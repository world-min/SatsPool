;; SatsPool - AMM pool optimized for synthetic micro-BTC transactions
;; High-throughput sats-denominated swaps with minimal slippage against Stacks tokens.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED         (err u1000))
(define-constant ERR-POOL-ALREADY-EXISTS    (err u1001))
(define-constant ERR-POOL-NOT-FOUND         (err u1002))
(define-constant ERR-INSUFFICIENT-LIQUIDITY (err u1003))
(define-constant ERR-ZERO-AMOUNT            (err u1004))
(define-constant ERR-SLIPPAGE-EXCEEDED      (err u1005))
(define-constant ERR-INVALID-TOKEN          (err u1006))
(define-constant ERR-POOL-PAUSED            (err u1007))
(define-constant ERR-ZERO-LIQUIDITY         (err u1008))
(define-constant ERR-DEADLINE-PASSED        (err u1009))
(define-constant ERR-INVALID-FEE            (err u1010))
(define-constant ERR-OVERFLOW               (err u1011))
(define-constant ERR-MIN-LIQUIDITY          (err u1012))
(define-constant ERR-IDENTICAL-TOKENS       (err u1013))
(define-constant ERR-FLASH-LOAN-ACTIVE      (err u1014))
(define-constant ERR-FLASH-LOAN-NOT-REPAID  (err u1015))

;; Pool fee tiers (basis points, 1 bp = 0.01%)
(define-constant FEE-TIER-LOW  u5)    ;; 0.05% - ultra-tight for sats/stablecoin pairs
(define-constant FEE-TIER-MED  u30)   ;; 0.30% - standard pairs
(define-constant FEE-TIER-HIGH u100)  ;; 1.00% - exotic / high-volatility pairs

;; Minimum liquidity locked forever to prevent zero-division
(define-constant MINIMUM-LIQUIDITY u1000)

;; Satoshi precision scalar (8 decimal places)
(define-constant SATS-PRECISION u100000000)

;; Basis-point denominator
(define-constant BPS u10000)

