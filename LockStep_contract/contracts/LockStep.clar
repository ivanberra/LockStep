;; LockStep
;; Measures staking commitment patterns: lock duration, re-stake frequency,
;; and withdrawal discipline. A higher commitment score reflects consistent,
;; long-term staking behaviour with minimal early withdrawals.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER          (err u100))
(define-constant ERR-ALREADY-STAKED     (err u101))
(define-constant ERR-NO-STAKE           (err u102))
(define-constant ERR-STILL-LOCKED       (err u103))
(define-constant ERR-ZERO-AMOUNT        (err u104))
(define-constant ERR-INVALID-DURATION   (err u105))
(define-constant ERR-INSUFFICIENT-FUNDS (err u106))
(define-constant ERR-NOT-AUTHORIZED     (err u107))
(define-constant ERR-ALREADY-PAUSED     (err u108))
(define-constant ERR-NOT-PAUSED         (err u109))
(define-constant ERR-CONTRACT-PAUSED    (err u110))
(define-constant ERR-INVALID-PENALTY    (err u111))

;; Lock duration bounds (in blocks).
;; ~1 day  at ~10 min/block = 144 blocks
;; ~5 years at ~10 min/block = 262800 blocks
(define-constant MIN-LOCK-DURATION  u144)
(define-constant MAX-LOCK-DURATION  u262800)

;; Scoring weights (points, must sum to 100)
(define-constant SCORE-WEIGHT-DURATION   u40)
(define-constant SCORE-WEIGHT-RESTAKE    u35)
(define-constant SCORE-WEIGHT-DISCIPLINE u25)

;; Early-withdrawal penalty rate in basis points (500 = 5%)
(define-constant DEFAULT-PENALTY-BPS u500)
(define-constant MAX-PENALTY-BPS     u3000)   ;; 30% cap

;; Basis-point divisor
(define-constant BPS u10000)

;; ---------------------------------------------------------------------------
;; Data vars
;; ---------------------------------------------------------------------------

(define-data-var contract-paused    uint u0)  ;; 0 = active, 1 = paused
(define-data-var penalty-bps        uint DEFAULT-PENALTY-BPS)
(define-data-var total-staked       uint u0)
(define-data-var total-penalty-pool uint u0)

;; ---------------------------------------------------------------------------
;; Data maps
;; ---------------------------------------------------------------------------

;; Active stake record for each principal
(define-map stakes
  principal
  {
    amount:            uint,  ;; uSTX currently locked
    lock-start:        uint,  ;; block at which this stake began
    lock-end:          uint,  ;; block at which this stake unlocks
    lock-duration:     uint,  ;; chosen lock length in blocks
    restake-count:     uint,  ;; consecutive on-time restakes in this session
    early-exits:       uint,  ;; early withdrawals in this session
    total-staked-ever: uint   ;; cumulative uSTX staked across all rounds
  }
)

