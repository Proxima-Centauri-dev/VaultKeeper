# VaultKeeper

A Clarity smart contract deployed on the Stacks blockchain that scores escrow-agent trustworthiness by analyzing three weighted dimensions: release punctuality, dispute handling, and counterparty satisfaction. Each agent accumulates an on-chain trust score between 0 and 1000 that updates automatically after every relevant event.

---

## Table of Contents

- [Overview](#overview)
- [Trust Score Model](#trust-score-model)
- [Features](#features)
- [Contract Architecture](#contract-architecture)
- [Contract Functions](#contract-functions)
  - [Agent Registration](#agent-registration)
  - [Escrow Lifecycle](#escrow-lifecycle)
  - [Disputes](#disputes)
  - [Satisfaction Reviews](#satisfaction-reviews)
  - [Admin Utilities](#admin-utilities)
  - [Read-Only Queries](#read-only-queries)
- [Error Codes](#error-codes)
- [Escrow States](#escrow-states)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)

---

## Overview

VaultKeeper provides a permissionless reputation layer for escrow agents operating on Stacks. Any principal can register as an agent, accept escrow deposits, and build a verifiable trust history directly on-chain. Depositors can inspect an agent's score and full breakdown before committing funds, making agent quality transparent and tamper-resistant.

STX is locked inside the contract at deposit time and is only released when the agent explicitly releases it, the depositor cancels, or the contract owner resolves a dispute. Every state transition feeds back into the agent's trust score automatically.

---

## Trust Score Model

The composite trust score is an integer in the range **0–1000**, composed of three independent components recomputed after every relevant on-chain event.

| Component | Max Points | Weight | Signal |
|---|---|---|---|
| Punctuality | 400 | 40% | Ratio of on-time releases to total releases |
| Dispute handling | 350 | 35% | Ratio of disputes won to total disputes |
| Satisfaction | 250 | 25% | Average counterparty rating (1–5 scale) |

**Neutral defaults.** An agent with no history receives a neutral starting score of 500. Each component independently defaults to its maximum neutral value when no data exists for that dimension (400 / 350 / 250), ensuring new agents are not penalized before they have a track record.

**Reliability threshold.** A score is considered statistically meaningful only after an agent has processed at least **3 escrows** (`MIN-ESCROWS-FOR-SCORE`). The `is-score-reliable` read-only function exposes this flag.

### Punctuality Component (0–400)

```
score = (on_time_releases / (on_time_releases + late_releases)) * 400
```

A release is on time when it occurs at or before the `release-deadline` block height specified at deposit.

### Dispute Component (0–350)

```
score = (disputes_won / disputes_total) * 350
```

When the contract owner resolves a dispute in favor of the beneficiary, the agent is credited with a win. A resolution in favor of the depositor counts as a loss.

### Satisfaction Component (0–250)

Ratings are integers from 1 to 5. The component maps the average rating linearly onto the 0–250 range:

```
avg_x10 = (total_satisfaction * 10) / satisfaction_count
score   = (avg_x10 - 10) * 250 / 40
```

An average of 1.0 maps to 0 and an average of 5.0 maps to 250.

---

## Features

- **On-chain agent registration** — any principal self-registers; no approval required.
- **STX escrow with deadline** — funds are locked at the contract address until release, cancellation, or dispute resolution.
- **Automatic trust score updates** — every release, cancellation, dispute resolution, and review immediately recomputes and persists the agent's score.
- **Dispute arbitration** — depositors or beneficiaries can raise a dispute; the contract owner adjudicates and routes funds to the winning party.
- **Satisfaction reviews** — depositors and beneficiaries each submit one rating (1–5) per completed or resolved escrow, with an optional off-chain comment anchored by a SHA-256 hash.
- **Live score computation** — `compute-live-trust-score` recalculates directly from counters, bypassing the cache, for trustless verification.
- **Score breakdown query** — `get-score-breakdown` returns every component alongside raw counters in a single call.
- **Admin override** — the contract owner can manually adjust a trust score (for example, after verified off-chain fraud); the override is superseded by the next on-chain event.
- **Role-overlap prevention** — depositor, agent, and beneficiary must be three distinct principals.

---

## Contract Architecture

```
VaultKeeper
├── Data vars
│   └── next-escrow-id           -- monotonically increasing escrow counter
├── Data maps
│   ├── escrows                  -- per-escrow record keyed by escrow-id
│   ├── agent-stats              -- per-agent aggregated counters + trust score
│   ├── reviews                  -- one review per (escrow-id, reviewer) pair
│   └── agent-escrow-index       -- sequential index mapping agent -> escrow-id
└── Functions
    ├── Public (write)
    │   ├── register-agent
    │   ├── deposit-escrow
    │   ├── release-escrow
    │   ├── cancel-escrow
    │   ├── raise-dispute
    │   ├── resolve-dispute
    │   ├── submit-review
    │   └── admin-set-trust-score
    └── Read-only
        ├── get-escrow
        ├── get-agent-stats
        ├── get-trust-score
        ├── is-score-reliable
        ├── get-review
        ├── get-agent-escrow-by-index
        ├── compute-live-trust-score
        ├── get-score-breakdown
        └── get-next-escrow-id
```

---

## Contract Functions

### Agent Registration

#### `register-agent`

Registers the transaction sender as an escrow agent with a neutral starting trust score of 500.

| Parameter | Type | Description |
|---|---|---|
| — | — | None |

**Returns:** `(ok true)`

**Errors:** `ERR-ESCROW-ALREADY-EXISTS (u103)` if the caller is already registered.

**Notes:** Registration is self-service and permissionless. The agent's `registered-at` block height is recorded for informational purposes.

---

### Escrow Lifecycle

#### `deposit-escrow`

Creates a new escrow, locks the specified STX amount inside the contract, and records the escrow under the nominated agent's index.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Registered escrow agent who will control the release |
| `beneficiary` | `principal` | Party who receives funds upon successful release |
| `release-deadline` | `uint` | Stacks block height by which the agent must release |
| `amount` | `uint` | Amount of STX (in micro-STX) to lock |

**Returns:** `(ok escrow-id)` where `escrow-id` is the assigned uint identifier.

**Errors:**

| Code | Condition |
|---|---|
| `ERR-INVALID-AMOUNT (u105)` | `amount` is zero |
| `ERR-AGENT-NOT-FOUND (u102)` | `agent` is not a registered agent |
| `ERR-NOT-AUTHORIZED (u100)` | Caller equals `agent`, caller equals `beneficiary`, or `agent` equals `beneficiary` |
| `ERR-DEADLINE-NOT-REACHED (u107)` | `release-deadline` is not in the future |

---

#### `release-escrow`

Called by the agent to transfer the locked STX to the beneficiary. Records whether the release was on time and recomputes the trust score.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to release |

**Returns:** `(ok true)`

**Errors:**

| Code | Condition |
|---|---|
| `ERR-ESCROW-NOT-FOUND (u101)` | No escrow with the given ID |
| `ERR-NOT-AUTHORIZED (u100)` | Caller is not the escrow's agent |
| `ERR-INVALID-STATE (u104)` | Escrow is not in `STATE-OPEN` |

---

#### `cancel-escrow`

Called by the depositor to cancel an open escrow and reclaim their STX. Increments the agent's cancellation counter and recomputes the trust score.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to cancel |

**Returns:** `(ok true)`

**Errors:**

| Code | Condition |
|---|---|
| `ERR-ESCROW-NOT-FOUND (u101)` | No escrow with the given ID |
| `ERR-NOT-AUTHORIZED (u100)` | Caller is not the depositor |
| `ERR-INVALID-STATE (u104)` | Escrow is not in `STATE-OPEN` |

---

### Disputes

#### `raise-dispute`

Transitions an open escrow into the `STATE-DISPUTED` state. Either the depositor or the beneficiary may raise a dispute.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to dispute |

**Returns:** `(ok true)`

**Errors:**

| Code | Condition |
|---|---|
| `ERR-ESCROW-NOT-FOUND (u101)` | No escrow with the given ID |
| `ERR-NOT-PARTICIPANT (u110)` | Caller is neither the depositor nor the beneficiary |
| `ERR-INVALID-STATE (u104)` | Escrow is not in `STATE-OPEN` |

---

#### `resolve-dispute`

Called exclusively by the contract owner to arbitrate a disputed escrow. Routes funds to the winning party and updates the agent's dispute counters and trust score.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the disputed escrow |
| `winner-is-beneficiary` | `bool` | `true` routes funds to the beneficiary (agent wins); `false` routes funds back to the depositor (agent loses) |

**Returns:** `(ok true)`

**Errors:**

| Code | Condition |
|---|---|
| `ERR-ESCROW-NOT-FOUND (u101)` | No escrow with the given ID |
| `ERR-NOT-AUTHORIZED (u100)` | Caller is not `CONTRACT-OWNER` |
| `ERR-INVALID-STATE (u104)` | Escrow is not in `STATE-DISPUTED` |

**Notes:** When `winner-is-beneficiary` is `true`, the escrow is considered completed and `completed-escrows` is incremented. When `false`, only the dispute counters are updated; the escrow is marked `STATE-RESOLVED` in both cases.

---

### Satisfaction Reviews

#### `submit-review`

Submits a 1–5 satisfaction rating for a completed (`STATE-RELEASED`) or resolved (`STATE-RESOLVED`) escrow. Each eligible party (depositor, beneficiary) may submit exactly one review per escrow.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow being reviewed |
| `rating` | `uint` | Integer satisfaction rating from 1 (lowest) to 5 (highest) |
| `comment-hash` | `(buff 32)` | SHA-256 hash of the off-chain comment text; use `0x` + 32 zero bytes if no comment |

**Returns:** `(ok true)`

**Errors:**

| Code | Condition |
|---|---|
| `ERR-ESCROW-NOT-FOUND (u101)` | No escrow with the given ID |
| `ERR-NOT-PARTICIPANT (u110)` | Caller is neither the depositor nor the beneficiary |
| `ERR-INVALID-STATE (u104)` | Escrow is not released or resolved |
| `ERR-INVALID-RATING (u106)` | Rating is outside the 1–5 range |
| `ERR-ALREADY-REVIEWED (u108)` | Caller has already reviewed this escrow |
| `ERR-SELF-REVIEW (u109)` | Caller is the agent of the escrow |

---

### Admin Utilities

#### `admin-set-trust-score`

Allows the contract owner to manually override an agent's cached trust score without altering any underlying counters. The override is superseded by the next on-chain event (release, cancellation, dispute resolution, or review) that triggers a recomputation.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent whose score is being overridden |
| `score` | `uint` | New trust score value (must be between 0 and 1000 inclusive) |

**Returns:** `(ok true)`

**Errors:**

| Code | Condition |
|---|---|
| `ERR-NOT-AUTHORIZED (u100)` | Caller is not `CONTRACT-OWNER` |
| `ERR-AGENT-NOT-FOUND (u102)` | Agent is not registered |
| `ERR-INVALID-RATING (u106)` | Score exceeds 1000 |

---

### Read-Only Queries

#### `get-escrow`

Returns the full escrow record for the given ID, or `none` if it does not exist.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | Escrow identifier |

**Returns:** `(optional { agent, depositor, beneficiary, amount, release-deadline, created-at, released-at, state, dispute-resolved-for-agent })`

---

#### `get-agent-stats`

Returns all aggregated statistics and the cached trust score for an agent, or `none` if the agent is not registered.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent principal |

**Returns:** `(optional { total-escrows, completed-escrows, on-time-releases, late-releases, cancelled-escrows, disputes-total, disputes-won, disputes-lost, total-satisfaction, satisfaction-count, trust-score, registered-at })`

---

#### `get-trust-score`

Returns only the cached trust score for an agent.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent principal |

**Returns:** `(ok uint)` or `ERR-AGENT-NOT-FOUND`

---

#### `is-score-reliable`

Returns whether the agent has processed enough escrows for their score to be considered statistically meaningful (minimum threshold: 3 escrows).

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent principal |

**Returns:** `(ok bool)` or `ERR-AGENT-NOT-FOUND`

---

#### `get-review`

Returns a specific review record.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | Escrow identifier |
| `reviewer` | `principal` | Principal who submitted the review |

**Returns:** `(optional { rating, comment-hash, submitted-at })`

---

#### `get-agent-escrow-by-index`

Returns the escrow ID at a given sequential position within an agent's escrow history.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent principal |
| `index` | `uint` | Zero-based index |

**Returns:** `(optional { escrow-id })`

---

#### `compute-live-trust-score`

Computes the composite trust score in real time directly from stored counters, bypassing the cached value. Useful for trustless verification.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent principal |

**Returns:** `(ok uint)` or `ERR-AGENT-NOT-FOUND`

---

#### `get-score-breakdown`

Returns a detailed breakdown of each scoring component alongside the raw counters that produced them.

| Parameter | Type | Description |
|---|---|---|
| `agent` | `principal` | Agent principal |

**Returns:**

```clarity
(ok {
  punctuality-score:   uint,
  dispute-score:       uint,
  satisfaction-score:  uint,
  total-score:         uint,
  stored-trust-score:  uint,
  total-escrows:       uint,
  completed-escrows:   uint,
  on-time-releases:    uint,
  late-releases:       uint,
  disputes-total:      uint,
  disputes-won:        uint,
  satisfaction-count:  uint,
  is-reliable:         bool
})
```

**Errors:** `ERR-AGENT-NOT-FOUND`

---

#### `get-next-escrow-id`

Returns the escrow ID that will be assigned to the next `deposit-escrow` call.

**Returns:** `uint`

---

## Error Codes

| Constant | Code | Description |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | u100 | Caller lacks permission for the operation |
| `ERR-ESCROW-NOT-FOUND` | u101 | No escrow exists with the provided ID |
| `ERR-AGENT-NOT-FOUND` | u102 | Agent is not registered |
| `ERR-ESCROW-ALREADY-EXISTS` | u103 | Agent is already registered (reused for duplicate registration) |
| `ERR-INVALID-STATE` | u104 | Escrow is not in the required state for this operation |
| `ERR-INVALID-AMOUNT` | u105 | Deposit amount must be greater than zero |
| `ERR-INVALID-RATING` | u106 | Rating is outside 1–5, or score exceeds 1000 |
| `ERR-DEADLINE-NOT-REACHED` | u107 | Release deadline must be a future block height |
| `ERR-ALREADY-REVIEWED` | u108 | Caller has already reviewed this escrow |
| `ERR-SELF-REVIEW` | u109 | Agent cannot review their own escrow |
| `ERR-NOT-PARTICIPANT` | u110 | Caller is not the depositor or beneficiary |
| `ERR-DEADLINE-PASSED` | u111 | Reserved for future enforcement logic |

---

## Escrow States

| Constant | Value | Description |
|---|---|---|
| `STATE-OPEN` | u1 | Escrow is active; funds are locked |
| `STATE-RELEASED` | u2 | Agent has released funds to the beneficiary |
| `STATE-DISPUTED` | u3 | A dispute has been raised; awaiting arbitration |
| `STATE-RESOLVED` | u4 | Contract owner has resolved the dispute |
| `STATE-CANCELLED` | u5 | Depositor cancelled; funds returned |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for integration tests)
- A funded Stacks wallet for mainnet or testnet deployment

### Clone and initialize

```bash
git clone https://github.com/your-org/vaultkeeper.git
cd vaultkeeper
clarinet check
```

`clarinet check` parses and type-checks all Clarity contracts. A clean output confirms the contract is syntactically valid.

### Project structure

```
vaultkeeper/
├── contracts/
│   └── vault-keeper.clar
├── tests/
│   └── vault-keeper.test.ts
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
└── Clarinet.toml
```

### Add the contract to Clarinet.toml

```toml
[contracts.vault-keeper]
path = "contracts/vault-keeper.clar"
clarity_version = 2
epoch = "2.5"
```

---

## Running Tests

Start an interactive Clarinet console to test individual function calls manually:

```bash
clarinet console
```

Run the full automated test suite:

```bash
clarinet test
```

Run a specific test file:

```bash
clarinet test tests/vault-keeper.test.ts
```

### Example console walkthrough

```clarity
;; Register an agent
(contract-call? .vault-keeper register-agent)

;; Deposit an escrow (as the depositor)
(contract-call? .vault-keeper deposit-escrow
  'ST1AGENT...
  'ST1BENEFICIARY...
  u200          ;; release-deadline block height
  u1000000)     ;; 1 STX in micro-STX

;; Release the escrow (as the agent)
(contract-call? .vault-keeper release-escrow u1)

;; Submit a satisfaction review (as the depositor)
(contract-call? .vault-keeper submit-review
  u1
  u5
  0x0000000000000000000000000000000000000000000000000000000000000000)

;; Check the score breakdown
(contract-call? .vault-keeper get-score-breakdown 'ST1AGENT...)
```

---

## Deployment

### Testnet

1. Configure your testnet deployer account in `settings/Testnet.toml`.
2. Fund the account using the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).
3. Deploy:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

4. Verify the deployment on the [Hiro Explorer (testnet)](https://explorer.hiro.so/?chain=testnet) by searching for your deployer address.

### Mainnet

1. Configure your mainnet deployer account in `settings/Mainnet.toml`. Never commit private keys; use environment variable substitution supported by Clarinet.
2. Ensure the deployer address holds sufficient STX to cover the deployment fee.
3. Generate and review the deployment plan:

```bash
clarinet deployments generate --mainnet
```

4. Apply after reviewing the plan:

```bash
clarinet deployments apply --mainnet
```

5. The `CONTRACT-OWNER` is set to `tx-sender` at deploy time and cannot be changed after deployment. Use the deployer address for all future admin operations.

### Post-deployment checklist

- Confirm `get-next-escrow-id` returns `u1` on the deployed contract.
- Register a test agent and verify the neutral trust score of 500.
- Perform a small end-to-end escrow cycle (deposit, release, review) on testnet before directing users to the mainnet deployment.
- Document the deployed contract address and share it with integrators.

---

## Security Considerations

- **Contract owner key.** The `CONTRACT-OWNER` constant is bound at deployment. The private key controlling that address can arbitrate disputes and override trust scores. Protect it accordingly; consider a multi-sig wallet.
- **Admin override is temporary.** `admin-set-trust-score` does not modify counters. The next on-chain event overwrites the override. It is intended for emergency use only.
- **Comment hashes.** Only the SHA-256 hash of review comments is stored on-chain. The pre-image must be stored and served off-chain by the application layer. Loss of the pre-image makes the hash unverifiable.
- **Deadline block heights.** Block times on Stacks average approximately 10 minutes but can vary. Agents and depositors should account for variance when negotiating `release-deadline` values. The contract does not enforce any minimum deadline gap beyond requiring it to be strictly in the future.
- **Role separation.** The contract enforces that depositor, agent, and beneficiary are distinct principals. Ensure your frontend validates this before constructing transactions to avoid confusing error messages.
- **No upgrade mechanism.** This contract is not upgradeable. Any bug fixes or feature additions require redeployment of a new contract address.