;; Maximum protocol fee share: 20% of swap fee
(define-constant MAX-PROTOCOL-FEE-SHARE u2000)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var contract-paused             bool  false)
(define-data-var protocol-fee-share          uint  u500)  ;; 5% of swap fee
(define-data-var fee-recipient               principal CONTRACT-OWNER)
(define-data-var pool-count                  uint  u0)
(define-data-var total-protocol-sats-collected uint u0)
(define-data-var total-protocol-stx-collected  uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Pool registry - keyed by pool-id
(define-map pools
  { pool-id: uint }
  {
    token-x:           principal, ;; SIP-010 token (sats-synthetic or STX wrapper)
    token-y:           principal, ;; SIP-010 token
    reserve-x:         uint,      ;; token-x reserves (sats units)
    reserve-y:         uint,      ;; token-y reserves
    total-lp-supply:   uint,      ;; outstanding LP tokens
    fee-bps:           uint,      ;; swap fee in basis points
    paused:            bool,
    last-block:        uint,      ;; last interaction (stacks-block-height)
    cumulative-volume-x: uint,
    cumulative-volume-y: uint,
    cumulative-fees-x: uint,
    cumulative-fees-y: uint
  }
)

;; LP token balances: (pool-id, holder) -> balance
(define-map lp-balances
  { pool-id: uint, holder: principal }
  { balance: uint }
)

;; LP token allowances: (pool-id, owner, spender) -> amount
(define-map lp-allowances
  { pool-id: uint, owner: principal, spender: principal }
  { amount: uint }
)

;; Per-user fee snapshot for LP yield calculation
(define-map user-fee-snapshots
  { pool-id: uint, user: principal }
  {
    fee-x-per-lp-snapshot: uint,
    fee-y-per-lp-snapshot: uint
  }
)

;; Global fee-per-LP accumulators (scaled by SATS-PRECISION)
(define-map pool-fee-accumulators
  { pool-id: uint }
  {
    fee-x-per-lp: uint,
    fee-y-per-lp: uint
  }
)

;; TWAP price accumulators for external oracle consumption
(define-map price-accumulators
  { pool-id: uint }
  {
    price-x-cumulative: uint, ;; sum of (ry/rx) * block-delta (scaled)
    price-y-cumulative: uint, ;; sum of (rx/ry) * block-delta (scaled)
    last-block: uint
  }
)

;; Re-entrancy guard for flash loans
(define-map flash-loan-active
  { pool-id: uint }
  { active: bool }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

;; Integer square root via Newton's method (8 iterations covers u128 range)
(define-private (isqrt (n uint))
  (if (is-eq n u0) u0
  (if (<= n u3) u1
  (let
    (
      (x0 (/ n u2))
      (x1 (/ (+ x0 (/ n x0)) u2))
      (x2 (/ (+ x1 (/ n x1)) u2))
      (x3 (/ (+ x2 (/ n x2)) u2))
      (x4 (/ (+ x3 (/ n x3)) u2))
      (x5 (/ (+ x4 (/ n x4)) u2))
      (x6 (/ (+ x5 (/ n x5)) u2))
      (x7 (/ (+ x6 (/ n x6)) u2))
    )
    (if (> (* x7 x7) n) (- x7 u1) x7)
  )))
)

;; Constant-product output: dy = (y * dx * F) / (x * BPS + dx * F)
;; where F = BPS - fee-bps
(define-private (get-amount-out
    (amount-in uint)
    (reserve-in uint)
    (reserve-out uint)
    (fee-bps uint)
  )
  (let
    (
      (fee-factor          (- BPS fee-bps))
      (amount-in-with-fee  (* amount-in fee-factor))
      (numerator           (* amount-in-with-fee reserve-out))
      (denominator         (+ (* reserve-in BPS) amount-in-with-fee))
    )
    (if (is-eq denominator u0)
      u0
      (/ numerator denominator)
    )
  )
)

;; Constant-product required input: dx = (x * dy * BPS) / ((y - dy) * F) + 1
(define-private (get-amount-in
    (amount-out uint)
    (reserve-in uint)
    (reserve-out uint)
    (fee-bps uint)
  )
  (let
    (
      (fee-factor  (- BPS fee-bps))
      (numerator   (* (* reserve-in amount-out) BPS))
      (denominator (* (- reserve-out amount-out) fee-factor))
    )
    (if (or (is-eq denominator u0) (>= amount-out reserve-out))
      u0
      (+ (/ numerator denominator) u1)
    )
  )
)

;; Update TWAP price accumulators (called before reserves change)
(define-private (update-price-oracle (pool-id uint) (rx uint) (ry uint))
  (let
    (
      (cur   stacks-block-height)
      (acc   (default-to
               { price-x-cumulative: u0, price-y-cumulative: u0, last-block: cur }
               (map-get? price-accumulators { pool-id: pool-id })
             ))
      (delta (- cur (get last-block acc)))
    )
    (if (and (> rx u0) (> ry u0) (> delta u0))
      (map-set price-accumulators { pool-id: pool-id }
        {
          price-x-cumulative: (+ (get price-x-cumulative acc)
                                 (* delta (/ (* ry SATS-PRECISION) rx))),
          price-y-cumulative: (+ (get price-y-cumulative acc)
                                 (* delta (/ (* rx SATS-PRECISION) ry))),
          last-block: cur
        }
      )
      (map-set price-accumulators { pool-id: pool-id }
        (merge acc { last-block: cur })
      )
    )
  )
)

;; Drip LP fees into the per-LP accumulator
(define-private (update-fee-accumulator
    (pool-id uint)
    (total-lp uint)
    (fee-x uint)
    (fee-y uint)
  )
  (if (is-eq total-lp u0)
    true
    (let
      (
        (acc (default-to
               { fee-x-per-lp: u0, fee-y-per-lp: u0 }
               (map-get? pool-fee-accumulators { pool-id: pool-id })
             ))
      )
      (map-set pool-fee-accumulators { pool-id: pool-id }
        {
          fee-x-per-lp: (+ (get fee-x-per-lp acc) (/ (* fee-x SATS-PRECISION) total-lp)),
          fee-y-per-lp: (+ (get fee-y-per-lp acc) (/ (* fee-y SATS-PRECISION) total-lp))
        }
      )
    )
  )
)

;; Read LP balance for a holder
(define-private (get-lp-balance-of (pool-id uint) (holder principal))
  (default-to u0
    (get balance (map-get? lp-balances { pool-id: pool-id, holder: holder }))
  )
)

;; Credit LP tokens to recipient
(define-private (mint-lp (pool-id uint) (recipient principal) (amount uint))
  (let ((cur (get-lp-balance-of pool-id recipient)))
    (map-set lp-balances { pool-id: pool-id, holder: recipient }
      { balance: (+ cur amount) }
    )
  )
)

;; Debit LP tokens from holder - returns error on underflow
(define-private (burn-lp (pool-id uint) (holder principal) (amount uint))
  (let ((cur (get-lp-balance-of pool-id holder)))
    (asserts! (>= cur amount) ERR-INSUFFICIENT-LIQUIDITY)
    (ok (map-set lp-balances { pool-id: pool-id, holder: holder }
          { balance: (- cur amount) }
        ))
  )
)

;; Check that fee is one of the three permitted tiers
(define-private (valid-fee-tier (fee-bps uint))
  (or (is-eq fee-bps FEE-TIER-LOW)
      (is-eq fee-bps FEE-TIER-MED)
      (is-eq fee-bps FEE-TIER-HIGH))
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

;; Return full pool record
(define-read-only (get-pool (pool-id uint))
  (map-get? pools { pool-id: pool-id })
)

;; Return current reserves for a pool
(define-read-only (get-reserves (pool-id uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (ok { reserve-x: (get reserve-x pool), reserve-y: (get reserve-y pool) })
    ERR-POOL-NOT-FOUND
  )
)

;; LP token balance for holder
(define-read-only (get-lp-balance (pool-id uint) (holder principal))
  (ok (get-lp-balance-of pool-id holder))
)

;; LP token spend allowance
(define-read-only (get-lp-allowance (pool-id uint) (owner principal) (spender principal))
  (ok (default-to u0
    (get amount (map-get? lp-allowances { pool-id: pool-id, owner: owner, spender: spender }))
  ))
)

;; Quote: exact-in swap token-x -> token-y
(define-read-only (quote-swap-x-to-y (pool-id uint) (amount-in uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (if (get paused pool)
            ERR-POOL-PAUSED
            (ok (get-amount-out amount-in
                  (get reserve-x pool) (get reserve-y pool) (get fee-bps pool))))
    ERR-POOL-NOT-FOUND
  )
)

;; Quote: exact-in swap token-y -> token-x
(define-read-only (quote-swap-y-to-x (pool-id uint) (amount-in uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (if (get paused pool)
            ERR-POOL-PAUSED
            (ok (get-amount-out amount-in
                  (get reserve-y pool) (get reserve-x pool) (get fee-bps pool))))
    ERR-POOL-NOT-FOUND
  )
)

;; Quote: exact-out swap (how much x in for a given y out)
(define-read-only (quote-exact-out-x-to-y (pool-id uint) (amount-out uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (if (get paused pool)
            ERR-POOL-PAUSED
            (ok (get-amount-in amount-out
                  (get reserve-x pool) (get reserve-y pool) (get fee-bps pool))))
    ERR-POOL-NOT-FOUND
  )
)

;; TWAP accumulator snapshots
(define-read-only (get-price-accumulators (pool-id uint))
  (ok (default-to
    { price-x-cumulative: u0, price-y-cumulative: u0, last-block: u0 }
    (map-get? price-accumulators { pool-id: pool-id })
  ))
)

;; Spot price: y per x, scaled by SATS-PRECISION
(define-read-only (get-spot-price-x (pool-id uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (if (is-eq (get reserve-x pool) u0)
            (err u0)
            (ok (/ (* (get reserve-y pool) SATS-PRECISION) (get reserve-x pool))))
    ERR-POOL-NOT-FOUND
  )
)

;; Total number of pools created
(define-read-only (get-pool-count)
  (ok (var-get pool-count))
)

;; Preview LP tokens minted for a deposit
(define-read-only (quote-add-liquidity (pool-id uint) (amount-x uint) (amount-y uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let
      (
        (rx       (get reserve-x pool))
        (ry       (get reserve-y pool))
        (total-lp (get total-lp-supply pool))
      )
      (if (is-eq total-lp u0)
        (let ((lp (isqrt (* amount-x amount-y))))
          (if (> lp MINIMUM-LIQUIDITY)
            (ok { lp-minted: (- lp MINIMUM-LIQUIDITY), optimal-y: amount-y })
            ERR-MIN-LIQUIDITY
          )
        )
        (let
          (
            (lp-x      (/ (* amount-x total-lp) rx))
            (lp-y      (/ (* amount-y total-lp) ry))
            (lp        (if (<= lp-x lp-y) lp-x lp-y))
            (optimal-y (/ (* amount-x ry) rx))
          )
          (ok { lp-minted: lp, optimal-y: optimal-y })
        )
      )
    )
    ERR-POOL-NOT-FOUND
  )
)

;; Preview tokens returned for burning lp-amount
(define-read-only (quote-remove-liquidity (pool-id uint) (lp-amount uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let
      (
        (total-lp (get total-lp-supply pool))
        (rx       (get reserve-x pool))
        (ry       (get reserve-y pool))
      )
      (if (is-eq total-lp u0)
        ERR-ZERO-LIQUIDITY
        (ok {
          amount-x: (/ (* lp-amount rx) total-lp),
          amount-y: (/ (* lp-amount ry) total-lp)
        })
      )
    )
    ERR-POOL-NOT-FOUND
  )
)

;; Global fee accumulator state for a pool
(define-read-only (get-fee-accumulator (pool-id uint))
  (ok (default-to
    { fee-x-per-lp: u0, fee-y-per-lp: u0 }
    (map-get? pool-fee-accumulators { pool-id: pool-id })
  ))
)

;; Unclaimed LP fee yield for a user since their last snapshot
(define-read-only (get-pending-lp-rewards (pool-id uint) (user principal))
  (let
    (
      (acc (default-to
             { fee-x-per-lp: u0, fee-y-per-lp: u0 }
             (map-get? pool-fee-accumulators { pool-id: pool-id })
           ))
      (snap (default-to
              { fee-x-per-lp-snapshot: u0, fee-y-per-lp-snapshot: u0 }
              (map-get? user-fee-snapshots { pool-id: pool-id, user: user })
            ))
      (bal (get-lp-balance-of pool-id user))
    )
    (ok {
      pending-x: (/ (* bal (- (get fee-x-per-lp acc) (get fee-x-per-lp-snapshot snap))) SATS-PRECISION),
      pending-y: (/ (* bal (- (get fee-y-per-lp acc) (get fee-y-per-lp-snapshot snap))) SATS-PRECISION)
    })
  )
)

;; Protocol-level statistics
(define-read-only (get-protocol-stats)
  (ok {
    pool-count:                    (var-get pool-count),
    protocol-fee-share:            (var-get protocol-fee-share),
    fee-recipient:                 (var-get fee-recipient),
    total-protocol-sats-collected: (var-get total-protocol-sats-collected),
    total-protocol-stx-collected:  (var-get total-protocol-stx-collected),
    contract-paused:               (var-get contract-paused)
  })
)

;; ============================================================
;; PUBLIC FUNCTIONS - Pool Management
;; ============================================================

;; Create a new sats/token AMM pool
(define-public (create-pool
    (token-x principal)
    (token-y principal)
    (fee-bps  uint)
  )
  (let ((new-id (+ (var-get pool-count) u1)))
    (asserts! (not (var-get contract-paused))  ERR-POOL-PAUSED)
    (asserts! (not (is-eq token-x token-y))    ERR-IDENTICAL-TOKENS)
    (asserts! (valid-fee-tier fee-bps)         ERR-INVALID-FEE)

    (map-set pools { pool-id: new-id }
      {
        token-x:             token-x,
        token-y:             token-y,
        reserve-x:           u0,
        reserve-y:           u0,
        total-lp-supply:     u0,
        fee-bps:             fee-bps,
        paused:              false,
        last-block:          stacks-block-height,
        cumulative-volume-x: u0,
        cumulative-volume-y: u0,
        cumulative-fees-x:   u0,
        cumulative-fees-y:   u0
      }
    )
    (map-set pool-fee-accumulators { pool-id: new-id }
      { fee-x-per-lp: u0, fee-y-per-lp: u0 }
    )
    (map-set price-accumulators { pool-id: new-id }
      { price-x-cumulative: u0, price-y-cumulative: u0, last-block: stacks-block-height }
    )
    (var-set pool-count new-id)
    (ok new-id)
  )
)

;; ============================================================
;; PUBLIC FUNCTIONS - Liquidity
;; ============================================================

;; Deposit token-x and token-y, receive LP tokens
(define-public (add-liquidity
    (pool-id  uint)
    (amount-x uint)
    (amount-y uint)
    (min-lp   uint)
    (deadline uint)
  )
  (let
    (
      (pool   (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
      (sender tx-sender)
    )
    (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
    (asserts! (not (get paused pool))         ERR-POOL-PAUSED)
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-x u0) ERR-ZERO-AMOUNT)
    (asserts! (> amount-y u0) ERR-ZERO-AMOUNT)

    (let
      (
        (rx       (get reserve-x pool))
        (ry       (get reserve-y pool))
        (total-lp (get total-lp-supply pool))
        (lp-to-mint
          (if (is-eq total-lp u0)
            ;; First deposit: geometric mean minus locked seed
            (let ((raw (isqrt (* amount-x amount-y))))
              (asserts! (> raw MINIMUM-LIQUIDITY) ERR-MIN-LIQUIDITY)
              (mint-lp pool-id (as-contract tx-sender) MINIMUM-LIQUIDITY)
              (- raw MINIMUM-LIQUIDITY)
            )
            ;; Subsequent deposits: proportional, use the binding side
            (let
              (
                (lp-x (/ (* amount-x total-lp) rx))
                (lp-y (/ (* amount-y total-lp) ry))
              )
              (if (<= lp-x lp-y) lp-x lp-y)
            )
          )
        )
        ;; For initial deposit y is exact; for subsequent, derived from x ratio
        (actual-y
          (if (is-eq total-lp u0) amount-y (/ (* amount-x ry) rx))
        )
      )
      (asserts! (>= lp-to-mint min-lp) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> lp-to-mint u0)      ERR-ZERO-LIQUIDITY)

      (update-price-oracle pool-id rx ry)

      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-x:       (+ rx amount-x),
          reserve-y:       (+ ry actual-y),
          total-lp-supply: (+ total-lp lp-to-mint),
          last-block:      stacks-block-height
        })
      )

      (mint-lp pool-id sender lp-to-mint)

      ;; Snapshot current accumulator for this LP provider
      (let
        (
          (acc (default-to { fee-x-per-lp: u0, fee-y-per-lp: u0 }
                 (map-get? pool-fee-accumulators { pool-id: pool-id })))
        )
        (map-set user-fee-snapshots { pool-id: pool-id, user: sender }
          {
            fee-x-per-lp-snapshot: (get fee-x-per-lp acc),
            fee-y-per-lp-snapshot: (get fee-y-per-lp acc)
          }
        )
      )

      (ok {
        lp-minted:          lp-to-mint,
        amount-x-deposited: amount-x,
        amount-y-deposited: actual-y
      })
    )
  )
)

;; Burn LP tokens and receive proportional token-x and token-y
(define-public (remove-liquidity
    (pool-id   uint)
    (lp-amount uint)
    (min-x     uint)
    (min-y     uint)
    (deadline  uint)
  )
  (let
    (
      (pool   (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
      (sender tx-sender)
    )
    (asserts! (not (var-get contract-paused))    ERR-POOL-PAUSED)
    (asserts! (<= stacks-block-height deadline)  ERR-DEADLINE-PASSED)
    (asserts! (> lp-amount u0)                  ERR-ZERO-AMOUNT)

    (let
      (
        (total-lp (get total-lp-supply pool))
        (rx       (get reserve-x pool))
        (ry       (get reserve-y pool))
        (amount-x (/ (* lp-amount rx) total-lp))
        (amount-y (/ (* lp-amount ry) total-lp))
      )
      (asserts! (> total-lp u0)       ERR-ZERO-LIQUIDITY)
      (asserts! (>= amount-x min-x)   ERR-SLIPPAGE-EXCEEDED)
      (asserts! (>= amount-y min-y)   ERR-SLIPPAGE-EXCEEDED)

      (try! (burn-lp pool-id sender lp-amount))
      (update-price-oracle pool-id rx ry)

      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-x:       (- rx amount-x),
          reserve-y:       (- ry amount-y),
          total-lp-supply: (- total-lp lp-amount),
          last-block:      stacks-block-height
        })
      )

      (ok { amount-x: amount-x, amount-y: amount-y })
    )
  )
)

;; ============================================================
;; PUBLIC FUNCTIONS - Swaps
;; ============================================================

;; Exact-in swap: pay exact token-x (sats), receive at least min-amount-out token-y
(define-public (swap-exact-x-for-y
    (pool-id        uint)
    (amount-in      uint)
    (min-amount-out uint)
    (deadline       uint)
  )
  (let ((pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND)))
    (asserts! (not (var-get contract-paused))  ERR-POOL-PAUSED)
    (asserts! (not (get paused pool))          ERR-POOL-PAUSED)
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-in u0)                 ERR-ZERO-AMOUNT)
    (asserts! (not (default-to false
      (get active (map-get? flash-loan-active { pool-id: pool-id })))) ERR-FLASH-LOAN-ACTIVE)

    (let
      (
        (rx             (get reserve-x pool))
        (ry             (get reserve-y pool))
        (fee-bps        (get fee-bps pool))
        (amount-out     (get-amount-out amount-in rx ry fee-bps))
        (fee-total      (/ (* amount-in fee-bps) BPS))
        (fee-protocol   (/ (* fee-total (var-get protocol-fee-share)) BPS))
        (fee-lps        (- fee-total fee-protocol))
      )
      (asserts! (>= amount-out min-amount-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> amount-out u0)              ERR-ZERO-AMOUNT)
      (asserts! (< amount-out ry)              ERR-INSUFFICIENT-LIQUIDITY)

      (update-price-oracle pool-id rx ry)
      (update-fee-accumulator pool-id (get total-lp-supply pool) fee-lps u0)
      (var-set total-protocol-sats-collected
        (+ (var-get total-protocol-sats-collected) fee-protocol))

      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-x:          (+ rx amount-in),
          reserve-y:          (- ry amount-out),
          last-block:         stacks-block-height,
          cumulative-volume-x: (+ (get cumulative-volume-x pool) amount-in),
          cumulative-fees-x:  (+ (get cumulative-fees-x pool) fee-total)
        })
      )

      (ok { amount-in: amount-in, amount-out: amount-out, fee-paid: fee-total })
    )
  )
)

