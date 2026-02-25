# SatsPool

A constant-product AMM pool on Stacks, optimized for synthetic micro-BTC (sats-denominated) transactions. SatsPool enables high-throughput sats/token swaps with minimal slippage, on-chain TWAP price accumulation, LP fee yield tracking, and atomic flash loans.

---

## Features

- **Three fee tiers** — 0.05% (sats/stablecoin), 0.30% (standard), 1.00% (exotic)
- **Constant-product AMM** — `x * y = k` invariant with exact-in and exact-out swap routing
- **LP token system** — mint/burn/transfer/approve with per-pool allowances
- **LP fee yield** — per-LP fee accumulator enables trustless yield accounting without external contracts
- **TWAP oracle** — cumulative price accumulators updated on every pool interaction for external oracle consumption
- **Flash loans** — sats-denominated flash loans with re-entrancy guard
- **Protocol fee** — configurable share of swap fees (capped at 20%) routed to a designated recipient
- **Minimum liquidity lock** — 1000 LP units burned on pool creation to prevent division-by-zero attacks
- **Deadline protection** — all mutating operations accept a block-height deadline
- **Pausability** — contract-level and per-pool pause controlled by the contract owner

---

## Contract Functions

### Pool Management

#### `create-pool`
```
(create-pool (token-x principal) (token-y principal) (fee-bps uint))
```
Creates a new AMM pool for two distinct SIP-010 tokens. `fee-bps` must be one of `5`, `30`, or `100`. Returns the new `pool-id`.

---

### Liquidity

#### `add-liquidity`
```
(add-liquidity (pool-id uint) (amount-x uint) (amount-y uint) (min-lp uint) (deadline uint))
```
Deposits `amount-x` and `amount-y` into the pool and mints LP tokens to the caller. On first deposit, LP tokens are calculated as the geometric mean minus a locked seed of 1000 units. Subsequent deposits are proportional to existing reserves. Reverts if LP minted is below `min-lp` or the deadline has passed.

#### `remove-liquidity`
```
(remove-liquidity (pool-id uint) (lp-amount uint) (min-x uint) (min-y uint) (deadline uint))
```
Burns `lp-amount` LP tokens and returns a proportional share of pool reserves to the caller. Reverts if either returned amount falls below `min-x` or `min-y`.

---

### Swaps

#### `swap-exact-x-for-y`
```
(swap-exact-x-for-y (pool-id uint) (amount-in uint) (min-amount-out uint) (deadline uint))
```
Exact-in swap. Pays a fixed `amount-in` of token-x (sats-synthetic) and receives at least `min-amount-out` of token-y.

#### `swap-exact-y-for-x`
```
(swap-exact-y-for-x (pool-id uint) (amount-in uint) (min-amount-out uint) (deadline uint))
```
Exact-in swap. Pays a fixed `amount-in` of token-y and receives at least `min-amount-out` of token-x (sats).

#### `swap-x-for-exact-y`
```
(swap-x-for-exact-y (pool-id uint) (amount-out uint) (max-amount-in uint) (deadline uint))
```
Exact-out swap. Receives a fixed `amount-out` of token-y while paying at most `max-amount-in` of token-x.

---

### LP Token Operations

#### `transfer-lp`
```
(transfer-lp (pool-id uint) (amount uint) (recipient principal))
```
Transfers `amount` LP tokens from the caller to `recipient`.

#### `approve-lp`
```
(approve-lp (pool-id uint) (spender principal) (amount uint))
```
Grants `spender` the right to transfer up to `amount` of the caller's LP tokens for the given pool.

#### `transfer-lp-from`
```
(transfer-lp-from (pool-id uint) (amount uint) (owner principal) (recipient principal))
```
Transfers LP tokens on behalf of `owner` using a previously granted allowance. Decrements the allowance by `amount`.

---

### Flash Loans

#### `flash-loan-x`
```
(flash-loan-x (pool-id uint) (amount uint) (fee-override-bps uint))
```
Opens a sats-denominated flash loan from the pool. Temporarily reduces `reserve-x` and sets a re-entrancy guard. Returns the loan amount, fee, and required repayment total. The integrating contract must call `repay-flash-loan` within the same transaction.

#### `repay-flash-loan`
```
(repay-flash-loan (pool-id uint) (repay-amount uint))
```
Closes an open flash loan. Restores `reserve-x` with the repayment amount (principal + fee) and clears the re-entrancy guard.

---

### Read-Only Functions

| Function | Description |
|---|---|
| `get-pool (pool-id)` | Returns the full pool record |
| `get-reserves (pool-id)` | Returns current `reserve-x` and `reserve-y` |
| `get-lp-balance (pool-id, holder)` | LP token balance for an address |
| `get-lp-allowance (pool-id, owner, spender)` | Remaining LP spend allowance |
| `get-spot-price-x (pool-id)` | Spot price of token-x in terms of token-y, scaled by `1e8` |
| `get-price-accumulators (pool-id)` | TWAP cumulative price snapshots |
| `get-fee-accumulator (pool-id)` | Global fee-per-LP accumulator state |
| `get-pending-lp-rewards (pool-id, user)` | Unclaimed fee yield for an LP provider |
| `get-pool-count` | Total number of pools created |
| `get-protocol-stats` | Protocol-level statistics and configuration |
| `quote-swap-x-to-y (pool-id, amount-in)` | Simulates an exact-in X-to-Y swap |
| `quote-swap-y-to-x (pool-id, amount-in)` | Simulates an exact-in Y-to-X swap |
| `quote-exact-out-x-to-y (pool-id, amount-out)` | Simulates an exact-out X-to-Y swap |
| `quote-add-liquidity (pool-id, amount-x, amount-y)` | Previews LP minted for a deposit |
| `quote-remove-liquidity (pool-id, lp-amount)` | Previews tokens returned for LP burn |

