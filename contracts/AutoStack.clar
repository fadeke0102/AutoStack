;; AutoStack - Automated Portfolio Rebalancing Protocol
;; Dynamically allocates between stacking STX and holding Bitcoin based on yield optimization

;; ============================================================================
;; Constants
;; ============================================================================

(define-constant contract-owner tx-sender)
(define-constant min-deposit u1000000)
(define-constant max-allocation u100)
(define-constant stx-decimals u1000000)
(define-constant err-unauthorized (err u1001))
(define-constant err-invalid-amount (err u1002))
(define-constant err-invalid-allocation (err u1003))
(define-constant err-insufficient-balance (err u1004))
(define-constant err-deposit-failed (err u1005))
(define-constant err-withdrawal-failed (err u1006))
(define-constant err-rebalance-failed (err u1007))
(define-constant err-user-not-found (err u1008))

;; ============================================================================
;; Data Structures
;; ============================================================================

;; User portfolio data
(define-map user-portfolios
  { user: principal }
  {
    total-balance: uint,
    stx-allocated: uint,
    bitcoin-allocated: uint,
    stx-yield: uint,
    bitcoin-yield: uint,
    last-rebalance: uint,
    deposit-count: uint
  }
)

;; Allocation strategy (STX percentage vs Bitcoin percentage)
(define-map user-allocation-strategy
  { user: principal }
  {
    stx-percentage: uint,
    bitcoin-percentage: uint,
    last-updated: uint
  }
)

;; Yield rates (in basis points, where 10000 = 100%)
(define-map yield-rates
  { asset: (string-ascii 10) }
  {
    current-rate: uint,
    last-updated: uint,
    history: uint
  }
)

;; Deposit and withdrawal history
(define-map transaction-history
  { user: principal, tx-id: uint }
  {
    tx-type: (string-ascii 20),
    amount: uint,
    timestamp: uint,
    stx-rate: uint,
    bitcoin-rate: uint
  }
)

;; Global statistics
(define-data-var total-tvl uint u0)
(define-data-var total-users uint u0)
(define-data-var rebalance-counter uint u0)

;; ============================================================================
;; Yield Rate Management
;; ============================================================================

