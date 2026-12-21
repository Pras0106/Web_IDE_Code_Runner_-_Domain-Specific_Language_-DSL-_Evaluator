#lang racket/base

;; =============================================================================
;; Web IDE — Sandboxed Racket Business Rule & Formula DSL Engine
;; =============================================================================
;; Provides a strictly whitelisted S-expression evaluator wrapped in
;; `racket/sandbox` time/memory limits (`call-with-limits`) with zero access
;; to filesystem, network, OS processes, dynamic `eval`, or Racket reader
;; extensions (`#lang`, `#reader`, compiled bytecode).
;; =============================================================================

(require json
         racket/exn
         racket/list
         racket/match
         racket/math
         racket/port
         racket/sandbox
         racket/string)

(provide eval-rule
         eval-rule-json
         default-timeout-sec
         default-memory-mb
         dsl-version
         (struct-out exn:fail:dsl-security)
         (struct-out exn:fail:dsl-syntax))

;; -----------------------------------------------------------------------------
;; Constants & Custom Exceptions
;; -----------------------------------------------------------------------------

(define dsl-version "racket-sandbox-dsl/1.0")
(define default-timeout-sec 3)
(define default-memory-mb 64)
(define max-timeout-sec 5)
(define max-memory-mb 128)
(define max-eval-depth 128)
(define max-eval-steps 50000)
(define max-exponent 10000)
(define max-collection-size 10000)

