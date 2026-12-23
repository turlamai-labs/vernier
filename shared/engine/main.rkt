#lang racket/base

;; Vernier engine — the typed API surface (glaze.rktd schema-module) and
;; the workbench session.
;;
;; Vernier is an XCP calibration workbench: an A2L file says what lives
;; in the ECU and how to display it, XCP reads and writes it. This slice
;; carries the demo ECU (synthetic model, in-process XCP slave), scalar /
;; curve / map editing with page switching and burn, and a DAQ stream
;; for the selected measurements. TCP/UDP transports land with their
;; slice (see docs/PRODUCT.md).
;;
;; Every string-bearing route takes `lang` ("en" | "zh"); string tables
;; live in ../i18n. Engine errors carry stable keys with the raw cause
;; in `detail`.

(require glaze
         glaze/api-macros
         glaze/types
         racket/async-channel
         racket/file
         racket/format
         racket/list
         racket/match
         racket/runtime-path
         "../i18n/en.rkt"
         (prefix-in zh: "../i18n/zh.rkt")
         "session.rkt"
         (only-in "updater.rkt" update-check! update-download! update-state)
         "xcp.rkt")

(provide api
         vernier-app-id
         app-version
         ;; read face for acceptance scripts (verify.rkt) and the agent
         ;; faces: the same procedures the routes call. Session state is
         ;; only touched on the engine worker, so callers go through
         ;; `engine` exactly like the routes do.
         engine
         current-session
         session-path
         open-a2l!
         connect-ecu!
         demo-a2l-file
         raise-vernier-error
         open-a2l
         model-summary
         measurements-json
         characteristics-json
         measurement-read
         characteristic-read
         characteristic-write!
         cal-page-get
         cal-page-set!
         cal-page-copy!
         cal-checksum
         daq-start!
         daq-stop!
         daq-poll
         (struct-out exn:fail:vernier)
         (struct-out exn:fail:xcp))

(define vernier-app-id "com.turlamai.vernier")
(define app-version "0.1.0")

;; The sample description as a plain string path for the agent faces
;; (a runtime-path does not survive re-export as an expression).
(define demo-a2l-file (path->string demo-a2l-path))

;; ---- string tables ----------------------------------------------------------

(define en-strings strings)
(define zh-strings zh:strings)

(define (strings-for lang)
  (if (equal? lang "zh") zh-strings en-strings))

(define (s lang key)
  (hash-ref (strings-for lang) key (hash-ref en-strings key (symbol->string key))))

(define (norm-lang lang)
  (if (equal? lang "zh") "zh" "en"))

