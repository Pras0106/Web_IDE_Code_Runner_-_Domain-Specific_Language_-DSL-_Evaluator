#lang racket/base

;; =============================================================================
;; Unit & Security Tests for rule_engine.rkt
;; Run with: racket tests.rkt
;; =============================================================================

(require rackunit
         rackunit/text-ui
         json
         "rule_engine.rkt")

(define rule-engine-tests
  (test-suite
   "Racket Sandboxed DSL Rule Engine"

   ;; -------------------------------------------------------------------------
   ;; 1. Arithmetic & Financial Helpers
   ;; -------------------------------------------------------------------------
   (test-case "Basic arithmetic"
     (check-equal? (eval-rule "(+ 10 20 5)") 35)
     (check-equal? (eval-rule "(- 100 35)") 65)
     (check-equal? (eval-rule "(* 6 7)") 42)
     (check-= (eval-rule "(/ 10 4)") 2.5 1e-6)
     (check-equal? (eval-rule "(mod 17 5)") 2)
     (check-equal? (eval-rule "(round-to (/ 10 3) 2)") 3.33))

   (test-case "Aggregation functions (sum/avg/min/max/pct)"
     (define ctx (hash 'scores '(80 90 100 70)))
     (check-equal? (eval-rule "(sum scores)" ctx) 340)
     (check-= (eval-rule "(avg scores)" ctx) 85.0 1e-6)
     (check-equal? (eval-rule "(min scores)" ctx) 70)
     (check-equal? (eval-rule "(max scores)" ctx) 100)
     (check-= (eval-rule "(pct 200 15)" ctx) 30.0 1e-6)
     (check-= (eval-rule "(pct-of 25 200)" ctx) 12.5 1e-6)
     (check-= (eval-rule "(discount 1000 20)" ctx) 800.0 1e-6)
     (check-= (eval-rule "(tax 1000 11)" ctx) 110.0 1e-6))

   ;; -------------------------------------------------------------------------
   ;; 2. Conditionals, Logic, Local Bindings & JSON Context
   ;; -------------------------------------------------------------------------
   (test-case "Conditionals and dotted JSON context access"
     (define ctx
       (hash 'order (hash 'total 1500000 'items '(200000 500000 800000))
             'customer (hash 'tier "VIP" 'active #t)))
     (check-equal?
      (eval-rule
       "(if (and customer.active (>= order.total 1000000))
            (cond
              [(== customer.tier \"VIP\") (discount order.total 20)]
              [(== customer.tier \"GOLD\") (discount order.total 10)]
              [else order.total])
            order.total)"
       ctx)
      1200000.0)
     (check-equal? (eval-rule "(get customer \"tier\")" ctx) "VIP")
     (check-equal? (eval-rule "(get-in order '(\"missing\" \"key\") 0)" ctx) 0)
     (check-true (eval-rule "(has-key? customer \"active\")" ctx)))

   (test-case "let and let* with structured object output"
     (define ctx (hash 'amount 500 'tax_rate 11))
     (define res
       (eval-rule
        "(let* ([tax_amt (tax amount tax_rate)]
                [grand (+ amount tax_amt)])
           (obj \"subtotal\" amount \"tax\" tax_amt \"total\" grand \"eligible\" (>= grand 500)))"
        ctx))
     (check-equal? (hash-ref res "subtotal") 500)
     (check-= (hash-ref res "tax") 55.0 1e-6)
     (check-= (hash-ref res "total") 555.0 1e-6)
     (check-true (hash-ref res "eligible")))

   ;; -------------------------------------------------------------------------
   ;; 3. Security & Sandbox Isolation Tests
   ;; -------------------------------------------------------------------------
   (test-case "Blocks OS command execution"
     (define r (eval-rule-json "(system \"ls\")"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "security"))

   (test-case "Blocks filesystem access"
     (define r (eval-rule-json "(file->string \"/etc/passwd\")"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "security"))

   (test-case "Blocks network access"
     (define r (eval-rule-json "(tcp-connect \"example.com\" 80)"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "security"))

   (test-case "Blocks dynamic eval and require"
     (define r1 (eval-rule-json "(eval '(+ 1 2))"))
     (define r2 (eval-rule-json "(require racket/system)"))
     (check-false (hash-ref r1 'ok))
     (check-equal? (hash-ref r1 'error_kind) "security")
     (check-false (hash-ref r2 'ok))
     (check-equal? (hash-ref r2 'error_kind) "security"))

   (test-case "Blocks #lang reader injection"
     (define r (eval-rule-json "#lang racket\n(system \"id\")"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "security"))

   (test-case "Blocks unknown identifiers as disallowed"
     (define r (eval-rule-json "(my-secret-fn 1 2)"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "security"))

   ;; -------------------------------------------------------------------------
   ;; 4. Syntax & Runtime Safety Tests
   ;; -------------------------------------------------------------------------
   (test-case "Handles division by zero gracefully"
     (define r (eval-rule-json "(/ 10 0)"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "runtime"))

   (test-case "Rejects huge exponentiation"
     (define r (eval-rule-json "(expt 10 99999999)"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "runtime"))

   (test-case "Handles syntax errors gracefully"
     (define r (eval-rule-json "(+ 1 2"))
     (check-false (hash-ref r 'ok))
     (check-equal? (hash-ref r 'error_kind) "syntax"))

   (test-case "Returns valid JSON envelope on success"
     (define r (eval-rule-json "(+ 2 3)" (hash)))
     (check-true (hash-ref r 'ok))
     (check-equal? (hash-ref r 'result) 5)
     (check-equal? (hash-ref r 'type) "integer")
     (check-true (string? (jsexpr->string r))))))

(define failures (run-tests rule-engine-tests))
(exit (if (= failures 0) 0 1))
