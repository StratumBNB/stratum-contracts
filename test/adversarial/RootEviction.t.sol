// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {TestHub} from "../mocks/TestHub.sol";
import {AnyTokenVerifier} from "../../contracts/AnyTokenVerifier.sol";
import {IVerifierVault} from "../../contracts/interfaces/IVerifier.sol";
import {IStratumHub} from "../../contracts/interfaces/IStratum.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {YesVerifier} from "../VaultExits.t.sol";

/// Regression test. The bug, fixed before launch: anyone could push every pending proof's root out of the
/// 4096-root history with a token they minted themselves. The token verifier admits any plain 18-decimal token
/// (OpenTokenVerifier on 56, AnyTokenVerifier here: same rule for a fresh token), `minShield` is 0 for every token,
/// deposits are free, and every `shield` is one root: 4096 one-wei shields (~5B gas, ~0.25 BNB) invalidated every proof
/// built against an older root (prepared proofs, limit-order tickets). No funds at risk: liveness only.
/// The fix: the deployed vault has rootHistorySize = 2^20 (deployments/56.json). The vault keeps every root's
/// insert number (rootSeq), so the gas of a shield / transact and the storage it writes do not depend on the history
/// length (measured below); the same eviction now takes 2^20 shields (~1.3T gas, ~63 BNB at 0.05 gwei, thousands of
/// full blocks).
contract RootEvictionTest is Test {
    using stdJson for string;

    address admin = makeAddr("admin");
    address attacker = makeAddr("attacker");
    TestHub hub;
    StratumVault vault;
    MockERC20 junk;
    uint32 history56;

    function setUp() public {
        history56 = uint32(vm.readFile("./deployments/56.json").readUint(".rootHistorySize"));
        hub = new TestHub(admin, admin, address(0));
        vm.prank(attacker);
        junk = new MockERC20("Junk", "JUNK");
        junk.mint(attacker, 1e30);
        vault = _vault(history56);
    }

    function _vault(uint32 history) internal returns (StratumVault v) {
        v = new StratumVault(
            IVerifierVault(address(new YesVerifier())), IVerifierVault(address(new YesVerifier())), 32, history,
            IStratumHub(address(hub)), IVerifierVault(address(0)), 0
        );
        address tv = address(new AnyTokenVerifier());
        vm.prank(admin);
        v.setTokenVerifier(tv);
        vm.prank(attacker);
        junk.approve(address(v), type(uint256).max);
    }

    function test_mainnetHistoryIs2pow20() public view {
        assertEq(history56, 1 << 20, "56.json rootHistorySize");
        assertEq(vault.rootHistorySize(), 1 << 20);
    }

    /// the attack, on the mainnet parameters: 4096 junk shields no longer push the pending proof's root out
    function test_junkTokenShieldsNoLongerEvictAPendingRoot() public {
        bytes32 victimRoot = vault.getLastRoot(); // a user's proof was built against this root
        assertTrue(vault.isKnownRoot(victimRoot));
        vm.startPrank(attacker);
        vm.pauseGasMetering(); // 4096 shields exceed one test's gas budget
        for (uint256 i; i < 4096; i++) {
            vault.shield(IERC20(address(junk)), 1, 1, i + 1, "");
        }
        vm.resumeGasMetering();
        vm.stopPrank();
        assertTrue(vault.isKnownRoot(victimRoot), "the pending proof's root is still accepted");
        assertEq(vault.rootCount() - vault.rootSeq(victimRoot), 4096);
        // what an eviction needs now: rootHistorySize - 4096 more roots
        assertEq(uint256(vault.rootHistorySize()) - 4096, (1 << 20) - 4096);
    }

    /// gas and storage of the hot paths are the same with a 4096 and a 2^20 history (rootSeq: one slot per root, and
    /// isKnownRoot is one SLOAD + a comparison whatever the history)
    function test_historyLengthCostsNothing() public {
        StratumVault small = _vault(4096);
        StratumVault big = _vault(1 << 20);
        (uint256 gSmall, uint256 wSmall) = _shieldCost(small);
        (uint256 gBig, uint256 wBig) = _shieldCost(big);
        console2.log("shield gas, history 4096 / 2^20:", gSmall, gBig);
        console2.log("storage slots written per shield, 4096 / 2^20:", wSmall, wBig);
        assertEq(gSmall, gBig, "shield gas");
        assertEq(wSmall, wBig, "storage written");
        bytes32 r1 = small.getLastRoot();
        bytes32 r2 = big.getLastRoot();
        uint256 g = gasleft();
        small.isKnownRoot(r1);
        uint256 k1 = g - gasleft();
        g = gasleft();
        big.isKnownRoot(r2);
        uint256 k2 = g - gasleft();
        console2.log("isKnownRoot gas, 4096 / 2^20:", k1, k2);
        assertEq(k1, k2, "isKnownRoot gas");
    }

    function _shieldCost(StratumVault v) internal returns (uint256 gasUsed, uint256 slotsWritten) {
        vm.startPrank(attacker);
        v.shield(IERC20(address(junk)), 1, 1, 1, ""); // cold tree slots
        vm.record();
        uint256 g = gasleft();
        v.shield(IERC20(address(junk)), 1, 1, 2, "");
        gasUsed = g - gasleft();
        (, bytes32[] memory writes) = vm.accesses(address(v));
        slotsWritten = writes.length;
        vm.stopPrank();
    }
}
