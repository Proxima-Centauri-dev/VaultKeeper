;; VaultKeeper
;; Scores escrow-agent trustworthiness by analyzing release punctuality,
;; dispute handling, and counterparty satisfaction.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED          (err u100))
(define-constant ERR-ESCROW-NOT-FOUND        (err u101))
(define-constant ERR-AGENT-NOT-FOUND         (err u102))
(define-constant ERR-ESCROW-ALREADY-EXISTS   (err u103))
(define-constant ERR-INVALID-STATE           (err u104))
(define-constant ERR-INVALID-AMOUNT          (err u105))
(define-constant ERR-INVALID-RATING          (err u106))
(define-constant ERR-DEADLINE-NOT-REACHED    (err u107))
(define-constant ERR-ALREADY-REVIEWED        (err u108))
(define-constant ERR-SELF-REVIEW             (err u109))
(define-constant ERR-NOT-PARTICIPANT         (err u110))
(define-constant ERR-DEADLINE-PASSED         (err u111))

;; Escrow states
(define-constant STATE-OPEN       u1)
(define-constant STATE-RELEASED   u2)
(define-constant STATE-DISPUTED   u3)
(define-constant STATE-RESOLVED   u4)
(define-constant STATE-CANCELLED  u5)

;; Scoring weights -- final score is 0-1000
;; punctuality  : up to 400 points (40%)
;; dispute      : up to 350 points (35%)
;; satisfaction : up to 250 points (25%)

;; Late-release threshold tiers (in Stacks blocks)
(define-constant LATE-TIER-1-BLOCKS  u144)   ;; ~1 day  at 10 min/block
(define-constant LATE-TIER-2-BLOCKS  u1008)  ;; ~1 week
(define-constant LATE-TIER-3-BLOCKS  u4320)  ;; ~1 month

;; Maximum composite trust score
(define-constant MAX-SCORE u1000)

;; Minimum escrows before a trust score is deemed reliable
(define-constant MIN-ESCROWS-FOR-SCORE u3)

;; ---------------------------------------------------------------------------
;; Data vars
;; ---------------------------------------------------------------------------

(define-data-var next-escrow-id uint u1)

;; ---------------------------------------------------------------------------
;; Data maps
;; ---------------------------------------------------------------------------

;; Core escrow record
(define-map escrows
  { escrow-id: uint }
  {
    agent:            principal,
    depositor:        principal,
    beneficiary:      principal,
    amount:           uint,
    release-deadline: uint,   ;; stacks-block-height by which agent should release
    created-at:       uint,
    released-at:      uint,   ;; 0 if not yet released
    state:            uint,
    dispute-resolved-for-agent: bool
  }
)

;; Per-agent aggregated stats and trust score
(define-map agent-stats
  { agent: principal }
  {
    total-escrows:      uint,
    completed-escrows:  uint,
    on-time-releases:   uint,
    late-releases:      uint,
    cancelled-escrows:  uint,
    disputes-total:     uint,
    disputes-won:       uint,
    disputes-lost:      uint,
    total-satisfaction: uint,  ;; sum of all satisfaction ratings (each 1-5)
    satisfaction-count: uint,
    trust-score:        uint,  ;; 0-1000, recomputed on every relevant update
    registered-at:      uint
  }
)

;; Satisfaction reviews -- one per (escrow-id, reviewer)
(define-map reviews
  { escrow-id: uint, reviewer: principal }
  {
    rating:       uint,        ;; 1-5
    comment-hash: (buff 32),   ;; sha256 of the off-chain comment text
    submitted-at: uint
  }
)

