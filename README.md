# LockStep

A Stacks smart contract that measures staking commitment patterns — lock duration, re-stake frequency, and withdrawal discipline — and distills them into a single on-chain commitment score between 0 and 100.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Commitment Score](#commitment-score)
- [Contract Functions](#contract-functions)
  - [Public Functions](#public-functions)
  - [Admin Functions](#admin-functions)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Constants and Configuration](#constants-and-configuration)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)

---

## Overview

LockStep allows principals to lock STX for a chosen duration and tracks three behavioural signals over time:

1. **Lock duration** — how long a staker commits per round.
2. **Re-stake frequency** — how consistently a staker renews their position after expiry.
3. **Withdrawal discipline** — whether a staker exits on time or incurs early-withdrawal penalties.

These signals are combined into a 0-100 commitment score that is stored on-chain and updated automatically after every stake action. The score can be consumed by other contracts or off-chain systems as a reputation primitive.

---

## Features

- Lock STX for any duration between ~1 day (144 blocks) and ~5 years (262,800 blocks)
- Penalty-free withdrawal after lock expiry
- Early withdrawal with a configurable penalty (default 5%, capped at 30%)
- Continuous on-chain commitment score updated after every user action
- Lifetime stats that persist across stake rounds: total rounds, early exits, longest streak, blocks locked
- Penalty pool collected by the contract owner
- Owner-controlled pause/unpause mechanism for emergency use
- Fully read-only query surface for integration with frontends and other contracts

---

## Commitment Score

The score is computed as the sum of three weighted components (total weight: 100 points).

### Duration Component — 40 points

Proportional to the chosen lock duration relative to the maximum allowed duration.

```
duration-score = (lock-duration / MAX-LOCK-DURATION) * 40
```

A lock of the full 262,800 blocks earns the maximum 40 points. A minimum-length lock earns approximately 0.02 points.

### Re-stake Component — 35 points

Rewards stakers who repeatedly renew their position on time. The formula uses a diminishing-returns curve so that each additional restake contributes meaningfully but the score never reaches the ceiling from restaking alone.

```
restake-score = (restake-count / (restake-count + 1)) * 35
```

### Discipline Component — 25 points

Reflects the ratio of on-time completions to total attempts (on-time completions plus early exits) across all historical rounds.

```
discipline-score = (total-rounds / (total-rounds + total-early-exits)) * 25
```

A staker with no history but an active stake receives the full 25 discipline points as a starting benefit of the doubt. A staker with no active stake and no history receives a score of 0.

---

## Contract Functions

### Public Functions

#### `stake`

```
(stake (amount uint) (lock-duration uint))
```

Locks STX for the specified number of blocks. The caller must not already have an active stake. STX is transferred from the caller to the contract at the time of staking.

| Parameter | Type | Description |
|---|---|---|
| `amount` | `uint` | Amount of uSTX to lock. Must be greater than zero. |
| `lock-duration` | `uint` | Lock length in blocks. Must be between 144 and 262,800 inclusive. |

Returns `(ok true)` on success.

---

#### `restake`

```
(restake (new-lock-duration uint) (extra-amount uint))
```

Renews an expired stake for a new lock period. The caller must have an existing stake whose lock period has already ended. Completing a round on time increments the on-time completion counter and the current streak, both of which improve the commitment score. An optional additional STX amount can be added to the position at restake time.

| Parameter | Type | Description |
|---|---|---|
| `new-lock-duration` | `uint` | New lock length in blocks. Must be between 144 and 262,800 inclusive. |
| `extra-amount` | `uint` | Additional uSTX to add to the stake. Pass `u0` to restake the existing balance only. |

Returns `(ok true)` on success.

---

#### `withdraw`

```
(withdraw)
```

Withdraws the full staked amount after the lock period has expired. No penalty is applied. Completion is recorded as an on-time round, incrementing the staker's streak and total-rounds counter before the stake record is deleted.

Takes no parameters. Returns `(ok amount)` where `amount` is the uSTX returned to the caller.

---

#### `early-withdraw`

```
(early-withdraw)
```

Withdraws the staked amount before the lock period expires. A penalty is deducted from the returned amount and added to the on-contract penalty pool. The early exit is recorded in the staker's lifetime stats and resets their current streak to zero.

Takes no parameters. Returns `(ok { withdrawn: uint, penalty: uint })` where `withdrawn` is the net uSTX returned and `penalty` is the uSTX retained by the contract.

---

### Admin Functions

These functions are restricted to the contract deployer (`CONTRACT-OWNER`).

#### `claim-penalty-pool`

```
(claim-penalty-pool)
```

Transfers the entire accumulated penalty pool balance to the contract owner. Fails if the pool is empty.

Returns `(ok pool-amount)` on success.

---

#### `set-penalty-bps`

```
(set-penalty-bps (new-bps uint))
```

Updates the early-withdrawal penalty rate. The rate is expressed in basis points where 10,000 basis points equals 100%. The maximum allowed value is 3,000 (30%).

| Parameter | Type | Description |
|---|---|---|
| `new-bps` | `uint` | New penalty rate in basis points. Maximum value: 3000. |

Returns `(ok new-bps)` on success.

---

#### `pause-contract`

```
(pause-contract)
```

Pauses the contract, disabling `stake`, `restake`, `withdraw`, and `early-withdraw`. Fails if the contract is already paused. Admin-only read functions and `claim-penalty-pool` remain available while paused.

Returns `(ok true)` on success.

---

#### `unpause-contract`

```
(unpause-contract)
```

Resumes normal contract operation. Fails if the contract is not currently paused.

Returns `(ok true)` on success.

---

### Read-Only Functions

#### `get-stake`

```
(get-stake (staker principal))
```

Returns the active stake record for the given principal, or `none` if no active stake exists.

Response fields:

| Field | Type | Description |
|---|---|---|
| `amount` | `uint` | uSTX currently locked |
| `lock-start` | `uint` | Block height when the stake began |
| `lock-end` | `uint` | Block height when the stake unlocks |
| `lock-duration` | `uint` | Chosen lock length in blocks |
| `restake-count` | `uint` | Consecutive on-time restakes in this session |
| `early-exits` | `uint` | Early withdrawals in this session |
| `total-staked-ever` | `uint` | Cumulative uSTX staked across all rounds |

---

#### `get-commitment-stats`

```
(get-commitment-stats (staker principal))
```

Returns the lifetime commitment statistics for the given principal, or `none` if the principal has never staked.

Response fields:

| Field | Type | Description |
|---|---|---|
| `total-rounds` | `uint` | Total stake rounds completed on time |
| `total-early-exits` | `uint` | Total early withdrawals ever made |
| `total-blocks-locked` | `uint` | Sum of lock durations from all on-time exits |
| `best-streak` | `uint` | Longest consecutive on-time completion streak |
| `current-streak` | `uint` | Current consecutive on-time completion streak |
| `last-score` | `uint` | Most recently saved commitment score (0-100) |

---

#### `get-score`

```
(get-score (staker principal))
```

Computes and returns the current commitment score (0-100) for the given principal. The score reflects all active stake data and lifetime history at the current block height.

---

#### `get-blocks-remaining`

```
(get-blocks-remaining (staker principal))
```

Returns the number of blocks remaining until the staker's lock expires. Returns `u0` if the lock has already expired or if the principal has no active stake.

---

#### `can-withdraw`

```
(can-withdraw (staker principal))
```

Returns `true` if the staker has an active stake whose lock period has ended, `false` otherwise.

---

#### `get-total-staked`

```
(get-total-staked)
```

Returns the total uSTX currently held across all active stake positions.

---

#### `get-penalty-pool`

```
(get-penalty-pool)
```

Returns the accumulated uSTX balance in the penalty pool that has not yet been claimed by the owner.

---

#### `get-penalty-bps`

```
(get-penalty-bps)
```

Returns the current early-withdrawal penalty rate in basis points.

---

#### `is-paused`

```
(is-paused)
```

Returns `true` if the contract is currently paused, `false` otherwise.

---

#### `get-lock-bounds`

```
(get-lock-bounds)
```

Returns the minimum and maximum allowed lock durations as `{ min: uint, max: uint }`.

---

#### `estimate-penalty`

```
(estimate-penalty (amount uint))
```

Returns a breakdown of gross amount, penalty, and net amount for a hypothetical early withdrawal of the given uSTX amount at the current penalty rate. Does not modify any state.

| Parameter | Type | Description |
|---|---|---|
| `amount` | `uint` | Hypothetical uSTX amount to estimate penalty for |

Response: `{ gross: uint, penalty: uint, net: uint }`

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| `u100` | `ERR-NOT-OWNER` | Caller is not the contract owner |
| `u101` | `ERR-ALREADY-STAKED` | Caller already has an active stake |
| `u102` | `ERR-NO-STAKE` | Caller has no active stake |
| `u103` | `ERR-STILL-LOCKED` | The lock period has not expired yet (or has already expired for early-withdraw) |
| `u104` | `ERR-ZERO-AMOUNT` | Amount must be greater than zero |
| `u105` | `ERR-INVALID-DURATION` | Lock duration is outside the allowed range |
| `u106` | `ERR-INSUFFICIENT-FUNDS` | Caller does not have enough STX |
| `u107` | `ERR-NOT-AUTHORIZED` | Caller is not authorised for this operation |
| `u108` | `ERR-ALREADY-PAUSED` | Contract is already paused |
| `u109` | `ERR-NOT-PAUSED` | Contract is not currently paused |
| `u110` | `ERR-CONTRACT-PAUSED` | Operation rejected because the contract is paused |
| `u111` | `ERR-INVALID-PENALTY` | Penalty rate exceeds the maximum allowed value |

---

## Constants and Configuration

| Constant | Value | Description |
|---|---|---|
| `MIN-LOCK-DURATION` | `144` blocks | Minimum lock period (~1 day at 10 min/block) |
| `MAX-LOCK-DURATION` | `262800` blocks | Maximum lock period (~5 years at 10 min/block) |
| `DEFAULT-PENALTY-BPS` | `500` | Default early-withdrawal penalty (5%) |
| `MAX-PENALTY-BPS` | `3000` | Maximum configurable penalty rate (30%) |
| `SCORE-WEIGHT-DURATION` | `40` | Points allocated to the duration component |
| `SCORE-WEIGHT-RESTAKE` | `35` | Points allocated to the re-stake component |
| `SCORE-WEIGHT-DISCIPLINE` | `25` | Points allocated to the discipline component |
| `BPS` | `10000` | Basis-point divisor for penalty calculations |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for testing with Vitest)
- [Stacks CLI](https://github.com/hirosystems/stacks.js) (optional, for manual deployment)

### Set Up the Project

Clone the repository and navigate to the project root:

```bash
git clone <repository-url>
cd lockstep
```

Install Clarinet if you have not already:

```bash
brew install clarinet
```

Or follow the [official Clarinet installation guide](https://docs.hiro.so/clarinet/getting-started) for your platform.

Verify the installation:

```bash
clarinet --version
```

Initialize the Clarinet project (if starting from scratch):

```bash
clarinet new lockstep
cd lockstep
```

Place the contract file at:

```
contracts/lock-step.clar
```

Register the contract in `Clarinet.toml`:

```toml
[contracts.lock-step]
path = "contracts/lock-step.clar"
clarity_version = 2
epoch = "2.5"
```

Check the contract for syntax errors:

```bash
clarinet check
```

---

## Running Tests

Launch an interactive Clarinet console to manually test function calls:

```bash
clarinet console
```

Example session:

```clarity
;; Stake 1,000,000 uSTX for ~7 days (1008 blocks)
(contract-call? .lock-step stake u1000000 u1008)

;; Check the score
(contract-call? .lock-step get-score tx-sender)

;; Check blocks remaining
(contract-call? .lock-step get-blocks-remaining tx-sender)

;; Estimate penalty on 1,000,000 uSTX
(contract-call? .lock-step estimate-penalty u1000000)
```

To run automated tests with Vitest, place test files under the `tests/` directory and execute:

```bash
clarinet test
```

---

## Deployment

### Testnet Deployment

Ensure your Stacks testnet account is funded. You can obtain testnet STX from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

Deploy using the Clarinet deployment plan:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

Alternatively, deploy with the Stacks CLI:

```bash
stx deploy_contract lock-step.clar lock-step 0 <private-key> -t
```

### Mainnet Deployment

Review all constants before mainnet deployment. In particular, confirm the penalty rate and lock duration bounds suit your intended use case.

Generate and review the mainnet deployment plan:

```bash
clarinet deployments generate --mainnet
```

Inspect the generated plan at `deployments/default.mainnet-plan.yaml`, then apply it:

```bash
clarinet deployments apply --mainnet
```

After deployment, verify the contract on the [Stacks Explorer](https://explorer.hiro.so/).

### Post-Deployment Checklist

- Confirm `is-paused` returns `false`
- Confirm `get-penalty-bps` returns `u500`
- Confirm `get-lock-bounds` returns `{ min: u144, max: u262800 }`
- Confirm `get-total-staked` returns `u0`
- Call `get-penalty-pool` and confirm it returns `u0`

---

## Security Considerations

- **Owner key custody**: `CONTRACT-OWNER` is set at deploy time to `tx-sender` and cannot be changed. Secure the deployer key carefully, as it controls penalty claims, rate changes, and the pause switch.
- **Penalty cap**: The early-withdrawal penalty is hard-capped at 30% (3,000 basis points) and cannot be raised above this limit by any means.
- **No upgradeability**: The contract has no upgrade path. Any changes require a new deployment.
- **Integer arithmetic**: All division is integer division, which may produce slight rounding in favour of the contract (rounding down penalty refunds). These rounding errors are bounded to less than 1 uSTX per operation.
- **Pause scope**: The pause mechanism affects only user-facing write functions. The owner can still claim the penalty pool while the contract is paused.
- **Single active stake per principal**: Each principal may only hold one active stake at a time. Attempting to open a second stake while one is active returns `ERR-ALREADY-STAKED`.