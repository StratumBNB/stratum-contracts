// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IWETH, IPermit2} from "../interfaces/IExternal.sol";
import {IStratumAdapter, IStratumHub} from "../interfaces/IStratum.sol";
import {StratumVault} from "./StratumVault.sol";
import {SwapLeg2} from "./SwapLeg2.sol";

/// @title TicketSwapAdapter: pre-proved vault swaps ("trade tickets"), docs/adapters.md
/// @notice A ticket is a vault JoinSplit proved in advance that unshields a STANDARD amount (e.g. 1 WBNB) to this
///         adapter. Its proof-bound `adapterData` fixes WHO gets the output (note key + blinding), until when the
///         ticket is valid, optionally which token may be bought, and a one-time ORDER KEY. What to buy (target,
///         calldata, tokenOut, minOut, deadline) is chosen at click time and signed with the order key (EIP-712,
///         secp256k1), so a click needs a ~2 ms signature instead of a multi-second proof.
///
///         Flow (one transaction, sent by any relayer):
///           execute(proof, extData, order, sig)
///             -> check the order signature against ticket.orderSigner, deadlines, executor
///             -> vault.transact(proof, extData)         (nullifiers spent, `amount` sent here, onUnshield called)
///             -> swap on a whitelisted target            (same rules as VaultSwapAdapter: exact-input, minOut)
///             -> vault.shield(tokenOut, out, ticket.notePubkey, ticket.blinding, order.encryptedOutput)
///         A ticket proof submitted to the vault directly (without a signed order) reverts in onUnshield, so nobody
///         can burn or misuse a ticket without the order key. Even WITH the order key the output can only go back
///         into the vault under the note key fixed by the proof.
/// @dev Nothing here depends on the proof system: the `Proof` struct is only passed through to the vault.
contract TicketSwapAdapter is IStratumAdapter, EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Proof-bound part of a ticket (= abi.encode(Ticket) in extData.adapterData)
    struct Ticket {
        address orderSigner; // one-time order key (secp256k1 address), never reused
        uint256 notePubkey; // output note owner (one-time Stratum note key)
        uint256 blinding; // output note blinding
        address tokenOut; // 0 = any vault-allowed token (buy tickets); sell tickets fix WBNB
        uint64 expiry; // unix seconds, quantized by the wallet; the ticket is dead after it
    }

    /// @notice Click-time part, signed by `orderSigner`
    struct Order {
        bytes32 ticket; // keccak256(extData.adapterData)
        address executor; // relayer allowed to submit (0 = anyone)
        address target; // whitelisted router / bonding curve
        bytes callData;
        bool nativeIn;
        bool nativeOut;
        bool usePermit2;
        address tokenOut;
        uint256 minOut;
        uint64 deadline; // unix seconds
        bytes encryptedOutput; // note ciphertext for the wallet (carries the asset, so it is made at click time)
        // ---- leg 2 (two-leg orders only, same meaning as in VaultSwapAdapter.Order; mid == 0 = single leg)
        address mid; // intermediate token: leg 1 output, fully consumed by leg 2
        address target2; // whitelisted router of leg 2 (pays `mid` by plain approve or Permit2)
        bytes callData2; // leg 2 exact-input call; the adapter writes leg 1's output at `amountOffset2`
        uint256 amountOffset2; // byte offset of leg 2's amountIn word in callData2
        bool usePermit2Leg2; // leg 2 pulls `mid` through Permit2 (Universal Router) instead of a plain approve
    }

    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "TicketOrder(bytes32 ticket,address executor,address target,bytes callData,bool nativeIn,bool nativeOut,bool usePermit2,address tokenOut,uint256 minOut,uint64 deadline,bytes encryptedOutput,address mid,address target2,bytes callData2,uint256 amountOffset2,bool usePermit2Leg2)"
    );
    /// @notice the Permit2 that `usePermit2` orders approve through (PancakeSwap's own on BSC)
    address public immutable PERMIT2;

    IStratumHub public immutable hub;
    StratumVault public immutable vault;
    IWETH public immutable wbnb;
    uint16 public swapFeeBps = 30; // 0.3%, same as VaultSwapAdapter
    mapping(address => bool) public isTarget;

    /// @dev ticket id the vault is expected to unshield for (set only inside execute)
    bytes32 private transient _expected;

    event TargetSet(address target, bool enabled);
    event SwapFeeSet(uint16 bps);
    event TicketSwap(
        bytes32 indexed ticket, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, uint256 fee
    );

    /// @param name EIP-712 domain name. "bnbp ticket" on BNB Chain; it must
    ///        equal TICKET_EIP712.name in the client library.
    constructor(IStratumHub _hub, StratumVault _vault, IWETH _wbnb, address _permit2, string memory name, string memory version)
        EIP712(name, version)
    {
        require(_permit2 != address(0), "no permit2");
        hub = _hub;
        vault = _vault;
        wbnb = _wbnb;
        PERMIT2 = _permit2;
    }

    receive() external payable {}

    modifier onlyAdmin() {
        require(msg.sender == hub.owner(), "only admin");
        _;
    }

    function setTarget(address t, bool e) external onlyAdmin {
        isTarget[t] = e;
        emit TargetSet(t, e);
    }

    function setSwapFee(uint16 bps) external onlyAdmin {
        require(bps <= 100, "fee too high");
        swapFeeBps = bps;
        emit SwapFeeSet(bps);
    }

    // ------------------------------------------------------------------ views

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function hashOrder(Order calldata o) public view returns (bytes32) {
        // every member encodes to one 32-byte word, so the two halves concatenate to the single abi.encode of the
        // struct hash (split only to stay within the stack limit)
        bytes memory head = abi.encode(
            ORDER_TYPEHASH,
            o.ticket,
            o.executor,
            o.target,
            keccak256(o.callData),
            o.nativeIn,
            o.nativeOut,
            o.usePermit2,
            o.tokenOut,
            o.minOut,
            o.deadline,
            keccak256(o.encryptedOutput)
        );
        bytes memory leg2 = abi.encode(o.mid, o.target2, keccak256(o.callData2), o.amountOffset2, o.usePermit2Leg2);
        return _hashTypedDataV4(keccak256(bytes.concat(head, leg2)));
    }

    // ------------------------------------------------------------------ entry points

    /// @notice Execute a ticket with a signed order. Callable by any relayer (or only `order.executor`).
    /// @dev If extData.relayer is this adapter ("open ticket"), the vault pays the relayer fee here and it is
    ///      forwarded to msg.sender, so the ticket does not depend on one relayer being online.
    function execute(StratumVault.Proof calldata p, StratumVault.ExtData calldata e, Order calldata o, bytes calldata sig)
        external
        nonReentrant
        returns (uint256 out)
    {
        require(e.recipient == address(this) && e.extAmount < 0, "not a ticket");
        bytes32 id = keccak256(e.adapterData);
        Ticket memory t = abi.decode(e.adapterData, (Ticket));
        require(o.ticket == id, "order for another ticket");
        require(block.timestamp <= o.deadline, "order expired");
        require(block.timestamp <= t.expiry, "ticket expired");
        require(o.executor == address(0) || o.executor == msg.sender, "wrong executor");
        require(t.tokenOut == address(0) || t.tokenOut == o.tokenOut, "token not allowed by ticket");
        require(t.orderSigner != address(0) && ECDSA.recover(hashOrder(o), sig) == t.orderSigner, "bad order signature");

        IERC20 tokenIn = IERC20(e.token);
        uint256 amount = uint256(-e.extAmount);

        // open ticket: the relayer fees the vault pays here are forwarded to msg.sender. Measured as balance deltas:
        // the vault keeps its withdraw fee from a relayer fee, and nothing else held here is forwarded.
        bool open = e.relayer == address(this);
        uint256 inBefore = open ? tokenIn.balanceOf(address(this)) : 0;
        uint256 gasBefore = open && e.gasToken != e.token && e.gasFee > 0 ? IERC20(e.gasToken).balanceOf(address(this)) : 0;

        _expected = id;
        vault.transact(p, e); // spends the nullifiers, sends `amount` of tokenIn here, calls onUnshield
        require(_expected == bytes32(0), "not unshielded");

        uint256 fee;
        (out, fee) = _swapAndShield(tokenIn, amount, o, t);

        if (open) {
            // tokenIn: `amount` arrived and was spent exactly (swap fee + swap input, "partial fill" check), so its
            // delta is the relayer fee (plus the gas fee when the gas note is in the same token)
            _forward(tokenIn, inBefore);
            if (e.gasToken != e.token && e.gasFee > 0) _forward(IERC20(e.gasToken), gasBefore);
        }
        emit TicketSwap(id, address(tokenIn), o.tokenOut, amount - fee, out, fee);
    }

    /// @notice Called by the vault inside execute. Rejects any unshield to this adapter that execute did not expect.
    function onUnshield(IERC20, uint256, bytes calldata data) external {
        require(msg.sender == address(vault), "only vault");
        bytes32 id = _expected;
        require(id != bytes32(0) && keccak256(data) == id, "no signed order");
        _expected = bytes32(0);
    }

    /// @notice Return tokens or BNB sent here by mistake. Holds nothing between transactions.
    function rescue(address token, address to, uint256 amount) external onlyAdmin nonReentrant {
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "send failed");
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    // ------------------------------------------------------------------ internal

    function _forward(IERC20 token, uint256 before) internal {
        uint256 b = token.balanceOf(address(this));
        if (b > before) token.safeTransfer(msg.sender, b - before);
    }

    /// @dev Same swap rules as VaultSwapAdapter.onUnshield; the shield runs after transact returned (vault unlocked).
    function _swapAndShield(IERC20 tokenIn, uint256 amount, Order calldata o, Ticket memory t)
        internal
        returns (uint256 out, uint256 fee)
    {
        require(isTarget[o.target], "target not allowed");
        require(!(o.nativeIn && o.nativeOut), "native in and out");
        require(!(o.nativeIn && o.usePermit2), "native in with permit2");
        require(amount <= type(uint160).max, "amount too large");
        require(vault.isTokenAllowed(o.tokenOut), "token not allowed");

        fee = (amount * swapFeeBps) / 10_000;
        // a fee the treasury cannot take (e.g. frozen in this token) stays with the user, as in a plain withdrawal
        // (StratumVault._collectUnshieldFee): the adapter never blocks the user's exit over the fee
        if (fee > 0 && !tokenIn.trySafeTransfer(hub.feeRouter(), fee)) fee = 0;
        out = _swap(tokenIn, amount - fee, o);

        IERC20 tokenOut = IERC20(o.tokenOut);
        tokenOut.forceApprove(address(vault), out);
        vault.shield(tokenOut, out, t.notePubkey, t.blinding, o.encryptedOutput);
    }

    function _swap(IERC20 tokenIn, uint256 amountIn, Order calldata o) internal returns (uint256 out) {
        bool twoLeg = o.mid != address(0);
        if (twoLeg) {
            require(isTarget[o.target2], "target not allowed");
            require(!o.nativeIn && !o.nativeOut, "two-leg orders are ERC-20 only");
            require(o.mid != address(tokenIn) && o.mid != o.tokenOut, "bad mid");
        }
        uint256 midBefore = twoLeg ? IERC20(o.mid).balanceOf(address(this)) : 0;
        uint256 outBefore = _balanceOut(o);
        uint256 inBefore = tokenIn.balanceOf(address(this));
        // native balance is measured, never assumed zero: anyone can send BNB here
        uint256 nativeBefore = address(this).balance;
        bool ok;
        bytes memory ret;
        if (o.nativeIn) {
            require(address(tokenIn) == address(wbnb), "nativeIn needs WBNB");
            wbnb.withdraw(amountIn);
            (ok, ret) = o.target.call{value: amountIn}(o.callData);
        } else if (o.usePermit2) {
            // allowance valid for this block only, cleared right after the call
            tokenIn.forceApprove(PERMIT2, amountIn);
            IPermit2(PERMIT2).approve(address(tokenIn), o.target, uint160(amountIn), uint48(block.timestamp));
            (ok, ret) = o.target.call(o.callData);
            IPermit2(PERMIT2).approve(address(tokenIn), o.target, 0, 0);
            tokenIn.forceApprove(PERMIT2, 0);
        } else {
            tokenIn.forceApprove(o.target, amountIn);
            (ok, ret) = o.target.call(o.callData);
            tokenIn.forceApprove(o.target, 0);
        }
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        if (twoLeg) SwapLeg2.run(IERC20(o.mid), midBefore, o.target2, o.callData2, o.amountOffset2, o.usePermit2Leg2, PERMIT2);
        // exact-input: nothing of the input may stay behind
        require(inBefore - tokenIn.balanceOf(address(this)) == amountIn, "partial fill");
        if (o.nativeIn) require(address(this).balance <= nativeBefore, "native leftover");

        out = _balanceOut(o) - outBefore;
        require(out >= o.minOut && out > 0, "slippage");
        if (o.nativeOut) {
            require(o.tokenOut == address(wbnb), "nativeOut needs WBNB");
            wbnb.deposit{value: out}();
        }
    }

    function _balanceOut(Order calldata o) internal view returns (uint256) {
        return o.nativeOut ? address(this).balance : IERC20(o.tokenOut).balanceOf(address(this));
    }
}
