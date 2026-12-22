#lang racket/base

;; Vernier's agent operation table (#6): the one contract the command line
;; and the MCP server are generated from (keel/cli, mcp-stdio). Every
;; operation is a thin adapter over the engine procedures the GUI routes
;; drive; session state is only touched on the engine worker, so each
;; handler runs its body through `engine`.
;;
;; Results are Keel app-values: engine hashes carry symbol keys, so the
;; boundary converts keys and symbols to strings. The rich description
;; and read results (A2L state, measurements, values, DAQ frames) are
;; typed as Value for now; the small results are typed records.
;;
;; The CLI takes list arguments as comma-separated text (names=A,B) so
;; shells on every platform stay simple.

(require keel/error
         keel/operation
         keel/schema
         keel/value
         racket/format
         racket/string
         "../shared/engine/main.rkt")

(provide vernier-operations)

;; ---- value boundary ---------------------------------------------------------

(define (->app-value v)
  (cond
    [(symbol? v) (symbol->string v)]
    [(hash? v)
     ;; The engine marks every answer with `ok`; a Keel result already means
     ;; success, and typed records reject the extra key.
     (make-immutable-hash
      (for/list ([(k x) (in-hash v)] #:unless (eq? k 'ok))
        (cons (->string-key k) (->app-value x))))]
    [(void? v) (hasheq)]
    [(pair? v) (map ->app-value v)]
    [(and (real? v) (exact? v) (not (fixnum? v))) (exact->inexact v)]
    [else v]))

(define (->string-key k)
  (if (symbol? k) (symbol->string k) (format "~a" k)))

;; ---- error boundary ---------------------------------------------------------

(define (vernier-failure e)
  (make-app-error (symbol->string (exn:fail:vernier-key e))
                  (exn-message e)
                  (if (exn:fail:vernier-data e)
                      (make-immutable-hash (list (cons "detail" (->app-value (exn:fail:vernier-data e)))))
                      (hasheq))))

(define (xcp-failure e)
  (make-app-error "err-xcp"
                  (format "xcp error ~a (~a)" (exn:fail:xcp-code e) (exn:fail:xcp-name e))
                  (hasheq)))

;; Keel handlers must return an app-error, never raise one.
(define (guarded thunk)
  (with-handlers ([exn:fail:vernier? vernier-failure]
                  [exn:fail:xcp? xcp-failure]
                  [exn:fail? (lambda (e)
                               (make-app-error "err-internal" (exn-message e) (hasheq)))])
    (thunk)))

(define read-error-codes
  '("err-unknown-measurement" "err-unknown-characteristic" "err-page-unknown"
    "err-no-virtual-ecu" "err-xcp" "err-internal"))
(define write-error-codes
  '("err-file-missing" "err-unknown-measurement" "err-unknown-characteristic" "err-value-count"
    "err-daq-empty" "err-page-unknown" "err-no-virtual-ecu" "err-xcp" "err-internal"))

;; ---- schema -----------------------------------------------------------------

(define (record name . fields)
  (define (type-of t)
    (case t
      [(String) String]
      [(Int64) Int64]
      [(Value) Value]
      [else (reference-type t)]))
  (schema-record name (map (lambda (f) (schema-field (car f) (type-of (cadr f)))) fields)))

(define ModelSummary
  (record 'ModelSummary
          '(path String) '(module String) '(transport Value) '(description String)
          '(measurements Int64) '(characteristics Int64) '(compuMethods Int64)
          '(groups Int64) '(daq Value)))

