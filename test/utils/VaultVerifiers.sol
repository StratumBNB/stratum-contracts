// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CommonBase} from "forge-std/Base.sol";

/// @notice The vault's two UltraHonk verifiers. Both check the same proofs with the same key
///         (test/VaultVerifierDiff.t.sol); the optimized one batches field inversions (~1.6M gas cheaper).
///         The vault gets BOTH, immutable (StratumVault "Verifiers"): the optimized one is active from deploy, the admin
///         can fall back to the stock one at once and switch back only after a 7-day announcement.
///         VAULT_VERIFIER=optimized (default) | stock picks which one is active.
/// @dev Deployed from the compiled artifact, not imported: importing it would compile the test, and the vault
///      with it, in the verifier's 10,000-runs profile, which puts StratumVault over EIP-170.
abstract contract VaultVerifiers is CommonBase {
    /// @return optimized VaultHonkVerifierOpt, linked
    /// @return stock VaultHonkVerifier (bb-generated), linked
    /// @return startStock true if VAULT_VERIFIER=stock: the caller must call vault.useStockVerifier() at once
    function _deployVaultVerifiers() internal returns (address optimized, address stock, bool startStock) {
        string memory kind = vm.envOr("VAULT_VERIFIER", string("optimized"));
        startStock = keccak256(bytes(kind)) == keccak256("stock");
        require(startStock || keccak256(bytes(kind)) == keccak256("optimized"), "VAULT_VERIFIER must be optimized or stock");
        optimized = _deployLinked("VaultHonkVerifierOpt");
        stock = _deployLinked("VaultHonkVerifier");
    }

    /// @dev the verifier calls RelationsLib and ZKTranscriptLib as external libraries: deploy them first and link
    ///      their addresses into the verifier's bytecode (placeholder `__$` + keccak256("<file>:<lib>")[0:17] + `$__`)
    function _deployLinked(string memory name) private returns (address) {
        string memory dir = string.concat(vm.projectRoot(), "/out/", name, ".sol/");
        string memory code = vm.parseJsonString(vm.readFile(string.concat(dir, name, ".json")), ".bytecode.object");
        code = _link(code, dir, name, "RelationsLib");
        code = _link(code, dir, name, "ZKTranscriptLib");
        require(vm.indexOf(code, "__$") == type(uint256).max, "unlinked library left");
        return _create(vm.parseBytes(code));
    }

    function _link(string memory code, string memory dir, string memory name, string memory lib) private returns (string memory) {
        address a = _create(vm.parseBytes(vm.parseJsonString(vm.readFile(string.concat(dir, lib, ".json")), ".bytecode.object")));
        bytes memory h = bytes(vm.toString(keccak256(bytes(string.concat("contracts/verifiers/", name, ".sol:", lib)))));
        bytes memory ph = bytes("__$0000000000000000000000000000000000$__");
        for (uint256 i = 0; i < 34; i++) ph[3 + i] = h[2 + i];
        require(vm.indexOf(code, string(ph)) != type(uint256).max, "library placeholder not found");
        bytes memory hexA = bytes(vm.toString(a));
        bytes memory addr = new bytes(40);
        for (uint256 i = 0; i < 40; i++) addr[i] = hexA[i + 2];
        return vm.replace(code, string(ph), string(addr));
    }

    function _create(bytes memory code) private returns (address a) {
        assembly {
            a := create(0, add(code, 0x20), mload(code))
        }
        require(a != address(0), "verifier deploy failed");
    }
}
