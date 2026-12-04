### Deployment

The supported top-level protocol deployment entry point is
[`script/DeployDoppler.s.sol`](../script/DeployDoppler.s.sol). It deploys or reuses the versioned contracts
controlled by [`script/utils/Versions.sol`](../script/utils/Versions.sol), writes deployment outputs back to
[`deployments.config.toml`](../deployments.config.toml) during broadcast runs, and can be rerun after bumping only
the versions that need new deployments.

The intended deployment path is the **Deploy Contracts** GitHub Action. Local commands are supported for
simulation, debugging, and emergency manual execution.

> [!IMPORTANT]
> If deploying locally, install [Bun](https://bun.sh), run `bun install --frozen-lockfile`, then run `forge install`
> followed by `forge clean` prior to simulating or broadcasting any deployment scripts. This will help ensure
> installed dependencies are consistent, and aid in contract verification.

> [!IMPORTANT]
> Broadcast runs require the `ETHERSCAN_API_KEY` repository secret. The workflow verifies `DopplerHookInitializer` with its dedicated Bun script, then uses Foundry to verify every contract recorded in the broadcast receipts.

#### Current Wrappers

| Chain           | Chain ID | Protocol script                     | CreateX deployer script                                | Testnet |
| --------------- | -------: | ----------------------------------- | ------------------------------------------------------ | ------- |
| Ethereum        |      `1` | `DeployDopplerScriptEthereum`       | `DeployDopplerCreateXDeployerScriptEthereum`           | `false` |
| BNB Smart Chain |     `56` | `DeployDopplerScriptBsc`            | `DeployDopplerCreateXDeployerScriptBsc`                | `false` |
| Monad           |    `143` | `DeployDopplerScriptMonad`          | `DeployDopplerCreateXDeployerScriptMonad`               | `false` |
| Robinhood Chain |   `4663` | `DeployDopplerScriptRobinhood`      | `DeployDopplerCreateXDeployerScriptRobinhood`           | `false` |
| Arc             |   `5042` | `DeployDopplerScriptArc`            | `DeployDopplerCreateXDeployerScriptArc`                 | `false` |
| Base            |   `8453` | `DeployDopplerScriptBase`           | `DeployDopplerCreateXDeployerScriptBase`                | `false` |
| Arbitrum One    |  `42161` | `DeployDopplerScriptArbitrum`       | `DeployDopplerCreateXDeployerScriptArbitrum`            | `false` |
| Base Sepolia    |  `84532` | `DeployDopplerScriptBaseSepolia`    | `DeployDopplerCreateXDeployerScriptBaseSepolia`         | `true`  |

Chain-specific wrappers are recommended for both the CreateX deployer script and the protocol deployment script.
They keep the target chain, testnet flag, salts, and expected addresses explicit, and they work cleanly from both
local commands and the GitHub Action.

#### All Mainnets

Every mainnet-capable deployment script also exposes an `AllMainnets` suffix, such as `DeployDopplerCreateXDeployerScriptAllMainnets` or `DeployAirlockScriptAllMainnets`. It calls each existing mainnet wrapper's `setUp()` and `run()` in ascending chain-ID order, excluding testnets. All target RPCs and per-chain deployment prerequisites must be configured. Build the scripts first with `forge build ./script --via-ir --build-info`, then select the suffixed script in the workflow or with `forge script --ffi`; leave the workflow's `rpc_url` input blank.

A wrapper failure stops execution. Broadcasts across chains are not atomic: a later broadcast failure cannot undo transactions already confirmed elsewhere. When manually resuming or verifying a multichain receipt, pass `--multi` to Forge; the workflow selects this flag from the actual receipt format.

#### Prepare Config

Before deploying, make sure the target chain is fully represented in the repo:

1. If this is a new supported chain, add its chain ID to
   [`script/utils/ChainIds.sol`](../script/utils/ChainIds.sol).
2. Add or confirm the chain-specific wrapper in `script/DeployDoppler.s.sol`.
3. Add or confirm the chain-specific wrapper in `script/DeployDopplerCreateXDeployer.s.sol`. This wrapper should set the mined `salt` and `expectedAddress` for the bootstrap `DopplerCreateXDeployer`. Add chain-specific wrappers to the supported standalone scripts in [`script/deploy`](../script/deploy) as well. For a new mainnet, also add its wrapper suffix to [`script/utils/AllMainnetsScript.sol`](../script/utils/AllMainnetsScript.sol) in chain-ID order.
4. Update [`script/utils/Versions.sol`](../script/utils/Versions.sol) if any deployed protocol contract needs a new
   version.
5. Add the RPC alias to `[rpc_endpoints]` in [`foundry.toml`](../foundry.toml).
6. Add the chain section to [`deployments.config.toml`](../deployments.config.toml).
7. Add the RPC environment variable to [`.env.example`](../.env.example) and configure it in local `.env`.
8. Wire the RPC secret into both the **Run deployment script** and **Verify deployment contracts** environment blocks in [`.github/workflows/deploy-contracts.yml`](../.github/workflows/deploy-contracts.yml). Provision the GitHub secret separately before using the workflow; a repository change alone does not create it.
9. Register the chain in both `supportedChainIds` and `chains` in [`deployments/cli.ts`](../deployments/cli.ts), including its explorer URL and testnet flag, so later broadcasts can be included in generated history.
10. Update this wrapper table and the README deployment list. Keep chain registrations and wrappers in numeric chain ID order.

Each chain section in `deployments.config.toml` needs:

- `[chain] endpoint_url`: the same RPC environment variable used by `foundry.toml`, for example
  `"${BASE_SEPOLIA_RPC_URL}"`.
- `[chain.bool] is_testnet`: `true` only for chains where the script should deploy `AirlockMultisigTestnet`.
- `[chain.bool] deploy_static_launches`, `deploy_dynamic_launches`, and `deploy_multicurve_launches`: select the launch contracts and simulation suites for that chain.
- `[chain.address] deployer_owner`: owner for the `DopplerCreateXDeployer`.
- `[chain.address] protocol_deployer`: written after the CreateX deployer broadcast succeeds.
- `[chain.address] airlock_multisig`: required for non-testnets. Testnet deployments write this after deploying
  `AirlockMultisigTestnet`.
- External dependency addresses for enabled launch types: `uniswap_v3_factory` for static launches; `uniswap_v2_factory` and `weth` for static or dynamic launches; `uniswap_v4_pool_manager` for any enabled launch type, including the shared V4 migrator; and `uniswap_v4_state_view` for dynamic or multicurve launches.

Verify external dependency addresses against official deployment sources and the target chain before deployment; do not copy another chain's addresses merely because they are deterministic. Include `create2_factory` and `create_x` in the chain config. Bootstrap deployment uses the canonical CreateX address hardcoded in [`script/DeployBase.s.sol`](../script/DeployBase.s.sol), so changing `create_x` in TOML does not redirect it. The `weth` key denotes the chain's wrapped native token, even when that token is not WETH.

#### Deploy DopplerCreateXDeployer

`DopplerCreateXDeployer` must be deployed before the full protocol deployment. The aggregate deployment script
requires `protocol_deployer` in the target chain config and routes deterministic deployments through that contract.

Changing `deployer_owner` changes the bootstrap constructor arguments and its CREATE2 address. Recompute the wrapper's `expectedAddress` or mine a new salt before redeploying; changing the config does not transfer ownership of an existing contract.

1. Mine a CreateX salt and compute the expected address for `DopplerCreateXDeployer`.

   [`createXcrunch`](https://github.com/HrikB/createXcrunch) is recommended for mining CreateX vanity or
   pattern-matching salts.

2. Set the mined `salt` and `expectedAddress` in the target wrapper in
   `script/DeployDopplerCreateXDeployer.s.sol`.

3. Set `deployer_owner` in the target chain's `deployments.config.toml` section.

4. Simulate the deployment through the GitHub Action or locally.

5. Broadcast the deployment. A successful broadcast writes `protocol_deployer` to `deployments.config.toml`.

Primary GitHub Action simulation input:

```text
script_name: DeployDopplerCreateXDeployerScriptBaseSepolia
broadcast: false
rpc_url: leave blank for chain-specific wrappers, or override if necessary
```

If the simulation passes, broadcast with:

```text
script_name: DeployDopplerCreateXDeployerScriptBaseSepolia
broadcast: true
rpc_url: leave blank for chain-specific wrappers, or override if necessary
```

Local equivalent:

```shell
DEPLOYER_ADDRESS=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")

forge script script/DeployDopplerCreateXDeployer.s.sol \
  --target-contract DeployDopplerCreateXDeployerScriptBaseSepolia \
  --private-key "$DEPLOYER_PRIVATE_KEY" \
  --sender "$DEPLOYER_ADDRESS" \
  --broadcast \
  --slow \
  --non-interactive \
  -vvv
```

After a GitHub broadcast, review and merge the generated deployment-record PR before running the full protocol
deployment. That PR is what brings the new `protocol_deployer` value back into the branch.

#### Authorize The GitHub Deployer

Before running any other deploy script, the `deployer_owner` must authorize the GitHub workflow deployer address:

```text
0xcCe8c8461F91dCD4c1f99520b685648DF3462D4C
```

Grant only the Deployer role. This address does not need the Admin role and should not receive it.

```shell
cast send <protocol_deployer> \
  "addDeployers(address[])" \
  "[0xcCe8c8461F91dCD4c1f99520b685648DF3462D4C]" \
  --rpc-url <target-rpc-url-or-alias> \
  --private-key <deployer-owner-or-admin-private-key>
```

#### Select Launch Types

Set the three booleans in the target chain's `[chain.bool]` section of `deployments.config.toml`. `DeployDopplerScript`, its chain-specific wrappers, and `DeployDopplerScriptAllMainnets` use the same selection.

| Boolean | Contracts |
| --- | --- |
| `deploy_static_launches` | `LockableUniswapV3Initializer`, plus the shared migration contracts |
| `deploy_dynamic_launches` | `UniswapV4Initializer` and its `DopplerDeployer`, plus the shared migration contracts |
| `deploy_multicurve_launches` | `DopplerHookInitializer`, `RehypeDopplerHookInitializer` with its quoter, and `Bundler` |

The shared migration contracts are `UniswapV2MigratorSplit` with its `UniswapV2Locker`, `DopplerHookMigrator`, and `StreamableFeesLockerV2`. They are deployed once when either static or dynamic launches are enabled. `DopplerLensQuoter` is deployed when dynamic or multicurve launches are enabled.

`Airlock`, both token factories, all governance factories, and `NoOpMigrator` are always deployed or reused. Disabling all three launch types deploys only these common contracts.

Disabled groups are not deployed or simulated, and their recorded addresses are left unchanged. Enabled groups retain the versioned deployment behavior: reruns reuse matching deployments, while version changes select new deployment addresses. Simulation failures still abort the deployment script.

#### Deploy The Protocol With GitHub Actions

The GitHub Action is the primary process for protocol deployments.

Required `doppler` repository or environment secrets:

- `DEPLOYER_PRIVATE_KEY`: private key for the workflow deployer. The current expected deployer address is `0xcCe8c8461F91dCD4c1f99520b685648DF3462D4C`, and it must be authorized as a Deployer on `DopplerCreateXDeployer` before the protocol deployment runs.
- Target chain RPC secret, for example `BASE_SEPOLIA_RPC_URL`.
- Any other RPC secrets referenced by `deployments.config.toml` should also exist in the repository environment so config loading is consistent across chains.
- `ETHERSCAN_API_KEY`: Etherscan V2 API key used for contract verification.

Run a simulation first:

```text
script_name: DeployDopplerScriptBaseSepolia
broadcast: false
rpc_url: leave blank for chain-specific wrappers
```

If the simulation passes, run the broadcast:

```text
script_name: DeployDopplerScriptBaseSepolia
broadcast: true
rpc_url: leave blank for chain-specific wrappers
```

During workflow execution:

1. The workflow sets up Bun, installs dependencies with `bun install --frozen-lockfile` for both simulations and broadcasts, and derives the sender from `DEPLOYER_PRIVATE_KEY`.
2. It builds all scripts with `forge build ./script --via-ir --build-info` and records the initializer's compiler build ID for exact-bytecode verification.
3. It runs `forge script` with `--ffi`, `--target-contract`, `--private-key`, `--sender`, `--non-interactive`, and `-vvv`.
4. For broadcasts, it also adds `--broadcast --slow`.
5. For each chain whose fresh broadcast receipt contains `DopplerHookInitializer`, it runs `scripts/VerifyDopplerHookInitializer.ts` with that chain ID.
6. If the run recorded transactions, it resumes with `--verify --verifier etherscan` to verify every contract found in the receipts, adding `--multi` for multichain receipts.
7. After successful verification, it runs `make generate-history`.
8. It uploads deployment artifacts and opens a pull request containing broadcast logs, `deployments.config.toml`, `Deployments.md`, `Deployments.json`, and per-chain deployment docs.

Review the generated deployment-record PR, confirm the addresses and transaction hashes, then merge it.

#### Local Protocol Deployment

Local execution is mainly for simulation and debugging. Use the same sender that GitHub will use whenever possible.

Simulation:

```shell
DEPLOYER_ADDRESS=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")

forge script script/DeployDoppler.s.sol \
  --target-contract DeployDopplerScriptBaseSepolia \
  --private-key "$DEPLOYER_PRIVATE_KEY" \
  --sender "$DEPLOYER_ADDRESS" \
  --non-interactive \
  --ffi \
  -vvv
```

Broadcast:

```shell
DEPLOYER_ADDRESS=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")

forge script script/DeployDoppler.s.sol \
  --target-contract DeployDopplerScriptBaseSepolia \
  --private-key "$DEPLOYER_PRIVATE_KEY" \
  --sender "$DEPLOYER_ADDRESS" \
  --broadcast \
  --slow \
  --non-interactive \
  --ffi \
  -vvv

make generate-history
```

Commit the broadcast logs, `deployments.config.toml`, generated deployment docs, and `Deployments.json` after local
broadcasts.

#### Standalone Scripts

Individual scripts in [`script/deploy`](../script/deploy) can still be run directly when deploying one contract at a
time. Use them only after `protocol_deployer` is configured and the broadcasting address is authorized on
`DopplerCreateXDeployer`.

Standalone deploy scripts expose chain-specific wrappers named like `<DeployScriptName>Ethereum`, `<DeployScriptName>Bsc`, `<DeployScriptName>Monad`, `<DeployScriptName>Robinhood`, `<DeployScriptName>Arc`, `<DeployScriptName>Base`, `<DeployScriptName>Arbitrum`, and `<DeployScriptName>BaseSepolia` when supported. Scripts that call `_loadConfigForCurrentChain()` instead of selecting a fork internally should be run with a target `--rpc-url`.

#### Deployment Fork Integration Tests

[`TestDeployment.s.sol`](../script/TestDeployment.s.sol) runs the enabled launch scenarios in [`test/fork`](../test/fork) against deployed contracts, using the same per-chain booleans as deployment. `DeployDopplerScript` runs these checks before submitting deployment transactions; a failed assertion aborts the script. All test activity is local to the simulation, and state is restored between suites. Module and locker approvals use owner impersonation and do not change production authorizations.

Dynamic scenarios require Bun on `PATH`, `bun install --frozen-lockfile`, and explicit `--ffi` on Forge commands, including aggregate protocol simulations and broadcasts and the test dispatcher. FFI executes the trusted repository script [`scripts/mine-v4-salt.ts`](../scripts/mine-v4-salt.ts) locally to compute CREATE2 salts; the miner makes no RPC calls. It searches at most 2,000,000 candidates (salts `0` through `1,999,999`) and fails on exhaustion. Solidity validates the result and checks hook-address occupancy against the fork, retrying occupied addresses within the same limit.

| Test contract | Launch paths |
| --- | --- |
| `DeploymentMulticurveTest` | Native DirectBuyback with NoOp governance and six-decimal mock USDC beneficiary routing with Launchpad governance; both use Rehype and NoOpMigrator. Checks bundled-buy fee exemptions, fee decay from 80% to 1% over 30 seconds, asymmetric fee routing in both currencies, beneficiary and integrator payouts, owner claims, and three vesting schedules across two recipients. Released tokens are sold through the pool. |
| `DeploymentDynamicTest` | Native two-day auction with GovernanceFactory, DopplerHookMigrator without an optional hook, and a 10% proceeds split; six-decimal mock USDC auction with Launchpad governance, UniswapV2MigratorSplit, and a 20% proceeds split. Checks hourly and skipped-epoch trading, failed-auction refunds, maturity and maximum-proceeds exits, post-migration trading, migration fee allocation, and V2 principal and fee redemption at lock expiry. |
| `DeploymentStaticTest` | All supply allocated to a permanently locked V3 curve against an 18-decimal mock ERC20 numeraire. Checks trading, beneficiary fee claims, and rejection of V2 migration after crossing the price threshold and advancing 100 years. |
| `DeploymentSafetyTest` | Checks rejection of active transaction recording, acceptance after recording stops, and restoration of balances, nonces, time, and authorizations after the scenarios run. |

Run the deployment tests against recorded deployments using the stored RPC aliases. Tests for disabled launch types are skipped:

```shell
forge test --ffi --match-path 'test/fork/Deployment*.t.sol' --fork-url base --rpc-timeout 20 --fork-retries 1 -vv
forge test --ffi --match-path 'test/fork/Deployment*.t.sol' --fork-url robinhood --rpc-timeout 20 --fork-retries 1 --threads 1 -vv
```

Select one suite with `--match-contract DeploymentDynamicTest`, or one case with `--match-test test_dynamicERC20Deployment`. Tests use the CLI-selected fork and default to `base` when none is selected. Deployment configuration is read-only. For a reproducible historical run, add `--fork-block-number` if the RPC retains that block's state.

Run the script dispatcher without deploying protocol contracts:

```shell
forge script script/TestDeployment.s.sol:TestDeploymentScript --ffi --rpc-url base --rpc-timeout 20 --fork-retries 1 -vv
forge script script/TestDeployment.s.sol:TestDeploymentScript --ffi --rpc-url robinhood --rpc-timeout 20 --fork-retries 1 -vv
```

No signer or private key is needed. **Do not add `--broadcast`**: the standalone script rejects it.

Contract constraints exercised by these tests:

- Native auction thresholds use a **$2,000/native test valuation**, not a live oracle: $50,000/$250,000 becomes 25/125 native tokens. The mock USDC thresholds are `50_000e6`/`250_000e6`.
- Zero-fee multicurve pools accept an empty pool-beneficiary list. NoOpMigrator leaves these launches on their original pools. Rehype fee beneficiaries are configured separately.
- Token and Bundler vesting allocations are immutable. `buybackDst` can update the **Rehype fee-distribution matrix**; subsequent swaps and claims verify the new allocations.
- Airlock protocol and integrator fees accrue at migration, not during the auction. Locked V3 pools pay beneficiaries directly, and post-migration V4 pools use the locker.
- The V2 migrator locks **5% of LP for 365 days** and transfers 95% immediately to the recipient. This is separate from the configured 20% proceeds split.
- Permanent V3 locking forbids migration. The scenario allocates 90% of supply to sale positions and 10% to the locked tail, with bounded mint-rounding dust. A 100% sale-position share creates a zero-liquidity tail that V3 rejects.
