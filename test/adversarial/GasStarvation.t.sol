// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {OpenTokenVerifier} from "../../contracts/OpenTokenVerifier.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";

contract EmptyLaunchpad {
    function pools(address) external pure returns (uint256, uint256) {
        return (0, 0);
    }
}

/// a rebasing-style token: its marker answers, but burns some gas first
contract RebasingMarked is ERC20("Shares", "SHR") {
    mapping(uint256 => uint256) internal s;

    constructor(address to) {
        _mint(to, 1e30);
    }

    function sharesOf(address) external view returns (uint256 x) {
        for (uint256 i; i < 15; i++) x += s[i]; // ~32k gas, all cold
        x += 1;
    }
}

/// Attacks that failed. The vault and the open verifier use bounded-gas calls whose failure is
/// swallowed (the withdraw fee is skipped, a marker counts as absent). The caller picks the gas limit, so can a
/// starved inner call fail while the rest of the transaction still succeeds? No: a call that runs out leaves 1/64.
contract GasStarvationTest is VaultExitsBase {
    function setUp() public {
        _setUpVault();
        vm.prank(admin);
        hub.setFees(0, 30);
        _deposit(tokenA, 50_000 ether);
    }

    function test_held_noGasLimitSkipsTheWithdrawFee() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 100 ether, recipient);
        bytes memory call = abi.encodeCall(StratumVault.transact, (p, e));
        uint256 snap = vm.snapshotState();
        uint256 paid;
        for (uint256 g = 200_000; g < 3_000_000; g += 1_500) {
            vm.cool(address(hub));
            vm.cool(address(tokenA));
            (bool ok,) = address(vault).call{gas: g}(call);
            if (ok) {
                assertEq(tokenA.balanceOf(address(feeRouter)), 0.3 ether, "a withdrawal without the fee");
                if (++paid == 40) break;
            }
            vm.revertToState(snap);
        }
        assertEq(paid, 40, "the loop crossed the success threshold");
    }

    function test_held_noGasLimitAdmitsAMarkedToken() public {
        OpenTokenVerifier v = new OpenTokenVerifier(address(0), address(new EmptyLaunchpad()));
        RebasingMarked t = new RebasingMarked(user);
        vm.prank(admin);
        vault.setTokenVerifier(address(v));
        vm.prank(user);
        t.approve(address(vault), type(uint256).max);
        assertFalse(vault.isTokenAllowed(address(t)));
        bytes memory call = abi.encodeCall(StratumVault.shield, (IERC20(address(t)), 1 ether, 1, 1, ""));
        for (uint256 g = 30_000; g < 3_000_000; g += 2_000) {
            vm.cool(address(t));
            vm.prank(user);
            (bool ok,) = address(vault).call{gas: g}(call);
            assertFalse(ok, "a rebasing token got in");
        }
    }
}