;; Index: agent -> escrow IDs (by sequential position)
(define-map agent-escrow-index
  { agent: principal, index: uint }
  { escrow-id: uint }
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

(define-private (agent-exists (agent principal))
  (is-some (map-get? agent-stats { agent: agent }))
)

(define-private (get-stats-or-default (agent principal))
  (default-to
    {
      total-escrows:      u0,
      completed-escrows:  u0,
      on-time-releases:   u0,
      late-releases:      u0,
      cancelled-escrows:  u0,
      disputes-total:     u0,
      disputes-won:       u0,
      disputes-lost:      u0,
      total-satisfaction: u0,
      satisfaction-count: u0,
      trust-score:        u0,
      registered-at:      stacks-block-height
    }
    (map-get? agent-stats { agent: agent })
  )
)

;; Punctuality component: 0-400 points.
;; Full 400 when all releases are on time; 0 when all are late.
;; No data => neutral 400.
(define-private (compute-punctuality-score (on-time uint) (late uint))
  (let ((total (+ on-time late)))
    (if (is-eq total u0)
      u400
      (/ (* on-time u400) total)
    )
  )
)

;; Dispute component: 0-350 points.
;; Each dispute won by agent = good; lost = bad.
;; No disputes => neutral 350.
(define-private (compute-dispute-score (total-d uint) (won uint))
  (if (is-eq total-d u0)
    u350
    (/ (* won u350) total-d)
  )
)

;; Satisfaction component: 0-250 points.
;; Average rating (1-5) mapped linearly onto 0-250.
;; No reviews => neutral 250.
(define-private (compute-satisfaction-score (total-sat uint) (count uint))
  (if (is-eq count u0)
    u250
    (let (
      ;; Multiply by 10 to retain one decimal place of precision.
      ;; avg-x10 is in range 10-50 (representing 1.0-5.0).
      (avg-x10 (/ (* total-sat u10) count))
    )
      (if (<= avg-x10 u10)
        u0
        ;; Map [10,50] -> [0,250]:  (avg-x10 - 10) * 250 / 40
        (/ (* (- avg-x10 u10) u250) u40)
      )
    )
  )
)

;; Recompute the composite trust score and persist it.
(define-private (recompute-trust-score (agent principal))
  (let (
    (s         (get-stats-or-default agent))
    (p-score   (compute-punctuality-score
                 (get on-time-releases s)
                 (get late-releases s)))
    (d-score   (compute-dispute-score
                 (get disputes-total s)
                 (get disputes-won s)))
    (sat-score (compute-satisfaction-score
                 (get total-satisfaction s)
                 (get satisfaction-count s)))
    (raw       (+ p-score (+ d-score sat-score)))
  )
    (map-set agent-stats { agent: agent }
      (merge s { trust-score: raw })
    )
    raw
  )
)

;; Returns true when a release occurred on or before the deadline.
(define-private (release-is-on-time (released-at uint) (deadline uint))
  (<= released-at deadline)
)

;; ---------------------------------------------------------------------------
;; Public: Agent registration
;; ---------------------------------------------------------------------------

;; Any principal may self-register as an escrow agent.
(define-public (register-agent)
  (begin
    (asserts! (not (agent-exists tx-sender)) ERR-ESCROW-ALREADY-EXISTS)
    (map-set agent-stats { agent: tx-sender }
      {
        total-escrows:      u0,
        completed-escrows:  u0,
        on-time-releases:   u0,
        late-releases:      u0,
        cancelled-escrows:  u0,
        disputes-total:     u0,
        disputes-won:       u0,
        disputes-lost:      u0,
        total-satisfaction: u0,
        satisfaction-count: u0,
        trust-score:        u500,  ;; neutral midpoint for new agents
        registered-at:      stacks-block-height
      }
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Public: Escrow lifecycle
;; ---------------------------------------------------------------------------

;; Create a new escrow and lock STX in the contract.
;; Caller is the depositor; they nominate an agent and a beneficiary.
(define-public (deposit-escrow
    (agent            principal)
    (beneficiary      principal)
    (release-deadline uint)
    (amount           uint))
  (let (
    (escrow-id (var-get next-escrow-id))
  )
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (agent-exists agent) ERR-AGENT-NOT-FOUND)
    ;; Prevent degenerate role overlaps
    (asserts! (not (is-eq tx-sender agent))        ERR-NOT-AUTHORIZED)
    (asserts! (not (is-eq tx-sender beneficiary))  ERR-NOT-AUTHORIZED)
    (asserts! (not (is-eq agent beneficiary))      ERR-NOT-AUTHORIZED)
    (asserts! (> release-deadline stacks-block-height) ERR-DEADLINE-NOT-REACHED)
    ;; Lock STX inside the contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    ;; Persist the escrow record
    (map-set escrows { escrow-id: escrow-id }
      {
        agent:            agent,
        depositor:        tx-sender,
        beneficiary:      beneficiary,
        amount:           amount,
        release-deadline: release-deadline,
        created-at:       stacks-block-height,
        released-at:      u0,
        state:            STATE-OPEN,
        dispute-resolved-for-agent: false
      }
    )
    ;; Register the escrow in the agent index and bump their total
    (let (
      (s   (get-stats-or-default agent))
      (idx (get total-escrows s))
    )
      (map-set agent-escrow-index { agent: agent, index: idx }
        { escrow-id: escrow-id }
      )
      (map-set agent-stats { agent: agent }
        (merge s { total-escrows: (+ idx u1) })
      )
    )
    ;; Advance global escrow counter
    (var-set next-escrow-id (+ escrow-id u1))
    (ok escrow-id)
  )
)

;; Agent releases funds to the beneficiary.
;; Records punctuality and updates the trust score.
(define-public (release-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id })
                     ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get agent escrow)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state escrow) STATE-OPEN) ERR-INVALID-STATE)
    ;; Send locked STX to the beneficiary
    (try! (as-contract
      (stx-transfer? (get amount escrow) tx-sender (get beneficiary escrow))
    ))
    ;; Update escrow state
    (map-set escrows { escrow-id: escrow-id }
      (merge escrow {
        released-at: stacks-block-height,
        state:       STATE-RELEASED
      })
    )
    ;; Update agent punctuality counters
    (let (
      (on-time (release-is-on-time stacks-block-height (get release-deadline escrow)))
      (agent   (get agent escrow))
      (s       (get-stats-or-default agent))
    )
      (if on-time
        (map-set agent-stats { agent: agent }
          (merge s {
            completed-escrows: (+ (get completed-escrows s) u1),
            on-time-releases:  (+ (get on-time-releases s) u1)
          })
        )
        (map-set agent-stats { agent: agent }
          (merge s {
            completed-escrows: (+ (get completed-escrows s) u1),
            late-releases:     (+ (get late-releases s) u1)
          })
        )
      )
      (recompute-trust-score agent)
    )
    (ok true)
  )
)

