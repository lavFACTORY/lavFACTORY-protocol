# Risks and Trust Assumptions

## 1. No Independent Security Audit
These contracts have undergone internal reviews, invariant tests, and formal verification sweeps, but have not been audited by an external third-party security firm.

## 2. 5% Exit Penalty
Calling `ragequit` withholds 5% of the position's pro-rata body (`RAGEQUIT_BURN_BPS = 500`), rounded down in the user's favor, and burns it to `0x...dEaD`. The body per share never falls, so this burn is the whole cost of exiting, minus whatever the body gained since the deposit. This is an irreversible, deflationary design guarantee.

## 3. Position Account (ERC-6551) After Exit
- Calling `ragequit` deletes the position and permanently burns the receipt NFT.
- The associated ERC-6551 token-bound account permanently loses its authorized signer (`ownerOf` reverts).
- **All assets must be withdrawn from the TBA before calling `ragequit`.** Any tokens, ETH, or airdrops sent to a burned TBA remain permanently locked at that address.

## 4. Yield Stream Restarts
Any incoming yield arrival merges unstreamed tokens into a fresh 24-hour distribution window. Multiple small periodic deposits smooth payout timing but do not reduce total yield amount.

## 5. Descriptor & Metadata Authority
- The vault owner retains authority to update the SVG receipt descriptor via `setDescriptor()`.
- The descriptor is executed strictly via view-mode `tokenURI` and cannot halt or block deposits, claims, or ragequits.
- Third-party applications should read financial accounting data directly from contract state rather than unvalidated `tokenURI` metadata.

## 6. Non-Standard Tokens & Decimals
- Rebasing tokens or tokens with transfer limits/pauses can distort share accounting and are unsupported.
- Tokens with 6 decimals experience negligible entry/exit variance from `SHARE_OFFSET = 1e6`; for 18-decimal tokens the difference is micro-dust (~10⁻¹² tokens).

- **Empty-vault tax sweep:** while `totalShares == 0`, 90% of incoming staking-token tax goes to the current vault owner (or fallback to protocol treasury). An owner who is the sole staker could exit (paying the 5% ragequit burn) to route subsequent tax to themselves. Token projects integrating a vault should be aware of this when directing transfer taxes to it. Note: the `TaxSweptEarly` event emits `(projectShare, protocolFee)` without indexing the recipient address; verify recipient onchain via the ERC-20 `Transfer` event in the same transaction.
- **Frozen-stream capture:** reward yield that arrives while `totalShares == 0` is held and resumes streaming on the next deposit. Until other stakers join, the first depositor (regardless of size) accrues the full stream.

## 7. Known Edge Cases & Limitations
- **Stray staking tokens in an empty vault:** If `totalShares == 0` and the vault holds staking tokens sent directly (`balanceOf(stakingToken, vault) > totalBody + lockedBurn`), `notifyTaxBody()` sweeps them: 90% project share goes to the owner via low-level call, falling back to the treasury Safe on failure. If neither the owner nor the treasury Safe can receive the staking token (e.g. issuer blacklist or pause), `notifyTaxBody()` reverts until the restriction is lifted. Dust amounts sent by any actor while empty can trigger this branch. Not applicable to standard tokens without transfer restrictions.
- **Immutable protocol treasury in adapters:** `protocolTreasury` is copied once during `bindVault` and is immutable. If the treasury Safe is ever blacklisted or restricted by a token issuer, `claimTreasuryOwed()` on the adapter and `sweepProtocolYield()` in the vault cannot be redirected to an alternate address.
- **PONS Parameter Immutability:** The vault/team ratio fixed at `bindVault` assumes PONS pool fee parameters (`hookFeeBps`, `creatorTaxBps`, `protocolFeeShareBps`) remain immutable after pool launch.

## 8. Best-Effort Yield at Exit
`ragequit` sends the accrued yield with a bounded, non-reverting call (`TOKEN_XFER_GAS = 500 000`). A yield token that blacklists the recipient, is paused, or returns `false` cannot block the exit: the position is deleted, the receipt NFT is burned, `YieldPayoutFailed(tokenId, to, amount)` is emitted, and the `Ragequitted` event reports `yieldPayout = 0`.

The unclaimed yield stays on the vault. It is still counted as distributed to stakers (`accountedYieldBalance` is not reduced on failure), so it is not streamed to anyone else, and no function can move it afterwards: from the exiting holder's point of view it is lost.

The other side of the exit behaves in the opposite way: the principal transfer in `ragequit` and the payout in `claimYield` are reverting, so a refused transfer there can simply be retried once the token allows it.

Integrators that reconcile vault balances should not assume that everything booked as distributed has left the vault: index `YieldPayoutFailed` alongside `Ragequitted`.

## 9. Pending Staking-Token Tax

A staking token that sends its tax to the vault address by a plain transfer leaves that tax on the
vault's balance but not in `totalBody` until someone calls `notifyTaxBody()`. That call is
permissionless, and `depositTo` and `ragequit` both book pending **yield** before they touch shares
(via `_syncYieldInternal()`) but neither books pending **tax**.

This concerns the staking token, not the vault's own flows. A vault wired the way this repository
describes does not reach the state: project top-ups go through `receiveTaxBody(amount)`, which
measures the amount received and calls `_processTax()` in the same transaction, and the yield
adapters call `syncYield()`. The gap exists only for a token that moves its tax to the vault and
leaves the notify to someone else, including a token that batches its tax or wraps the notify in a
try/catch.

If such a token is used, two things follow.

- **A deposit before the notify takes a share of tax that arrived earlier.** With body `B`, deposit
  `X` and pending tax `T`, the deposit is priced against the pre-tax body. When `notifyTaxBody()`
  runs, 90% of `T` is spread over all shares, the new ones included. Depositing, notifying and
  calling `ragequit` in one transaction returns more than it puts in once
  `0.95 * 0.9 * T * X / (B + X) > 0.05 * X`, that is once `T > (B + X) / 17.1`, about 5.85% of body
  plus deposit. Below that the 5% ragequit burn makes the round trip a loss.
- **An exit before the notify leaves the exiter's share behind.** A staker who calls `ragequit`
  while tax is pending is paid `shares * totalBody / totalShares` on the pre-tax body, so tax that
  arrived while they held is shared by the stakers who remain.

The deployed vaults are immutable, so nothing here can be changed in place. The state is avoided by
not producing it: a project topping up its vault uses `receiveTaxBody`, and a token that routes its
tax to the vault address books it in the same transaction instead of leaving it for the public
notify.
