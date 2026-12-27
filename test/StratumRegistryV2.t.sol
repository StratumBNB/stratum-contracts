// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StratumRegistry} from "../contracts/StratumRegistry.sol";
import {StratumRegistryV2} from "../contracts/StratumRegistryV2.sol";

contract StratumRegistryV2Test is Test {
    StratumRegistry reg = new StratumRegistry();
    StratumRegistryV2 v2 = new StratumRegistryV2(reg);
    bytes32 constant H = keccak256("ml-kem key hash");
    address constant OTHER = address(0xBEEF);

    event PqKeyHashSet(string name, bytes32 pqKeyHash, address controller);

    function test_setAndResolve() public {
        reg.register("alice", 123, bytes32(uint256(456)));
        vm.expectEmit(address(v2));
        emit PqKeyHashSet("alice", H, address(this));
        v2.setPqKeyHash("alice", H);
        StratumRegistryV2.ShieldedAddressV2 memory a = v2.resolve("alice");
        assertEq(a.notePubkey, 123);
        assertEq(a.encryptionKey, bytes32(uint256(456)));
        assertEq(a.pqKeyHash, H);
        assertEq(a.controller, address(this));
        // the legacy registry is untouched: old wallets keep resolving the name (x25519 only)
        assertEq(reg.resolve("alice").notePubkey, 123);
    }

    function test_withoutPqKeyLooksLikeV1() public {
        reg.register("bob", 7, bytes32(uint256(8)));
        StratumRegistryV2.ShieldedAddressV2 memory a = v2.resolve("bob");
        assertEq(a.notePubkey, 7);
        assertEq(a.pqKeyHash, bytes32(0));
        StratumRegistryV2.ShieldedAddressV2 memory none = v2.resolve("nobody");
        assertEq(none.controller, address(0));
        assertEq(none.pqKeyHash, bytes32(0));
    }

    function test_onlyTheLegacyController() public {
        vm.expectRevert("not registered");
        v2.setPqKeyHash("carol", H);
        reg.register("carol", 1, bytes32(uint256(2)));
        vm.prank(OTHER);
        vm.expectRevert("not the controller");
        v2.setPqKeyHash("carol", H);
    }

    function test_hashDroppedWhenTheLegacyEntryChanges() public {
        reg.register("dave", 1, bytes32(uint256(2)));
        v2.setPqKeyHash("dave", H);
        // the controller re-registers new keys in StratumRegistry: the old PQ hash no longer applies
        reg.register("dave", 3, bytes32(uint256(4)));
        assertEq(v2.resolve("dave").pqKeyHash, bytes32(0));
        assertEq(v2.resolve("dave").notePubkey, 3);
        (bytes32 stored, bool current) = v2.pqKeyHashOf("dave");
        assertEq(stored, H, "the old hash is still stored");
        assertFalse(current, "but stale");
        v2.setPqKeyHash("dave", keccak256("new"));
        assertEq(v2.resolve("dave").pqKeyHash, keccak256("new"));
        (, bool now_) = v2.pqKeyHashOf("dave");
        assertTrue(now_);
        (bytes32 none, bool cur) = v2.pqKeyHashOf("nobody");
        assertEq(none, bytes32(0));
        assertFalse(cur);
        v2.setPqKeyHash("dave", bytes32(0)); // cleared
        assertEq(v2.resolve("dave").pqKeyHash, bytes32(0));
    }

    function test_constructorNeedsARegistry() public {
        vm.expectRevert("legacy registry");
        new StratumRegistryV2(StratumRegistry(address(0x1234)));
    }

    function testFuzz_resolveNeverReturnsAStaleHash(uint256 note, bytes32 enc, bytes32 h, uint256 note2) public {
        vm.assume(note2 != note);
        reg.register("fuzz_name", note, enc);
        v2.setPqKeyHash("fuzz_name", h);
        assertEq(v2.resolve("fuzz_name").pqKeyHash, h);
        reg.register("fuzz_name", note2, enc);
        assertEq(v2.resolve("fuzz_name").pqKeyHash, bytes32(0));
    }
}
