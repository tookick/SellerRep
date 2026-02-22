# SellerRep

**Version:** 1.0.0  
**Language:** Clarity (Stacks blockchain)

A marketplace seller reputation contract that tracks transaction history, handles buyer disputes, and uses escrow-backed score locking to freeze a seller's reputation while any dispute is in progress. Scores are updated automatically as transactions complete or disputes resolve.

---

## Table of Contents

- [Overview](#overview)
- [How It Works](#how-it-works)
- [Reputation Score Model](#reputation-score-model)
- [Escrow Mechanic](#escrow-mechanic)
- [Dispute System](#dispute-system)
- [Score Locking](#score-locking)
- [Transaction & Dispute Statuses](#transaction--dispute-statuses)
- [Public Functions](#public-functions)
- [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Constants Reference](#constants-reference)

---

## Overview

SellerRep is built around three core ideas:

1. **Transaction-driven scoring.** Seller scores change only in response to real on-chain events — completed transactions reward the seller, and disputes lost by the seller penalise them.
2. **Escrow-backed trust.** Every transaction locks the buyer's STX inside the contract. Funds are only released when the buyer confirms receipt, or by the arbitrator during dispute resolution.
3. **Score locking during disputes.** A seller's score is frozen the moment a dispute is opened against them. It cannot increase or decrease until all open disputes are resolved, preventing gaming and ensuring scores are stable reference points during arbitration.

---

## How It Works

```
Seller calls register-seller()
         ↓
Buyer calls create-transaction(seller, amount)
  └─ buyer's STX locked in escrow
  └─ transaction created as STATUS-PENDING
         ↓
  ┌──────────────────────────────────────┐
  │  Happy path                          │
  │  Buyer calls complete-transaction()  │
  │  └─ escrow released to seller        │
  │  └─ score +10                        │
  └──────────────────────────────────────┘
  ┌──────────────────────────────────────┐
  │  Dispute path                        │
  │  Buyer calls raise-dispute()         │
  │  └─ score frozen (locked)            │
  │  └─ transaction → STATUS-DISPUTED   │
  │                                      │
  │  Owner resolves or dismisses:        │
  │  ├─ resolve (seller wins)            │
  │  │  └─ escrow → seller, score +10   │
  │  ├─ resolve (buyer wins)             │
  │  │  └─ escrow → buyer, score -25    │
  │  └─ dismiss (frivolous dispute)      │
  │     └─ tx restored to PENDING        │
  │     └─ score unlocked, no change    │
  └──────────────────────────────────────┘
```

---

## Reputation Score Model

Every seller starts with a score of **500**. There is no upper cap — scores grow unboundedly with successful trades — but the floor is **0** (scores cannot go negative).

| Event | Score Change |
|-------|-------------|
| Transaction completed (buyer confirms) | **+10** |
| Dispute resolved in seller's favour | **+10** |
| Dispute resolved in buyer's favour | **−25** |
| Dispute dismissed | No change |

Score changes are not applied while a seller is locked (see [Score Locking](#score-locking)). The lock is released atomically when the last open dispute against the seller is resolved or dismissed.

---

## Escrow Mechanic

When a buyer calls `create-transaction`, the full `amount` in microSTX is transferred from the buyer into the contract and held there until one of the following occurs:

| Event | Funds go to |
|-------|------------|
| `complete-transaction` called by buyer | Seller |
| `resolve-dispute` in favour of seller | Seller |
| `resolve-dispute` in favour of buyer | Buyer (refunded) |

Funds remain locked in the contract for the lifetime of a dispute. A dismissed dispute restores the transaction to `STATUS-PENDING` without moving funds — the buyer can still complete or re-dispute it.

---

## Dispute System

Any buyer may open a dispute on their own pending transaction by calling `raise-dispute` with a short reason string. Only one dispute may be open per transaction at a time.

Disputes are resolved exclusively by the **contract owner**, who acts as arbitrator. The three outcomes are:

**Seller wins** — Escrow is released to the seller. Score is rewarded (+10). The transaction is marked `STATUS-COMPLETED`.

**Buyer wins** — Escrow is refunded to the buyer. Seller's score is penalised (−25). The transaction is marked `STATUS-REFUNDED`.

**Dismissed** — The dispute is closed as frivolous or invalid. The transaction is restored to `STATUS-PENDING` (still completable). The seller's score lock is released with no score change.

---

## Score Locking

A seller's score is **frozen** (the `is-locked` flag is set to `true`) the moment any dispute is opened against them. While locked:

- Score cannot increase from completed transactions.
- Score cannot be penalised by further dispute outcomes.

The lock is released only when the seller's `open-disputes` counter reaches zero — i.e. every open dispute against them has been resolved or dismissed. A seller with multiple concurrent disputes remains locked until all of them are closed.

This prevents a scenario where a seller manipulates their score during arbitration by completing other transactions, and also prevents a malicious arbitrator from penalising a seller multiple times via stacked disputes.

---

## Transaction & Dispute Statuses

### Transaction Statuses

| Status | Constant | Value | Meaning |
|--------|----------|-------|---------|
| Pending | `STATUS-PENDING` | `u1` | Escrow held; awaiting completion or dispute |
| Completed | `STATUS-COMPLETED` | `u2` | Buyer confirmed; funds released to seller |
| Disputed | `STATUS-DISPUTED` | `u3` | Dispute open; funds held pending arbitration |
| Refunded | `STATUS-REFUNDED` | `u4` | Dispute resolved in buyer's favour; funds returned |

### Dispute Statuses

| Status | Constant | Value | Meaning |
|--------|----------|-------|---------|
| Open | `DISPUTE-OPEN` | `u1` | Awaiting arbitration |
| Seller wins | `DISPUTE-SELLER-WINS` | `u2` | Resolved in seller's favour |
| Buyer wins | `DISPUTE-BUYER-WINS` | `u3` | Resolved in buyer's favour |
| Dismissed | `DISPUTE-DISMISSED` | `u4` | Closed as frivolous or invalid |

---

## Public Functions

### Seller Registration

#### `register-seller`
Registers the calling principal as a seller with an initial score of `INITIAL-SCORE` (500) and zeroed counters. Fails if the caller is already registered. Permissionless.

---

### Transaction Lifecycle

#### `create-transaction (seller principal) (amount uint)`
Opens a new escrow transaction with a registered seller. Transfers `amount` microSTX from the buyer into the contract. The caller becomes the buyer. A seller cannot transact with themselves. Returns the assigned `tx-id`.

- `seller` — Must be a registered seller principal.
- `amount` — Must be greater than zero (in microSTX).

#### `complete-transaction (tx-id uint)`
Confirms receipt and releases escrowed funds to the seller. Only the buyer of that transaction may call this. Transaction must be `STATUS-PENDING`. Increases the seller's score by `SCORE-COMPLETE-REWARD` (+10).

---

### Dispute Lifecycle

#### `raise-dispute (tx-id uint) (reason string-ascii-256)`
Opens a dispute on a pending transaction. Only the buyer may call this. Only one dispute may be open per transaction at a time. Freezes the seller's score and increments their `open-disputes` counter. Returns the assigned `dispute-id`.

#### `resolve-dispute (dispute-id uint) (in-favor-of-seller bool)` *(owner only)*
Resolves an open dispute. Passing `true` releases escrow to the seller and rewards their score (+10). Passing `false` refunds escrow to the buyer and penalises the seller (−25). Releases the score lock if no further disputes remain open.

#### `dismiss-dispute (dispute-id uint)` *(owner only)*
Dismisses a frivolous or invalid dispute. Restores the transaction to `STATUS-PENDING` with no fund movement and no score change. Releases the score lock if no further disputes remain open.

---

## Read-Only Functions

| Function | Returns | Description |
|----------|---------|-------------|
| `get-seller-profile (seller principal)` | `(optional profile)` | Full seller record including score, all counters, lock status, and registration block |
| `get-seller-score (seller principal)` | `(response uint err)` | Just the numeric reputation score |
| `is-seller-locked (seller principal)` | `(response bool err)` | Whether the seller's score is currently frozen |
| `get-transaction (tx-id uint)` | `(optional transaction)` | Full transaction record including parties, amount, status, and timestamps |
| `get-dispute (dispute-id uint)` | `(optional dispute)` | Full dispute record including reason, outcome, and timestamps |
| `get-next-tx-id` | `(response uint err)` | Next transaction ID to be assigned (useful for enumeration) |
| `get-next-dispute-id` | `(response uint err)` | Next dispute ID to be assigned |
| `get-contract-owner` | `(response principal err)` | The arbitrator / contract owner address |

---

## Error Codes

| Code | Constant | When it's thrown |
|------|----------|-----------------|
| `u100` | `ERR-NOT-AUTHORIZED` | Caller is not the contract owner |
| `u101` | `ERR-SELLER-NOT-FOUND` | Referenced seller has not been registered |
| `u102` | `ERR-SELLER-ALREADY-EXISTS` | Caller is already a registered seller |
| `u103` | `ERR-TRANSACTION-NOT-FOUND` | Transaction ID does not exist |
| `u104` | `ERR-DISPUTE-NOT-FOUND` | Dispute ID does not exist |
| `u105` | `ERR-INVALID-STATUS` | Transaction or dispute is not in the expected status for the operation |
| `u106` | `ERR-SELLER-LOCKED` | Reserved for future use (lock currently enforced implicitly) |
| `u107` | `ERR-NOT-BUYER` | Caller is not the buyer of this transaction |
| `u108` | `ERR-ZERO-AMOUNT` | Transaction amount is zero |
| `u109` | `ERR-DISPUTE-ALREADY-OPEN` | A dispute is already open for this transaction |
| `u110` | `ERR-SELF-TRANSACTION` | Buyer and seller cannot be the same principal |

---

## Constants Reference

```clarity
;; Reputation Parameters
INITIAL-SCORE          u500   ;; Starting score for new sellers
SCORE-COMPLETE-REWARD  u10    ;; Score gained on completed transaction or won dispute
SCORE-DISPUTE-LOSS     u25    ;; Score lost when dispute is resolved against seller
SCORE-FLOOR            u0     ;; Score cannot go below this value

;; Transaction Status Codes
STATUS-PENDING    u1
STATUS-COMPLETED  u2
STATUS-DISPUTED   u3
STATUS-REFUNDED   u4

;; Dispute Outcome Codes
DISPUTE-OPEN          u1
DISPUTE-SELLER-WINS   u2
DISPUTE-BUYER-WINS    u3
DISPUTE-DISMISSED     u4
```