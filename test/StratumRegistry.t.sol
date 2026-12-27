// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StratumRegistry} from "../contracts/StratumRegistry.sol";

contract StratumRegistryTest is Test {
    StratumRegistry reg = new StratumRegistry();

    function test_registerAndResolve() public {
        reg.register("alice_1", 123, bytes32(uint256(456)));
        StratumRegistry.ShieldedAddress memory a = reg.resolve("alice_1");
        assertEq(a.notePubkey, 123);
        assertEq(a.controller, address(this));
    }

    function test_nameTaken() public {
        reg.register("alice", 1, 0);
        vm.prank(address(0xBEEF));
        vm.expectRevert("name taken");
        reg.register("alice", 2, 0);
    }

    function test_invalidNames() public {
        vm.expectRevert("invalid name");
        reg.register("Al", 1, 0);
        vm.expectRevert("invalid name");
        reg.register("ALICE", 1, 0);
    }
}
