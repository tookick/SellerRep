;; title: SellerRep
;; version: 1.0.0
;; summary: Marketplace seller reputation contract
;; description: Tracks seller reputation via transaction history, supports
;;              dispute resolution, and uses escrow-based score locking so a
;;              seller's score is frozen while a dispute is in progress.

;; ========== CONSTANTS ==========

(define-constant CONTRACT-OWNER tx-sender)

;; --- Error codes ---
(define-constant ERR-NOT-AUTHORIZED          (err u100))
(define-constant ERR-SELLER-NOT-FOUND        (err u101))
(define-constant ERR-SELLER-ALREADY-EXISTS   (err u102))
(define-constant ERR-TRANSACTION-NOT-FOUND   (err u103))
(define-constant ERR-DISPUTE-NOT-FOUND       (err u104))
(define-constant ERR-INVALID-STATUS          (err u105))
(define-constant ERR-SELLER-LOCKED           (err u106))
(define-constant ERR-NOT-BUYER               (err u107))
(define-constant ERR-ZERO-AMOUNT             (err u108))
(define-constant ERR-DISPUTE-ALREADY-OPEN    (err u109))
(define-constant ERR-SELF-TRANSACTION        (err u110))

;; --- Transaction status codes ---
(define-constant STATUS-PENDING   u1)
(define-constant STATUS-COMPLETED u2)
(define-constant STATUS-DISPUTED  u3)
(define-constant STATUS-REFUNDED  u4)

;; --- Dispute outcome codes ---
(define-constant DISPUTE-OPEN            u1)
(define-constant DISPUTE-SELLER-WINS     u2)
(define-constant DISPUTE-BUYER-WINS      u3)
(define-constant DISPUTE-DISMISSED       u4)

;; --- Reputation parameters ---
(define-constant INITIAL-SCORE           u500)
(define-constant SCORE-COMPLETE-REWARD   u10)
(define-constant SCORE-DISPUTE-LOSS      u25)
(define-constant SCORE-FLOOR            u0)

;; ========== DATA VARIABLES ==========

(define-data-var next-tx-id      uint u1)
(define-data-var next-dispute-id uint u1)

;; ========== DATA MAPS ==========

;; Seller profile and reputation
(define-map sellers principal
  {
    score:                uint,   ;; current reputation score
    total-transactions:   uint,   ;; number of transactions ever created
    completed-count:      uint,   ;; successfully completed transactions
    disputed-count:       uint,   ;; transactions that became disputed
    is-locked:            bool,   ;; true while >= 1 dispute is open (score frozen)
    open-disputes:        uint,   ;; count of currently open disputes
    registered-at:        uint    ;; stacks block height at registration
  }
)

;; Escrow-backed transaction record
(define-map transactions uint
  {
    seller:     principal,
    buyer:      principal,
    amount:     uint,    ;; microSTX held in escrow
    status:     uint,    ;; STATUS-* constant
    dispute-id: uint,    ;; 0 when no active dispute
    created-at: uint,
    closed-at:  uint     ;; 0 while still open
  }
)

;; Dispute record
(define-map disputes uint
  {
    tx-id:       uint,
    buyer:       principal,
    seller:      principal,
    status:      uint,           ;; DISPUTE-* constant
    reason:      (string-ascii 256),
    created-at:  uint,
    resolved-at: uint            ;; 0 while still open
  }
)

;; ========== PRIVATE HELPERS ==========

;; Increase a seller's score by `delta`, returning true on success.
(define-private (add-to-score (seller principal) (delta uint))
  (match (map-get? sellers seller)
    data
    (begin
      (map-set sellers seller
        (merge data { score: (+ (get score data) delta) }))
      true)
    false)
)

;; Decrease a seller's score by `delta`, flooring at SCORE-FLOOR.
(define-private (subtract-from-score (seller principal) (delta uint))
  (match (map-get? sellers seller)
    data
    (let ((current (get score data))
          (new-score (if (> current delta)
                       (- current delta)
                       SCORE-FLOOR)))
      (map-set sellers seller (merge data { score: new-score }))
      true)
    false)
)

;; Decrement open-disputes counter and unlock score when it reaches zero.
(define-private (release-dispute-lock (seller principal))
  (match (map-get? sellers seller)
    data
    (let ((remaining (get open-disputes data)))
      (if (<= remaining u1)
        (map-set sellers seller
          (merge data { is-locked: false, open-disputes: u0 }))
        (map-set sellers seller
          (merge data { open-disputes: (- remaining u1) })))
      true)
    false)
)

