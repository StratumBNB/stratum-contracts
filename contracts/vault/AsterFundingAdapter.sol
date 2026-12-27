// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IStratumAdapter, IStratumHub} from "../interfaces/IStratum.sol";

/// @notice Aster's BSC deposit vault (docs/adapters.md): credits `forAddress` on Aster, not msg.sender
interface IAsterVault {
    function depositFor(address currency, address forAddress, uint256 amount, uint256 broker) external payable;
}

/// @title AsterFundingAdapter: fund a one-time Aster perps account straight from the vault
/// @notice A vault withdrawal to this adapter (extData.recipient = adapter, adapterData = abi.encode(account, broker))
///         takes the funding fee and calls `aster.depositFor(token, account, net, broker)`: the one-time account is
///         credited on Aster without ever holding the tokens on BSC, so no public transfer links it to anything.
///         The account then trades through Aster's API with its own key (an API key registered from it).
///         Rules, the same as every other adapter that sends value out of the vault:
///           * it must be flagged `vault.setExitAdapter` (exit limits apply) and `hub.setAdapter`;
///           * the fee is the vault's withdraw fee (hub.unshieldFee, read with bounded gas, capped at 1%, 0 if the
///             hub cannot answer), the same as SessionFundingAdapter: funding perps is never a cheaper way out of the
///             vault than a withdrawal. It goes to hub.feeRouter();
///           * it holds nothing between transactions: all of `amount` leaves in the same call (fee + deposit).
///         The return path (Aster withdrawal -> the account -> a public vault.shield) needs a little native BNB on the
///         account: a separate SessionFundingAdapter gas drop, not this adapter.
contract AsterFundingAdapter is IStratumAdapter, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_FEE_BPS = 100; // 1%, same hard cap as StratumVault.MAX_UNSHIELD_FEE_BPS
    uint256 internal constant FEE_QUERY_GAS = 300_000;

    IStratumHub public immutable hub;
    address public immutable vault;
    IAsterVault public immutable aster;
    /// @notice tokens Aster accepts as margin that this adapter may deposit (the admin lists them)
    mapping(address => bool) public isCurrency;

    event CurrencySet(address indexed token, bool enabled);
    event AsterFunded(address indexed token, address indexed account, uint256 amount, uint256 fee, uint256 broker);

    constructor(IStratumHub _hub, address _vault, IAsterVault _aster) {
        require(address(_aster).code.length > 0, "no aster vault");
        hub = _hub;
        vault = _vault;
        aster = _aster;
    }

    modifier onlyAdmin() {
        require(msg.sender == hub.owner(), "only admin");
        _;
    }

    function setCurrency(address token, bool enabled) external onlyAdmin {
        isCurrency[token] = enabled;
        emit CurrencySet(token, enabled);
    }

    /// @param data abi.encode(address account, uint256 broker): the one-time Aster account (an address without code,
    ///        so it can sign Aster API requests) and Aster's broker id (1000 = spot, anything else = futures)
    function onUnshield(IERC20 token, uint256 amount, bytes calldata data) external nonReentrant {
        require(msg.sender == vault, "only vault");
        require(isCurrency[address(token)], "currency not listed");
        (address account, uint256 broker) = abi.decode(data, (address, uint256));
        require(account != address(0) && account.code.length == 0, "account must be a plain address");

        uint256 before = token.balanceOf(address(this)); // includes `amount`, already sent here by the vault
        uint256 fee = fundingFee(account, amount);
        // a fee the treasury cannot take (e.g. frozen in this token) stays with the user, as in a plain withdrawal
        // (StratumVault._collectUnshieldFee): the adapter never blocks the user's exit over the fee
        if (fee > 0 && !token.trySafeTransfer(hub.feeRouter(), fee)) fee = 0;
        uint256 net = amount - fee;
        require(net > 0, "amount too small");
        token.forceApprove(address(aster), net);
        aster.depositFor(address(token), account, net, broker);
        token.forceApprove(address(aster), 0);
        // exactly `amount` left: nothing of the user's funds stays here, and Aster pulled all of `net`
        require(before - token.balanceOf(address(this)) == amount, "deposit not pulled");
        emit AsterFunded(address(token), account, net, fee, broker);
    }

    /// @notice the fee of funding `account` with `amount`: the vault's withdraw fee for it, capped at 1%
    function fundingFee(address account, uint256 amount) public view returns (uint256 fee) {
        try hub.unshieldFee{gas: FEE_QUERY_GAS}(account, amount) returns (uint256 f) {
            fee = f;
        } catch {
            return 0;
        }
        uint256 cap = (amount * MAX_FEE_BPS) / 10_000;
        if (fee > cap) fee = cap;
    }

    /// @notice return tokens sent here by mistake (the adapter holds nothing between transactions)
    function rescue(address token, address to, uint256 amount) external onlyAdmin nonReentrant {
        IERC20(token).safeTransfer(to, amount);
    }
}
