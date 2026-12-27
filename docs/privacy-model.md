# What is private and what is not

The vault hides the **link** between what goes in and what comes out, and what happens inside it. It does not hide that value entered or left.

## Not visible on chain

- **Private transfers.** Sender, recipient, amount and token are not in the transaction. It contains a proof, three nullifiers, three new commitments and three encrypted outputs.
- **Which note is spent.** The Merkle proof is checked inside the circuit. The transaction does not name a leaf.
- **Who submitted it.** A relayer sends the transaction, and the user's address does not appear.
- **Who traded.** The adapter makes the swap, and the output goes back into the vault under a one-time note key.
- **Whose perps account it is.** A one-time account on Aster is funded from the vault, not from the user's address.

Proofs are made on the user's device. The wallet finds its notes by scanning all encrypted outputs itself.

## Visible on chain

- **Deposits.** Address, token and amount.
- **Withdrawals.** Recipient, token and amount.
- **Swaps.** Both tokens, both amounts, route and price. Exact amounts can link trades: selling exactly what was bought connects the two.
- **Funded accounts.** An address or perps account funded from the vault is visibly funded from the vault. What it does afterwards is public.
- **The token of a transfer, if the relayer fee is paid in it.** The fee normally comes from a separate gas note, which keeps the token hidden.
- **Time.** Every transaction has one.

## What can be inferred

The hiding set is the number of notes in the vault that a transaction could spend. It is small while the vault is new. A withdrawal soon after a deposit of a similar amount is easy to connect. Waiting, using round amounts and withdrawing to a new address all help.

A relayer and an RPC server see the network address of whoever talks to them. The contracts cannot change that.

## What the contracts enforce

- A note can be spent once, by the holder of its key, against a root the vault produced.
- Value is conserved for the main asset and for the gas asset. Amounts are limited to 248 bits.
- Recipient, relayer, fees, encrypted outputs and adapter instructions are bound to the proof, together with the chain id and the vault address.
- Screening and the deposit pause apply to deposits only.

They do not promise that nothing can delay a withdrawal. Large withdrawals wait 24 hours, and a guardian can hold one once, for up to 24 more hours. The admin can block a withdrawal to a contract address; the notes stay unspent, and the user can choose another recipient. The README lists these powers under "Limits and trust".

## Quantum computers

Every encrypted note is public forever, so its encryption matters longest. It combines X25519 and ML-KEM-768, and an attacker has to break both to read a note. The proofs and the ECDSA signatures of BNB Chain accounts are not quantum-resistant.
