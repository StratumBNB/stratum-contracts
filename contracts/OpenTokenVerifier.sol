// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LaunchpadTokenVerifier} from "./LaunchpadTokenVerifier.sol";

/// @title OpenTokenVerifier
/// @notice Every token can be traded privately, plus the launchpad rule of
///         LaunchpadTokenVerifier. A token without an admin listing is admitted when EITHER
///           * a launchpad created it (OpenFour Core knows it / the test launchpad launched it), 18 decimals; or
///           * it is a plain 18-decimal ERC-20 (code, supply > 0) that shows none of the "listing required" markers:
///               - rebasing balances (Backed xStocks `multiplier()`, Lido-style `sharesOf`, Aave-style
///                 `scaledBalanceOf`): a note holds a fixed amount, a rebasing balance would drift away from it;
///               - transfer rules run by an issuer (ERC-3643 `identityRegistry()` / `compliance()`, Ondo Global
///                 Markets `tokenPauseManager()`, ERC-1404 `detectTransferRestriction`, `isWhitelisted` allowlists):
///                 such a token may refuse to leave the vault, so it enters only through an explicit listing
///                 (`vault.setToken`) with its own USD-sized limits (the deploy lists the tokenized stocks that way);
///               - the calling vault is on the token's blocklist right now (`isBlacklisted` / `isBlackListed` /
///                 `isFrozen`): a deposit would be trapped.
///         Fee-on-transfer tokens are refused by the vault itself (balance check on every deposit and swap output).
///         Every other decimals count needs a listing: the default limits are raw amounts sized for 18 decimals.
///         The admin can still block any token (`vault.setToken(t, false, true)`).
///         Every probe is a bounded-gas staticcall; a probe that reverts means "marker absent", never a revert here.
contract OpenTokenVerifier is LaunchpadTokenVerifier {
    uint256 internal constant PROBE_GAS = 60_000;

    constructor(address _openFourCore, address _testLaunchpad) LaunchpadTokenVerifier(_openFourCore, _testLaunchpad) {}

    function isAllowedToken(address token) external view override returns (bool) {
        if (token.code.length == 0 || !_eighteenDecimals(token)) return false;
        if (_fromOpenFour(token) || _fromTestLaunchpad(token)) return true;
        return !needsListing(token) && !_blocksCaller(token);
    }

    /// @notice true if `token` shows a marker that keeps it out of the permissionless path (rebasing balances or
    ///         issuer-run transfer rules): it can still be traded once the admin lists it explicitly
    function needsListing(address token) public view returns (bool) {
        address self = address(this);
        return _answers(token, abi.encodeWithSignature("multiplier()"))
            || _answers(token, abi.encodeWithSignature("sharesOf(address)", self))
            || _answers(token, abi.encodeWithSignature("scaledBalanceOf(address)", self))
            || _answers(token, abi.encodeWithSignature("identityRegistry()"))
            || _answers(token, abi.encodeWithSignature("compliance()"))
            || _answers(token, abi.encodeWithSignature("tokenPauseManager()"))
            || _answers(token, abi.encodeWithSignature("detectTransferRestriction(address,address,uint256)", self, self, 1))
            || _answers(token, abi.encodeWithSignature("isWhitelisted(address)", self))
            || _answers(token, abi.encodeWithSignature("whitelisted(address)", self));
    }

    /// @notice true if `token` exposes rebasing balances (never listable: a note holds a fixed amount)
    function isRebasing(address token) public view returns (bool) {
        address self = address(this);
        return _answers(token, abi.encodeWithSignature("multiplier()"))
            || _answers(token, abi.encodeWithSignature("sharesOf(address)", self))
            || _answers(token, abi.encodeWithSignature("scaledBalanceOf(address)", self));
    }

    /// @dev the caller (the vault, which asks on every deposit) is blocked by the token right now
    function _blocksCaller(address token) internal view returns (bool) {
        return _true(token, abi.encodeWithSignature("isBlacklisted(address)", msg.sender))
            || _true(token, abi.encodeWithSignature("isBlackListed(address)", msg.sender))
            || _true(token, abi.encodeWithSignature("isFrozen(address)", msg.sender));
    }

    /// @dev the call succeeds and returns at least one word: the function exists
    function _answers(address token, bytes memory call) internal view returns (bool) {
        (bool ok, bytes memory r) = token.staticcall{gas: PROBE_GAS}(call);
        return ok && r.length >= 32;
    }

    /// @dev the call succeeds and its first word is non-zero
    function _true(address token, bytes memory call) internal view returns (bool) {
        (bool ok, bytes memory r) = token.staticcall{gas: PROBE_GAS}(call);
        if (!ok || r.length < 32) return false;
        uint256 w;
        assembly {
            w := mload(add(r, 32))
        }
        return w != 0;
    }
}
