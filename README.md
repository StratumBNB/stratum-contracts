<p align="center"><img src="docs/banner.jpg" alt="Stratum" width="100%"></p>

# Stratum: contracts and circuits

[![CI](https://github.com/StratumBNB/stratum-contracts/actions/workflows/ci.yml/badge.svg)](https://github.com/StratumBNB/stratum-contracts/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-c9973f.svg)](LICENSE)
![Solidity 0.8.28](https://img.shields.io/badge/Solidity-0.8.28-363636.svg)
![Noir 1.0.0](https://img.shields.io/badge/Noir-1.0.0-363636.svg)

**Stratum is a quantum-resistant private wallet for BNB Chain.** Your balance sits in one shielded vault together with every other token. What you do inside the vault is proven, not shown.

This repository is the on-chain side: the shielded vault, its Merkle tree, the zero-knowledge circuit with its verifiers, and the adapters that let private funds trade. The same code is deployed on [BNB Chain mainnet](#mainnet-chain-id-56) and on [BNB Chain Testnet](#testnet-chain-id-97), and [one command](#check-both-deployments-in-one-command) compares both with the source.

Site: https://stratumbnb.com · Contact: support@stratumbnb.com

## Architecture

- **Quantum resistance.** Spend keys are hash-based (`pubkey = Poseidon(privKey)`, no curve signature). Commitments, nullifiers and the tree are Poseidon2. Notes to other people are encrypted with X25519 and ML-KEM-768 together, so an attacker has to break both to read one. The UltraHonk proofs on BN254 and the ECDSA signatures of BNB Chain accounts are not quantum-resistant yet.
- **One vault for every token.** Value inside the vault exists only as notes: `commitment = Poseidon2(amount, pubkey, Poseidon2(blinding, asset))`. The token is part of the hidden note, so all users of the vault share one set, whatever they hold.
- **Notes and nullifiers.** Spending a note publishes a hash that only its owner can compute. The vault stores it, so a note cannot be spent twice. The hash does not say which note was spent.
- **Poseidon2 Merkle tree, depth 32.** Every new note is a leaf of one append-only tree. A proof may be built against any of the last 1,048,576 roots, so a proof made in advance stays valid while others transact.
- **UltraHonk proofs.** Every spend is a zero-knowledge proof written in Noir and made on the user's device. There is no trusted setup per circuit. The vault checks the proof on chain.
- **Relayers.** A relayer sends the transaction and is usually paid from a separate gas note, so the user's address is not in it. The proof fixes recipient, amounts and fees; a relayer can submit it unchanged or not at all.
- **Adapters.** A proof can hand value to an adapter inside the same transaction. Swaps and prepared trade tickets put their output straight back into the vault under a new note key.
- **Large withdrawals wait.** Normal withdrawals are paid at once. Very large ones wait 24 hours, and a guardian can hold one once.

```mermaid
flowchart LR
    U[User wallet] -- "1. deposit (public)" --> V[(StratumVault)]
    V -- "note commitment" --> T[Poseidon2 Merkle tree<br/>depth 32]
    U -. "proof made on the device" .-> R[Relayer]
    R -- "2. private transfer" --> V
    R -- "3. swap" --> V
    V -- "tokens" --> A[Swap adapter]
    A -- "trade" --> D[PancakeSwap, launch curves]
    A -- "output as a new note" --> V
    R -- "4. withdrawal" --> V
    V -- "tokens (public)" --> W[Any address]
    V -- "every proof" --> P[UltraHonk verifier]
```

More detail: [what is private and what is not](docs/privacy-model.md), [proving system](docs/proving-system.md), [adapters](docs/adapters.md), [circuits](circuits/README.md).

## Repository layout

```
contracts/
  vault/        StratumVault, its Merkle tree, Poseidon2, the delay for large withdrawals, the adapters
  verifiers/    UltraHonk verifiers of the vault circuit (generated)
  interfaces/   interfaces the contracts use
  periphery/    router, quoter and token probe
circuits/
  vault/        the circuit of one vault transaction (Noir)
  aggregate/    one proof for several vault proofs (not used by the current deployments)
  lib/poseidon/ vendored Noir Poseidon and Poseidon2 library
deployments/    addresses on mainnet (56.json) and testnet (97.json)
docs/           privacy model, proving system, adapters
scripts/        check-deployed.mjs
test/           Foundry tests, mocks, fixtures with real proofs
```

## Deployed contracts

### Mainnet (chain id 56)

| Contract | Address |
|---|---|
| StratumVault | [`0x74e4Eeb7942318e678de726085fa85821A8D8c9b`](https://bscscan.com/address/0x74e4Eeb7942318e678de726085fa85821A8D8c9b) |
| VaultHonkVerifierOpt (active verifier) | [`0x3EF328e5DaFDa6e5bE41571EfcE618D2B7374Dc5`](https://bscscan.com/address/0x3EF328e5DaFDa6e5bE41571EfcE618D2B7374Dc5) |
| VaultHonkVerifier (fallback verifier) | [`0x5377d371fD45c6f925D5b42B6b258053138bCA05`](https://bscscan.com/address/0x5377d371fD45c6f925D5b42B6b258053138bCA05) |
| VaultSwapAdapter | [`0xDcCC0e4f555D93780CD492E3E676dcD6F2e8647a`](https://bscscan.com/address/0xDcCC0e4f555D93780CD492E3E676dcD6F2e8647a) |
| TicketSwapAdapter | [`0x230F4127602671E705a87Bc009B8f2F037754E61`](https://bscscan.com/address/0x230F4127602671E705a87Bc009B8f2F037754E61) |
| SessionFundingAdapter | [`0x6462e4Bc7fDBc1516a3F572A35df44F5366B48C6`](https://bscscan.com/address/0x6462e4Bc7fDBc1516a3F572A35df44F5366B48C6) |
| AsterFundingAdapter | [`0x77348b1A95810062D31C8487E6986656574d81DC`](https://bscscan.com/address/0x77348b1A95810062D31C8487E6986656574d81DC) |
| OpenTokenVerifier | [`0x1952e4f9C9C88c56384e80D6258468427F0357FB`](https://bscscan.com/address/0x1952e4f9C9C88c56384e80D6258468427F0357FB) |
| OpenFourRouter | [`0xC43C2300eBE283d4580fAF8FeC56DDCBd73c2A40`](https://bscscan.com/address/0xC43C2300eBE283d4580fAF8FeC56DDCBd73c2A40) |
| StratumV3Quoter | [`0x8fBb0E373C25df6106025dc88d22CF54F5d17C20`](https://bscscan.com/address/0x8fBb0E373C25df6106025dc88d22CF54F5d17C20) |
| StratumRegistry | [`0xFfc7FfF8987bd2aA5118457f3A876e0711d053f9`](https://bscscan.com/address/0xFfc7FfF8987bd2aA5118457f3A876e0711d053f9) |
| StratumRegistryV2 | [`0xe1FbbcF45E2350552e6CCCbc61dF1bff5f8FdC9c`](https://bscscan.com/address/0xe1FbbcF45E2350552e6CCCbc61dF1bff5f8FdC9c) |

### Testnet (chain id 97)

| Contract | Address |
|---|---|
| StratumVault | [`0xe1abD3864F4e6996f72bC49B7386f148d6290568`](https://testnet.bscscan.com/address/0xe1abD3864F4e6996f72bC49B7386f148d6290568) |
| VaultHonkVerifierOpt (active verifier) | [`0x036d529736Cd3613eAF0393b78bb90fa27069040`](https://testnet.bscscan.com/address/0x036d529736Cd3613eAF0393b78bb90fa27069040) |
| VaultHonkVerifier (fallback verifier) | [`0xB0DF2d45a1046a4D39a22Fe44805B0BE99Ad5aA9`](https://testnet.bscscan.com/address/0xB0DF2d45a1046a4D39a22Fe44805B0BE99Ad5aA9) |
| VaultSwapAdapter | [`0x093922EA291C742E11D9C99f970CA25AF6f8564F`](https://testnet.bscscan.com/address/0x093922EA291C742E11D9C99f970CA25AF6f8564F) |
| TicketSwapAdapter | [`0x73fDd035838F8C893952647161D9f33C360FE221`](https://testnet.bscscan.com/address/0x73fDd035838F8C893952647161D9f33C360FE221) |
| SessionFundingAdapter | [`0xb785e9f8225CE3fBf51bBf6A4799E3AaD18d1CBb`](https://testnet.bscscan.com/address/0xb785e9f8225CE3fBf51bBf6A4799E3AaD18d1CBb) |
| AsterFundingAdapter | [`0xFff2FcfcC9E9834c63e460Ed659E8E88d724F30c`](https://testnet.bscscan.com/address/0xFff2FcfcC9E9834c63e460Ed659E8E88d724F30c) |
| OpenTokenVerifier | [`0x142F74c35f5C8342CC3C3F6412fE75BB4e211008`](https://testnet.bscscan.com/address/0x142F74c35f5C8342CC3C3F6412fE75BB4e211008) |
| OpenFourRouter | [`0x66a1F53090169A6ab4F958c5d8518e9D4b0aaa78`](https://testnet.bscscan.com/address/0x66a1F53090169A6ab4F958c5d8518e9D4b0aaa78) |
| StratumV3Quoter | [`0xe04631a44aC2EDb3a48ED47C9fd7Df49A03ef4e5`](https://testnet.bscscan.com/address/0xe04631a44aC2EDb3a48ED47C9fd7Df49A03ef4e5) |
| StratumRegistry | [`0xeFA21268F26b07DA46cBB3B55c283D9524457298`](https://testnet.bscscan.com/address/0xeFA21268F26b07DA46cBB3B55c283D9524457298) |
| StratumRegistryV2 | [`0x9c680d7A3eE66c6Fa66ec224fa316Fa951769283`](https://testnet.bscscan.com/address/0x9c680d7A3eE66c6Fa66ec224fa316Fa951769283) |

Every contract in both tables, and every library they link, is also verified on Sourcify, for example the vault on [mainnet](https://repo.sourcify.dev/56/0x74e4Eeb7942318e678de726085fa85821A8D8c9b) and on [testnet](https://repo.sourcify.dev/97/0xe1abD3864F4e6996f72bC49B7386f148d6290568).

Both vaults have a tree depth of 32 and a history of 1,048,576 roots. On the testnet the perps adapter pays into a mock of Aster's vault, because Aster takes no deposits there. The lists are in [`deployments/`](deployments).

Two parts of the system are not in this repository: the hub, which holds the settings and fees the vault reads through `IStratumHub`, and the contract that screens deposits. The tests use small stand-ins for both (`test/mocks/TestHub.sol`, `test/mocks/TestGuard.sol`).

## Check both deployments in one command

You need [Foundry](https://getfoundry.sh) and Node.js 20 or newer.

```sh
npm ci && forge build && npm run check-deployed
```

This compiles the sources, reads the code of the contracts above and of the libraries they link from both networks (`eth_getCode`), and compares every opcode. Three things the source does not decide are masked: constructor arguments written into the code, the addresses of linked libraries (each library is compared on its own), and the metadata hash at the end, which covers comments and file paths. CI runs the same check on every push.

One network only: `npm run check-deployed -- --chain 56` or `--chain 97`.

## Contracts

| Contract | Purpose |
|---|---|
| `vault/StratumVault.sol` | The shielded vault: deposits, private transfers, withdrawals and adapter calls, each checked by a zero-knowledge proof. |
| `vault/VaultMerkleTree.sol` | Append-only Poseidon2 Merkle tree with a constant-cost lookup of recent roots. |
| `vault/Poseidon2.sol` | The hash the circuit uses, as a linked library. |
| `vault/VaultExits.sol`, `VaultExitsLib.sol` | The delay for large withdrawals. |
| `vault/VaultSwapAdapter.sol` | Private swaps on allowlisted routers. |
| `vault/TicketSwapAdapter.sol` | Swaps with a proof made in advance; a one-time key signs the order at the click. |
| `vault/SwapLeg2.sol` | The second leg of a two-leg swap route. |
| `vault/SessionFundingAdapter.sol` | Withdraws WBNB as native BNB, so that a new address can pay gas. |
| `vault/AsterFundingAdapter.sol` | Funds a one-time perps account on Aster from the vault. |
| `verifiers/VaultHonkVerifier.sol` | The verifier as bb.js generates it. |
| `verifiers/VaultHonkVerifierOpt.sol` | The same verifier with batched inversions, which costs less gas. |
| `OpenTokenVerifier.sol`, `LaunchpadTokenVerifier.sol` | Decide which tokens may enter without being listed one by one. |
| `AnyTokenVerifier.sol` | A simpler rule. Not deployed; the tests use it. |
| `StratumRegistry.sol` | Name to private address. No admin. |
| `StratumRegistryV2.sol` | The hash of a name's ML-KEM-768 key. Only the name's controller can set it. |
| `periphery/OpenFourRouter.sol` | Exact-input trades on OpenFour launch curves, for the swap adapters. |
| `periphery/StratumV3Quoter.sol` | Quotes for PancakeSwap v3 pools, read with `eth_call`. |
| `periphery/TokenProbe.sol` | Simulates buy, transfer and sell of a token. Run with `eth_call`, never deployed. |

## Tests

```sh
npm ci
forge test
```

223 tests, and none of them needs a network. One suite, `VaultExitInvariants`, takes several minutes; `forge test --no-match-contract VaultExitInvariants` skips it.

- `StratumVault`, `TicketSwapAdapter`: the vault with both real verifiers and real proofs from `test/fixtures/`.
- `VaultVerifierDiff`: both verifiers accept and reject the same proofs.
- `Poseidon2Diff`, `VaultMerkleTree`: the on-chain hash against vectors from the circuit's code; the batched tree insert against single inserts.
- `VaultExits`: the delay for large withdrawals, including invariants.
- `TwoLegSwap`, `TokenProbe`, `PqNoteGas`, `StratumRegistry`, `StratumRegistryV2`: the remaining parts.
- `bnb/`: what is specific to BNB Chain (adapters, token rules, limits, proofs bound to one chain and one vault).
- `adversarial/`: attacks we tried. Some failed, some found a bug that is now fixed and tested, and two document a limit that remains (admin powers, relayer fees).

Solidity 0.8.28 (EVM `cancun`, optimizer 200 runs; the verifiers 10,000), OpenZeppelin 5.4.0, poseidon-solidity 0.0.5, poseidon2-evm 2.0.0. Noir 1.0.0, bb.js 6.0.0.

## Limits and trust

- **Audit.** These tests are the team's own. There is no external audit yet.
- **Deposits and withdrawals are public.** Amount and time can connect them. See [the privacy model](docs/privacy-model.md).
- **The admin** sets fees (at most 1%, enforced by the vault), limits, listed tokens and adapters, and can pause deposits. It cannot take funds or change a recipient. It can block a withdrawal to a **contract** address by registering that address as an adapter. The notes stay unspent then, and the user can withdraw to another address. A withdrawal to an ordinary account cannot be blocked this way. Both cases are shown in [`AdminPowers.t.sol`](test/adversarial/AdminPowers.t.sol).
- **The guardian** can hold a queued large withdrawal once, for up to 24 more hours. It cannot move funds, change the recipient or touch a normal withdrawal.
- **Two verifiers** are fixed in the vault forever. The admin can switch to the unmodified one at once; switching back takes 7 days.
- **No upgrade and no rescue function.** The vault is not a proxy, and no function moves users' tokens.
- **Relayer fees are outside the withdrawal limits.** With a valid proof this only spends the prover's own notes. If the proof system itself had a flaw, the limits would not stop that path; see [`RelayerFeeExit.t.sol`](test/adversarial/RelayerFeeExit.t.sol).

## License

MIT, see [`LICENSE`](LICENSE), except where a file says otherwise. The transaction logic of the vault is adapted from Tornado Nova (MIT). The generated verifiers and the vendored Noir Poseidon library in `circuits/lib/poseidon` are Apache-2.0.
