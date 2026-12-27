# Proving system

## Circuit

`circuits/vault` is a multi-asset JoinSplit based on the Tornado Nova transaction circuit, written in Noir 1.0.0. One transaction spends up to two main notes and one gas note, and creates two main outputs and one gas change note. The rules and the 12 public inputs are in [`circuits/README.md`](../circuits/README.md).

- **Poseidon2** (Barretenberg's permutation, t = 4) is used for commitments, nullifiers and the tree. The circuit has 2^14 rows.
- **circomlib Poseidon** is used only for the note key, `pubkey = Poseidon(privKey)`. The note key is the first part of a private address (`bnbp1…`).

The contracts compute the same Poseidon2 (`contracts/vault/Poseidon2.sol`), so a deposit can create its commitment on chain.

## Proofs

- UltraHonk (Barretenberg, bb.js 6.0.0), keccak transcript, zero-knowledge. There is no setup per circuit; the prover uses the universal BN254 reference string.
- A proof has 8,000 bytes and is made on the user's device.
- `StratumVault.verifyProof` builds the public inputs from the transaction, rejects any input that is not a canonical field element, and calls the verifier.

UltraHonk on BN254 is not quantum-resistant.

## Verifiers

Two verifiers of the same verification key are fixed in the vault at deployment:

- `VaultHonkVerifierOpt` is active. It is the generated verifier with its field inversions batched into one modular exponentiation. `test/VaultVerifierDiff.t.sol` compares it with the generated one.
- `VaultHonkVerifier` is the verifier exactly as bb.js generates it.

The admin can switch to the generated one at once. Switching back must be announced and takes effect 7 days later (`VERIFIER_SWITCH_DELAY`). No function can set another verifier.

## Binding the transaction to the proof

`extDataHash = keccak256(abi.encode(chainId, vault, extData)) % p` is a public input. `extData` holds the recipient, the external amount and token, the relayer and both fees, the encrypted outputs and the adapter instructions. A proof is therefore valid for one transaction, on one chain, in one vault.

## Tree and roots

- Depth 32, so 2^32 leaves.
- A transaction appends its three outputs and one padding leaf that nobody can spend, and creates one new root. A swap adds a second root when its output comes back.
- The vault accepts proofs against the last 1,048,576 (2^20) roots. The lookup costs the same for any history length. The long history also makes it expensive to push out the roots of pending proofs with junk deposits (`test/adversarial/RootEviction.t.sol`).

## Batch lane

`circuits/aggregate` checks N vault proofs in one proof, and `StratumVault.transactBatch` would run the N transactions after one verification. This is disabled in the current deployment: the batch verifier is the zero address.