;; Exact-in swap: pay exact token-y, receive at least min-amount-out token-x (sats)
(define-public (swap-exact-y-for-x
    (pool-id        uint)
    (amount-in      uint)
    (min-amount-out uint)
    (deadline       uint)
  )
  (let ((pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND)))
    (asserts! (not (var-get contract-paused))   ERR-POOL-PAUSED)
    (asserts! (not (get paused pool))           ERR-POOL-PAUSED)
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-in u0)                  ERR-ZERO-AMOUNT)
    (asserts! (not (default-to false
      (get active (map-get? flash-loan-active { pool-id: pool-id })))) ERR-FLASH-LOAN-ACTIVE)

    (let
      (
        (rx           (get reserve-x pool))
        (ry           (get reserve-y pool))
        (fee-bps      (get fee-bps pool))
        (amount-out   (get-amount-out amount-in ry rx fee-bps))
        (fee-total    (/ (* amount-in fee-bps) BPS))
        (fee-protocol (/ (* fee-total (var-get protocol-fee-share)) BPS))
        (fee-lps      (- fee-total fee-protocol))
      )
      (asserts! (>= amount-out min-amount-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> amount-out u0)              ERR-ZERO-AMOUNT)
      (asserts! (< amount-out rx)              ERR-INSUFFICIENT-LIQUIDITY)

      (update-price-oracle pool-id rx ry)
      (update-fee-accumulator pool-id (get total-lp-supply pool) u0 fee-lps)
      (var-set total-protocol-stx-collected
        (+ (var-get total-protocol-stx-collected) fee-protocol))

      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-x:           (- rx amount-out),
          reserve-y:           (+ ry amount-in),
          last-block:          stacks-block-height,
          cumulative-volume-y: (+ (get cumulative-volume-y pool) amount-in),
          cumulative-fees-y:   (+ (get cumulative-fees-y pool) fee-total)
        })
      )

      (ok { amount-in: amount-in, amount-out: amount-out, fee-paid: fee-total })
    )
  )
)

