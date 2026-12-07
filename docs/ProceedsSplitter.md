# Proceeds Splitter

## Overview

The `ProceedsSplitter` base contract distributes a share of migration proceeds to a specified recipient. The recipient and share are passed to the associated `LiquidityMigrator` through `liquidityMigratorData` when an asset is created.

Key points:

- Only numeraire tokens can be distributed to the recipient.
- The numeraire can be either an ERC-20 token or native ETH (represented as `address(0)`).
- A maximum of 50% of the proceeds can be allocated to the recipient.
- The share is expressed in WAD (`1e18 = 100%`), so the maximum value is `0.5e18`.
- A share of 0 is valid and does not transfer proceeds.

Here is the initialization flow:

```mermaid
flowchart TD
    User -->|create| A[Airlock]
    A -->|initialize| LM[LiquidityMigrator<br />/ ProceedsSplitter]
    LM -->|initialize| LP[Liquidity Pool]
```

Here is the migration flow:

```mermaid
flowchart TD
    User -->|migrate| A[Airlock]
    A -->|migrate| LM[LiquidityMigrator<br />/ ProceedsSplitter]
    LM -->|mint| LP[Liquidity Pool]
    LM -->|transfer split| R[Recipient]
```

## Technical Details

### Proceeds Splitter

The `ProceedsSplitter` contract is designed to be inherited by `LiquidityMigrator` contracts. Data are passed through the `liquidityMigratorData` field of the `CreateParams` structure during the `Airlock.create` call.

Asset / numeraire pairs are stored using canonical token ordering (`token0 < token1`). During migration, `_distributeSplit` calculates the configured share from the numeraire balance, transfers it to the recipient, and returns the balances left for liquidity migration.
