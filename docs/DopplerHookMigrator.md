# DopplerHookMigrator

## Overview

The `DopplerHookMigrator` is a `LiquidityMigrator` module that migrates liquidity from an auction pool into a fresh Uniswap V4 pool. It also acts as a Uniswap V4 hook itself (`beforeInitialize`, `beforeSwap`, and `afterSwap`), allowing it to gate pool creation and forward swap events to optional external Doppler hooks.

It integrates with the [`StreamableFeesLockerV2`](./StreamableFeesLockerV2.md) to lock the migrated liquidity for a configurable duration, and with the [`ProceedsSplitter`](./ProceedsSplitter.md) to optionally distribute a share of the proceeds to a designated recipient during migration.

## Lifecycle

A pool managed by the migrator goes through three statuses:

| Status          | Description                                                           |
| --------------- | --------------------------------------------------------------------- |
| `Uninitialized` | Default state — no asset data has been registered for this token pair |
| `Initialized`   | Asset data has been registered via `initialize`, pool is not yet live |
| `Locked`        | Pool has been created and liquidity locked via `migrate`              |

```mermaid
flowchart LR
    U[Uninitialized] -->|initialize| I[Initialized]
    I -->|migrate| L[Locked]
```

### Initialization

`initialize` is called by the Airlock contract during asset creation. It validates and stores the configuration for the future pool, including fee settings, beneficiaries, the optional Doppler Hook address, and an optional proceeds split. No Uniswap V4 pool is created at this stage.

### Migration

`migrate` is called by the Airlock contract when the auction completes. It:

1. Creates the Uniswap V4 pool at the given price
2. Sets the initial LP fee (fixed or dynamic)
3. Calls `onInitialization` on the Doppler Hook, if one is set
4. Distributes the proceeds split, if configured
5. Adds liquidity to each valid single-sided range below and above the current price
6. Transfers the exact currency amounts required by those positions to `StreamableFeesLockerV2` and locks them
7. Credits any unused currency remainder to the migration recipient for later claim

At ordinary prices, both single-sided positions are created. Near a usable tick boundary, only the valid side is created and unused currency is credited for pull-based claiming.

## Features

### Doppler Hook Support

The migrator supports pluggable external Doppler hooks that receive callbacks during the pool lifecycle. Doppler hooks must be approved by the Airlock owner via `setDopplerHookState` before they can be used. Each hook is registered with a set of flags that determine which callbacks it supports (`ON_INITIALIZATION_FLAG`, `ON_BEFORE_SWAP_FLAG`, `ON_AFTER_SWAP_FLAG`, `REQUIRES_DYNAMIC_LP_FEE_FLAG`).

Key behaviors:

- A Doppler hook can be set at initialization time or added/changed later via `setDopplerHook`, but only once the pool is `Locked`
- A pool can opt out of its Doppler Hook by setting the address to `address(0)`
- Before every swap, the migrator's `beforeSwap` hook forwards the event to the associated Doppler Hook's `onBeforeSwap` callback (if the `ON_BEFORE_SWAP_FLAG` is enabled), allowing the hook to execute preparatory logic
- After every swap, the migrator's `afterSwap` hook forwards the event to the associated Doppler Hook's `onAfterSwap` callback (if the `ON_AFTER_SWAP_FLAG` is enabled), which can return a fee delta in the swap's unspecified token
- A positive post-swap hook delta is settled by the migrator to the external hook in the returned `feeCurrency`
- `setDopplerHook()` can only be called by the asset timelock or its delegated authority

### Dynamic LP Fees

Pools can be configured with either a fixed LP fee or a dynamic LP fee. When using dynamic fees:

- The associated Doppler hook must be registered with `REQUIRES_DYNAMIC_LP_FEE_FLAG`
- That requirement is checked during `initialize()`, re-checked during `migrate()`, and enforced again when replacing the hook on a locked pool
- The associated Doppler Hook can update the LP fee at any time via `updateDynamicLPFee`
- The maximum LP fee is capped at 15%

### Authority Delegation

After migration, pool governance is managed by the asset's timelock contract. The timelock can delegate its authority to another address via `delegateAuthority`, allowing that address to call `setDopplerHook` on its behalf. This is useful for DAOs that want to grant operational control to a specific address without transferring full timelock ownership.

### Proceeds Splitting

The migrator inherits from `ProceedsSplitter`, enabling a share of the numeraire proceeds to be distributed to a designated recipient during migration. See the [ProceedsSplitter documentation](./ProceedsSplitter.md) for details.

### Migration Refunds

Unused migration balances use pull-based accounting keyed by the migrated pool ID. The authorized recipient calls `claimMigrationRefund(poolId, to)` to claim both currencies.

Aggregate refund liabilities are tracked per currency and excluded from the balance available to subsequent migrations.

### Liquidity Locking

Liquidity represented by valid positions is locked in `StreamableFeesLockerV2` for the configured duration. Currency that cannot be deployed into a valid position is credited to the migration recipient for a later claim. Fees accrued during the lock period can be streamed to the configured beneficiaries. See the [StreamableFeesLockerV2 documentation](./StreamableFeesLockerV2.md) for details.