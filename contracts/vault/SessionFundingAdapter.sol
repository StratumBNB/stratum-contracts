// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IWETH} from "../interfaces/IExternal.sol";
import {IStratumAdapter, IStratumHub} from "../interfaces/IStratum.sol";

/// @title SessionFundingAdapter: withdraw WBNB from the vault as NATIVE BNB ("Fast mode" sessions, docs/adapters.md)
/// @notice A fresh session address that receives only WBNB cannot pay gas for its first transaction. Withdrawing
///         through this adapter (extData.recipient = adapter, adapterData = abi.encode(to)) unwraps the WBNB and
///         sends native BNB to `to`, so a session is usable right away without any public top-up that would link it.
///         Charges the same unshield fee as a direct vault withdrawal (hub.unshieldFee, capped at 1%, bounded gas),
///         so it is not a way around the protocol fee. Holds nothing between transactions.
contract SessionFundingAdapter is IStratumAdapter, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_FEE_BPS = 100; // same cap as StratumVault.MAX_UNSHIELD_FEE_BPS
    uint256 internal constant FEE_QUERY_GAS = 300_000;

    IStratumHub public immutable hub;
    address public immutable vault;
    IWETH public immutable wbnb;

    event SessionFunded(address indexed to, uint256 amount, uint256 fee);

    constructor(IStratumHub _hub, address _vault, IWETH _wbnb) {
        hub = _hub;
        vault = _vault;
        wbnb = _wbnb;
    }

    receive() external payable {
        require(msg.sender == address(wbnb), "only WBNB");
    }

    function onUnshield(IERC20 token, uint256 amount, bytes calldata data) external nonReentrant {
        require(msg.sender == vault, "only vault");
        require(address(token) == address(wbnb), "WBNB only");
        address to = abi.decode(data, (address));
        require(to != address(0), "no recipient");

        uint256 fee = _fee(to, amount);
        // a fee the treasury cannot take (e.g. frozen in this token) stays with the user, as in a plain withdrawal
        // (StratumVault._collectUnshieldFee): the adapter never blocks the user's exit over the fee
        if (fee > 0 && !token.trySafeTransfer(hub.feeRouter(), fee)) fee = 0;
        uint256 net = amount - fee;
        wbnb.withdraw(net);
        (bool ok,) = to.call{value: net}("");
        require(ok, "send failed");
        emit SessionFunded(to, net, fee);
    }

    function _fee(address to, uint256 amount) internal view returns (uint256 fee) {
        try hub.unshieldFee{gas: FEE_QUERY_GAS}(to, amount) returns (uint256 f) {
            fee = f;
        } catch {
            return 0;
        }
        uint256 cap = (amount * MAX_FEE_BPS) / 10_000;
        if (fee > cap) fee = cap;
    }
}