---

### Admin Functions

All admin functions require `tx-sender` to equal `CONTRACT-OWNER`.

#### `set-contract-paused`
```
(set-contract-paused (paused bool))
```
Pauses or resumes all pool interactions contract-wide.

#### `set-pool-paused`
```
(set-pool-paused (pool-id uint) (paused bool))
```
Pauses or resumes a single pool without affecting others.

#### `set-protocol-fee-share`
```
(set-protocol-fee-share (new-share uint))
```
Updates the protocol's share of swap fees in basis points. Capped at `2000` (20% of the swap fee).

#### `set-fee-recipient`
```
(set-fee-recipient (new-recipient principal))
```
Updates the principal that receives the protocol fee portion of swap fees.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| `u1000` | `ERR-NOT-AUTHORIZED` | Caller is not the contract owner |
| `u1001` | `ERR-POOL-ALREADY-EXISTS` | Pool already registered |
| `u1002` | `ERR-POOL-NOT-FOUND` | Pool ID does not exist |
| `u1003` | `ERR-INSUFFICIENT-LIQUIDITY` | Reserves too low to fulfill the request |
| `u1004` | `ERR-ZERO-AMOUNT` | A required amount was zero |
| `u1005` | `ERR-SLIPPAGE-EXCEEDED` | Output/input outside caller's tolerance |
| `u1006` | `ERR-INVALID-TOKEN` | Token address invalid or sender equals recipient |
| `u1007` | `ERR-POOL-PAUSED` | Pool or contract is paused |
| `u1008` | `ERR-ZERO-LIQUIDITY` | Pool has no liquidity |
| `u1009` | `ERR-DEADLINE-PASSED` | Current block height exceeds deadline |
| `u1010` | `ERR-INVALID-FEE` | Fee is not a permitted tier or exceeds cap |
| `u1011` | `ERR-OVERFLOW` | Arithmetic overflow detected |
| `u1012` | `ERR-MIN-LIQUIDITY` | Initial deposit too small to cover minimum liquidity |
| `u1013` | `ERR-IDENTICAL-TOKENS` | Both tokens in a pair are the same principal |
| `u1014` | `ERR-FLASH-LOAN-ACTIVE` | A flash loan is already open on this pool |
| `u1015` | `ERR-FLASH-LOAN-NOT-REPAID` | Attempted to close a flash loan that is not open |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) >= 2.0
- Node.js >= 18 (optional, for testing scripts)

### Setup

1. Clone the repository.

```bash
git clone https://github.com/your-org/satspool
cd satspool
```

2. Initialize a Clarinet project if one does not already exist.

```bash
clarinet new satspool
cd satspool
```

3. Place the contract file in the `contracts/` directory.

```bash
cp path/to/sats-pool.clar contracts/sats-pool.clar
```

4. Register the contract in `Clarinet.toml`.

```toml
[contracts.sats-pool]
path = "contracts/sats-pool.clar"
clarity_version = 2
epoch = "2.5"
```

5. Check the contract for errors.

```bash
clarinet check
```

---

## Testing

Run the full test suite using Clarinet's built-in test runner.

```bash
clarinet test
```

To open an interactive console against a local devnet with the contract deployed:

```bash
clarinet console
```

Example: create a pool in the console.

```clarity
(contract-call? .sats-pool create-pool
  'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM.sats-token
  'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM.stx-token
  u30
)
```

---

## Deployment

### Testnet

1. Configure your testnet account in `settings/Testnet.toml`.

```toml
[network]
name = "testnet"

[accounts.deployer]
mnemonic = "your twenty four word mnemonic phrase here"
```

2. Deploy using the Clarinet CLI.

```bash
clarinet deployments apply --testnet
```

### Mainnet

1. Configure your mainnet account in `settings/Mainnet.toml` using the same format as above.

2. Generate a deployment plan and review it before applying.

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

3. After deployment, verify the contract is live.

```bash
clarinet deployments check --mainnet
```

The deployer address becomes `CONTRACT-OWNER` and is the only principal authorized to call admin functions. Store the deployer mnemonic securely and consider transferring admin responsibilities to a multisig principal immediately after deployment via `set-fee-recipient`.

---

## Architecture Notes

**Constant-product invariant** — SatsPool uses the standard `x * y = k` formula. The `get-amount-out` function applies the fee factor before computing output, consistent with Uniswap V2 semantics.

**Satoshi precision** — All price accumulators and fee-per-LP values are scaled by `SATS-PRECISION` (`1e8`) to preserve eight decimal places of precision without floating-point arithmetic.

**TWAP oracle** — `price-x-cumulative` and `price-y-cumulative` are updated before every reserve change. External contracts can snapshot two values at different block heights and divide the delta to derive a time-weighted average price over any window.

**LP fee yield** — Each pool maintains a global `fee-x-per-lp` and `fee-y-per-lp` accumulator. When an LP provider deposits, their current snapshot is recorded. Pending yield equals `(current_accumulator - snapshot) * lp_balance / SATS_PRECISION`. This design requires no iteration over LP holders.

**Flash loan guard** — A per-pool boolean map prevents re-entrant calls to swap functions while a flash loan is open. The guard is set in `flash-loan-x` and cleared in `repay-flash-loan`.

**Minimum liquidity** — On first deposit, `MINIMUM-LIQUIDITY` (`u1000`) LP tokens are minted to the contract address and locked permanently. This prevents a pool from reaching a state where tiny reserve values cause pathological pricing.