;; Lifetime commitment stats (persist even after full withdrawal)
(define-map commitment-stats
  principal
  {
    total-rounds:        uint, ;; total stake rounds completed on time
    total-early-exits:   uint, ;; total early withdrawals ever
    total-blocks-locked: uint, ;; sum of lock durations from on-time exits
    best-streak:         uint, ;; longest consecutive on-time completion streak
    current-streak:      uint, ;; current consecutive on-time completion streak
    last-score:          uint  ;; most recently computed commitment score (0-100)
  }
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

;; Compute a commitment score 0-100 for a principal.
;;
;; Component 1 - Duration score (40 pts):
;;   Proportional to lock-duration relative to MAX-LOCK-DURATION.
;;
;; Component 2 - Re-stake score (35 pts):
;;   Based on restake-count / (restake-count + 1) to reward longevity.
;;
;; Component 3 - Discipline score (25 pts):
;;   total-rounds / (total-rounds + total-early-exits)
(define-private (compute-score (staker principal))
  (let (
    (stake-data (map-get? stakes staker))
    (stats      (default-to
                  { total-rounds: u0, total-early-exits: u0,
                    total-blocks-locked: u0, best-streak: u0,
                    current-streak: u0, last-score: u0 }
                  (map-get? commitment-stats staker)))
  )
  (if (is-none stake-data)
    ;; No active stake -- return discipline sub-score from history only
    (let (
      (total-rounds  (get total-rounds stats))
      (total-exits   (get total-early-exits stats))
      (total-attempts (+ total-rounds total-exits))
    )
    (if (is-eq total-attempts u0)
      u0
      (/ (* total-rounds SCORE-WEIGHT-DISCIPLINE) total-attempts)
    ))
    ;; Active stake exists
    (let (
      (sd            (unwrap-panic stake-data))
      (lock-dur      (get lock-duration sd))
      (restake-count (get restake-count sd))
      (total-rounds  (get total-rounds stats))
      (total-exits   (+ (get total-early-exits stats) (get early-exits sd)))
      (total-attempts (+ total-rounds total-exits))

      ;; Duration component: proportion of MAX-LOCK-DURATION
      (dur-capped  (if (> lock-dur MAX-LOCK-DURATION) MAX-LOCK-DURATION lock-dur))
      (dur-score   (/ (* dur-capped SCORE-WEIGHT-DURATION) MAX-LOCK-DURATION))

      ;; Re-stake component: restake-count / (restake-count + 1)
      (restake-score
        (if (is-eq restake-count u0)
          u0
          (/ (* restake-count SCORE-WEIGHT-RESTAKE) (+ restake-count u1))))

      ;; Discipline component: on-time rounds / total attempts
      (discipline-score
        (if (is-eq total-attempts u0)
          SCORE-WEIGHT-DISCIPLINE  ;; no history yet -> full discipline score
          (/ (* total-rounds SCORE-WEIGHT-DISCIPLINE) total-attempts)))
    )
    (+ dur-score (+ restake-score discipline-score))
    )
  ))
)

;; Apply early-withdrawal penalty and return net and penalty amounts
(define-private (apply-penalty (amount uint))
  (let (
    (penalty (/ (* amount (var-get penalty-bps)) BPS))
    (net     (- amount penalty))
  )
  { net: net, penalty: penalty }
  )
)

;; Update commitment stats after a completed (on-time) round
(define-private (record-on-time-completion (staker principal) (lock-duration uint))
  (let (
    (stats (default-to
              { total-rounds: u0, total-early-exits: u0,
                total-blocks-locked: u0, best-streak: u0,
                current-streak: u0, last-score: u0 }
              (map-get? commitment-stats staker)))
    (new-streak  (+ (get current-streak stats) u1))
    (best-streak (if (> new-streak (get best-streak stats))
                    new-streak
                    (get best-streak stats)))
  )
  (map-set commitment-stats staker
    (merge stats {
      total-rounds:        (+ (get total-rounds stats) u1),
      total-blocks-locked: (+ (get total-blocks-locked stats) lock-duration),
      current-streak:      new-streak,
      best-streak:         best-streak
    })
  )
  )
)

;; Update commitment stats after an early exit
(define-private (record-early-exit (staker principal))
  (let (
    (stats (default-to
              { total-rounds: u0, total-early-exits: u0,
                total-blocks-locked: u0, best-streak: u0,
                current-streak: u0, last-score: u0 }
              (map-get? commitment-stats staker)))
  )
  (map-set commitment-stats staker
    (merge stats {
      total-early-exits: (+ (get total-early-exits stats) u1),
      current-streak:    u0
    })
  )
  )
)

;; Persist current score into commitment-stats
(define-private (save-score (staker principal))
  (let (
    (score (compute-score staker))
    (stats (default-to
              { total-rounds: u0, total-early-exits: u0,
                total-blocks-locked: u0, best-streak: u0,
                current-streak: u0, last-score: u0 }
              (map-get? commitment-stats staker)))
  )
  (map-set commitment-stats staker (merge stats { last-score: score }))
  )
)

;; ---------------------------------------------------------------------------
;; Public functions
;; ---------------------------------------------------------------------------

;; stake
;; Lock uSTX for a chosen number of blocks.
;; Callers must not already have an active stake.
(define-public (stake (amount uint) (lock-duration uint))
  (begin
    (asserts! (is-eq (var-get contract-paused) u0) ERR-CONTRACT-PAUSED)
    (asserts! (> amount u0) ERR-ZERO-AMOUNT)
    (asserts! (>= lock-duration MIN-LOCK-DURATION) ERR-INVALID-DURATION)
    (asserts! (<= lock-duration MAX-LOCK-DURATION)  ERR-INVALID-DURATION)
    (asserts! (is-none (map-get? stakes tx-sender)) ERR-ALREADY-STAKED)

    ;; Transfer STX from caller to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))

    (let (
      (start-block stacks-block-height)
      (end-block   (+ stacks-block-height lock-duration))
      (prev-stats  (default-to
                      { total-rounds: u0, total-early-exits: u0,
                        total-blocks-locked: u0, best-streak: u0,
                        current-streak: u0, last-score: u0 }
                      (map-get? commitment-stats tx-sender)))
    )
    (map-set stakes tx-sender {
      amount:            amount,
      lock-start:        start-block,
      lock-end:          end-block,
      lock-duration:     lock-duration,
      restake-count:     (get total-rounds prev-stats),
      early-exits:       u0,
      total-staked-ever: amount
    })
    (var-set total-staked (+ (var-get total-staked) amount))
    (save-score tx-sender)
    (ok true)
    )
  )
)