;; Localized sentence for an update state snapshot (see the update routes).
;; Phase → i18n key; the available/downloaded phrases carry the version
;; and the staged installer path.
(define (update-phrase lang st)
  (define key
    (case (hash-ref st 'phase "idle")
      [("available") 'update-available]
      [("up-to-date") 'update-up-to-date]
      [("checking") 'update-checking]
      [("downloading") 'update-downloading]
      [("downloaded") 'update-downloaded]
      [("cancelled") 'update-cancelled]
      [("error") 'update-error]
      [else 'update-idle]))
  (define text (s lang key))
  (define version (hash-ref st 'availableVersion #f))
  (define path (hash-ref st 'downloadedPath #f))
  (cond
    [(and (eq? key 'update-available) (string? version))
     (format text version)]
    [(and (eq? key 'update-downloaded) (string? version))
     (format text version)]
    [(and (eq? key 'update-downloading) (string? version))
     (format text version)]
    [else text]))

;; ---- engine errors ------------------------------------------------------------

;; Route body wrapper: runs the body on the engine worker and translates
;; vernier errors into the `{ok: #f, blocked, error-key, error, detail}`
;; answer the UI expects.
(define (guard lang thunk)
  (with-handlers
      ([exn:fail:vernier?
        (lambda (e)
          (hasheq 'ok #f
                  'blocked #t
                  'error-key (exn:fail:vernier-key e)
                  'error (s lang (exn:fail:vernier-key e))
                  'detail (exn:fail:vernier-data e)))])
    (engine thunk)))

;; ---- session -------------------------------------------------------------------
;;
;; Every glaze request runs on a connection thread under a custodian that
;; the web server shuts down when the connection ends (a page navigation
;; aborts the fetch and the connection). Two consequences shape this
;; layer:
;;
;;   1. Threads raised inside a handler die with the connection. The
;;      virtual ECU and the master reader therefore live under a
;;      process-lifetime custodian (xcp.rkt engine-custodian), never
;;      under the request's.
;;   2. A handler killed while it holds a lock leaves the lock held
;;      forever (custodian shutdown does not unwind). No request thread
;;      ever holds a lock or talks XCP: it posts the work to ONE engine
;;      worker thread and waits for the reply with a timeout. A killed
;;      request merely drops its reply; the worker finishes the command
;;      and stays in protocol sync (XCP replies carry no sequence number,
;;      so a command abandoned mid-exchange would otherwise hand its
;;      answer to the next command).

(define state-box (box #f))

;; The worker's custodian is created at module instantiation (the program
;; start, on the main thread), so it outlives every request connection.
(define engine-custodian (make-custodian))
(define engine-requests (make-async-channel 256))

(define (engine-worker-loop)
  (let loop ()
    (define req (async-channel-get engine-requests))
    (match-define (list thunk reply) req)
    (define outcome
      (with-handlers ([exn:fail? (lambda (e) (cons 'error e))])
        (cons 'ok (thunk))))
    (async-channel-put reply outcome)
    (loop)))

(define engine-thread
  (parameterize ([current-custodian engine-custodian])
    (thread engine-worker-loop)))

(define DEFAULT-ENGINE-TIMEOUT-SECONDS 10.0)

;; Runs `thunk` on the engine worker; raises `exn:fail:xcp 'timeout`
;; when the worker does not answer within the timeout (a real ECU
;; transport stuck mid-command must not freeze the UI thread forever).
(define (engine thunk [timeout-s DEFAULT-ENGINE-TIMEOUT-SECONDS])
  (define reply (make-async-channel 1))
  (async-channel-put engine-requests (list thunk reply))
  (define v (sync/timeout timeout-s reply))
  (cond
    [(not v)
     (raise (make-exn:fail:xcp (format "vernier: engine did not answer within ~a s" timeout-s)
                               (current-continuation-marks) 'timeout "timeout"))]
    [(eq? (car v) 'ok) (cdr v)]
    [else (raise (cdr v))]))

;; One session per process: boot loads the demo description so the first
;; run has a story to tell (family pattern: sample boots with the app).
;; VERNIER_BOOT_A2L points the boot at another description file.
(define (boot-path)
  (define override (getenv "VERNIER_BOOT_A2L"))
  (if (and override (file-exists? override))
      override
      (path->string demo-a2l-path)))

;; Worker-side: the session is created lazily on the worker thread, so
;; its ECU and reader threads inherit the engine custodian.
(define (current-session)
  (or (unbox state-box)
      (let ([sess (open-a2l (boot-path))])
        (set-box! state-box sess)
        sess)))

(define (replace-session! sess)
  (define old (unbox state-box))
  (when old
    (close-session! old)
    ;; The old client's reader thread outlives its ECU otherwise.
    (with-handlers ([exn:fail? (lambda (_) (void))])
      (xcp-stop-reader! (session-client old))))
  (set-box! state-box sess)
  sess)

(define (resolve-a2l-path path)
  (define given (if (string? path) (string->path path) path))
  (define full (if (relative-path? given) (path->complete-path given) given))
  (unless (file-exists? full)
    (raise (exn:fail:vernier "vernier: file missing" (current-continuation-marks) 'err-file-missing (path->string full))))
  (path->string full))

(define (open-a2l! path)
  ;; Callers hand over strings (routes, agent faces); normalise to a path.
  (replace-session! (open-a2l (resolve-a2l-path path))))

;; Serves the description over XCP to the ECU at host:port, over UDP
;; (default) or TCP. The CONNECT handshake runs here, so a peer that
;; does not answer fails with a stable xcp error key (timeout for UDP,
;; connect for a refused TCP connection); the agent faces report both
;; as err-xcp.
(define (connect-ecu! path host port [transport "udp"])
  (unless (and (string? host) (positive? (string-length host)) (exact-positive-integer? port)
               (member transport '("udp" "tcp")))
    (raise (exn:fail:vernier "vernier: transport target" (current-continuation-marks) 'err-transport-target (list transport host port))))
  (replace-session!
   (if (equal? transport "udp")
       (open-a2l (resolve-a2l-path path) #:udp (list host port))
       (open-a2l (resolve-a2l-path path) #:tcp (list host port)))))

;; ---- typed routes ----------------------------------------------------------------

(define-api-routes api
  [(GET "api/health" #:returns (grecord "Health" "ok" GString
                                         "version" GString))
   (health)
   (hasheq 'ok #t 'version app-version)]

  [(POST "api/app/meta" #:returns GValue)
   (app-meta [lang GString "en"])
   (hasheq 'ok #t 'name (s (norm-lang lang) 'app-name) 'version app-version)]

  ;; ---- online update (engine routes; the UI entry follows the design
  ;; ---- prototype) --------------------------------------------------------
  ;; All three are non-blocking: check/download only reserve the operation
  ;; on the engine worker (the controller's worker inherits the process-
  ;; lifetime custodian, never a request connection's) and return the state
  ;; snapshot; the UI polls update-state. The snapshot's `phase` is idle |
  ;; checking | available | up-to-date | downloading | downloaded |
  ;; cancelled | error; `error` is a reason string or false. `phrase` is the
  ;; localized sentence for the current phase.
  [(POST "api/app/update-check" #:returns GValue)
   (app-update-check [lang GString "en"])
   (let ([st (engine (lambda () (update-check! app-version)))])
     (hasheq 'ok #t 'state st 'phrase (update-phrase (norm-lang lang) st)))]

  [(POST "api/app/update-download" #:returns GValue)
   (app-update-download [lang GString "en"])
   (let ([st (engine (lambda () (update-download! app-version)))])
     (hasheq 'ok #t 'state st 'phrase (update-phrase (norm-lang lang) st)))]

  [(POST "api/app/update-state" #:returns GValue)
   (app-update-state [lang GString "en"])
   (let ([st (engine (lambda () (update-state app-version)))])
     (hasheq 'ok #t 'state st 'phrase (update-phrase (norm-lang lang) st)))]

  [(POST "api/i18n/strings" #:returns GValue)
   (i18n-strings [lang GString "en"])
   (strings-for (norm-lang lang))]

  ;; ---- description -------------------------------------------------------
  [(POST "api/a2l/state" #:returns GValue)
   (a2l-state [lang GString "en"])
   (guard (norm-lang lang) (lambda () (model-summary (current-session))))]

  [(POST "api/a2l/open" #:returns GValue)
   (a2l-open [path GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (if (zero? (string-length path))
           (hasheq 'ok #t 'cancelled #t)
           (begin
             (open-a2l! path)
             (hasheq 'ok #t 'opened #t 'state (model-summary (current-session)))))))]

  [(POST "api/a2l/demo" #:returns GValue)
   (a2l-demo [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (open-a2l! (path->string demo-a2l-path))
       (hasheq 'ok #t 'opened #t 'state (model-summary (current-session)))))]

  ;; Connect the loaded description to a real ECU over XCP (udp or tcp).
  [(POST "api/ecu/connect" #:returns GValue)
   (ecu-connect [path GString ""] [host GString ""] [port GInt64 0] [lang GString "en"] [transport (goptional GString) 'null])
   (guard (norm-lang lang)
     (lambda ()
       (connect-ecu! (if (zero? (string-length path)) (path->string demo-a2l-path) path)
                     host port
                     (if (string? transport) transport "udp"))
       (hasheq 'ok #t 'connected #t 'state (model-summary (current-session)))))]

  ;; Back to the in-process virtual ECU for the loaded description.
  [(POST "api/ecu/disconnect" #:returns GValue)
   (ecu-disconnect [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (open-a2l! (session-path (current-session)))
       (hasheq 'ok #t 'connected #f 'state (model-summary (current-session)))))]

  [(POST "api/measurements" #:returns GValue)
   (measurements [lang GString "en"])
   (guard (norm-lang lang) (lambda () (measurements-json (current-session))))]

  [(POST "api/measurement/read" #:returns GValue)
   (measurement-get [name GString] [page GString "work"] [lang GString "en"])
   (guard (norm-lang lang) (lambda () (measurement-read (current-session) name page)))]

  [(POST "api/characteristics" #:returns GValue)
   (characteristics [lang GString "en"])
   (guard (norm-lang lang) (lambda () (characteristics-json (current-session))))]

  [(POST "api/characteristic/read" #:returns GValue)
   (characteristic-get [name GString] [page GString "work"] [lang GString "en"])
   (guard (norm-lang lang) (lambda () (characteristic-read (current-session) name page)))]

  [(POST "api/characteristic/write" #:returns GValue)
   (characteristic-set [name GString] [value GFloat64 0] [values (glist GFloat64) '()] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define r (characteristic-write! (current-session) name value (or values '())))
       (hash-set r 'state (characteristic-read (current-session) name))))]

  ;; ---- calibration pages -------------------------------------------------------
  [(POST "api/cal/page" #:returns GValue)
   (cal-page [lang GString "en"])
   (guard (norm-lang lang) (lambda () (cal-page-get (current-session))))]

  [(POST "api/cal/page/set" #:returns GValue)
   (cal-page-switch [segment GInt64 0] [page GInt64 0] [mode GInt64 1] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda () (cal-page-set! (current-session) segment page mode)))]

  [(POST "api/cal/copy" #:returns GValue)
   (cal-page-copy [srcSegment GInt64 0] [srcPage GInt64 0]
                  [dstSegment GInt64 1] [dstPage GInt64 0] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda () (cal-page-copy! (current-session) srcSegment srcPage dstSegment dstPage)))]

  [(POST "api/cal/checksum" #:returns GValue)
   (cal-checksum-route [name GString] [type GInt64 2] [page GString "work"] [lang GString "en"])
   (guard (norm-lang lang) (lambda () (cal-checksum (current-session) name type page)))]

  ;; ---- DAQ -----------------------------------------------------------------------
  [(POST "api/daq/start" #:returns GValue)
   (daq-start-route [names (glist GString) '()] [prescaler GInt64 10] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda () (daq-start! (current-session) (or names '()) (max 1 prescaler))))]

  [(POST "api/daq/stop" #:returns GValue)
   (daq-stop-route [lang GString "en"])
   (guard (norm-lang lang) (lambda () (daq-stop! (current-session))))]

  [(POST "api/daq/poll" #:returns GValue)
   (daq-poll-route [lang GString "en"])
   (guard (norm-lang lang) (lambda () (daq-poll (current-session))))])
