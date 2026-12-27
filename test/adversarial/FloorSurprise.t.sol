// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VaultExitsBase} from "../VaultExits.t.sol";

/// Regression test. The bug, fixed before launch: the admin could turn a withdrawal that is normal right now into a
/// delayed one, by surprise, with `setExitFloor`. VaultExits promises the opposite ("Limits that make exits stricter take effect only
/// LIMITS_DELAY after they are announced, so the admin can never turn a withdrawal that is normal right now into a
/// delayed one by surprise").
///
/// A HIGHER floor applies at once, and every exit at or below the floor used to move to the small-exit window, which is
/// only windowCap / 10: an exit that fitted the main window could then be queued. The fix: a small exit that does not
/// fit its own window falls back to the main one.
contract FloorSurpriseTest is VaultExitsBase {
    function setUp() public {
        _setUpVault();
        _deposit(tokenA, 50_000 ether);
        // tokenA: threshold 1,000, window 5,000 (VaultExitsBase); floor 0 (the default)
    }

    function test_raisingTheFloorNeverDelaysANormalExit() public {
        assertTrue(vault.isNormalExit(address(tokenA), 900 ether), "normal right now");
        // the admin raises the floor in the block before the user's withdrawal (applies at once)
        vm.prank(admin);
        vault.setExitFloor(address(tokenA), 1_000 ether);
        // before the fix: 900 > 5,000 / 10 = 500 (the small-exit window), so the withdrawal was QUEUED
        assertTrue(vault.isNormalExit(address(tokenA), 900 ether), "still normal");
        _withdraw(address(tokenA), 900 ether, recipient);
        assertEq(vault.exitCount(), 0, "paid at once");
    }

    /// the bound the floor was introduced with still holds: small exits get at most windowCap / 10 on top of the
    /// main window per 24 h, whatever the floor
    function test_smallExitsStillBoundedToMainPlusATenth() public {
        vm.prank(admin);
        vault.setExitFloor(address(tokenA), 1_000 ether);
        for (uint256 i; i < 11; i++) {
            _withdraw(address(tokenA), 500 ether, recipient);
        }
        assertEq(vault.exitCount(), 0, "5,000 main + 500 small window");
        _withdraw(address(tokenA), 1 ether, recipient);
        assertEq(vault.exitCount(), 1, "the 5,500 bound holds");
    }

    /// fuzz: after ANY floor change by the admin, a withdrawal that was normal is still normal
    function testFuzz_noFloorChangeDelaysANormalExit(uint128 floor, uint256 amount, uint256 used) public {
        used = bound(used, 0, 4_000 ether);
        if (used > 0) _withdraw(address(tokenA), used, recipient);
        amount = bound(amount, 1, 1_000 ether);
        vm.assume(vault.isNormalExit(address(tokenA), amount));
        vm.prank(admin);
        vault.setExitFloor(address(tokenA), floor);
        uint256 count = vault.exitCount();
        _withdraw(address(tokenA), amount, recipient);
        assertEq(vault.exitCount(), count, "a normal exit was delayed by a floor change");
    }
}