;; Depositor cancels an open escrow and reclaims their STX.
;; Increments the agent's cancellation counter.
(define-public (cancel-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id })
                     ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get depositor escrow)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state escrow) STATE-OPEN) ERR-INVALID-STATE)
    ;; Refund depositor
    (try! (as-contract
      (stx-transfer? (get amount escrow) tx-sender (get depositor escrow))
    ))
    (let (
      (agent (get agent escrow))
      (s     (get-stats-or-default agent))
    )
      (map-set escrows { escrow-id: escrow-id }
        (merge escrow { state: STATE-CANCELLED })
      )
      (map-set agent-stats { agent: agent }
        (merge s { cancelled-escrows: (+ (get cancelled-escrows s) u1) })
      )
      (recompute-trust-score agent)
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Public: Disputes
;; ---------------------------------------------------------------------------

;; Either the depositor or the beneficiary may raise a dispute on an open escrow.
(define-public (raise-dispute (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id })
                     ERR-ESCROW-NOT-FOUND))
  )
    (asserts!
      (or (is-eq tx-sender (get depositor escrow))
          (is-eq tx-sender (get beneficiary escrow)))
      ERR-NOT-PARTICIPANT)
    (asserts! (is-eq (get state escrow) STATE-OPEN) ERR-INVALID-STATE)
    (map-set escrows { escrow-id: escrow-id }
      (merge escrow { state: STATE-DISPUTED })
    )
    (ok true)
  )
)