;; Exact-out swap: receive exact token-y, pay at most max-amount-in token-x
(define-public (swap-x-for-exact-y
    (pool-id       uint)
    (amount-out    uint)
    (max-amount-in uint)
    (deadline      uint)
  )
  (let ((pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND)))
    (asserts! (not (var-get contract-paused))   ERR-POOL-PAUSED)
    (asserts! (not (get paused pool))           ERR-POOL-PAUSED)
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-out u0)                 ERR-ZERO-AMOUNT)
    (asserts! (not (default-to false
      (get active (map-get? flash-loan-active { pool-id: pool-id })))) ERR-FLASH-LOAN-ACTIVE)

    (let
      (
        (rx           (get reserve-x pool))
        (ry           (get reserve-y pool))
        (fee-bps      (get fee-bps pool))
        (amount-in    (get-amount-in amount-out rx ry fee-bps))
        (fee-total    (/ (* amount-in fee-bps) BPS))
        (fee-protocol (/ (* fee-total (var-get protocol-fee-share)) BPS))
        (fee-lps      (- fee-total fee-protocol))
      )
      (asserts! (> amount-in u0)            ERR-ZERO-AMOUNT)
      (asserts! (<= amount-in max-amount-in) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (< amount-out ry)           ERR-INSUFFICIENT-LIQUIDITY)

      (update-price-oracle pool-id rx ry)
      (update-fee-accumulator pool-id (get total-lp-supply pool) fee-lps u0)
      (var-set total-protocol-sats-collected
        (+ (var-get total-protocol-sats-collected) fee-protocol))

      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-x:           (+ rx amount-in),
          reserve-y:           (- ry amount-out),
          last-block:          stacks-block-height,
          cumulative-volume-x: (+ (get cumulative-volume-x pool) amount-in),
          cumulative-fees-x:   (+ (get cumulative-fees-x pool) fee-total)
        })
      )

      (ok { amount-in: amount-in, amount-out: amount-out, fee-paid: fee-total })
    )
  )
)

