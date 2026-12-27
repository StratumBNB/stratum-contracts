# Circuits

Noir 1.0.0 sources of the circuits behind `StratumVault`, proved with UltraHonk (bb.js 6.0.0).

| Package | What it proves |
|---|---|
| `vault/` | One vault transaction: two main inputs and outputs, and one gas note. |
| `aggregate/` | That N vault proofs are valid. Not used by the current deployment. |
| `lib/poseidon/` | Vendored `noir-lang/poseidon` v0.4.0 (Apache-2.0): circomlib Poseidon and Poseidon2. |

Compile with `nargo compile` in `vault/`.

## The vault circuit

A note is `{ amount, pubkey, blinding, asset }`.

```
pubkey     = Poseidon(privKey)                    (circomlib Poseidon)
commitment = P2(amount, pubkey, P2(blinding, asset))
signature  = P2(privKey, commitment, pathIndex)
nullifier  = P2(commitment, pathIndex, signature)
tree node  = P2(left, right),   zero leaf = keccak256("tornado") % p
```

`P2` is Barretenberg's Poseidon2 sponge (t = 4). `contracts/vault/Poseidon2.sol` computes the same hash.

The circuit enforces:

- every input note with a non-zero amount is in the tree under `root`, and its nullifier is correct;
- the three nullifiers differ;
- every output commitment is correct, and every output amount fits in 248 bits;
- main notes: `sum(inputs) + public_amount = sum(outputs)`, all in one private `asset`. If value enters or leaves, `asset` equals the public `public_asset`;
- gas note: `gas input = gas_fee + gas change`, in `gas_asset`.

Inputs with amount zero are dummies and need no Merkle proof. The circuit has 2^14 rows.

## Public inputs

`StratumVault.verifyProof` builds the same 12 field elements in the same order.

| # | Input | Meaning |
|---|---|---|
| 0 | `root` | One of the last 1,048,576 roots of the tree. |
| 1 | `public_amount` | `extAmount - fee`: positive for a deposit, negative (`p - x`) for a withdrawal, 0 for a private transfer. |
| 2 | `public_asset` | The token of `extAmount` and `fee`; 0 for a private transfer. |
| 3 | `gas_fee` | The relayer fee paid from the gas note. |
| 4 | `gas_asset` | The token of the gas note, usually WBNB. |
| 5 | `ext_data_hash` | `keccak256(abi.encode(chainId, vault, extData)) % p`. |
| 6–8 | `input_nullifier[3]` | Two main inputs and the gas input. |
| 9–11 | `output_commitment[3]` | Two main outputs and the gas change. |

The verifier contract reports 20 public inputs: these 12 and the 8 limbs of the pairing points that bb adds to every UltraHonk proof.

## The aggregate circuit

It verifies N vault proofs against the vault circuit's verification key, which is a constant in `src/vault_vk.nr`. It sees only proofs and public inputs, never notes or keys.
