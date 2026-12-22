#lang racket/base

;; Vernier agent face — the operation table both agent surfaces share.
;; `app/cli.rkt` (headless, one operation per process) and `app/mcp.rkt`
;; (MCP stdio server) call the SAME engine procedures the GUI routes
;; drive: one engine, one truth. Every operation answers a jsexpr with
;; `ok`; failures answer `ok: #f` with a stable `error-key` (a JSON
;; string) and the raw cause in `detail`, never an exception across the
;; boundary.

(require json
         racket/list
         racket/string
         "../shared/engine/main.rkt")

(provide face-ops
         face-call
         arg-str
         arg-int
         arg-num
         arg-nums)

;; ---- argument helpers --------------------------------------------------------

(define (arg-ref args key)
  (hash-ref args (string->symbol key)
            (lambda () (hash-ref args key #f))))

(define (arg-str args key [default ""])
  (define v (arg-ref args key))
  (if (string? v) v default))

(define (arg-int args key [default 0])
  (define v (arg-ref args key))
  (cond [(exact-integer? v) v]
        [(and (real? v) (= v (floor v))) (inexact->exact (floor v))]
        [(string? v) (or (string->number v) default)]
        [else default]))

(define (arg-num args key [default 0])
  (define v (arg-ref args key))
  (cond [(real? v) v]
        [(string? v) (or (string->number v) default)]
        [else default]))

(define (arg-nums args key [default '()])
  (define v (arg-ref args key))
  (cond [(list? v) (filter real? (map (lambda (x) (if (real? x) x (and (string? x) (string->number x)))) v))]
        [(string? v) (filter real? (map string->number (string-split v ",")))]
        [else default]))

;; ---- operations ----------------------------------------------------------------
;;
;; Each operation runs its body on the engine worker (the session is only
;; touched there). The `lang` argument selects the error language.

(define (with-session f)
  (lambda (args)
    (engine (lambda () (f (current-session) args)))))

;; Keys are strings compared with equal? — operation names come in from
;; argv / JSON and are never `eq?` to the literals here.
(define face-ops
  (hash
   "a2l_state" (with-session (lambda (s _a) (model-summary s)))
   "a2l_demo" (lambda (_args)
                (engine (lambda () (open-a2l! demo-a2l-file) (model-summary (current-session)))))
   "a2l_open" (lambda (args)
                (define path (arg-str args "path"))
                (if (zero? (string-length path))
                    (raise-vernier-error 'err-file-missing #:detail "path")
                    (engine (lambda () (open-a2l! path) (model-summary (current-session))))))
   "ecu_connect" (lambda (args)
                   (define host (arg-str args "host"))
                   (define port (arg-int args "port"))
                   (define path (arg-str args "path"))
                   (engine (lambda ()
                             (connect-ecu! (if (zero? (string-length path)) demo-a2l-file path)
                                           host port (arg-str args "transport" "udp"))
                             (model-summary (current-session)))))
   "ecu_disconnect" (lambda (_args)
                      (engine (lambda ()
                                (open-a2l! (session-path (current-session)))
                                (model-summary (current-session)))))
   "measurements" (with-session (lambda (s _a) (measurements-json s)))
   "measurement_read" (with-session
                       (lambda (s a) (measurement-read s (arg-str a "name") (arg-str a "page" "work"))))
   "characteristics" (with-session (lambda (s _a) (characteristics-json s)))
   "characteristic_read" (with-session
                          (lambda (s a) (characteristic-read s (arg-str a "name") (arg-str a "page" "work"))))
   "characteristic_write" (with-session
                          (lambda (s a)
                            (define name (arg-str a "name"))
                            (define values (arg-nums a "values"))
                            (define r (characteristic-write! s name (if (null? values) (arg-num a "value") 0) values))
                            (hash-set r 'state (characteristic-read s name))))
   "cal_page" (with-session (lambda (s _a) (cal-page-get s)))
   "cal_copy" (with-session
               (lambda (s a)
                 (cal-page-copy! s (arg-int a "srcSegment" 0) (arg-int a "srcPage" 0)
                                 (arg-int a "dstSegment" 1) (arg-int a "dstPage" 0))))
   "cal_checksum" (with-session
                   (lambda (s a)
                     (cal-checksum s (arg-str a "name") (arg-int a "type" 2) (arg-str a "page" "work"))))
   "daq_start" (with-session
                (lambda (s a)
                  (define names (filter string?
                                       (let ([v (arg-ref a "names")])
                                         (cond [(list? v) (filter string? v)]
                                               [(string? v) (string-split v ",")]
                                               [else '()]))))
                  (daq-start! s names (arg-int a "prescaler" 10))))
   "daq_poll" (with-session (lambda (s _a) (daq-poll s)))
   "daq_stop" (with-session (lambda (s _a) (daq-stop! s)))))

(define (sorted-ops)
  (sort (hash-keys face-ops) string<?))

;; ---- boundary -------------------------------------------------------------

;; jsexpr-safe: symbols become strings (an error-key or a page name is
;; meaningful text at the boundary, never a Racket value).
(define (json-safe v)
  (cond
    [(symbol? v) (symbol->string v)]
    [(hash? v) (for/hasheq ([(k x) (in-hash v)]) (values k (json-safe x)))]
    [(pair? v) (map json-safe v)]
    [(void? v) (hasheq)]
    [else v]))

(define (err-key->string k)
  (if (symbol? k) (string-append (string-trim (symbol->string k) #px"^:*") "") "err-internal"))

(define (face-call name args)
  (define op (hash-ref face-ops name #f))
  (cond
    [(not op)
     (hasheq 'ok #f 'error-key "err-unknown-op" 'error "unknown operation"
             'detail (sorted-ops))]
    [else
     (with-handlers
         ([exn:fail:vernier?
           (lambda (e)
             (hasheq 'ok #f
                     'error-key (err-key->string (exn:fail:vernier-key e))
                     'error (exn-message e)
                     'detail (exn:fail:vernier-data e)))]
          [exn:fail:xcp?
           (lambda (e)
             (hasheq 'ok #f 'error-key "err-xcp"
                     'error (format "xcp error ~a (~a)" (exn:fail:xcp-code e) (exn:fail:xcp-name e))
                     'detail (exn-message e)))]
          [exn:fail?
           (lambda (e)
             (hasheq 'ok #f 'error-key "err-internal" 'error (exn-message e) 'detail #f))])
       (define result (op args))
       (hasheq 'ok #t 'result (json-safe result)))]))