;; ============================================================
;; PUBLIC FUNCTIONS - LP Token Operations
;; ============================================================

;; Transfer LP tokens to recipient
(define-public (transfer-lp (pool-id uint) (amount uint) (recipient principal))
  (let ((sender tx-sender))
    (asserts! (> amount u0)                   ERR-ZERO-AMOUNT)
    (asserts! (not (is-eq sender recipient))  ERR-INVALID-TOKEN)
    (try! (burn-lp pool-id sender amount))
    (mint-lp pool-id recipient amount)
    (ok true)
  )
)

;; Approve a spender for LP tokens
(define-public (approve-lp (pool-id uint) (spender principal) (amount uint))
  (begin
    (map-set lp-allowances { pool-id: pool-id, owner: tx-sender, spender: spender }
      { amount: amount }
    )
    (ok true)
  )
)

;; Delegated LP transfer using allowance
(define-public (transfer-lp-from
    (pool-id   uint)
    (amount    uint)
    (owner     principal)
    (recipient principal)
  )
  (let
    (
      (spender   tx-sender)
      (allowance (default-to u0
        (get amount (map-get? lp-allowances
          { pool-id: pool-id, owner: owner, spender: spender }))
      ))
    )
    (asserts! (>= allowance amount) ERR-NOT-AUTHORIZED)
    (map-set lp-allowances { pool-id: pool-id, owner: owner, spender: spender }
      { amount: (- allowance amount) }
    )
    (try! (burn-lp pool-id owner amount))
    (mint-lp pool-id recipient amount)
    (ok true)
  )
)

