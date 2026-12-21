#lang racket/base

;; session — one calibration workbench session: the loaded A2L model, the
;; virtual ECU it describes and the connected XCP master client.
;;
;; The workbench is page-aware: the master reads and writes the working
;; page (RAM), the reference page keeps the values the ECU booted with,
;; and the flash segment is what survives a power cycle. "Burn" copies the
;; working page into flash and hands the bytes to the on-flash callback
;; (the application decides where they go).
;;
;; Numbers cross the XCP link as raw bytes; every physical value shown in
;; the workbench goes through the A2L conversion, so the UI never formats
;; a raw number by accident.

(require racket/bytes
         racket/format
         racket/list
         racket/match
         racket/math
         racket/runtime-path
         racket/string
         "a2l.rkt"
         "conv.rkt"
         "xcp.rkt")

(provide (struct-out session)
         (struct-out exn:fail:vernier)
         raise-vernier-error
         boot-session
         open-a2l
         close-session!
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
         cal-flash-bytes
         daq-start!
         daq-stop!
         daq-poll
         daq-state
         demo-a2l-path
         demo-flash-bytes
         demo-sim!)

(struct exn:fail:vernier exn:fail (key data) #:transparent)

(define (raise-vernier-error key #:detail [detail #f])
  (raise (exn:fail:vernier (format "vernier: ~a" key) (current-continuation-marks)
                           key detail)))

(define-runtime-path demo-a2l-path "../../examples/demo.a2l")

;; ---- session --------------------------------------------------------------------

;; daq: #f or (hash 'id 'names 'sizes 'timestamp? 'prescaler)
;; ecu: the in-process virtual ECU, or #f when the master talks to a real
;; ECU over a transport. link: the transport handle to close with the
;; session (a udp-link, or #f for the in-process link).
(struct session (model path ecu client link [daq #:mutable]) #:transparent)

;; ---- demo model ------------------------------------------------------------------

(define demo-addresses
  (hasheq 'gain #x1000 'offset #x1002 'rpm-max #x1004 'curve #x1008 'map #x1018
          'map-x #x1030 'map-y #x1038 'curve-axis #x1040 'mode #x1050 'temp #x1052))

(define (demo-flash-bytes size)
  (define b (make-bytes size))
  (define (put addr bs) (bytes-copy! b addr bs))
  (put (hash-ref demo-addresses 'gain) (integer->integer-bytes 100 2 #f))
  (put (hash-ref demo-addresses 'offset) (integer->integer-bytes 0 2 #t))
  (put (hash-ref demo-addresses 'rpm-max) (integer->integer-bytes 6000 4 #f))
  (for ([i (in-range 8)])
    (put (+ (hash-ref demo-addresses 'curve) (* 2 i)) (integer->integer-bytes (+ 100 (* 50 i)) 2 #f))
    (put (+ (hash-ref demo-addresses 'curve-axis) (* 2 i)) (integer->integer-bytes (* 500 (add1 i)) 2 #f)))
  (for ([y (in-range 3)])
    (for ([x (in-range 4)])
      (put (+ (hash-ref demo-addresses 'map) (* 2 (+ (* y 4) x)))
           (integer->integer-bytes (+ 200 (* 20 x) (* 30 y)) 2 #f))))
  (for ([x (in-range 4)])
    (put (+ (hash-ref demo-addresses 'map-x) (* 2 x)) (integer->integer-bytes (* 25 (add1 x)) 2 #f)))
  (for ([y (in-range 3)])
    (put (+ (hash-ref demo-addresses 'map-y) (* 2 y)) (integer->integer-bytes (* 1000 (add1 y)) 2 #f)))
  (put (hash-ref demo-addresses 'mode) (bytes 1))
  (put (hash-ref demo-addresses 'temp) (integer->integer-bytes 250 2 #t))
  b)

;; The simulated application: it runs every tick, writes its measurements
;; on the ECU page and reads the calibration the ECU page points at, so
;; a value written by the master is what the next tick uses. rpm and
;; throttle are slow sine sweeps; torque is the calibrated gain times the
;; distance from idle; the counter proves the stream is live.
(define (demo-sim! e)
  (virtual-ecu-set-sim!
   e
   (lambda (tick)
     (define t (/ tick 1000.0))
     (define rpm (inexact->exact (round (+ 2400 (* 1600 (sin (* 2 pi 0.4 t)))))))
     (define thr (inexact->exact (round (+ 50 (* 40 (sin (* 2 pi 0.15 t)))))))
     (define gain (/ (integer-bytes->integer (virtual-ecu-mem-get e #x1000 2) #f #f) 100.0))
     (define torque (inexact->exact (round (* (- rpm 800) gain 0.05))))
     (define temp (inexact->exact (round (+ 250 (* 30 (sin (* 2 pi 0.02 t)))))))
     (virtual-ecu-mem-set! e #x2000 (integer->integer-bytes rpm 4 #f))
     (virtual-ecu-mem-set! e #x2004 (integer->integer-bytes torque 2 #t))
     (virtual-ecu-mem-set! e #x2006 (bytes thr))
     (virtual-ecu-mem-set! e #x2007 (integer->integer-bytes temp 2 #t))
     (virtual-ecu-mem-set! e #x2009 (integer->integer-bytes (modulo tick #x100000000) 4 #f))
     (virtual-ecu-mem-set! e #x200D (bytes (modulo (quotient tick 5000) 3))))))

;; ---- boot and open -----------------------------------------------------------

(define (boot-session)
  (open-a2l (path->string demo-a2l-path)))

;; Without a target the description boots the virtual ECU in-process.
;; With #:udp (host, port) the same model is served by a real XCP master
;; over UDP: no local ECU, no simulation, everything read or written
;; goes to the ECU at that address.
(define (open-a2l path #:udp [udp #f])
  (define model (parse-a2l-file path))
  (cond
    [udp
     (define ul (make-udp-link (car udp) (cadr udp)))
     (define client (with-handlers ([exn:fail? (lambda (ex) (udp-link-close! ul) (raise ex))])
                      (xcp-connect #:link (udp-link-link ul))))
     (session model path #f client ul #f)]
    [else
     (define ecu (start-virtual-ecu #:size 65536 #:flash-image (demo-flash-bytes 65536)))
     (demo-sim! ecu)
     (define client (xcp-connect #:link (virtual-ecu-link ecu)))
     (session model path ecu client #f #f)]))

(define (close-session! sess)
  (when (session-ecu sess) (stop-virtual-ecu! (session-ecu sess)))
  (when (session-link sess) (udp-link-close! (session-link sess))))

;; ---- model views ---------------------------------------------------------------

(define (transport-json sess)
  (define ul (session-link sess))
  (if ul
      (hasheq 'kind "udp" 'host (udp-link-host ul) 'port (udp-link-port ul))
      (hasheq 'kind "virtual")))

(define (model-summary sess)
  (define m (session-model sess))
  (hasheq 'ok #t
          'path (session-path sess)
          'module (a2l-model-name m)
          'transport (transport-json sess)
          'description (a2l-model-desc m)
          'measurements (length (a2l-model-measurements m))
          'characteristics (length (a2l-model-characteristics m))
          'compuMethods (length (a2l-model-compu-methods m))
          'groups (length (a2l-model-groups m))
          'daq (daq-state sess)))

(define (conversion-json model name)
  (conv->jsexpr (find-conversion model name)))

(define (measurements-json sess)
  (define m (session-model sess))
  (for/list ([me (in-list (a2l-model-measurements m))])
    (hasheq 'name (a2l-measurement-name me)
            'description (or (a2l-measurement-desc me) "")
            'address (a2l-measurement-address me)
            'datatype (symbol->string (a2l-measurement-datatype me))
            'size (a2l-item-size m me)
            'unit (physical-unit (find-conversion m (a2l-measurement-conversion me)))
            'conversion (conversion-json m (a2l-measurement-conversion me)))))

(define (characteristics-json sess)
  (define m (session-model sess))
  (for/list ([c (in-list (a2l-model-characteristics m))])
    (match-define (list nx ny) (char-dims m c))
    (hasheq 'name (a2l-characteristic-name c)
            'description (or (a2l-characteristic-desc c) "")
            'type (symbol->string (a2l-characteristic-type c))
            'address (a2l-characteristic-address c)
            'datatype (symbol->string (item-datatype m c))
            'size (a2l-item-size m c)
            'dims (list nx ny)
            'unit (physical-unit (find-conversion m (a2l-characteristic-conversion c)))
            'conversion (conversion-json m (a2l-characteristic-conversion c))
            'axes (for/list ([ax (in-list (a2l-characteristic-axes c))])
                    (define spec (axis-pts-spec m ax))
                    (hasheq 'name (a2l-axis-descr-index-name ax)
                            'points (if spec (second spec) 0)
                            'fixed (and spec #t))))))

;; ---- value plumbing ---------------------------------------------------------------

(define (item-datatype model item)
  (cond
    [(a2l-measurement? item) (a2l-measurement-datatype item)]
    [else
     (define layout (a2l-find-record-layout model (a2l-characteristic-layout item)))
     (if (and layout (a2l-record-layout-fnc layout))
         (car (a2l-record-layout-fnc layout))
         'UWORD)]))

(define (item-endian model item)
  (cond
    [(a2l-measurement? item) 'little]
    [else (byte-order->endian-symbol (layout-byte-order model item))]))

;; conv.rkt keeps its endian spelling; the XCP layer speaks 'big/'little.
(define (byte-order->endian-symbol bo) (if (eq? bo 'MSB_FIRST) 'big 'little))

(define (read-raw sess addr n)
  (xcp-upload (session-client sess) addr n))

(define (value-json model conv dt endian raw-bytes)
  (define raw (raw-bytes->value raw-bytes dt endian))
  (define c (and conv (find-conversion model conv)))
  (define phys (raw->physical c raw))
  (hasheq 'raw raw
          'phys phys
          'text (format-physical c phys)
          'unit (physical-unit c)))

;; Reading on another page switches the XCP page for the duration of the
;; read and restores the working page afterwards, so the ECU page (what
;; the application runs on) is never touched.
(define (with-xcp-page sess seg page thunk)
  (define client (session-client sess))
  (define before (xcp-get-cal-page client #:mode 1))
  (dynamic-wind
    (lambda () (xcp-set-cal-page client seg page #:mode 1))
    thunk
    (lambda () (xcp-set-cal-page client (car before) (cdr before) #:mode 1))))

(define (page-id page)
  (match page
    ["work" (cons 0 0)]
    ["reference" (cons 0 1)]
    ["flash" (cons 1 0)]
    [else (raise-vernier-error 'err-page-unknown #:detail page)]))

(define (measurement-read sess name [page "work"])
  (define m (session-model sess))
  (define me (a2l-find-measurement m name))
  (unless me (raise-vernier-error 'err-unknown-measurement #:detail name))
  (define n (or (a2l-item-size m me) 1))
  (match-define (cons seg pg) (page-id page))
  (define bs (with-xcp-page sess seg pg (lambda () (read-raw sess (a2l-measurement-address me) n))))
  (hasheq 'ok #t 'name name 'page page
          'value (value-json m (a2l-measurement-conversion me) (item-datatype m me)
                            (item-endian m me) bs)))

;; Reads the elements of a characteristic in row-major order and decodes
;; every element with the characteristic's conversion. Axis points are
;; decoded with the axis conversion.
(define (characteristic-read sess name [page "work"])
  (define m (session-model sess))
  (define c (a2l-find-characteristic m name))
  (unless c (raise-vernier-error 'err-unknown-characteristic #:detail name))
  (match-define (list nx ny) (char-dims m c))
  (define layout (a2l-find-record-layout m (a2l-characteristic-layout c)))
  (define dt (item-datatype m c))
  (define endian (item-endian m c))
  (define esz (or (a2l-item-size m c) 1))
  (match-define (cons seg pg) (page-id page))
  (define (read-addr addr n)
    (with-xcp-page sess seg pg (lambda () (read-raw sess addr n))))
  (define (axis-json ax)
    (define spec (axis-pts-spec m ax))
    (cond
      [(not spec)
       (hasheq 'name (a2l-axis-descr-index-name ax) 'points '())]
      [else
       (match-define (list addr count conv) spec)
       (define bs (read-addr addr (* count esz)))
       (hasheq 'name (a2l-axis-descr-index-name ax)
               'points (for/list ([i (in-range count)])
                         (value-json m conv 'UWORD endian (subbytes bs (* i esz) (* (add1 i) esz)))))]))
  (define cells
    (for/list ([y (in-range ny)])
      (for/list ([x (in-range nx)])
        (define off (layout-index-offset layout nx ny x y esz))
        (value-json m (a2l-characteristic-conversion c) dt endian
                    (read-addr (+ (a2l-characteristic-address c) off) esz)))))
  (hasheq 'ok #t 'name name 'page page 'dims (list nx ny)
          'axes (map axis-json (a2l-characteristic-axes c))
          'cells cells))

;; Writing: a VALUE takes one number; a CURVE / VAL_BLK takes a flat list
;; in index order; a MAP takes nx*ny numbers row-major (y rows of x).
;; Physical numbers are converted back to raw; if the conversion is not
;; invertible (tables) the number is taken as the raw value.
(define (characteristic-write! sess name value values)
  (define m (session-model sess))
  (define c (a2l-find-characteristic m name))
  (unless c (raise-vernier-error 'err-unknown-characteristic #:detail name))
  (match-define (list nx ny) (char-dims m c))
  (define layout (a2l-find-record-layout m (a2l-characteristic-layout c)))
  (define dt (item-datatype m c))
  (define endian (item-endian m c))
  (define esz (or (a2l-item-size m c) 1))
  (define conv (find-conversion m (a2l-characteristic-conversion c)))
  (define flat
    (cond
      [(and (null? values) (equal? (symbol->string (a2l-characteristic-type c)) "VALUE")) (list value)]
      [(= (length values) (* nx ny)) values]
      [else (raise-vernier-error 'err-value-count #:detail (list (length values) nx ny))]))
  (define client (session-client sess))
  (for ([v (in-list flat)] [i (in-naturals)])
    (define x (modulo i nx))
    (define y (quotient i nx))
    (define raw (or (and (number? v) (physical->raw conv v)) v))
    (xcp-download client (+ (a2l-characteristic-address c)
                            (layout-index-offset layout nx ny x y esz))
                  (value->raw-bytes raw dt endian)))
  (hasheq 'ok #t 'name name 'written (length flat)))

;; ---- calibration pages -----------------------------------------------------------

(define (cal-page-get sess)
  (define client (session-client sess))
  (define xcp (xcp-get-cal-page client #:mode 1))
  (define ecu (xcp-get-cal-page client #:mode 0))
  (hasheq 'ok #t 'xcp (list (car xcp) (cdr xcp)) 'ecu (list (car ecu) (cdr ecu))))

;; Switching what the ECU runs on is a separate, deliberate act (the ECU
;; page); switching what the master edits (the XCP page) is the default.
(define (cal-page-set! sess seg page [mode 1])
  (xcp-set-cal-page (session-client sess) seg page #:mode mode)
  (cal-page-get sess))

(define (cal-page-copy! sess src-seg src-page dst-seg dst-page)
  (xcp-copy-cal-page (session-client sess) src-seg src-page dst-seg dst-page)
  (hasheq 'ok #t 'source (list src-seg src-page) 'target (list dst-seg dst-page)))

;; Checksum of a characteristic on one page; the workbench compares the
;; working page against flash to tell "burned" from "not yet burned".
(define (cal-checksum sess name [type 2] [page "work"])
  (define m (session-model sess))
  (define c (a2l-find-characteristic m name))
  (unless c (raise-vernier-error 'err-unknown-characteristic #:detail name))
  (match-define (list nx ny) (char-dims m c))
  (define n (* nx ny (or (a2l-item-size m c) 1)))
  (define client (session-client sess))
  (match-define (cons seg pg) (page-id page))
  (define crc (with-xcp-page sess seg pg
               (lambda () (xcp-build-checksum client (a2l-characteristic-address c) n #:type type))))
  (hasheq 'ok #t 'name name 'page page 'type type 'checksum crc))

;; The flash image as the ECU holds it — what an export or a persistent
;; store would receive after a burn.
;; Only the virtual ECU hands out its flash directly; a real ECU is read
;; through XCP (cal-checksum on the flash page tells burned from not).
(define (cal-flash-bytes sess [n 65536])
  (unless (session-ecu sess)
    (raise-vernier-error 'err-no-virtual-ecu))
  (virtual-ecu-page-get (session-ecu sess) 1 0 0 (min n 65536)))

;; ---- DAQ ----------------------------------------------------------------------------

(define (daq-state sess)
  (define d (session-daq sess))
  (if d
      (hasheq 'running #t 'id (hash-ref d 'id) 'names (hash-ref d 'names)
              'prescaler (hash-ref d 'prescaler) 'timestamp (hash-ref d 'timestamp?))
      (hasheq 'running #f)))

;; One DAQ list holds the requested measurements, one ODT per list; the
;; prescaler is in 1 ms ticks. Entries sample the ECU page, so what the
;; stream shows is what the application runs on.
(define (daq-start! sess names [prescaler 10])
  (define m (session-model sess))
  (define items
    (for/list ([n (in-list names)])
      (define me (a2l-find-measurement m n))
      (unless me (raise-vernier-error 'err-unknown-measurement #:detail n))
      me))
  (when (null? items) (raise-vernier-error 'err-daq-empty))
  (define client (session-client sess))
  (when (session-daq sess) (daq-stop! sess))
  (xcp-daq-free client)
  (xcp-daq-alloc client 1)
  (define entries (map (lambda (me) (cons (a2l-measurement-address me) (a2l-item-size m me))) items))
  (xcp-daq-write-entries client 0 entries #:timestamp? #t #:prescaler prescaler)
  (set-session-daq! sess (hash 'id 0
                               'names (map a2l-measurement-name items)
                               'sizes (map cdr entries)
                               'timestamp? #t
                               'prescaler prescaler))
  (xcp-daq-start client 0)
  (daq-state sess))

(define (daq-stop! sess)
  (define d (session-daq sess))
  (when d
    (xcp-daq-stop (session-client sess) (hash-ref d 'id))
    (set-session-daq! sess #f))
  (daq-state sess))

;; Drains the frames that arrived since the last poll and decodes every
;; entry with its measurement's conversion.
(define (daq-poll sess)
  (define d (session-daq sess))
  (cond
    [(not d) (hasheq 'ok #t 'running #f 'frames '())]
    [else
     (define m (session-model sess))
     (define names (hash-ref d 'names))
     (define frames
       (xcp-daq-read (session-client sess) (hash-ref d 'sizes) #:timestamp? (hash-ref d 'timestamp?)))
     (hasheq 'ok #t 'running #t 'id (hash-ref d 'id)
             'frames
             (for/list ([f (in-list frames)])
               (hasheq 'odt (hash-ref f 'odt)
                       'timestamp (hash-ref f 'timestamp)
                       'values (for/list ([v (in-list (hash-ref f 'values))] [n (in-list names)])
                                 (define me (a2l-find-measurement m n))
                                 (value-json m (a2l-measurement-conversion me) (item-datatype m me)
                                              (item-endian m me) v)))))]))