(define Measurement
  (record 'Measurement
          '(name String) '(description String) '(address Int64) '(datatype String)
          '(size Int64) '(unit String) '(conversion Value)))

(define PagePair
  (record 'PagePair '(segment Int64) '(page Int64)))

(define CalPage
  (record 'CalPage '(xcp PagePair) '(ecu PagePair)))

(define CalCopy
  (record 'CalCopy '(source PagePair) '(target PagePair)))

(define CalChecksum
  (record 'CalChecksum '(name String) '(page String) '(type Int64) '(checksum Int64)))

(define vernier-schema
  (make-app-schema "vernier" 1
                   #:records (list ModelSummary Measurement PagePair CalPage CalCopy CalChecksum)))

;; ---- helpers ----------------------------------------------------------------

(define (opt input key default)
  (if (hash-has-key? input key) (hash-ref input key) default))

(define (on-engine thunk)
  (guarded (lambda () (->app-value (engine thunk)))))

(define (summary input)
  (on-engine (lambda () (model-summary (current-session)))))

(define (page-pair l) (hash "segment" (car l) "page" (cadr l)))

(define (cal-page-out r)
  (hash "xcp" (page-pair (hash-ref r 'xcp)) "ecu" (page-pair (hash-ref r 'ecu))))

;; ---- operation table --------------------------------------------------------

(define vernier-operations
  (make-operation-table
   (list
    (make-operation
     'a2l_state
     '()
     (reference-type 'ModelSummary)
     read-error-codes
     #:description
     "The loaded ECU description: path, module name, counts of measurements,
characteristics, conversions and groups, the transport in use and the DAQ
state. Call this first: every other operation works on this description."
     #:permission 'read
     #:handler (lambda (input) (summary input)))
    (make-operation
     'a2l_demo
     '()
     (reference-type 'ModelSummary)
     write-error-codes
     #:description
     "Load the synthetic demo description (examples/demo.a2l) with its
virtual ECU and answer the description summary."
     #:permission 'write
     #:handler
     (lambda (input)
       (on-engine (lambda () (open-a2l! demo-a2l-file) (model-summary (current-session))))))
    (make-operation
     'a2l_open
     (list (schema-parameter 'path String))
     (reference-type 'ModelSummary)
     write-error-codes
     #:description
     "Load an A2L description file with its virtual ECU and answer the
description summary."
     #:permission 'write
     #:handler
     (lambda (input)
       (on-engine (lambda ()
                    (define path (hash-ref input "path"))
                    (when (zero? (string-length path))
                      (raise-vernier-error 'err-file-missing #:detail "path"))
                    (open-a2l! path)
                    (model-summary (current-session))))))
    (make-operation
     'ecu_connect
     (list (schema-parameter 'host String)
           (schema-parameter 'port Int64)
           (schema-parameter 'path (optional-type String))
           (schema-parameter 'transport (optional-type String)))
     (reference-type 'ModelSummary)
     write-error-codes
     #:description
     "Open the description (the demo one when path is empty) and connect to a
real ECU over the transport (udp by default) at host:port instead of the
virtual ECU."
     #:permission 'write
     #:handler
     (lambda (input)
       (define host (hash-ref input "host"))
       (define port (hash-ref input "port"))
       (define path (opt input "path" ""))
       (define transport (opt input "transport" "udp"))
       (on-engine (lambda ()
                    (connect-ecu! (if (zero? (string-length path)) demo-a2l-file path)
                                  host port transport)
                    (model-summary (current-session))))))
    (make-operation
     'ecu_disconnect
     '()
     (reference-type 'ModelSummary)
     write-error-codes
     #:description
     "Close the real ECU connection and reopen the current description with
its virtual ECU."
     #:permission 'write
     #:handler
     (lambda (input)
       (on-engine (lambda ()
                    (open-a2l! (session-path (current-session)))
                    (model-summary (current-session))))))
    (make-operation
     'measurements
     '()
     (list-type (reference-type 'Measurement))
     read-error-codes
     #:description
     "List every measurement in the description: name, description, address,
datatype, size in bytes, physical unit and its conversion."
     #:permission 'read
     #:handler
     (lambda (input)
       (on-engine (lambda () (measurements-json (current-session))))))
    (make-operation
     'measurement_read
     (list (schema-parameter 'name String)
           (schema-parameter 'page (optional-type String)))
     Value
     read-error-codes
     #:description
     "Read one measurement from a page (work by default, reference or
flash) and answer its physical value."
     #:permission 'read
     #:handler
     (lambda (input)
       (define name (hash-ref input "name"))
       (define page (opt input "page" "work"))
       (on-engine (lambda () (measurement-read (current-session) name page)))))
    (make-operation
     'characteristics
     '()
     (list-type Value)
     read-error-codes
     #:description
     "List every characteristic in the description: name, description, type,
address, datatype, dimensions and conversion."
     #:permission 'read
     #:handler
     (lambda (input)
       (on-engine (lambda () (characteristics-json (current-session))))))
    (make-operation
     'characteristic_read
     (list (schema-parameter 'name String)
           (schema-parameter 'page (optional-type String)))
     Value
     read-error-codes
     #:description
     "Read a characteristic's cells from a page (work by default) in
row-major order, every element decoded with its conversion."
     #:permission 'read
     #:handler
     (lambda (input)
       (define name (hash-ref input "name"))
       (define page (opt input "page" "work"))
       (on-engine (lambda () (characteristic-read (current-session) name page)))))
    (make-operation
     'characteristic_write
     (list (schema-parameter 'name String)
           (schema-parameter 'value (optional-type Float64))
           (schema-parameter 'values (optional-type String)))
     Value
     write-error-codes
     #:description
     "Write physical values into a characteristic on the working page and
answer the reread state. Scalar characteristics take value; curves and maps
take values as comma-separated text in row-major order."
     #:permission 'write
     #:handler
     (lambda (input)
       (define name (hash-ref input "name"))
       (define values
         (filter real? (map string->number (string-split (opt input "values" "") ","))))
       (on-engine (lambda ()
                    (define s (current-session))
                    (define out (characteristic-write! s name (opt input "value" 0) values))
                    (hash-set out 'state (characteristic-read s name))))))
    (make-operation
     'cal_page
     '()
     (reference-type 'CalPage)
     read-error-codes
     #:description
     "Read which calibration page the XCP master edits (xcp) and which page
the ECU runs on (ecu), as segment and page numbers."
     #:permission 'read
     #:handler
     (lambda (input)
       (on-engine (lambda () (cal-page-out (cal-page-get (current-session)))))))
    (make-operation
     'cal_copy
     (list (schema-parameter 'srcSegment Int64)
           (schema-parameter 'srcPage Int64)
           (schema-parameter 'dstSegment Int64)
           (schema-parameter 'dstPage Int64))
     (reference-type 'CalCopy)
     write-error-codes
     #:description
     "Copy one calibration page (segment and page) onto another: the burn
step from the working page to flash."
     #:permission 'write
     #:handler
     (lambda (input)
       (define (n key) (hash-ref input key))
       (on-engine (lambda ()
                    (cal-page-copy! (current-session) (n "srcSegment") (n "srcPage")
                                    (n "dstSegment") (n "dstPage"))
                    (hash "source" (hash "segment" (n "srcSegment") "page" (n "srcPage"))
                          "target" (hash "segment" (n "dstSegment") "page" (n "dstPage")))))))
    (make-operation
     'cal_checksum
     (list (schema-parameter 'name String)
           (schema-parameter 'type (optional-type Int64))
           (schema-parameter 'page (optional-type String)))
     (reference-type 'CalChecksum)
     read-error-codes
     #:description
     "Build the ECU checksum of a characteristic on a page (type 2 by
default): compare work against flash to tell burned from not yet burned."
     #:permission 'read
     #:handler
     (lambda (input)
       (define name (hash-ref input "name"))
       (define type (opt input "type" 2))
       (define page (opt input "page" "work"))
       (on-engine (lambda () (cal-checksum (current-session) name type page)))))
    (make-operation
     'daq_start
     (list (schema-parameter 'names String)
           (schema-parameter 'prescaler (optional-type Int64)))
     Value
     write-error-codes
     #:description
     "Start measuring the named measurements over DAQ (names as
comma-separated text) and answer the DAQ state."
     #:permission 'write
     #:handler
     (lambda (input)
       (define names (filter (lambda (s) (> (string-length s) 0))
                              (map string-trim (string-split (hash-ref input "names") ","))))
       (define prescaler (opt input "prescaler" 10))
       (on-engine (lambda () (daq-start! (current-session) names prescaler)))))
    (make-operation
     'daq_poll
     '()
     Value
     read-error-codes
     #:description
     "Drain the DAQ frames that arrived since the previous poll, every
entry decoded with its conversion."
     #:permission 'read
     #:handler
     (lambda (input) (on-engine (lambda () (daq-poll (current-session))))))
    (make-operation
     'daq_stop
     '()
     Value
     write-error-codes
     #:description "Stop the DAQ stream and answer the DAQ state."
     #:permission 'write
     #:handler
     (lambda (input) (on-engine (lambda () (daq-stop! (current-session)))))))
   vernier-schema))