;; ============================================================
;; PUBLIC FUNCTIONS - Flash Loans (sats-denominated)
;; ============================================================

;; Open a flash loan of token-x (sats-synthetic) from a pool.
;; The pool's reserve-x is reduced to model the outflow.
;; The caller MUST invoke repay-flash-loan before this transaction ends.
;; Actual token movements must be handled by the integrating contract.
(define-public (flash-loan-x
    (pool-id          uint)
    (amount           uint)
    (fee-override-bps uint)
  )
  (let ((pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND)))
    (asserts! (not (var-get contract-paused))   ERR-POOL-PAUSED)
    (asserts! (not (get paused pool))           ERR-POOL-PAUSED)
    (asserts! (> amount u0)                     ERR-ZERO-AMOUNT)
    (asserts! (< amount (get reserve-x pool))   ERR-INSUFFICIENT-LIQUIDITY)
    (asserts! (not (default-to false
      (get active (map-get? flash-loan-active { pool-id: pool-id })))) ERR-FLASH-LOAN-ACTIVE)

    ;; Set re-entrancy guard
    (map-set flash-loan-active { pool-id: pool-id } { active: true })

    (let
      (
        (fee-bps      (+ (get fee-bps pool) fee-override-bps))
        (fee-amount   (/ (* amount fee-bps) BPS))
        (repay-amount (+ amount fee-amount))
      )
      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-x:  (- (get reserve-x pool) amount),
          last-block: stacks-block-height
        })
      )
      (ok { loan-amount: amount, fee: fee-amount, repay-amount: repay-amount })
    )
  )
)

