# On-Chain Verification

## Verified Contracts (Robinhood Chain, chainId 4663)

| Contract | Address | Verification Status | Notes |
|---|---|---|---|
| `LavFactory` | `0x262d4d478eFe72Eb1731310a4f7A252644aA4B5F` | Verified (partial match) | Multi-vault factory |
| `ERC6551Registry` | `0x000000006551c19487814612e58FE06813775758` | Canonical singleton | Official EIP-6551 registry |
| `ERC6551Account` implementation | `0xC55D74fba44eb126ef5F6FbCcb93e443d4f40902` | Verified (partial match) | Non-upgradeable reference account |

**Why "partial match":** this build uses `appendCBOR: false` and `bytecodeHash: none`, so no metadata hash is appended to the runtime bytecode. Explorers rely on that hash to tie deployed code to a compiled artifact and report a partial match when it is missing. A partial match means that the explorer accepted the sources and the compiler settings for this address; it is not, by itself, proof that the runtime bytecode is identical to a local build.

**How to check an address yourself:**
- Compare the runtime code with your own build: `cast code <address> --rpc-url $RPC` against `forge inspect <file>:<Contract> bytecode` from this repository, built with the exact settings in the table below.
- Differences of a few bytes are normal when the solc version, the EVM version or the optimizer runs differ, so compare like with like instead of against a hash quoted somewhere else.
- Confirm the wiring: `protocolTreasury()`, `erc6551Registry()` and `erc6551Implementation()` are `immutable` in the factory, and no proxy or admin sits in front of the vaults.
- `script/check-onchain.sh` runs the constant checks in one go and compares the results with the values in this file.

## Compiler Profile in CI

`forge build` and `forge test` use the default profile, and that profile matches the deployment: solc
0.8.24, EVM `shanghai`, optimizer 200 runs, `appendCBOR: false`, `bytecodeHash: none`, no `via_ir`.
Compare on-chain bytecode against a build from this profile.

CI is the one exception. The test harness (`Handler`, `VaultInvariants`, the fuzz suites and the mocks)
does not compile under the legacy code generator: solc stops with

```
Compiler error (/solidity/libyul/backends/evm/AsmCodeGen.cpp:62): Stack too deep. Try compiling with
--via-ir (cli) or the equivalent viaIR: true (standard JSON) while enabling the optimizer.
When compiling inline assembly: Variable value0 is 2 slot(s) too deep inside the stack.
```

Foundry first tries dynamic test linking, that attempt fails with the same message, and the retry with
native linking fails too, so `--no-dynamic-test-linking` does not help. To keep the suite running, the
workflow selects the `ci` profile and `[profile.ci]` enables `via_ir`:

```yaml
- name: Build and Test
  run: FOUNDRY_PROFILE=ci forge test -vvv
```

What this means in practice:

- `src/` compiles under both pipelines; only the harness needs IR.
- CI artifacts are built with IR and are **not** byte-comparable with the deployed contracts. For
  verification use the default profile, or pass `--via-ir` deliberately when you want to match CI.
- This is a tooling workaround, not a protocol setting: nothing in `src/` depends on `via_ir`. The proper
  fix is to split the harness into smaller contracts so the legacy code generator fits the stack.

## Compiler Settings

| Setting | Value |
|---|---|
| solc | `0.8.24+commit.e11b9ed9` |
| EVM version | `shanghai` |
| Optimizer | enabled, 200 runs |
| `metadata.bytecodeHash` | `none` |
| `metadata.appendCBOR` | `false` |

## On-Chain Verification Commands

```bash
RPC=https://rpc.mainnet.chain.robinhood.com
F=0x262d4d478eFe72Eb1731310a4f7A252644aA4B5F

# 1. Factory constants
cast call $F "protocolTreasury()(address)"  --rpc-url $RPC # 0xeDbc87E40491b9edF65940acF63A5c0E81d8a4f1
cast call $F "CREATION_FEE()(uint256)"      --rpc-url $RPC # 2000000000000000 (0.002 ETH)
cast call $F "erc6551Registry()(address)"   --rpc-url $RPC # 0x000000006551c19487814612e58FE06813775758
cast call $F "erc6551Implementation()(address)" --rpc-url $RPC # 0xC55D74fba44eb126ef5F6FbCcb93e443d4f40902
```
