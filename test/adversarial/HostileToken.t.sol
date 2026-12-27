// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";

/// An 18-decimal token that passes the open token rule and, on every transfer, re-enters the vault with whatever call
/// it was armed with (and records whether that call succeeded), and can lie about the vault's balance.
contract HostileToken is ERC20 {
    address public target;
    bytes public reenter;
    bool public reentered;
    bool public reenterOk;
    uint256 public lieBonus;

    constructor() ERC20("Hostile", "HOST") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function arm(address t, bytes calldata d) external {
        target = t;
        reenter = d;
    }

    function setLie(uint256 b) external {
        lieBonus = b;
    }

    function balanceOf(address a) public view override returns (uint256) {
        return super.balanceOf(a) + (a == target ? lieBonus : 0);
    }

    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (target != address(0) && reenter.length > 0 && !reentered) {
            reentered = true;
            (reenterOk,) = target.call(reenter);
        }
    }
}

/// Attack test: what a hostile token admitted through the open token rule can do. HELD: every re-entry into the vault
/// from a transfer hook fails (deposit, withdrawal, release, shield), and a lying balanceOf only breaks its own pool.
contract HostileTokenTest is VaultExitsBase {
    HostileToken host;
    address attacker = makeAddr("attacker");

    function setUp() public {
        _setUpVault(); // AnyTokenVerifier admits any 18-decimal token, like OpenTokenVerifier for a plain ERC-20
        _deposit(tokenA, 10_000 ether);
        host = new HostileToken();
        host.mint(attacker, 1e30);
        vm.prank(attacker);
        host.approve(address(vault), type(uint256).max);
    }

    function _armAndShield(bytes memory call) internal {
        host.arm(address(vault), call);
        vm.prank(attacker);
        vault.shield(IERC20(address(host)), 1 ether, 1, 1, "");
        assertTrue(host.reentered(), "hook ran");
        assertFalse(host.reenterOk(), "re-entry refused");
    }

    function test_reentryFromDepositHookFails_shield() public {
        _armAndShield(abi.encodeCall(StratumVault.shield, (IERC20(address(host)), 1, 1, 2, "")));
    }

    function test_reentryFromDepositHookFails_transactWithdrawOtherToken() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 100 ether, attacker);
        _armAndShield(abi.encodeCall(StratumVault.transact, (p, e)));
        assertEq(tokenA.balanceOf(attacker), 0);
    }

    function test_reentryFromDepositHookFails_releaseExit() public {
        _withdraw(address(tokenA), 5_000 ether, recipient); // queued (threshold 1,000)
        vm.warp(block.timestamp + vault.EXIT_DELAY());
        _armAndShield(abi.encodeCall(vault.releaseExit, (0)));
        assertFalse(vault.exits(0).done);
    }

    /// a balanceOf that lies upwards cannot make the vault accept a deposit it did not get ("fee-on-transfer" check
    /// compares the delta to the amount), and it never touches token A's pool
    function test_lyingBalanceOnlyAffectsItsOwnPool() public {
        host.arm(address(vault), "");
        host.setLie(5 ether);
        vm.prank(attacker);
        vault.shield(IERC20(address(host)), 1 ether, 1, 1, ""); // the lie is constant: the delta is right
        assertEq(tokenA.balanceOf(address(vault)), 10_000 ether);
        // withdrawing host notes pays host tokens only
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(host), 1 ether, attacker);
        vault.transact(p, e);
        assertEq(tokenA.balanceOf(address(vault)), 10_000 ether, "token A untouched");
    }
}
