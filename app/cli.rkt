#lang racket/base

;; Vernier headless CLI — one operation per process over the same engine
;; the desktop workbench drives (app/face.rkt). Deterministic JSON on
;; stdout, exit code 0 on ok and 1 on failure (the error payload still
;; prints, so a caller can read the stable key and detail).
;;
;;   racket app/cli.rkt <operation> [key=value | --key value ...]
;;   racket app/cli.rkt --help
;;
;; Values parse as numbers when they look like numbers; lists (names,
;; values) are comma-separated. The virtual ECU boots with the demo
;; description unless a2l_open replaces it; set VERNIER_BOOT_A2L to
;; boot with another description.

(require json
         racket/cmdline
         racket/string
         "face.rkt")

(define (parse-value s)
  (define n (string->number s))
  (if n n s))

(define (parse-args lst)
  (let loop ([lst lst] [acc (hasheq)])
    (cond
      [(null? lst) acc]
      [(string-prefix? (car lst) "--")
       (define key (substring (car lst) 2))
       (if (null? (cdr lst))
           (loop (cdr lst) (hash-set acc (string->symbol key) #t))
           (loop (cddr lst) (hash-set acc (string->symbol key) (parse-value (cadr lst)))))]
      [else
       (define m (regexp-match #px"^([^=]+)=(.*)$" (car lst)))
       (if m
           (loop (cdr lst) (hash-set acc (string->symbol (cadr m)) (parse-value (caddr m))))
           (loop (cdr lst) (hash-set acc (string->symbol (car lst)) #t)))])))

(module+ main
  (define op #f)
  (define extra '())
  (command-line
   #:args args
   (unless (null? args)
     (set! op (car args))
     (set! extra (parse-args (cdr args)))))
  (cond
    [(or (not op) (equal? op "--help") (equal? op "help"))
     (printf "usage: racket app/cli.rkt <operation> [key=value | --key value ...]\n")
     (printf "operations:\n")
     (for ([name (in-list (sort (hash-keys face-ops) string<?))])
       (printf "  ~a\n" name))
     (printf "examples:\n")
     (printf "  racket app/cli.rkt a2l_demo\n")
     (printf "  racket app/cli.rkt characteristic_write name=Demo.gain value=2.0\n")
     (printf "  racket app/cli.rkt daq_start names=Demo.rpm,Demo.torque prescaler=10\n")
     (printf "  racket app/cli.rkt daq_poll\n")
     (exit (if op 0 1))]
    [else
     (define result (face-call op extra))
     (write-json result)
     (newline)
     (flush-output)
     (exit (if (hash-ref result 'ok #f) 0 1))]))

(module+ test
  (require rackunit)
  ;; The contract in process: ok answers carry the result; failures carry
  ;; a stable string key and never throw across the boundary.
  (define ok (face-call "a2l_demo" (hasheq)))
  (check-true (hash-ref ok 'ok))
  (check-equal? (hash-ref (hash-ref ok 'result) 'module) "DemoECU")
  (define written (face-call "characteristic_write" (hasheq 'name "Demo.gain" 'value 2.5)))
  (check-true (hash-ref written 'ok))
  (define gain (hash-ref (hash-ref written 'result) 'state))
  (check-equal? (hash-ref (car (car (hash-ref gain 'cells))) 'raw) 250)
  (define bad (face-call "characteristic_write" (hasheq 'name "Demo.nope" 'value 1)))
  (check-false (hash-ref bad 'ok))
  (check-equal? (hash-ref bad 'error-key) "err-unknown-characteristic")
  (define unknown (face-call "nope" (hasheq)))
  (check-false (hash-ref unknown 'ok))
  (check-equal? (hash-ref unknown 'error-key) "err-unknown-op")
  (define daq (face-call "daq_start" (hasheq 'names "Demo.rpm,Demo.torque" 'prescaler 5)))
  (check-true (hash-ref daq 'ok))
  (sleep 0.1)
  (define polled (face-call "daq_poll" (hasheq)))
  (check-true (hash-ref polled 'ok))
  (check-true (pair? (hash-ref (hash-ref polled 'result) 'frames)))
  (check-true (hash-ref (face-call "daq_stop" (hasheq)) 'ok)))
