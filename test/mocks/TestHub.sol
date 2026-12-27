// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TestGuard} from "./TestGuard.sol";

/// @title TestHub (TEST-ONLY)
/// @notice A test-only stand-in for the protocol hub: it answers the read-only `IStratumHub` getters that the vault
///         and its adapters consult, with values the tests can set. It is NOT the deployed hub and is never deployed
///         anywhere: it exists only so the tests in this folder can run without it.
/// @dev Defaults: no pause, a 0.3% withdrawal fee, limits of 1,000,000 tokens (18 decimals) per deposit and
///      10,000,000 per token in the vault. The owner is fixed at construction.
contract TestHub {
    uint256 internal constant BPS = 10_000;
    uint128 public constant INITIAL_DEFAULT_MAX_DEPOSIT = 1_000_000e18;
    uint128 public constant INITIAL_DEFAULT_TVL_CAP = 10_000_000e18;

    struct Limits {
        uint128 maxDeposit;
        uint128 tvlCap;
    }

    address public immutable owner;
    address public feeRouter;
    TestGuard public guard;
    bool public depositsPaused;
    uint16 public shieldFeeBps = 30;
    uint16 public unshieldFeeBps = 30;
    Limits public defaultLimits = Limits(INITIAL_DEFAULT_MAX_DEPOSIT, INITIAL_DEFAULT_TVL_CAP);

    mapping(address => bool) public isAdapter;
    mapping(address => bool) internal _hasLimits;
    mapping(address => Limits) internal _limits;

    constructor(address owner_, address feeRouter_, address guard_) {
        owner = owner_;
        feeRouter = feeRouter_;
        guard = TestGuard(guard_);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "TestHub: only owner");
        _;
    }

    // ------------------------------------------------------------------ IStratumHub getters

    function isAllowedDepositor(address account) external view returns (bool) {
        return address(guard) == address(0) || guard.isAllowed(account);
    }

    function poolLimits(address token) external view returns (uint128 maxDeposit, uint128 tvlCap) {
        Limits memory l = _hasLimits[token] ? _limits[token] : defaultLimits;
        return (l.maxDeposit, l.tvlCap);
    }

    function shieldFee(address, uint256 amount) external view returns (uint256) {
        return (amount * shieldFeeBps) / BPS;
    }

    function unshieldFee(address, uint256 amount) external view returns (uint256) {
        return (amount * unshieldFeeBps) / BPS;
    }

    // ------------------------------------------------------------------ test configuration

    function setAdapter(address account, bool enabled) external onlyOwner {
        isAdapter[account] = enabled;
    }

    function setDepositsPaused(bool paused) external onlyOwner {
        depositsPaused = paused;
    }

    function setFeeRouter(address recipient) external onlyOwner {
        feeRouter = recipient;
    }

    function setFees(uint16 shieldBps, uint16 unshieldBps) external onlyOwner {
        require(shieldBps <= 100 && unshieldBps <= 100, "fee too high");
        shieldFeeBps = shieldBps;
        unshieldFeeBps = unshieldBps;
    }

    function setLimits(address token, uint128 maxDeposit, uint128 tvlCap) external onlyOwner {
        _limits[token] = Limits(maxDeposit, tvlCap);
        _hasLimits[token] = true;
    }

    function setDefaultLimits(uint128 maxDeposit, uint128 tvlCap) external onlyOwner {
        require(maxDeposit != 0 && tvlCap != 0, "default limits must be finite");
        require(maxDeposit <= tvlCap, "maxDeposit above tvlCap");
        defaultLimits = Limits(maxDeposit, tvlCap);
    }
}
