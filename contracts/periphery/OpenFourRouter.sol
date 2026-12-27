// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IStratumHub} from "../interfaces/IStratum.sol";

/// @notice OpenFour (Four.meme's open launch engine) Core, trading part (openfour-docs IOpenFourCore.sol)
interface IOpenFourCore {
    function buyByBudget(address token, uint256 maxPayAmount, uint256 minAmountOut, uint256 options, bytes calldata proof)
        external
        payable;
    function sell(address token, uint256 amount, uint256 minReceiveAmount, uint256 options, bytes calldata proof) external;
    function wrappedNative() external view returns (address);
}

/// @title OpenFourRouter: exact-input buys and sells on OpenFour bonding curves for the swap adapters
/// @notice The swap adapters require exact input (all of amountIn spent, no native left over). OpenFour Core does not
///         spend exactly: `buyByBudget` refunds a little unspent BNB to the caller, and at graduation it fills only
///         the rest of the curve and refunds the remainder (measured on a BSC-testnet fork). This router wraps Core:
///           buy(token, minOut, deadline)  payable: buyByBudget with all of msg.value; tokens to the caller. A refund
///                                         of up to MAX_REFUND_BPS (rounding dust) goes to hub.feeRouter(); a larger
///                                         one (a partial fill at graduation) reverts the whole trade.
///           sell(token, amount, minOut, deadline)  pulls `amount` from the caller, sells it on Core for WBNB
///                                         (RECEIVE_WRAPPED_NATIVE), pays all of it to the caller.
///         Both revert after `deadline` (unix seconds), like the Pancake routers: a vault swap order has no deadline
///         of its own, so without it a proof for a curve trade would stay executable as long as its root is in the
///         vault's root history, and whoever holds it could run it days later and sandwich it down to its stale
///         minOut (test/bnb/BnbAdapters.t.sol).
///         Holds nothing between calls. Always the plain trade entry points of Core (no tx.origin variants), with
///         options = 0 / 1 and an empty proof (the simple trade module ignores it). Tokens that need a proof
///         (presale signatures, per-address caps) are not supported.
contract OpenFourRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_REFUND_BPS = 10; // 0.1%
    uint256 internal constant RECEIVE_WRAPPED_NATIVE = 1;

    IOpenFourCore public immutable core;
    IERC20 public immutable wrappedNative;
    IStratumHub public immutable hub;

    event Bought(address indexed token, uint256 paid, uint256 refundDust, uint256 amountOut);
    event Sold(address indexed token, uint256 amountIn, uint256 received);

    constructor(IOpenFourCore _core, IStratumHub _hub) {
        core = _core;
        wrappedNative = IERC20(_core.wrappedNative());
        hub = _hub;
    }

    /// @dev Core pays refunds and native sell proceeds here
    receive() external payable {
        require(msg.sender == address(core), "only core");
    }

    function buy(address token, uint256 minOut, uint256 deadline) external payable nonReentrant returns (uint256 out) {
        require(block.timestamp <= deadline, "expired");
        require(msg.value > 0, "no value");
        uint256 nativeBefore = address(this).balance - msg.value;
        uint256 tokenBefore = IERC20(token).balanceOf(address(this));
        core.buyByBudget{value: msg.value}(token, msg.value, minOut, 0, "");
        uint256 refund = address(this).balance - nativeBefore;
        require(refund * 10_000 <= msg.value * MAX_REFUND_BPS, "partial fill");
        out = IERC20(token).balanceOf(address(this)) - tokenBefore;
        require(out > 0 && out >= minOut, "slippage");
        IERC20(token).safeTransfer(msg.sender, out);
        if (refund > 0) {
            (bool ok,) = hub.feeRouter().call{value: refund}("");
            require(ok, "dust send failed");
        }
        emit Bought(token, msg.value - refund, refund, out);
    }

    function sell(address token, uint256 amount, uint256 minOut, uint256 deadline) external nonReentrant returns (uint256 out) {
        require(block.timestamp <= deadline, "expired");
        IERC20 t = IERC20(token);
        uint256 tokenBefore = t.balanceOf(address(this));
        t.safeTransferFrom(msg.sender, address(this), amount);
        require(t.balanceOf(address(this)) - tokenBefore == amount, "fee-on-transfer token");
        uint256 wBefore = wrappedNative.balanceOf(address(this));
        t.forceApprove(address(core), amount);
        core.sell(token, amount, minOut, RECEIVE_WRAPPED_NATIVE, "");
        t.forceApprove(address(core), 0);
        require(t.balanceOf(address(this)) == tokenBefore, "partial sell");
        out = wrappedNative.balanceOf(address(this)) - wBefore;
        require(out > 0 && out >= minOut, "slippage");
        wrappedNative.safeTransfer(msg.sender, out);
        emit Sold(token, amount, out);
    }
}
