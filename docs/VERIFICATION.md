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