;; ========== PUBLIC FUNCTIONS ==========

;; Register the caller as a seller with an initial reputation score.
(define-public (register-seller)
  (begin
    (asserts! (is-none (map-get? sellers tx-sender)) ERR-SELLER-ALREADY-EXISTS)
    (map-set sellers tx-sender
      {
        score:               INITIAL-SCORE,
        total-transactions:  u0,
        completed-count:     u0,
        disputed-count:      u0,
        is-locked:           false,
        open-disputes:       u0,
        registered-at:       stacks-block-height
      })
    (ok true))
)

;; Create a transaction with `seller`.  The caller (buyer) deposits `amount`
;; microSTX into the contract as escrow.  Returns the new transaction ID.
(define-public (create-transaction (seller principal) (amount uint))
  (let ((tx-id    (var-get next-tx-id))
        (seller-data (unwrap! (map-get? sellers seller) ERR-SELLER-NOT-FOUND)))
    (asserts! (> amount u0)                      ERR-ZERO-AMOUNT)
    (asserts! (not (is-eq tx-sender seller))     ERR-SELF-TRANSACTION)
    ;; Lock buyer's STX into escrow (held by this contract)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    ;; Record the transaction
    (map-set transactions tx-id
      {
        seller:     seller,
        buyer:      tx-sender,
        amount:     amount,
        status:     STATUS-PENDING,
        dispute-id: u0,
        created-at: stacks-block-height,
        closed-at:  u0
      })
    ;; Increment seller's total transaction counter
    (map-set sellers seller
      (merge seller-data
        { total-transactions: (+ (get total-transactions seller-data) u1) }))
    (var-set next-tx-id (+ tx-id u1))
    (ok tx-id))
)

;; Buyer confirms receipt and releases escrowed STX to the seller.
;; Seller's reputation score is incremented.
(define-public (complete-transaction (tx-id uint))
  (let ((tx   (unwrap! (map-get? transactions tx-id) ERR-TRANSACTION-NOT-FOUND))
        (seller (get seller tx)))
    (asserts! (is-eq tx-sender (get buyer tx)) ERR-NOT-BUYER)
    (asserts! (is-eq (get status tx) STATUS-PENDING) ERR-INVALID-STATUS)
    ;; Release escrow to seller
    (try! (as-contract (stx-transfer? (get amount tx) tx-sender seller)))
    ;; Update transaction record
    (map-set transactions tx-id
      (merge tx { status: STATUS-COMPLETED, closed-at: stacks-block-height }))
    ;; Reward seller score and update counter
    (add-to-score seller SCORE-COMPLETE-REWARD)
    (match (map-get? sellers seller)
      data
      (map-set sellers seller
        (merge data { completed-count: (+ (get completed-count data) u1) }))
      false)
    (ok true))
)

;; Buyer opens a dispute against a pending transaction.
;; The seller's reputation score is frozen (locked) until the dispute is resolved.
;; Returns the new dispute ID.
(define-public (raise-dispute (tx-id uint) (reason (string-ascii 256)))
  (let ((tx         (unwrap! (map-get? transactions tx-id) ERR-TRANSACTION-NOT-FOUND))
        (dispute-id (var-get next-dispute-id))
        (seller     (get seller tx)))
    (asserts! (is-eq tx-sender (get buyer tx))    ERR-NOT-BUYER)
    (asserts! (is-eq (get status tx) STATUS-PENDING) ERR-INVALID-STATUS)
    (asserts! (is-eq (get dispute-id tx) u0)     ERR-DISPUTE-ALREADY-OPEN)
    ;; Create the dispute
    (map-set disputes dispute-id
      {
        tx-id:       tx-id,
        buyer:       tx-sender,
        seller:      seller,
        status:      DISPUTE-OPEN,
        reason:      reason,
        created-at:  stacks-block-height,
        resolved-at: u0
      })
    ;; Update transaction to disputed state
    (map-set transactions tx-id
      (merge tx { status: STATUS-DISPUTED, dispute-id: dispute-id }))
    ;; Lock seller's score and track the new open dispute
    (match (map-get? sellers seller)
      data
      (map-set sellers seller
        (merge data
          {
            is-locked:     true,
            open-disputes: (+ (get open-disputes data) u1),
            disputed-count:(+ (get disputed-count data) u1)
          }))
      false)
    (var-set next-dispute-id (+ dispute-id u1))
    (ok dispute-id))
)