;; Contract owner arbitrates a disputed escrow.
;;   winner-is-beneficiary = true  -> agent performed correctly; funds go to beneficiary
;;   winner-is-beneficiary = false -> agent at fault; funds returned to depositor
(define-public (resolve-dispute
    (escrow-id              uint)
    (winner-is-beneficiary  bool))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id })
                     ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state escrow) STATE-DISPUTED) ERR-INVALID-STATE)
    ;; Distribute funds to the winning party
    (if winner-is-beneficiary
      (try! (as-contract
        (stx-transfer? (get amount escrow) tx-sender (get beneficiary escrow))
      ))
      (try! (as-contract
        (stx-transfer? (get amount escrow) tx-sender (get depositor escrow))
      ))
    )
    ;; agent-won: if beneficiary won the dispute the agent did their job correctly
    (let (
      (agent     (get agent escrow))
      (agent-won winner-is-beneficiary)
      (s         (get-stats-or-default agent))
    )
      (map-set escrows { escrow-id: escrow-id }
        (merge escrow {
          state:                      STATE-RESOLVED,
          dispute-resolved-for-agent: agent-won
        })
      )
      (if agent-won
        (map-set agent-stats { agent: agent }
          (merge s {
            completed-escrows: (+ (get completed-escrows s) u1),
            disputes-total:    (+ (get disputes-total s) u1),
            disputes-won:      (+ (get disputes-won s) u1)
          })
        )
        (map-set agent-stats { agent: agent }
          (merge s {
            disputes-total: (+ (get disputes-total s) u1),
            disputes-lost:  (+ (get disputes-lost s) u1)
          })
        )
      )
      (recompute-trust-score agent)
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Public: Satisfaction reviews
;; ---------------------------------------------------------------------------

;; Submit a 1-5 satisfaction rating for a completed or resolved escrow.
;; Only the depositor or beneficiary may review, and only once each.
(define-public (submit-review
    (escrow-id    uint)
    (rating       uint)
    (comment-hash (buff 32)))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id })
                     ERR-ESCROW-NOT-FOUND))
  )
    (asserts!
      (or (is-eq tx-sender (get depositor escrow))
          (is-eq tx-sender (get beneficiary escrow)))
      ERR-NOT-PARTICIPANT)
    (asserts!
      (or (is-eq (get state escrow) STATE-RELEASED)
          (is-eq (get state escrow) STATE-RESOLVED))
      ERR-INVALID-STATE)
    (asserts! (and (>= rating u1) (<= rating u5)) ERR-INVALID-RATING)
    (asserts!
      (is-none (map-get? reviews { escrow-id: escrow-id, reviewer: tx-sender }))
      ERR-ALREADY-REVIEWED)
    (asserts! (not (is-eq tx-sender (get agent escrow))) ERR-SELF-REVIEW)
    ;; Persist the review
    (map-set reviews
      { escrow-id: escrow-id, reviewer: tx-sender }
      {
        rating:       rating,
        comment-hash: comment-hash,
        submitted-at: stacks-block-height
      }
    )
    ;; Update agent satisfaction stats and recompute trust score
    (let (
      (agent (get agent escrow))
      (s     (get-stats-or-default agent))
    )
      (map-set agent-stats { agent: agent }
        (merge s {
          total-satisfaction: (+ (get total-satisfaction s) rating),
          satisfaction-count: (+ (get satisfaction-count s) u1)
        })
      )
      (recompute-trust-score agent)
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Public: Admin utilities
;; ---------------------------------------------------------------------------

;; Contract owner may manually override a trust score (e.g. after verified
;; off-chain fraud is confirmed). The underlying counters are unchanged;
;; the override is superseded by the next on-chain event for that agent.
(define-public (admin-set-trust-score (agent principal) (score uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (agent-exists agent) ERR-AGENT-NOT-FOUND)
    (asserts! (<= score MAX-SCORE) ERR-INVALID-RATING)
    (let ((s (get-stats-or-default agent)))
      (map-set agent-stats { agent: agent }
        (merge s { trust-score: score })
      )
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Read-only: Queries
;; ---------------------------------------------------------------------------

;; Full escrow record.
(define-read-only (get-escrow (escrow-id uint))
  (map-get? escrows { escrow-id: escrow-id })
)

;; Full agent statistics including the cached trust score.
(define-read-only (get-agent-stats (agent principal))
  (map-get? agent-stats { agent: agent })
)

;; Cached trust score for an agent (0-1000).
(define-read-only (get-trust-score (agent principal))
  (match (map-get? agent-stats { agent: agent })
    stats (ok (get trust-score stats))
    ERR-AGENT-NOT-FOUND
  )
)

;; Whether an agent has enough escrow history for the score to be meaningful.
(define-read-only (is-score-reliable (agent principal))
  (match (map-get? agent-stats { agent: agent })
    stats (ok (>= (get total-escrows stats) MIN-ESCROWS-FOR-SCORE))
    ERR-AGENT-NOT-FOUND
  )
)

;; Retrieve a specific review.
(define-read-only (get-review (escrow-id uint) (reviewer principal))
  (map-get? reviews { escrow-id: escrow-id, reviewer: reviewer })
)

;; Look up one of an agent's escrows by its sequential index.
(define-read-only (get-agent-escrow-by-index (agent principal) (index uint))
  (map-get? agent-escrow-index { agent: agent, index: index })
)

;; Compute a fresh trust score directly from stored counters (not from cache).
(define-read-only (compute-live-trust-score (agent principal))
  (match (map-get? agent-stats { agent: agent })
    s
    (let (
      (p-score   (compute-punctuality-score
                   (get on-time-releases s) (get late-releases s)))
      (d-score   (compute-dispute-score
                   (get disputes-total s) (get disputes-won s)))
      (sat-score (compute-satisfaction-score
                   (get total-satisfaction s) (get satisfaction-count s)))
    )
      (ok (+ p-score (+ d-score sat-score)))
    )
    ERR-AGENT-NOT-FOUND
  )
)

;; Detailed score breakdown showing each component's contribution.
(define-read-only (get-score-breakdown (agent principal))
  (match (map-get? agent-stats { agent: agent })
    s
    (let (
      (p-score   (compute-punctuality-score
                   (get on-time-releases s) (get late-releases s)))
      (d-score   (compute-dispute-score
                   (get disputes-total s) (get disputes-won s)))
      (sat-score (compute-satisfaction-score
                   (get total-satisfaction s) (get satisfaction-count s)))
    )
      (ok {
        punctuality-score:   p-score,
        dispute-score:       d-score,
        satisfaction-score:  sat-score,
        total-score:         (+ p-score (+ d-score sat-score)),
        stored-trust-score:  (get trust-score s),
        total-escrows:       (get total-escrows s),
        completed-escrows:   (get completed-escrows s),
        on-time-releases:    (get on-time-releases s),
        late-releases:       (get late-releases s),
        disputes-total:      (get disputes-total s),
        disputes-won:        (get disputes-won s),
        satisfaction-count:  (get satisfaction-count s),
        is-reliable:         (>= (get total-escrows s) MIN-ESCROWS-FOR-SCORE)
      })
    )
    ERR-AGENT-NOT-FOUND
  )
)

;; The next escrow ID that will be assigned on the next deposit.
(define-read-only (get-next-escrow-id)
  (var-get next-escrow-id)
)