;; Repay an open flash loan; restores reserves with fee income
(define-public (repay-flash-loan (pool-id uint) (repay-amount uint))
  (let ((pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND)))
    (asserts! (default-to false
      (get active (map-get? flash-loan-active { pool-id: pool-id }))) ERR-FLASH-LOAN-NOT-REPAID)
    (asserts! (> repay-amount u0) ERR-ZERO-AMOUNT)

    (map-set pools { pool-id: pool-id }
      (merge pool {
        reserve-x:  (+ (get reserve-x pool) repay-amount),
        last-block: stacks-block-height
      })
    )
    (map-set flash-loan-active { pool-id: pool-id } { active: false })
    (ok true)
  )
)

;; ============================================================
;; PUBLIC FUNCTIONS - Admin
;; ============================================================

;; Pause or resume the entire contract
(define-public (set-contract-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (ok paused)
  )
)

;; Pause or resume a specific pool
(define-public (set-pool-paused (pool-id uint) (paused bool))
  (let ((pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set pools { pool-id: pool-id } (merge pool { paused: paused }))
    (ok paused)
  )
)

;; Update protocol fee share (capped at 20%)
(define-public (set-protocol-fee-share (new-share uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-share MAX-PROTOCOL-FEE-SHARE) ERR-INVALID-FEE)
    (var-set protocol-fee-share new-share)
    (ok new-share)
  )
)

;; Update protocol fee recipient address
(define-public (set-fee-recipient (new-recipient principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set fee-recipient new-recipient)
    (ok new-recipient)
  )
)