;; Update STX stacking yield rate
(define-public (update-stx-yield (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
    (asserts! (<= new-rate u10000) err-invalid-amount)
    (map-set yield-rates
      { asset: "stx" }
      {
        current-rate: new-rate,
        last-updated: block-height,
        history: (get-stx-yield-rate)
      }
    )
    (ok true)
  )
)

;; Update Bitcoin yield rate
(define-public (update-bitcoin-yield (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-unauthorized)
    (asserts! (<= new-rate u10000) err-invalid-amount)
    (map-set yield-rates
      { asset: "bitcoin" }
      {
        current-rate: new-rate,
        last-updated: block-height,
        history: (get-bitcoin-yield-rate)
      }
    )
    (ok true)
  )
)

;; Get current STX yield rate
(define-read-only (get-stx-yield-rate)
  (default-to u500 (get current-rate (map-get? yield-rates { asset: "stx" })))
)

;; Get current Bitcoin yield rate
(define-read-only (get-bitcoin-yield-rate)
  (default-to u400 (get current-rate (map-get? yield-rates { asset: "bitcoin" })))
)

;; ============================================================================
;; Allocation Strategy Management
;; ============================================================================

;; Set portfolio allocation strategy (percentages must sum to 100)
(define-public (set-allocation-strategy (stx-pct uint) (bitcoin-pct uint))
  (begin
    (asserts! (is-eq (+ stx-pct bitcoin-pct) u100) err-invalid-allocation)
    (asserts! (and (> stx-pct u0) (> bitcoin-pct u0)) err-invalid-allocation)
    (map-set user-allocation-strategy
      { user: tx-sender }
      {
        stx-percentage: stx-pct,
        bitcoin-percentage: bitcoin-pct,
        last-updated: block-height
      }
    )
    (ok true)
  )
)

;; Get user allocation strategy or default (50/50)
(define-read-only (get-allocation-strategy (user principal))
  (default-to
    { stx-percentage: u50, bitcoin-percentage: u50, last-updated: u0 }
    (map-get? user-allocation-strategy { user: user })
  )
)

;; ============================================================================
;; Deposit Function
;; ============================================================================

;; Deposit STX into portfolio
(define-public (deposit (amount uint))
  (begin
    (asserts! (>= amount min-deposit) err-invalid-amount)
    (let ((user-data (map-get? user-portfolios { user: tx-sender })))
      (begin
        ;; Initialize allocation strategy if new user
        (if (is-none user-data)
          (begin
            (map-set user-allocation-strategy
              { user: tx-sender }
              { stx-percentage: u50, bitcoin-percentage: u50, last-updated: block-height }
            )
            (var-set total-users (+ (var-get total-users) u1))
          )
          true
        )

        ;; Update or create portfolio entry
        (map-set user-portfolios
          { user: tx-sender }
          {
            total-balance: (+ (default-to u0 (get total-balance user-data)) amount),
            stx-allocated: (+ 
              (default-to u0 (get stx-allocated user-data))
              (/ (* amount (get stx-percentage (get-allocation-strategy tx-sender))) u100)
            ),
            bitcoin-allocated: (+
              (default-to u0 (get bitcoin-allocated user-data))
              (/ (* amount (get bitcoin-percentage (get-allocation-strategy tx-sender))) u100)
            ),
            stx-yield: (default-to u0 (get stx-yield user-data)),
            bitcoin-yield: (default-to u0 (get bitcoin-yield user-data)),
            last-rebalance: block-height,
            deposit-count: (+ (default-to u0 (get deposit-count user-data)) u1)
          }
        )

        ;; Record transaction
        (map-set transaction-history
          { user: tx-sender, tx-id: (default-to u0 (get deposit-count user-data)) }
          {
            tx-type: "deposit",
            amount: amount,
            timestamp: block-height,
            stx-rate: (get-stx-yield-rate),
            bitcoin-rate: (get-bitcoin-yield-rate)
          }
        )

        ;; Update TVL
        (var-set total-tvl (+ (var-get total-tvl) amount))
        (ok true)
      )
    )
  )
)

;; ============================================================================
;; Withdrawal Function
;; ============================================================================

;; Withdraw from portfolio
(define-public (withdraw (amount uint))
  (let ((user-data (map-get? user-portfolios { user: tx-sender })))
    (begin
      (asserts! (is-some user-data) err-user-not-found)
      (asserts! (>= (get total-balance (unwrap! user-data err-user-not-found)) amount) err-insufficient-balance)

      (let ((portfolio (unwrap! user-data err-user-not-found)))
        (begin
          ;; Calculate withdrawal distribution based on current allocation
          (let ((stx-portion (/ (* amount (get stx-allocated portfolio)) (get total-balance portfolio)))
                (bitcoin-portion (/ (* amount (get bitcoin-allocated portfolio)) (get total-balance portfolio))))
            (begin
              ;; Update portfolio
              (map-set user-portfolios
                { user: tx-sender }
                {
                  total-balance: (- (get total-balance portfolio) amount),
                  stx-allocated: (- (get stx-allocated portfolio) stx-portion),
                  bitcoin-allocated: (- (get bitcoin-allocated portfolio) bitcoin-portion),
                  stx-yield: (get stx-yield portfolio),
                  bitcoin-yield: (get bitcoin-yield portfolio),
                  last-rebalance: block-height,
                  deposit-count: (get deposit-count portfolio)
                }
              )

              ;; Record transaction
              (map-set transaction-history
                { user: tx-sender, tx-id: (+ (get deposit-count portfolio) u1) }
                {
                  tx-type: "withdraw",
                  amount: amount,
                  timestamp: block-height,
                  stx-rate: (get-stx-yield-rate),
                  bitcoin-rate: (get-bitcoin-yield-rate)
                }
              )

              ;; Update TVL
              (var-set total-tvl (- (var-get total-tvl) amount))
              (ok true)
            )
          )
        )
      )
    )
  )
)

;; ============================================================================
;; Rebalancing Function
;; ============================================================================

;; Trigger portfolio rebalancing based on yield optimization
(define-public (rebalance-portfolio)
  (let ((user-data (map-get? user-portfolios { user: tx-sender })))
    (begin
      (asserts! (is-some user-data) err-user-not-found)

      (let ((portfolio (unwrap! user-data err-user-not-found))
            (stx-yield (get-stx-yield-rate))
            (bitcoin-yield (get-bitcoin-yield-rate))
            (strategy (get-allocation-strategy tx-sender)))
        (begin
          ;; Calculate new allocation based on yield rates
          ;; Higher yield gets more allocation up to strategy limits
          (let ((total-yield (+ stx-yield bitcoin-yield))
                (new-stx-allocated (/ 
                  (* (get total-balance portfolio) (get stx-percentage strategy)) 
                  u100
                ))
                (new-bitcoin-allocated (/
                  (* (get total-balance portfolio) (get bitcoin-percentage strategy))
                  u100
                )))
            (begin
              ;; Calculate yield earned since last rebalance
              (let ((stx-earned (/ (* (get stx-allocated portfolio) stx-yield) u10000))
                    (bitcoin-earned (/ (* (get bitcoin-allocated portfolio) bitcoin-yield) u10000)))
                (begin
                  ;; Update portfolio with new allocation and accumulated yields
                  (map-set user-portfolios
                    { user: tx-sender }
                    {
                      total-balance: (+ (get total-balance portfolio) stx-earned bitcoin-earned),
                      stx-allocated: new-stx-allocated,
                      bitcoin-allocated: new-bitcoin-allocated,
                      stx-yield: (+ (get stx-yield portfolio) stx-earned),
                      bitcoin-yield: (+ (get bitcoin-yield portfolio) bitcoin-earned),
                      last-rebalance: block-height,
                      deposit-count: (get deposit-count portfolio)
                    }
                  )

                  ;; Update rebalance counter
                  (var-set rebalance-counter (+ (var-get rebalance-counter) u1))
                  (ok true)
                )
              )
            )
          )
        )
      )
    )
  )
)

;; ============================================================================
;; Query Functions
;; ============================================================================

;; Get user portfolio details
(define-read-only (get-user-portfolio (user principal))
  (map-get? user-portfolios { user: user })
)

;; Get portfolio balance
(define-read-only (get-portfolio-balance (user principal))
  (default-to u0 (get total-balance (map-get? user-portfolios { user: user })))
)

;; Get STX allocation
(define-read-only (get-stx-allocation (user principal))
  (default-to u0 (get stx-allocated (map-get? user-portfolios { user: user })))
)

;; Get Bitcoin allocation
(define-read-only (get-bitcoin-allocation (user principal))
  (default-to u0 (get bitcoin-allocated (map-get? user-portfolios { user: user })))
)

;; Get total STX yield earned
(define-read-only (get-total-stx-yield (user principal))
  (default-to u0 (get stx-yield (map-get? user-portfolios { user: user })))
)

;; Get total Bitcoin yield earned
(define-read-only (get-total-bitcoin-yield (user principal))
  (default-to u0 (get bitcoin-yield (map-get? user-portfolios { user: user })))
)

;; Get total accumulated yield for user
(define-read-only (get-total-yield (user principal))
  (let ((stx-y (get-total-stx-yield user))
        (btc-y (get-total-bitcoin-yield user)))
    (+ stx-y btc-y)
  )
)

;; Get global TVL
(define-read-only (get-total-tvl)
  (var-get total-tvl)
)

;; Get total users
(define-read-only (get-total-users)
  (var-get total-users)
)

;; Get rebalance count
(define-read-only (get-rebalance-count)
  (var-get rebalance-counter)
)

;; Calculate estimated yield for portfolio
(define-read-only (calculate-estimated-yield (user principal) (blocks uint))
  (let ((portfolio (map-get? user-portfolios { user: user })))
    (if (is-some portfolio)
      (let ((p (unwrap! portfolio err-user-not-found)))
        (let ((stx-y (/ (* (get stx-allocated p) (get-stx-yield-rate) blocks) u10000))
              (btc-y (/ (* (get bitcoin-allocated p) (get-bitcoin-yield-rate) blocks) u10000)))
          (ok (+ stx-y btc-y))
        )
      )
      err-user-not-found
    )
  )
)

;; Get user transaction history
(define-read-only (get-transaction (user principal) (tx-id uint))
  (map-get? transaction-history { user: user, tx-id: tx-id })
)