;; restake
;; Renew a stake immediately after the lock expires.
;; Increments restake-count to boost the commitment score.
;; Optional extra-amount adds more STX to the position.
(define-public (restake (new-lock-duration uint) (extra-amount uint))
  (begin
    (asserts! (is-eq (var-get contract-paused) u0) ERR-CONTRACT-PAUSED)
    (asserts! (>= new-lock-duration MIN-LOCK-DURATION) ERR-INVALID-DURATION)
    (asserts! (<= new-lock-duration MAX-LOCK-DURATION)  ERR-INVALID-DURATION)

    (let (
      (sd (unwrap! (map-get? stakes tx-sender) ERR-NO-STAKE))
    )
    (asserts! (>= stacks-block-height (get lock-end sd)) ERR-STILL-LOCKED)

    ;; If caller is adding more STX, transfer it first
    (if (> extra-amount u0)
      (try! (stx-transfer? extra-amount tx-sender (as-contract tx-sender)))
      true
    )

    ;; Record completion of previous round
    (record-on-time-completion tx-sender (get lock-duration sd))

    (let (
      (new-amount        (+ (get amount sd) extra-amount))
      (new-start         stacks-block-height)
      (new-end           (+ stacks-block-height new-lock-duration))
      (new-restake-count (+ (get restake-count sd) u1))
    )
    (map-set stakes tx-sender {
      amount:            new-amount,
      lock-start:        new-start,
      lock-end:          new-end,
      lock-duration:     new-lock-duration,
      restake-count:     new-restake-count,
      early-exits:       (get early-exits sd),
      total-staked-ever: (+ (get total-staked-ever sd) extra-amount)
    })
    (var-set total-staked (+ (var-get total-staked) extra-amount))
    (save-score tx-sender)
    (ok true)
    )
    )
  )
)

