// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ISanctionsOracle {
    function isSanctioned(address account) external view returns (bool);
}

/// @title TestGuard (TEST-ONLY)
/// @notice A test-only stand-in for the deposit screening contract: an allowlist mode and a sanctions oracle. Like the
///         deployed one it fails closed: an oracle that cannot answer refuses deposits. Withdrawals never ask it.
contract TestGuard {
    address public immutable owner;
    bool public allowlistOnly;
    mapping(address => bool) public allowlisted;
    ISanctionsOracle public sanctionsOracle;

    constructor(address owner_) {
        owner = owner_;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "TestGuard: only owner");
        _;
    }

    function isAllowed(address account) external view returns (bool) {
        if (allowlistOnly && !allowlisted[account]) return false;
        if (address(sanctionsOracle) != address(0)) {
            try sanctionsOracle.isSanctioned{gas: 100_000}(account) returns (bool listed) {
                if (listed) return false;
            } catch {
                return false;
            }
        }
        return true;
    }

    function setAllowlistOnly(bool enabled) external onlyOwner {
        allowlistOnly = enabled;
    }

    function setAllowlisted(address[] calldata accounts, bool value) external onlyOwner {
        for (uint256 i; i < accounts.length; i++) allowlisted[accounts[i]] = value;
    }

    function setSanctionsOracle(address oracle) external onlyOwner {
        sanctionsOracle = ISanctionsOracle(oracle);
    }
}

/// @dev TEST-ONLY sanctions oracle: anyone can list an address
contract TestSanctionsOracle is ISanctionsOracle {
    mapping(address => bool) public isSanctioned;

    function set(address account, bool listed) external {
        isSanctioned[account] = listed;
    }
}

/// @dev TEST-ONLY fee recipient: a contract without functions, so its balance is exactly the fees it was sent
contract TestFeeSink {}
