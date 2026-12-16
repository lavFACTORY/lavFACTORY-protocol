# Changelog

All notable changes to this repository are documented here. The contracts are immutable and already
deployed, so the version below refers to the published source snapshot, not to a redeploy.

## [Unreleased]

### Added

- `src/adapters/LavAdapterPnsV3Eth.sol`: lavADAPTER v1.30.0 (PNS v3, native ETH), the first adapter for the PNS v3 generation, which launches straight into a concentrated liquidity pool with no bonding curve.
- `abi/LavAdapterPnsV3Eth.abi.json`: ABI for the above. All 27 function selectors match the dispatch table of the compiled artifact.
- `test/AdaptersV3Eth.t.sol`: seven tests, covering the bind path, the volume floor, the out-of-bounds share, the curve guard, the escrow guard in the constructor, the pull split and the version label. The mock vault measures the balance delta in `syncYield`, so the test proves the yield reached the stream, not just the vault address.

### Changed

- Adapter binding is now a share of the creator fee, not a share of trading volume. `bindVault` takes `vaultShareBps` in bps of the fee (0 to 10000) and `pull()` splits with `total * vaultShareBps / BPS`. The previous revision took a volume share and divided by the sum of two stored bps.
- The adapter no longer takes a protocol cut from the team part. Removed: `PROTOCOL_SHARE_BPS = 1000`, `protocolTreasury`, `treasuryOwed`, `claimTreasuryOwed()`, the `TreasuryOwedAccrued` and `TreasuryOwedPaid` events, and the fourth argument of `Pulled`. The team wallet now receives the whole remainder. The protocol's share comes only from income arriving at the vault, through the vault's own `TAX_PROTOCOL_SHARE_BPS` and `YIELD_PROTOCOL_FEE_BPS`.
- `PnsFeePolicyV3` declares six fields, the sixth being `uint64 buybackVestingSeconds`. The five fields the adapter reads are in the same positions as before.
- `ILavVault` no longer declares `protocolTreasury()`.
- A volume floor is enforced on chain. `bindVault` reverts `VaultShareBelowFloor` unless `vaultShareBps * totalCreatorBps / BPS >= MIN_VAULT_VOLUME_BPS`, which is 10 bps, or 0.10% of trading volume. The minimum share is therefore token dependent: 250 bps where the creator take is 400 bps of volume, 1429 bps where it is 70 bps.
- Two guards added: `EscrowMismatch` in the constructor, which checks `pnsFactory.feeEscrow()` against the escrow passed in, and `CurveNotSupported` in `bindVault`, which refuses a launch that still has a bonding curve.
- Version labels are positional from `v1.30.0` on: `v1.<launchpad><asset>.<patch>`, with launchpad 3 for PNS v3 and asset 0 for native ETH, 1 for USDG, 2 for RWA, 9 for a generic ERC-20. Releases below `v1.30.0` are pre-scheme and are not decoded by that convention.

### Changed

- `docs/RISKS.md`: new section 9 on pending staking-token tax, framed as a property of staking tokens
  that leave tax on the vault for the public notify, with the threshold at which a deposit and exit
  around that notify becomes profitable.
- README: the permissionless entry-point list notes that `notifyTaxBody()` decides who shares in the
  tax, and points at `docs/RISKS.md` section 9.

## [1.0.0] - 2026-12-02

First public source release: sources, tests, CI and documentation that match the deployment on
Robinhood Chain. Tag `v1.0.0` points at the commit holding this snapshot, and the release notes carry
the deployed addresses.

### Added

- `LICENSE`: all rights reserved, with a single MIT exception (`src/ERC6551Account.sol`, the ERC-6551
  reference implementation included unchanged).
- `CHANGELOG.md`.
- `test/VaultFuzz.t.sol`: the fuzz scenarios moved out of `test/Invariants.t.sol`.
- `.github/workflows/test.yml`: CI on pushes to `main` and on pull requests, `forge test -vvv`.
- README: `Deployments` section with the protocol addresses and explorer links.
- `docs/VERIFICATION.md`: `Compiler Profile in CI` section.

### Changed

- README: `createVault` documented as `createVault(stakingToken, yieldToken)`; name and symbol are
  derived on chain from the token's own `symbol()`, and the card renderer is bound afterwards with
  `setDescriptor`.
- README: minimum vault share is `MIN_VAULT_SHARE_BPS = 10` (0.10%), and Example 2 restated for
  0.10 / 99.90.
- README: ownership cannot be renounced, because `transferOwnership` rejects the zero address; the
  Engine 1 text no longer describes a renounced owner.
- README: the 95% exit figure applies to the position's pro-rata body; the principal transfer reverts
  on failure, while the accrued yield is best effort and reports `YieldPayoutFailed`.
- README: renderers described as modular and not part of the protocol deployment; fee-on-transfer
  wording aligned between the accounting and the adapter sections; `depositTo`, `syncYield`,
  `notifyTaxBody`, `distributeYield` and `sweepCurve` documented.
- README: the audit warning callout replaced by a sober `Security` section; the redundant
  `chmod +x script/check-onchain.sh` line dropped, since the file is committed as executable.
- `SECURITY.md`: vault owner role scoped correctly (cosmetics plus the empty-vault sweep recipient),
  reporting address is `security@lavfactory.xyz`.
- `docs/RISKS.md`: section 7 identifiers restored, section 2 wording aligned with the contract, new
  section 8 on best-effort yield at exit.
- `docs/VERIFICATION.md`: the "executable bytecodes match 1:1" claim replaced with what the explorer
  actually reports and with steps to compare the runtime code against a local build.
- Tests: SPDX identifiers unified to `UNLICENSED`; `src/ERC6551Account.sol` stays `MIT`.
- Tests: adapter intervals use absolute timestamps, owed snapshots are exact, and yield assertions
  warp past `STREAM_DURATION` because the stream releases over 24 hours.
- `foundry.toml`: the default profile matches the deployment (no `via_ir`), `[profile.ci]` enables
  `via_ir` for the test harness only, explicit `remappings` and the `robinhood` RPC endpoint restored.

### Fixed

- Adapter tests: `CapTooHigh` on the ETH adapter, stale escrow balance in the interval test, exact
  accrued-debt checks.
- `test/VaultFuzz.t.sol`: restored the `function` keyword lost while applying the refactor, and the
  missing closing brace of `VaultBase` in `test/Invariants.t.sol`.
- `invariant_I8_yieldAccounting` accounts for `unstreamedYield()` in its rounding budget;
  `invariant_I7_yieldFeeSplit` asserts that the vault owner receives no yield.