;; withdraw
;; Withdraw after the lock period expires. No penalty applied.
(define-public (withdraw)
  (begin
    (asserts! (is-eq (var-get contract-paused) u0) ERR-CONTRACT-PAUSED)

    (let (
      (sd (unwrap! (map-get? stakes tx-sender) ERR-NO-STAKE))
    )
    (asserts! (>= stacks-block-height (get lock-end sd)) ERR-STILL-LOCKED)

    (let (
      (amount (get amount sd))
    )
    ;; Record on-time completion before clearing the stake
    (record-on-time-completion tx-sender (get lock-duration sd))
    (map-delete stakes tx-sender)
    (var-set total-staked (- (var-get total-staked) amount))

    ;; Return STX to staker
    (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
    (save-score tx-sender)
    (ok amount)
    )
    )
  )
)

;; early-withdraw
;; Withdraw before the lock expires, incurring a penalty.
;; Penalty STX accrues to the on-contract penalty pool.
(define-public (early-withdraw)
  (begin
    (asserts! (is-eq (var-get contract-paused) u0) ERR-CONTRACT-PAUSED)

    (let (
      (sd (unwrap! (map-get? stakes tx-sender) ERR-NO-STAKE))
    )
    ;; Must still be within the lock window
    (asserts! (< stacks-block-height (get lock-end sd)) ERR-STILL-LOCKED)

    (let (
      (amount   (get amount sd))
      (result   (apply-penalty amount))
      (net      (get net result))
      (penalty  (get penalty result))
    )
    ;; Record early exit in lifetime stats and clear active stake
    (record-early-exit tx-sender)
    (map-delete stakes tx-sender)
    (var-set total-staked (- (var-get total-staked) amount))
    (var-set total-penalty-pool (+ (var-get total-penalty-pool) penalty))

    ;; Return net amount to caller (penalty remains in contract)
    (try! (as-contract (stx-transfer? net tx-sender tx-sender)))
    (save-score tx-sender)
    (ok { withdrawn: net, penalty: penalty })
    )
    )
  )
)

;; ---------------------------------------------------------------------------
;; Owner-only admin functions
;; ---------------------------------------------------------------------------

;; Withdraw accumulated penalty pool to contract owner
(define-public (claim-penalty-pool)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (let (
      (pool (var-get total-penalty-pool))
    )
    (asserts! (> pool u0) ERR-ZERO-AMOUNT)
    (var-set total-penalty-pool u0)
    (try! (as-contract (stx-transfer? pool tx-sender CONTRACT-OWNER)))
    (ok pool)
    )
  )
)

;; Update the early-withdrawal penalty rate (in basis points, max 3000)
(define-public (set-penalty-bps (new-bps uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (<= new-bps MAX-PENALTY-BPS) ERR-INVALID-PENALTY)
    (var-set penalty-bps new-bps)
    (ok new-bps)
  )
)

;; Pause the contract (disables stake / restake / withdraw / early-withdraw)
(define-public (pause-contract)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-eq (var-get contract-paused) u0) ERR-ALREADY-PAUSED)
    (var-set contract-paused u1)
    (ok true)
  )
)

;; Unpause the contract
(define-public (unpause-contract)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-eq (var-get contract-paused) u1) ERR-NOT-PAUSED)
    (var-set contract-paused u0)
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Read-only functions
;; ---------------------------------------------------------------------------

;; Return active stake record for a principal
(define-read-only (get-stake (staker principal))
  (map-get? stakes staker)
)

;; Return lifetime commitment stats for a principal
(define-read-only (get-commitment-stats (staker principal))
  (map-get? commitment-stats staker)
)

;; Return the current computed commitment score (0-100) for a principal
(define-read-only (get-score (staker principal))
  (compute-score staker)
)

;; Return blocks remaining until a stake unlocks (0 if already unlocked or no stake)
(define-read-only (get-blocks-remaining (staker principal))
  (match (map-get? stakes staker)
    sd (if (>= stacks-block-height (get lock-end sd))
          u0
          (- (get lock-end sd) stacks-block-height))
    u0
  )
)

;; Return whether a staker can withdraw without penalty right now
(define-read-only (can-withdraw (staker principal))
  (match (map-get? stakes staker)
    sd (>= stacks-block-height (get lock-end sd))
    false
  )
)

;; Return total STX currently staked across all active positions
(define-read-only (get-total-staked)
  (var-get total-staked)
)

;; Return accumulated penalty pool balance
(define-read-only (get-penalty-pool)
  (var-get total-penalty-pool)
)

;; Return current penalty rate in basis points
(define-read-only (get-penalty-bps)
  (var-get penalty-bps)
)

;; Return whether the contract is currently paused
(define-read-only (is-paused)
  (is-eq (var-get contract-paused) u1)
)

;; Return the minimum and maximum allowed lock durations in blocks
(define-read-only (get-lock-bounds)
  { min: MIN-LOCK-DURATION, max: MAX-LOCK-DURATION }
)

;; Estimate penalty for a given STX amount at the current penalty rate
(define-read-only (estimate-penalty (amount uint))
  (let (
    (penalty (/ (* amount (var-get penalty-bps)) BPS))
  )
  { gross: amount, penalty: penalty, net: (- amount penalty) }
  )
)
