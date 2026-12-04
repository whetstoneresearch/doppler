# Legacy Contracts

This directory contains contracts, scripts, tests, and docs that are kept for
historical reference only. Do not use these modules for new integrations.

Deployment records removed from the active canonical files are collected in
`Deployments.md`, `Deployments.json`, and `deployments.config.toml` for quick
reference. Complete pre-cleanup snapshots are preserved in
`deployments/Deployments.bak.md`, `deployments/Deployments.bak.json`, and
`deployments/deployments.config.bak.toml`; per-chain histories remain in
`deployments/`, and Foundry logs removed from the active tree remain in
`broadcast/`. Logs still present in the active `broadcast/` tree are not
duplicated here. None of these files are inputs to the active deployment
history generator.

## Legacy Documentation

| Document                                                                           | Notes                                                       |
| ---------------------------------------------------------------------------------- | ----------------------------------------------------------- |
| [`docs/UniswapV4MulticurveInitializer.md`](docs/UniswapV4MulticurveInitializer.md) | Legacy Uniswap V4 multicurve pool initializer documentation |
| [`docs/RehypeDopplerHookMigrator.md`](docs/RehypeDopplerHookMigrator.md) | Archived migrator-side Rehype hook documentation |

## Legacy Module Families

| Legacy modules                                                                                                                                                                                                                   | Current direction                                                                    |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| `UniswapV4MulticurveInitializer`, `UniswapV4MulticurveInitializerHook`, `UniswapV4ScheduledMulticurveInitializer`, `UniswapV4ScheduledMulticurveInitializerHook`, `DecayMulticurveInitializer`, `DecayMulticurveInitializerHook` | Use `DopplerHookInitializer` or `UniswapV4Initializer`, depending on the launch flow |
| `UniswapV3Initializer`                                                                                                                                                                                                           | Use `LockableUniswapV3Initializer` only where V3 support is still required           |
| `UniswapV4MigratorSplit`, `UniswapV4MigratorSplitHook`, `UniswapV4MulticurveMigrator`                                                                                                                                            | Use `DopplerHookMigrator`, `UniswapV2MigratorSplit`, or `NoOpMigrator`               |
| `CloneERC20`, `CloneERC20Factory`, `CloneERC20Votes`, `CloneERC20VotesFactory`, `CloneDERC20VotesV2`, `CloneDERC20VotesV2Factory`, `DERC20`, `DERC2080`, `TokenFactory`, `TokenFactory80`                                        | Use `DopplerERC20V1Factory` or `DN404Factory`                                        |
| `ScheduledLaunchDopplerHook`                                                                                                                                                                                                     | Use the current Doppler Hook interfaces and approved hook implementations            |
| `StreamableFeesLocker`                                                                                                                                                                                                           | Use `StreamableFeesLockerV2`                                                         |
| `TopUpDistributor`, legacy `ProceedsSplitter`                                                                                                                                                                                     | Current migrators distribute configured proceeds directly; do not use external top-ups |
| `RehypeDopplerHookMigrator` | Deprecated; `DopplerHookMigrator` and `RehypeDopplerHookInitializer` remain active |
| `SwapRestrictorDopplerHook` | Deprecated; do not use for new integrations |

The shared `Multicurve` library remains in active `src/` code where current
modules still depend on it; the legacy status applies to the legacy
initializer and migrator contracts listed above.