(struct exn:fail:dsl-security exn:fail () #:transparent)
(struct exn:fail:dsl-syntax exn:fail () #:transparent)

(define (raise-security msg)
  (raise (exn:fail:dsl-security msg (current-continuation-marks))))

(define (raise-syntax msg)
  (raise (exn:fail:dsl-syntax msg (current-continuation-marks))))

;; Explicit deny-list for clear, actionable security error messages.
;; Note: even symbols NOT in this list cannot execute arbitrary code because
;; the evaluator uses a strict whitelist and never calls Racket's `eval`.
(define blocked-identifiers
  (hasheq
   'system #t 'system* #t 'system/exit-code #t
   'process #t 'process* #t 'process/ports #t 'subprocess #t
   'file->string #t 'file->bytes #t 'file->lines #t 'file->list #t
   'open-input-file #t 'open-output-file #t 'call-with-input-file #t
   'call-with-output-file #t 'with-input-from-file #t 'with-output-to-file #t
   'delete-file #t 'rename-file-or-directory #t 'copy-file #t 'make-directory #t
   'directory-list #t 'find-files #t 'current-directory #t
   'tcp-connect #t 'tcp-listen #t 'tcp-accept #t
   'udp-open-socket #t 'udp-connect! #t 'udp-send #t
   'get-pure-port #t 'http-sendrecv #t
   'eval #t 'eval-syntax #t 'load #t 'load/use-compiled #t
   'require #t 'dynamic-require #t 'namespace-require #t 'local-require #t
   'make-evaluator #t 'make-module-evaluator #t 'make-namespace #t
   'getenv #t 'putenv #t 'environment-variables-ref #t
   'exit #t 'custodian-shutdown-all #t 'thread #t 'place #t
   'ffi-lib #t 'get-ffi-obj #t 'define-ffi-definer #t
   'unsafe-vector-ref #t 'unsafe-fx+ #t 'send #t 'new #t 'module #t))

(define (check-not-blocked! sym)
  (when (hash-has-key? blocked-identifiers sym)
    (raise-security
     (format "Blocked dangerous identifier: ~a" sym)))
  (define s (symbol->string sym))
  (when (or (string-prefix? s "unsafe-")
            (string-prefix? s "file->")
            (string-prefix? s "tcp-")
            (string-prefix? s "udp-")
            (string-prefix? s "#%"))
    (raise-security
     (format "Blocked restricted identifier prefix: ~a" sym))))

;; -----------------------------------------------------------------------------
;; Safe S-expression Reader
;; -----------------------------------------------------------------------------

(define (parse-rule-expr src)
  (unless (string? src)
    (raise-syntax "Rule expression must be a string"))
  (define trimmed (string-trim src))
  (when (string=? trimmed "")
    (raise-syntax "Rule expression cannot be empty"))
  (when (regexp-match? #px"(?m:^\\s*#lang\\b)" trimmed)
    (raise-security "#lang directives are not allowed in the DSL sandbox"))
  (when (regexp-match? #rx"#reader" trimmed)
    (raise-security "#reader macros are not allowed in the DSL sandbox"))
  (parameterize ([read-accept-reader #f]
                 [read-accept-lang #f]
                 [read-accept-compiled #f]
                 [read-accept-quasiquote #f]
                 [read-accept-bar-quote #f])
    (define in (open-input-string trimmed))
    (define expr
      (with-handlers ([exn:fail:read?
                       (lambda (e) (raise-syntax (exn-message e)))])
        (read in)))
    (when (eof-object? expr)
      (raise-syntax "Rule expression cannot be empty"))
    (define trailing
      (with-handlers ([exn:fail:read?
                       (lambda (e) (raise-syntax (exn-message e)))])
        (read in)))
    (unless (eof-object? trailing)
      (raise-syntax "Expected a single top-level DSL expression"))
    expr))

;; -----------------------------------------------------------------------------
;; Helpers for Context & Data Normalization
;; -----------------------------------------------------------------------------

(define (json-value-type v)
  (cond
    [(eq? v (json-null)) "null"]
    [(boolean? v) "boolean"]
    [(exact-integer? v) "integer"]
    [(number? v) "number"]
    [(string? v) "string"]
    [(list? v) "array"]
    [(hash? v) "object"]
    [else "unknown"]))

(define (normalize-json-value v)
  (cond
    [(eq? v (json-null)) 'null]
    [(eq? v 'null) 'null]
    [(boolean? v) v]
    [(real? v) v]
    [(string? v) v]
    [(list? v) (map normalize-json-value v)]
    [(hash? v)
     (for/hash ([(k val) (in-hash v)])
       (values (if (symbol? k) (symbol->string k) (format "~a" k))
               (normalize-json-value val)))]
    [else v]))

(define (to-jsexpr v)
  (cond
    [(eq? v 'null) (json-null)]
    [(eq? v (json-null)) (json-null)]
    [(boolean? v) v]
    [(exact-integer? v) v]
    [(real? v) (if (or (nan? v) (infinite? v)) (json-null) (exact->inexact v))]
    [(string? v) v]
    [(symbol? v) (symbol->string v)]
    [(list? v) (map to-jsexpr v)]
    [(hash? v)
     (for/hasheq ([(k val) (in-hash v)])
       (values (if (symbol? k) k (string->symbol (format "~a" k)))
               (to-jsexpr val)))]
    [else (format "~a" v)]))

(define (truthy? v)
  (not (or (eq? v #f) (eq? v 'null) (eq? v (json-null)))))

(define (ensure-number who v)
  (unless (real? v)
    (error who "expected a real number, got ~v" v))
  v)

(define (ensure-list who v)
  (unless (list? v)
    (error who "expected a list, got ~v" v))
  v)

(define (ensure-string who v)
  (unless (string? v)
    (error who "expected a string, got ~v" v))
  v)

(define (flatten-numeric-args who args)
  (cond
    [(null? args) (error who "expected at least one numeric argument")]
    [(and (= (length args) 1) (list? (car args)))
     (define xs (car args))
     (when (null? xs) (error who "expected a non-empty list"))
     (map (lambda (x) (ensure-number who x)) xs)]
    [else
     (map (lambda (x) (ensure-number who x)) args)]))

(define (hash-lookup-key h key)
  (cond
    [(not (hash? h)) (values #f #f)]
    [(hash-has-key? h key) (values (hash-ref h key) #t)]
    [(and (string? key) (hash-has-key? h (string->symbol key)))
     (values (hash-ref h (string->symbol key)) #t)]
    [(and (symbol? key) (hash-has-key? h (symbol->string key)))
     (values (hash-ref h (symbol->string key)) #t)]
    [else (values #f #f)]))

(define (lookup-dotted-path env sym)
  (define s (symbol->string sym))
  (cond
    [(hash-has-key? env s) (values (hash-ref env s) #t)]
    [(string-contains? s ".")
     (define parts (string-split s "."))
     (let loop ([cur env] [ps parts])
       (cond
         [(null? ps) (values cur #t)]
         [else
          (define-values (val found?) (hash-lookup-key cur (car ps)))
          (if found?
              (loop val (cdr ps))
              (values #f #f))]))]
    [else (values #f #f)]))

;; -----------------------------------------------------------------------------
;; Whitelisted Pure Built-in Functions
;; -----------------------------------------------------------------------------

(define (dsl-get args)
  (match args
    [(list obj key)
     (define-values (val found?) (hash-lookup-key obj key))
     (if found? val 'null)]
    [(list obj key default)
     (define-values (val found?) (hash-lookup-key obj key))
     (if found? val default)]
    [_ (error 'get "expected (get obj key [default])")]))

(define (dsl-get-in args)
  (match args
    [(list obj path) (dsl-get-in (list obj path 'null))]
    [(list obj path default)
     (unless (list? path)
       (error 'get-in "path must be a list of keys"))
     (let loop ([cur obj] [ps path])
       (cond
         [(null? ps) cur]
         [else
          (define-values (val found?) (hash-lookup-key cur (car ps)))
          (if found?
              (loop val (cdr ps))
              default)]))]
    [_ (error 'get-in "expected (get-in obj path-list [default])")]))

(define (dsl-has-key? args)
  (match args
    [(list obj key)
     (define-values (_ found?) (hash-lookup-key obj key))
     found?]
    [_ (error 'has-key? "expected (has-key? obj key)")]))

(define (dsl-obj args)
  (when (odd? (length args))
    (error 'obj "expected an even number of key/value arguments"))
  (let loop ([xs args] [acc (hash)])
    (if (null? xs)
        acc
        (let ([k (car xs)] [v (cadr xs)])
          (define kstr (if (symbol? k) (symbol->string k) (ensure-string 'obj k)))
          (loop (cddr xs) (hash-set acc kstr v))))))

(define (dsl-round-to args)
  (match args
    [(list x decimals)
     (ensure-number 'round-to x)
     (unless (and (exact-integer? decimals) (<= 0 decimals 12))
       (error 'round-to "decimals must be an integer between 0 and 12"))
     (define factor (expt 10 decimals))
     (/ (round (* x factor)) (exact->inexact factor))]
    [_ (error 'round-to "expected (round-to number decimals)")]))

(define (dsl-pct args)
  (match args
    [(list value percent)
     (ensure-number 'pct value)
     (ensure-number 'pct percent)
     (* value (/ percent 100.0))]
    [_ (error 'pct "expected (pct value percent)")]))

(define (dsl-pct-of args)
  (match args
    [(list part total)
     (ensure-number 'pct-of part)
     (ensure-number 'pct-of total)
     (when (zero? total)
       (error 'pct-of "division by zero"))
     (* (/ part (exact->inexact total)) 100.0)]
    [_ (error 'pct-of "expected (pct-of part total)")]))

(define (dsl-discount args)
  (match args
    [(list price rate)
     (ensure-number 'discount price)
     (ensure-number 'discount rate)
     (* price (- 1.0 (/ rate 100.0)))]
    [_ (error 'discount "expected (discount price rate-percent)")]))

(define (dsl-tax args)
  (match args
    [(list price rate)
     (ensure-number 'tax price)
     (ensure-number 'tax rate)
     (* price (/ rate 100.0))]
    [_ (error 'tax "expected (tax price rate-percent)")]))

(define (dsl-clamp args)
  (match args
    [(list x lo hi)
     (ensure-number 'clamp x)
     (ensure-number 'clamp lo)
     (ensure-number 'clamp hi)
     (max lo (min hi x))]
    [_ (error 'clamp "expected (clamp x min max)")]))

(define (dsl-between? args)
  (match args
    [(list x lo hi)
     (ensure-number 'between? x)
     (ensure-number 'between? lo)
     (ensure-number 'between? hi)
     (and (<= lo x) (<= x hi))]
    [_ (error 'between? "expected (between? x min max)")]))

(define (dsl-div args)
  (cond
    [(null? args) (error '/ "expected at least one argument")]
    [(= (length args) 1)
     (define x (ensure-number '/ (car args)))
     (when (zero? x) (error '/ "division by zero"))
     (/ 1.0 x)]
    [else
     (define head (ensure-number '/ (car args)))
     (for/fold ([acc head]) ([x (in-list (cdr args))])
       (ensure-number '/ x)
       (when (zero? x) (error '/ "division by zero"))
       (/ acc x))]))

(define (dsl-expt args)
  (match args
    [(list base exp)
     (ensure-number 'expt base)
     (ensure-number 'expt exp)
     (when (> (abs exp) max-exponent)
       (error 'expt "exponent exceeds safe limit (~a)" max-exponent))
     (expt base exp)]
    [_ (error 'expt "expected (expt base exponent)")]))

(define (make-numeric-cmp who pred)
  (lambda (args)
    (when (< (length args) 2)
      (error who "expected at least 2 arguments"))
    (for ([x (in-list args)]) (ensure-number who x))
    (apply pred args)))

(define builtins
  (hasheq
   ;; Arithmetic
   '+ (lambda (args) (apply + (map (lambda (x) (ensure-number '+ x)) args)))
   '- (lambda (args)
        (when (null? args) (error '- "expected at least one argument"))
        (apply - (map (lambda (x) (ensure-number '- x)) args)))
   '* (lambda (args) (apply * (map (lambda (x) (ensure-number '* x)) args)))
   '/ dsl-div
   'mod (lambda (args)
          (match args
            [(list a b)
             (ensure-number 'mod a)
             (ensure-number 'mod b)
             (when (zero? b) (error 'mod "division by zero"))
             (modulo a b)]
            [_ (error 'mod "expected 2 arguments")]))
   'modulo (lambda (args)
             (match args
               [(list a b)
                (ensure-number 'modulo a)
                (ensure-number 'modulo b)
                (when (zero? b) (error 'modulo "division by zero"))
                (modulo a b)]
               [_ (error 'modulo "expected 2 arguments")]))
   'quotient (lambda (args)
               (match args
                 [(list a b)
                  (when (zero? b) (error 'quotient "division by zero"))
                  (quotient a b)]
                 [_ (error 'quotient "expected 2 arguments")]))
   'abs (lambda (args) (match args [(list x) (abs (ensure-number 'abs x))] [_ (error 'abs "expected 1 argument")]))
   'round (lambda (args) (match args [(list x) (round (ensure-number 'round x))] [_ (error 'round "expected 1 argument")]))
   'floor (lambda (args) (match args [(list x) (floor (ensure-number 'floor x))] [_ (error 'floor "expected 1 argument")]))
   'ceiling (lambda (args) (match args [(list x) (ceiling (ensure-number 'ceiling x))] [_ (error 'ceiling "expected 1 argument")]))
   'ceil (lambda (args) (match args [(list x) (ceiling (ensure-number 'ceil x))] [_ (error 'ceil "expected 1 argument")]))
   'sqrt (lambda (args)
           (match args
             [(list x)
              (ensure-number 'sqrt x)
              (when (< x 0) (error 'sqrt "cannot take square root of negative number"))
              (sqrt x)]
             [_ (error 'sqrt "expected 1 argument")]))
   'expt dsl-expt
   'pow dsl-expt
   'clamp dsl-clamp
   'round-to dsl-round-to

   ;; Comparisons & Predicates
   '= (lambda (args)
        (match args
          [(list a b) (equal? a b)]
          [_ (error '= "expected 2 arguments")]))
   '== (lambda (args)
         (match args
           [(list a b)
            (if (and (real? a) (real? b)) (= a b) (equal? a b))]
           [_ (error '== "expected 2 arguments")]))
   '!= (lambda (args)
         (match args
           [(list a b)
            (not (if (and (real? a) (real? b)) (= a b) (equal? a b)))]
           [_ (error '!= "expected 2 arguments")]))
   '/= (lambda (args)
         (match args
           [(list a b)
            (not (if (and (real? a) (real? b)) (= a b) (equal? a b)))]
           [_ (error '/= "expected 2 arguments")]))
   '< (make-numeric-cmp '< <)
   '<= (make-numeric-cmp '<= <=)
   '> (make-numeric-cmp '> >)
   '>= (make-numeric-cmp '>= >=)
   'equal? (lambda (args) (match args [(list a b) (equal? a b)] [_ (error 'equal? "expected 2 arguments")]))
   'not (lambda (args) (match args [(list x) (not (truthy? x))] [_ (error 'not "expected 1 argument")]))
   'between? dsl-between?
   'null? (lambda (args) (match args [(list x) (or (eq? x 'null) (eq? x (json-null)))] [_ (error 'null? "expected 1 argument")]))
   'number? (lambda (args) (match args [(list x) (real? x)] [_ (error 'number? "expected 1 argument")]))
   'string? (lambda (args) (match args [(list x) (string? x)] [_ (error 'string? "expected 1 argument")]))
   'boolean? (lambda (args) (match args [(list x) (boolean? x)] [_ (error 'boolean? "expected 1 argument")]))
   'list? (lambda (args) (match args [(list x) (list? x)] [_ (error 'list? "expected 1 argument")]))
   'empty? (lambda (args)
             (match args
               [(list x) (cond [(list? x) (null? x)] [(string? x) (string=? x "")] [else #f])]
               [_ (error 'empty? "expected 1 argument")]))

   ;; Aggregation & Financial
   'sum (lambda (args) (for/sum ([x (in-list (flatten-numeric-args 'sum args))]) x))
   'avg (lambda (args)
          (define xs (flatten-numeric-args 'avg args))
          (/ (for/sum ([x (in-list xs)]) x) (exact->inexact (length xs))))
   'min (lambda (args) (apply min (flatten-numeric-args 'min args)))
   'max (lambda (args) (apply max (flatten-numeric-args 'max args)))
   'pct dsl-pct
   'pct-of dsl-pct-of
   'discount dsl-discount
   'tax dsl-tax

   ;; Lists & Collections
   'list (lambda (args)
           (when (> (length args) max-collection-size)
             (error 'list "collection exceeds maximum size (~a)" max-collection-size))
           args)
   'count (lambda (args)
            (match args
              [(list x) (if (string? x) (string-length x) (length (ensure-list 'count x)))]
              [_ (error 'count "expected 1 argument")]))
   'length (lambda (args) (match args [(list x) (length (ensure-list 'length x))] [_ (error 'length "expected 1 argument")]))
   'len (lambda (args)
          (match args
            [(list x) (if (string? x) (string-length x) (length (ensure-list 'len x)))]
            [_ (error 'len "expected 1 argument")]))
   'first (lambda (args)
            (match args
              [(list x)
               (define xs (ensure-list 'first x))
               (if (null? xs) 'null (car xs))]
              [_ (error 'first "expected 1 argument")]))
   'last (lambda (args)
           (match args
             [(list x)
              (define xs (ensure-list 'last x))
              (if (null? xs) 'null (last xs))]
             [_ (error 'last "expected 1 argument")]))
   'nth (lambda (args)
          (match args
            [(list x idx)
             (define xs (ensure-list 'nth x))
             (unless (and (exact-integer? idx) (>= idx 0) (< idx (length xs)))
               (error 'nth "index out of bounds: ~a" idx))
             (list-ref xs idx)]
            [_ (error 'nth "expected (nth list index)")]))
   'member? (lambda (args)
              (match args
                [(list item xs) (not (not (member item (ensure-list 'member? xs))))]
                [_ (error 'member? "expected (member? item list)")]))
   'contains? (lambda (args)
                (match args
                  [(list haystack needle)
                   (cond
                     [(string? haystack) (string-contains? haystack (ensure-string 'contains? needle))]
                     [(list? haystack) (not (not (member needle haystack)))]
                     [(hash? haystack)
                      (define-values (_ found?) (hash-lookup-key haystack needle))
                      found?]
                     [else (error 'contains? "expected string, list, or object")])]
                  [_ (error 'contains? "expected (contains? container value)")]))

   ;; Strings
   'str (lambda (args) (apply string-append (map (lambda (x) (if (string? x) x (format "~a" x))) args)))
   'string-append (lambda (args) (apply string-append (map (lambda (x) (ensure-string 'string-append x)) args)))
   'string-length (lambda (args) (match args [(list s) (string-length (ensure-string 'string-length s))] [_ (error 'string-length "expected 1 argument")]))
   'upper (lambda (args) (match args [(list s) (string-upcase (ensure-string 'upper s))] [_ (error 'upper "expected 1 argument")]))
   'lower (lambda (args) (match args [(list s) (string-downcase (ensure-string 'lower s))] [_ (error 'lower "expected 1 argument")]))
   'trim (lambda (args) (match args [(list s) (string-trim (ensure-string 'trim s))] [_ (error 'trim "expected 1 argument")]))
   'starts-with? (lambda (args)
                   (match args
                     [(list s prefix) (string-prefix? (ensure-string 'starts-with? s)
                                                      (ensure-string 'starts-with? prefix))]
                     [_ (error 'starts-with? "expected (starts-with? str prefix)")]))
   'ends-with? (lambda (args)
                 (match args
                   [(list s suffix) (string-suffix? (ensure-string 'ends-with? s)
                                                    (ensure-string 'ends-with? suffix))]
                   [_ (error 'ends-with? "expected (ends-with? str suffix)")]))

   ;; JSON Object Helpers
   'get dsl-get
   'get-in dsl-get-in
   'has-key? dsl-has-key?
   'obj dsl-obj))

;; -----------------------------------------------------------------------------
;; Strict AST Evaluator (No `eval`, Bounded Depth & Steps)
;; -----------------------------------------------------------------------------

(define (safe-datum? d)
  (cond
    [(or (real? d) (string? d) (boolean? d) (symbol? d) (null? d)) #t]
    [(list? d) (andmap safe-datum? d)]
    [else #f]))

(define (eval-ast expr env depth step-box)
  (when (> depth max-eval-depth)
    (error 'dsl "maximum nesting depth exceeded (~a)" max-eval-depth))
  (define steps (add1 (unbox step-box)))
  (set-box! step-box steps)
  (when (> steps max-eval-steps)
    (error 'dsl "maximum evaluation steps exceeded (~a)" max-eval-steps))

  (cond
    ;; Literals
    [(or (real? expr) (string? expr) (boolean? expr)) expr]

    ;; Symbols (constants, context lookup, dotted path lookup)
    [(symbol? expr)
     (check-not-blocked! expr)
     (cond
       [(or (eq? expr 'true)) #t]
       [(or (eq? expr 'false)) #f]
       [(or (eq? expr 'null) (eq? expr 'nil)) 'null]
       [(eq? expr 'else) #t]
       [else
        (define-values (val found?) (lookup-dotted-path env expr))
        (if found?
            val
            (error 'dsl "undefined variable: ~a" expr))])]

    ;; Empty list literal
    [(null? expr) '()]

    ;; Compound forms
    [(pair? expr)
     (unless (list? expr)
       (raise-syntax (format "Improper list syntax is not allowed: ~v" expr)))
     (define head (car expr))
     (define tail (cdr expr))
     (unless (symbol? head)
       (raise-syntax (format "Operator position must be a symbol, got ~v" head)))
     (check-not-blocked! head)

     (case head
       ;; (quote datum)
       [(quote)
        (unless (= (length tail) 1)
          (raise-syntax "quote expects exactly 1 argument"))
        (define d (car tail))
        (unless (safe-datum? d)
          (raise-security "unsafe quoted datum"))
        d]

       ;; (if cond then else)
       [(if)
        (unless (= (length tail) 3)
          (raise-syntax "if expects 3 arguments: (if test then else)"))
        (if (truthy? (eval-ast (first tail) env (add1 depth) step-box))
            (eval-ast (second tail) env (add1 depth) step-box)
            (eval-ast (third tail) env (add1 depth) step-box))]

       ;; (when test body ...)
       [(when)
        (when (< (length tail) 2)
          (raise-syntax "when expects (when test body ...)"))
        (if (truthy? (eval-ast (car tail) env (add1 depth) step-box))
            (eval-seq (cdr tail) env (add1 depth) step-box)
            'null)]

       ;; (unless test body ...)
       [(unless)
        (when (< (length tail) 2)
          (raise-syntax "unless expects (unless test body ...)"))
        (if (not (truthy? (eval-ast (car tail) env (add1 depth) step-box)))
            (eval-seq (cdr tail) env (add1 depth) step-box)
            'null)]

       ;; (cond [test expr ...] ... [else expr ...])
       [(cond)
        (let loop ([clauses tail])
          (cond
            [(null? clauses) 'null]
            [else
             (define clause (car clauses))
             (unless (and (list? clause) (>= (length clause) 2))
               (raise-syntax "cond clause must be (test expr ...)"))
             (define test-expr (car clause))
             (if (or (eq? test-expr 'else)
                     (truthy? (eval-ast test-expr env (add1 depth) step-box)))
                 (eval-seq (cdr clause) env (add1 depth) step-box)
                 (loop (cdr clauses)))]))]

       ;; (case expr [(val ...) result ...] ... [else result ...])
       [(case)
        (when (< (length tail) 2)
          (raise-syntax "case expects (case expr [(val ...) result ...] ...)"))
        (define target (eval-ast (car tail) env (add1 depth) step-box))
        (let loop ([clauses (cdr tail)])
          (cond
            [(null? clauses) 'null]
            [else
             (define clause (car clauses))
             (unless (and (list? clause) (>= (length clause) 2))
               (raise-syntax "case clause must be ((val ...) expr ...)"))
             (define pat (car clause))
             (cond
               [(eq? pat 'else) (eval-seq (cdr clause) env (add1 depth) step-box)]
               [(and (list? pat) (member target pat))
                (eval-seq (cdr clause) env (add1 depth) step-box)]
               [else (loop (cdr clauses))])]))]

       ;; Short-circuiting (and expr ...)
       [(and)
        (let loop ([xs tail] [last-val #t])
          (if (null? xs)
              last-val
              (let ([v (eval-ast (car xs) env (add1 depth) step-box)])
                (if (truthy? v)
                    (loop (cdr xs) v)
                    #f))))]

       ;; Short-circuiting (or expr ...)
       [(or)
        (let loop ([xs tail])
          (if (null? xs)
              #f
              (let ([v (eval-ast (car xs) env (add1 depth) step-box)])
                (if (truthy? v)
                    v
                    (loop (cdr xs))))))]

       ;; (let ([var expr] ...) body ...)
       [(let)
        (when (< (length tail) 2)
          (raise-syntax "let expects (let ([var expr] ...) body ...)"))
        (define bindings (car tail))
        (unless (list? bindings)
          (raise-syntax "let bindings must be a list"))
        (define new-env
          (for/fold ([e env]) ([b (in-list bindings)])
            (unless (and (list? b) (= (length b) 2) (symbol? (car b)))
              (raise-syntax "each let binding must be (var expr)"))
            (define var (car b))
            (check-not-blocked! var)
            (define val (eval-ast (cadr b) env (add1 depth) step-box))
            (hash-set e (symbol->string var) val)))
        (eval-seq (cdr tail) new-env (add1 depth) step-box)]

       ;; (let* ([var expr] ...) body ...)
       [(let*)
        (when (< (length tail) 2)
          (raise-syntax "let* expects (let* ([var expr] ...) body ...)"))
        (define bindings (car tail))
        (unless (list? bindings)
          (raise-syntax "let* bindings must be a list"))
        (define new-env
          (for/fold ([e env]) ([b (in-list bindings)])
            (unless (and (list? b) (= (length b) 2) (symbol? (car b)))
              (raise-syntax "each let* binding must be (var expr)"))
            (define var (car b))
            (check-not-blocked! var)
            (define val (eval-ast (cadr b) e (add1 depth) step-box))
            (hash-set e (symbol->string var) val)))
        (eval-seq (cdr tail) new-env (add1 depth) step-box)]

       ;; (begin expr ...)
       [(begin)
        (when (null? tail)
          (raise-syntax "begin expects at least one expression"))
        (eval-seq tail env (add1 depth) step-box)]

       ;; Whitelisted built-in function application
       [else
        (define fn (hash-ref builtins head #f))
        (unless fn
          (raise-security
           (format "Unknown or disallowed function: ~a" head)))
        (define evaled-args
          (map (lambda (arg) (eval-ast arg env (add1 depth) step-box)) tail))
        (fn evaled-args)])]

    [else
     (raise-syntax (format "Unsupported DSL datum: ~v" expr))]))

(define (eval-seq exprs env depth step-box)
  (let loop ([xs exprs] [res 'null])
    (if (null? xs)
        res
        (loop (cdr xs) (eval-ast (car xs) env depth step-box)))))

;; -----------------------------------------------------------------------------
;; Public Evaluation API (Wrapped in racket/sandbox call-with-limits)
;; -----------------------------------------------------------------------------

(define (clamp-limit val default max-val)
  (cond
    [(not (real? val)) default]
    [(<= val 0) default]
    [else (min val max-val)]))

(define (eval-rule rule-src
                   [context-hash (hash)]
                   #:timeout-sec [timeout-sec default-timeout-sec]
                   #:memory-mb [memory-mb default-memory-mb])
  (define eff-timeout (clamp-limit timeout-sec default-timeout-sec max-timeout-sec))
  (define eff-memory (clamp-limit memory-mb default-memory-mb max-memory-mb))
  (define env (normalize-json-value (if (hash? context-hash) context-hash (hash))))
  (define ast (parse-rule-expr rule-src))
  (define step-box (box 0))
  (call-with-limits
   eff-timeout
   eff-memory
   (lambda ()
     (eval-ast ast env 0 step-box))))

(define (eval-rule-json rule-src
                        [context-hash (hash)]
                        #:timeout-sec [timeout-sec default-timeout-sec]
                        #:memory-mb [memory-mb default-memory-mb])
  (define start-ms (current-inexact-milliseconds))
  (define (elapsed-ms)
    (inexact->exact (round (- (current-inexact-milliseconds) start-ms))))
  (with-handlers
      ([exn:fail:dsl-security?
        (lambda (e)
          (hasheq 'ok #f
                  'error (exn-message e)
                  'error_kind "security"
                  'duration_ms (elapsed-ms)
                  'engine dsl-version))]
       [exn:fail:dsl-syntax?
        (lambda (e)
          (hasheq 'ok #f
                  'error (exn-message e)
                  'error_kind "syntax"
                  'duration_ms (elapsed-ms)
                  'engine dsl-version))]
       [exn:fail:resource?
        (lambda (e)
          (define res (exn:fail:resource-resource e))
          (define kind (if (eq? res 'memory) "memory" "timeout"))
          (hasheq 'ok #f
                  'error (format "Sandbox ~a limit exceeded (~a)"
                                 kind
                                 (exn-message e))
                  'error_kind kind
                  'duration_ms (elapsed-ms)
                  'engine dsl-version))]
       [exn:fail?
        (lambda (e)
          (hasheq 'ok #f
                  'error (exn-message e)
                  'error_kind "runtime"
                  'duration_ms (elapsed-ms)
                  'engine dsl-version))])
    (define raw-result
      (eval-rule rule-src context-hash
                 #:timeout-sec timeout-sec
                 #:memory-mb memory-mb))
    (define jres (to-jsexpr raw-result))
    (hasheq 'ok #t
            'result jres
            'type (json-value-type jres)
            'duration_ms (elapsed-ms)
            'engine dsl-version)))

;; -----------------------------------------------------------------------------
;; CLI Entrypoint (Supports flags OR JSON payload on stdin)
;; -----------------------------------------------------------------------------

(module+ main
  (define rule-arg #f)
  (define context-arg "{}")
  (define timeout-arg default-timeout-sec)
  (define memory-arg default-memory-mb)

  (define argv (vector->list (current-command-line-arguments)))
  (let loop ([args argv])
    (match args
      ['() (void)]
      [(cons "--rule" (cons val rest))
       (set! rule-arg val)
       (loop rest)]
      [(cons "--code" (cons val rest))
       (set! rule-arg val)
       (loop rest)]
      [(cons "--context" (cons val rest))
       (set! context-arg val)
       (loop rest)]
      [(cons "--timeout" (cons val rest))
       (set! timeout-arg (or (string->number val) default-timeout-sec))
       (loop rest)]
      [(cons "--memory" (cons val rest))
       (set! memory-arg (or (string->number val) default-memory-mb))
       (loop rest)]
      [(cons other _)
       (write-json (hasheq 'ok #f
                           'error (format "Unknown CLI argument: ~a" other)
                           'error_kind "syntax"
                           'duration_ms 0
                           'engine dsl-version))
       (newline)
       (exit 2)]))

  (define response
    (if rule-arg
        (with-handlers ([exn:fail?
                         (lambda (e)
                           (hasheq 'ok #f
                                   'error (format "Invalid context JSON: ~a" (exn-message e))
                                   'error_kind "syntax"
                                   'duration_ms 0
                                   'engine dsl-version))])
          (define ctx (string->jsexpr context-arg))
          (eval-rule-json rule-arg
                          (if (hash? ctx) ctx (hash))
                          #:timeout-sec timeout-arg
                          #:memory-mb memory-arg))
        ;; Read JSON request from stdin: { "rule": "...", "context": {...}, "timeout_sec": 3, "memory_mb": 64 }
        (with-handlers ([exn:fail?
                         (lambda (e)
                           (hasheq 'ok #f
                                   'error (format "Invalid stdin JSON payload: ~a" (exn-message e))
                                   'error_kind "syntax"
                                   'duration_ms 0
                                   'engine dsl-version))])
          (define payload (read-json (current-input-port)))
          (unless (hash? payload)
            (error 'cli "stdin payload must be a JSON object"))
          (define rule-str (hash-ref payload 'rule ""))
          (define ctx (hash-ref payload 'context (hash)))
          (define t (hash-ref payload 'timeout_sec timeout-arg))
          (define m (hash-ref payload 'memory_mb memory-arg))
          (eval-rule-json rule-str
                          (if (hash? ctx) ctx (hash))
                          #:timeout-sec t
                          #:memory-mb m))))

  (write-json response)
  (newline)
  (exit (if (hash-ref response 'ok #f) 0 1)))