;; Arbitrator (contract owner) resolves an open dispute.
;; Pass `in-favor-of-seller true`  -> seller wins: funds released to seller, score rewarded.
;; Pass `in-favor-of-seller false` -> buyer wins:  funds refunded to buyer,  score penalised.
(define-public (resolve-dispute (dispute-id uint) (in-favor-of-seller bool))
  (let ((dispute (unwrap! (map-get? disputes dispute-id) ERR-DISPUTE-NOT-FOUND))
        (tx-id   (get tx-id dispute))
        (tx      (unwrap! (map-get? transactions tx-id) ERR-TRANSACTION-NOT-FOUND))
        (seller  (get seller dispute))
        (buyer   (get buyer dispute))
        (amount  (get amount tx)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status dispute) DISPUTE-OPEN) ERR-INVALID-STATUS)
    (if in-favor-of-seller
      ;; --- Seller wins ---
      (begin
        (try! (as-contract (stx-transfer? amount tx-sender seller)))
        (map-set transactions tx-id
          (merge tx { status: STATUS-COMPLETED, closed-at: stacks-block-height }))
        (map-set disputes dispute-id
          (merge dispute { status: DISPUTE-SELLER-WINS, resolved-at: stacks-block-height }))
        ;; Reward score and update completed counter
        (add-to-score seller SCORE-COMPLETE-REWARD)
        (match (map-get? sellers seller)
          data
          (map-set sellers seller
            (merge data { completed-count: (+ (get completed-count data) u1) }))
          false)
        (release-dispute-lock seller)
        (ok true))
      ;; --- Buyer wins ---
      (begin
        (try! (as-contract (stx-transfer? amount tx-sender buyer)))
        (map-set transactions tx-id
          (merge tx { status: STATUS-REFUNDED, closed-at: stacks-block-height }))
        (map-set disputes dispute-id
          (merge dispute { status: DISPUTE-BUYER-WINS, resolved-at: stacks-block-height }))
        ;; Penalise score
        (subtract-from-score seller SCORE-DISPUTE-LOSS)
        (release-dispute-lock seller)
        (ok true))))
)

;; Arbitrator (contract owner) dismisses a frivolous or invalid dispute.
;; The transaction is restored to PENDING so it can still be completed.
;; The seller's score lock is released.
(define-public (dismiss-dispute (dispute-id uint))
  (let ((dispute (unwrap! (map-get? disputes dispute-id) ERR-DISPUTE-NOT-FOUND))
        (tx-id   (get tx-id dispute))
        (tx      (unwrap! (map-get? transactions tx-id) ERR-TRANSACTION-NOT-FOUND)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status dispute) DISPUTE-OPEN) ERR-INVALID-STATUS)
    ;; Close dispute and restore transaction to pending
    (map-set disputes dispute-id
      (merge dispute { status: DISPUTE-DISMISSED, resolved-at: stacks-block-height }))
    (map-set transactions tx-id
      (merge tx { status: STATUS-PENDING, dispute-id: u0 }))
    (release-dispute-lock (get seller dispute))
    (ok true))
)

;; ========== READ-ONLY FUNCTIONS ==========

;; Full seller profile including score, counters, and lock status.
(define-read-only (get-seller-profile (seller principal))
  (map-get? sellers seller)
)

;; Current reputation score for a registered seller.
(define-read-only (get-seller-score (seller principal))
  (match (map-get? sellers seller)
    data (ok (get score data))
    ERR-SELLER-NOT-FOUND)
)

;; Whether a seller's score is currently frozen due to open disputes.
(define-read-only (is-seller-locked (seller principal))
  (match (map-get? sellers seller)
    data (ok (get is-locked data))
    ERR-SELLER-NOT-FOUND)
)

;; Full transaction record by ID.
(define-read-only (get-transaction (tx-id uint))
  (map-get? transactions tx-id)
)

;; Full dispute record by ID.
(define-read-only (get-dispute (dispute-id uint))
  (map-get? disputes dispute-id)
)

;; Next transaction ID that will be assigned (useful for enumeration).
(define-read-only (get-next-tx-id)
  (ok (var-get next-tx-id))
)

;; Next dispute ID that will be assigned.
(define-read-only (get-next-dispute-id)
  (ok (var-get next-dispute-id))
)

;; Address of the contract owner / arbitrator.
(define-read-only (get-contract-owner)
  (ok CONTRACT-OWNER)
)
