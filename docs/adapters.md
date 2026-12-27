# Adapters

An adapter receives funds from the vault **inside the transaction that carries the proof**, and acts on them:

```solidity
interface IStratumAdapter {
    function onUnshield(IERC20 token, uint256 amount, bytes calldata data) external;
}
```

## The common flow

1. The proof withdraws an amount with `extData.recipient = adapter` and `extData.adapterData = instructions`. The proof fixes both.
2. `StratumVault.transact` checks the proof, marks the nullifiers as spent and inserts the new commitments.
3. The vault sends the tokens to the adapter and calls `onUnshield`. Only contracts registered as adapters get this call.
4. If the result belongs in the vault, the adapter calls `vault.shield(...)` once. The vault allows one re-entrant `shield`, only from the adapter it is calling, and computes the commitment on chain. The note can therefore hold an amount that is known only after the trade.

Adapters hold nothing between transactions. If the treasury cannot receive a fee, for example because a token's issuer froze it, the fee stays with the user and the action continues.

## Swaps: `VaultSwapAdapter`

The instructions are an order: router, calldata, output token, minimum output, and the note key, blinding and encrypted note for the result.

- The router must be allowlisted. The swap must spend the exact input and return at least the minimum output.
- The output goes back into the vault under the note key from the proof.
- For two-leg routes (`SwapLeg2`), everything the first leg returned goes into the second, and the adapter checks that nothing of the middle token stays behind.

## Trade tickets: `TicketSwapAdapter`

A ticket is a proof made in advance that withdraws a standard amount, for example 1 WBNB, to this adapter. The proof fixes who gets the output, how long the ticket is valid, optionally which token it may buy, and a one-time order key.

At the click the wallet signs the order with that key (EIP-712, domain name `bnbp ticket`, version `1`). A relayer calls `execute(proof, extData, order, signature)`. A ticket without a signed order reverts. Even with the order key, the output can only go to the note key fixed by the proof.

## Native BNB for a new address: `SessionFundingAdapter`

An address that holds only WBNB cannot pay gas. This adapter unwraps the WBNB and sends BNB to the address in `adapterData`. It charges the vault's withdrawal fee.

## Perps accounts: `AsterFundingAdapter`

The adapter takes the withdrawal fee and calls Aster's deposit vault with `depositFor(token, account, amount, broker)`. Aster credits the one-time account, which never holds the tokens on BNB Chain. Positions on Aster are visible to Aster. Money comes back through Aster's own withdrawal, with its fee and rules, and then through a public deposit into the vault.

## Launch curves: `OpenFourRouter`

This is not an adapter but a router for the swap adapters. They need exact input, and OpenFour's launch contract returns unspent BNB. The router sends a rounding rest of up to 0.1% to the fee address and reverts if the rest is larger, as it is when a curve is almost full. Every trade has a deadline.

## Limits

- Deposits from outside pass screening, the deposit pause and the limits per token. Outputs that adapters return are not screened again.
- `SessionFundingAdapter` and `AsterFundingAdapter` send value out of the vault, so the withdrawal threshold and the 24-hour budget apply to them. Above those limits they revert; they are not queued.
- A withdrawal to an address that is not an adapter must have empty `adapterData`.
