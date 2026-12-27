// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IComplianceGuard {
    /// @return true if funds from `account` may enter the shielded vault
    function isAllowed(address account) external view returns (bool);
}

/// @notice Contracts that receive unshielded funds atomically and act on them (swap, trade ticket, session or perps account funding).
interface IStratumAdapter {
    /// @dev Called by the vault right after `amount` of `token` was transferred to the adapter.
    ///      `data` is bound to the user's ZK proof through extDataHash, so a relayer cannot change it.
    function onUnshield(IERC20 token, uint256 amount, bytes calldata data) external;
}

/// @notice The multi-asset shielded vault: one Merkle tree for every token
interface IStratumVault {
    function shield(IERC20 token, uint256 amount, uint256 notePubkey, uint256 blinding, bytes calldata encryptedOutput)
        external;
    function isTokenAllowed(address token) external view returns (bool);
}

/// @notice Decides which tokens may enter the vault without being listed one by one
interface ITokenVerifier {
    function isAllowedToken(address token) external view returns (bool);
}

/// @notice The read-only protocol configuration the vault and its adapters consult. None of these getters can move user
///         funds: they decide whether a NEW deposit may enter, which contracts are adapters, and the fees.
interface IStratumHub {
    /// @notice the protocol admin: the only address allowed to call the admin functions of the vault and adapters
    function owner() external view returns (address);
    /// @notice where protocol fees are sent
    function feeRouter() external view returns (address);
    /// @notice true while NEW deposits are paused (withdrawals are never paused)
    function depositsPaused() external view returns (bool);
    /// @notice compliance screen for deposits
    function isAllowedDepositor(address account) external view returns (bool);
    /// @notice contracts the vault may hand unshielded funds to inside one transaction
    function isAdapter(address account) external view returns (bool);
    /// @notice per-token limits: largest single deposit and total value cap
    function poolLimits(address token) external view returns (uint128 maxDeposit, uint128 tvlCap);
    /// @notice fee on a withdrawal of `amount` (the vault caps it at 1%)
    function unshieldFee(address recipient, uint256 amount) external view returns (uint256);
}
