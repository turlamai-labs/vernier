#lang racket/base

;; Engine tests: the A2L reader, the conversions, the XCP codec against the
;; virtual ECU and the workbench session built on top of them.
;;
;; Bare test-cases at module level: `raco test` runs them (Racket 9
;; rackunit does not walk a test-suite value on its own).

(require rackunit
         racket/bytes
         racket/list
         racket/runtime-path
         racket/tcp
         racket/udp
         "../shared/engine/a2l.rkt"
         "../shared/engine/conv.rkt"
         "../shared/engine/session.rkt"
         "../shared/engine/xcp.rkt")

(define-runtime-path demo-a2l "../examples/demo.a2l")

(module+ test
  ;; ---- a2l reader ------------------------------------------------------------
  (test-case "demo file parses into the expected model"
    (define m (parse-a2l-file demo-a2l))
    (check-equal? (a2l-model-name m) "DemoECU")
    (check-equal? (length (a2l-model-measurements m)) 6)
    (check-equal? (length (a2l-model-characteristics m)) 6)
    (check-equal? (length (a2l-model-record-layouts m)) 3)
    (check-equal? (length (a2l-model-compu-methods m)) 11)
    (check-equal? (length (a2l-model-groups m)) 1))

  (test-case "comments and brace groups are skipped"
    (define m (parse-a2l "
/begin MODULE M \"d\" // line
  /begin MEASUREMENT x \"desc\" UWORD NO_COMPU 1 1 0 10
    ECU_ADDRESS 16 /* block */
    IF_DATA { 1 2 { 3 } }
  /end MEASUREMENT
/end MODULE"))
    (define me (first (a2l-model-measurements m)))
    (check-equal? (a2l-measurement-address me) 16)
    (check-equal? (a2l-measurement-datatype me) 'UWORD))

  (test-case "measurement limits follow the positional order"
    (define me (a2l-find-measurement (parse-a2l-file demo-a2l) "Demo.torque"))
    (check-equal? (a2l-measurement-lower me) -1000)
    (check-equal? (a2l-measurement-upper me) 1000))

  (test-case "curves and maps resolve their dimensions"
    (define m (parse-a2l-file demo-a2l))
    (check-equal? (char-dims m (a2l-find-characteristic m "Demo.curve")) '(8 1))
    (check-equal? (char-dims m (a2l-find-characteristic m "Demo.map")) '(4 3))
    (check-equal? (char-dims m (a2l-find-characteristic m "Demo.gain")) '(1 1)))

  (test-case "groups collect their references"
    (define g (first (a2l-model-groups (parse-a2l-file demo-a2l))))
    (check-true (a2l-group-root g))
    (check-equal? (length (a2l-group-measurement-refs g)) 6)
    (check-equal? (length (a2l-group-characteristic-refs g)) 6))

  (test-case "unknown blocks do not break the walk"
    (define m (parse-a2l "
/begin MODULE M \"d\"
  /begin FUNCTION f \"vendor\"
    /begin IF_DATA \"x\"
    /end IF_DATA
  /end FUNCTION
/end MODULE"))
    (check-equal? (a2l-model-name m) "M"))

  ;; Configuration tools (Vector MICROSAR converters) write fragments
  ;; that list their blocks at the top level with no MODULE wrapper.
  (test-case "blocks listed without a MODULE wrapper are kept"
    (define m (parse-a2l "
/begin RECORD_LAYOUT RL_UBYTE FNC_VALUES 1 UBYTE ROW_DIR DIRECT
/end RECORD_LAYOUT
/begin GROUP CanTrcv \"\"
  /begin REF_MEASUREMENT
  /end REF_MEASUREMENT
/end GROUP"))
    (check-equal? (a2l-model-name m) "")
    (check-equal? (length (a2l-model-record-layouts m)) 1)
    (check-equal? (a2l-group-name (first (a2l-model-groups m))) "CanTrcv"))

  ;; A file with a large C-style header comment and no content at all
  ;; must still parse (an empty model, not an error).
  (test-case "a comment-only file yields an empty model"
    (define m (parse-a2l "/*******************************\n * Vector-style header\n *******************************/\n"))
    (check-equal? (a2l-model-name m) "")
    (check-true (null? (a2l-model-measurements m))))

  ;; ---- conversions ------------------------------------------------------------
  (test-case "little and big endian raw values"
    (check-equal? (raw-bytes->value (bytes 1 0) 'UWORD 'little) 1)
    (check-equal? (raw-bytes->value (bytes #xFF #xFF) 'SWORD 'little) -1)
    (check-equal? (raw-bytes->value (bytes 1 0 0 0) 'ULONG 'big) #x01000000)
    (check-equal? (value->raw-bytes 300 'UWORD 'little) (bytes #x2C 1)))

  (test-case "linear and table conversions"
    (define m (parse-a2l-file demo-a2l))
    (define gain (a2l-find-compu-method m "CM_Gain"))
    (check-equal? (raw->physical gain 100) 1.0)
    (check-= (physical->raw gain 2) 200 1e-9)
    (define temp (a2l-find-compu-method m "CM_Temp"))
    (check-equal? (raw->physical temp 250) -15.0)
    (define mode (a2l-find-compu-method m "CM_Mode"))
    (check-equal? (raw->physical mode 1) "Drive")
    (check-equal? (raw->physical mode 7) "Invalid"))

  (test-case "format strings"
    (define m (parse-a2l-file demo-a2l))
    (define gain (a2l-find-compu-method m "CM_Gain"))
    (check-equal? (format-physical gain 1.5) " 1.50")
    (define thr (a2l-find-compu-method m "CM_Throttle"))
    (check-equal? (format-physical thr 50.0) "50.0"))

  (test-case "index order picks the right cell"
    (define m (parse-a2l-file demo-a2l))
    (define layout (a2l-find-record-layout m "DemoMap"))
    (check-equal? (layout-index-offset layout 4 3 1 2 2) 18)
    (check-equal? (car (a2l-record-layout-axis-x layout)) 'UWORD))

  ;; ---- xcp codec against the virtual ECU ------------------------------------------
  (define ecu (start-virtual-ecu))
  (define client (xcp-connect #:link (virtual-ecu-link ecu)))

  (test-case "connect answers the resource sizes"
    (check-equal? (xcp-client-max-cto client) 8)
    (check-equal? (xcp-client-max-dto client) 64)
    (check-equal? (xcp-get-id client 1) "vernier-demo"))

  (test-case "download and upload round trip over 7-byte chunks"
    (define data (apply bytes (for/list ([i (in-range 20)]) (modulo (* 7 i) 256))))
    (xcp-download client #x1234 data)
    (check-equal? (xcp-upload client #x1234 20) data)
    (check-equal? (xcp-short-upload client #x1234 3) (subbytes data 0 3)))

  (test-case "checksums match the reference algorithms"
    (define data (bytes 1 2 3 4 5 6 7 8 9))
    (xcp-download client #x2200 data)
    (check-equal? (xcp-build-checksum client #x2200 9 #:type 0) (xcp-crc16-ccitt data))
    (check-equal? (xcp-build-checksum client #x2200 9 #:type 2) (xcp-crc32 data))
    (check-equal? (xcp-crc16-ccitt #"123456789") #x29B1)
    (check-equal? (xcp-crc32 #"123456789") #xCBF43926))

  (test-case "errors carry the ASAM code"
    (define ex (with-handlers ([exn:fail:xcp? values]) (xcp-upload client #xFFFF 4)))
    (check-equal? (exn:fail:xcp-code ex) #x20)
    (check-equal? (exn:fail:xcp-name ex) "memoryAccessViolation"))

  (test-case "calibration pages: edit RAM, burn, restore"
    (xcp-download client #x3000 (bytes 1 2 3 4))
    (check-equal? (xcp-short-upload client #x3000 4) (bytes 1 2 3 4))
    (xcp-copy-cal-page client 0 0 1 0)
    (xcp-set-cal-page client 1 0 #:mode 1)
    (check-equal? (xcp-short-upload client #x3000 4) (bytes 1 2 3 4))
    (xcp-set-cal-page client 0 1 #:mode 1)
    (check-equal? (xcp-short-upload client #x3000 4) (bytes 0 0 0 0))
    (xcp-set-cal-page client 0 0 #:mode 1)
    (define bad (with-handlers ([exn:fail:xcp? values]) (xcp-set-cal-page client 7 0 #:mode 1)))
    (check-equal? (exn:fail:xcp-code bad) #x18))

  (test-case "DAQ streams samples taken on the ECU page"
    (xcp-daq-free client)
    (xcp-daq-alloc client 1)
    (xcp-download client #x4000 (integer->integer-bytes 42 2 #f))
    (xcp-daq-write-entries client 0 (list (cons #x4000 2) (cons #x4002 1)) #:prescaler 1)
    (xcp-daq-start client 0)
    (sleep 0.05)
    (define frames (xcp-daq-read client (list 2 1)))
    (check-true (pair? frames))
    (check-equal? (bytes-ref (first (hash-ref (first frames) 'values)) 0) 42)
    (xcp-daq-stop client 0))

  (stop-virtual-ecu! ecu)

  ;; ---- workbench session ---------------------------------------------------------------
  (define sess (boot-session))

  (test-case "the model summary counts the demo"
    (define s (model-summary sess))
    (check-equal? (hash-ref s 'measurements) 6)
    (check-equal? (hash-ref s 'characteristics) 6))

  (test-case "measurements decode through the A2L conversion"
    (define r (measurement-read sess "Demo.throttle"))
    (check-true (hash-ref r 'ok))
    (check-true (number? (hash-ref (hash-ref r 'value) 'phys))))

  (test-case "a scalar write changes what the model computes"
    (define before (hash-ref (hash-ref (measurement-read sess "Demo.torque") 'value) 'raw))
    (characteristic-write! sess "Demo.gain" 2.0 '())
    ;; The slave catches up ticks on a ~16 ms floor; wait for the model
    ;; to run once instead of assuming a 1 ms tick.
    (define deadline (+ (current-inexact-milliseconds) 1000))
    (define after #f)
    (let loop ()
      (set! after (hash-ref (hash-ref (measurement-read sess "Demo.torque") 'value) 'raw))
      (when (and (equal? before after) (< (current-inexact-milliseconds) deadline))
        (sleep 0.02)
        (loop)))
    (check-false (equal? before after))
    (define gain (hash-ref (characteristic-read sess "Demo.gain") 'cells))
    (check-equal? (hash-ref (first (first gain)) 'raw) 200))

  (test-case "a map is written row-major"
    (characteristic-write! sess "Demo.map" 0 (for/list ([i (in-range 12)]) (* 10 (add1 i))))
    (define r (characteristic-read sess "Demo.map"))
    (define cells (hash-ref r 'cells))
    (check-equal? (length cells) 3)
    ;; values are physical (LINEAR factor 0.5), so raw = 2 x physical
    (check-equal? (hash-ref (first (first cells)) 'raw) 20)
    (check-equal? (hash-ref (fourth (third cells)) 'raw) 240)
    (check-equal? (length (hash-ref r 'axes)) 2))

  (test-case "reference page keeps the booted value"
    (define (gain-raw page)
      (hash-ref (first (first (hash-ref (characteristic-read sess "Demo.gain" page) 'cells))) 'raw))
    (define work (gain-raw "work"))
    (define ref (gain-raw "reference"))
    (check-equal? ref 100)
    (check-false (equal? work ref)))

  (test-case "DAQ poll decodes every entry"
    (daq-start! sess '("Demo.rpm" "Demo.state") 5)
    (sleep 0.05)
    (define p (daq-poll sess))
    (check-true (pair? (hash-ref p 'frames)))
    (define v (hash-ref (first (hash-ref p 'frames)) 'values))
    (check-equal? (length v) 2)
    (check-true (string? (hash-ref (second v) 'phys)))
    (daq-stop! sess))

  (stop-virtual-ecu! (session-ecu sess))

  ;; ---- cross-custodian lifecycle (regression anchor) -------------------
  ;; Every glaze request runs under its own custodian; a slave started in
  ;; one request must survive it, and a later request must be able to stop
  ;; it. kill-thread from a foreign custodian raises, so stop goes through
  ;; the per-start custodian.
  (test-case "slave survives its request custodian and stops from outside"
    (define foreign (make-custodian))
    (define link (make-virtual-link))
    (define ecu
      (parameterize ([current-custodian foreign])
        (start-virtual-ecu #:link link)))
    (define client (xcp-connect #:link link))
    (custodian-shutdown-all foreign)
    (check-true (exact-nonnegative-integer? (hash-ref (xcp-get-status client) 'session)))
    (define thd (virtual-ecu-thread ecu))
    (stop-virtual-ecu! ecu)
    (check-false (virtual-ecu-thread ecu))
    (sleep 0.05)
    (check-false (thread-running? thd))
    (xcp-stop-reader! client))

  (test-case "reader thread lives under the engine custodian"
    (define foreign (make-custodian))
    (define link (make-virtual-link))
    (define ecu (start-virtual-ecu #:link link))
    (define client
      (parameterize ([current-custodian foreign])
        (xcp-connect #:link link)))
    (custodian-shutdown-all foreign)
    (check-true (string? (xcp-get-id client 0)))
    (xcp-stop-reader! client)
    (sleep 0.05)
    (stop-virtual-ecu! ecu))

  ;; ---- XCP on UDP ----------------------------------------------------------------
  ;; The same command layer over a real socket: the virtual ECU listens
  ;; on a loopback UDP port, the master connects through make-udp-link.
  ;; Every value read or written over UDP must equal what the in-process
  ;; link gives for the same model.
  (define (udp-demo-ecu [on-flash #f])
    (define ecu (start-virtual-ecu #:size 65536
                                  #:flash-image (demo-flash-bytes 65536)
                                  #:udp-port 0
                                  #:on-flash on-flash))
    (demo-sim! ecu)
    ecu)

  (define (udp-target ecu) (list "127.0.0.1" (virtual-ecu-udp-port ecu)))

  (test-case "ethernet framing round-trips and rejects malformed datagrams"
    (define framed (xcp-eth-frame (bytes 255 0 0 1) 7))
    (check-equal? (bytes-length framed) 8)
    (check-equal? (bytes-ref framed 0) 0)
    (check-equal? (bytes-ref framed 1) 4)
    (define back (xcp-eth-unframe framed))
    (check-equal? (car back) 7)
    (check-equal? (cdr back) (bytes 255 0 0 1))
    (define wrapped (xcp-eth-unframe (xcp-eth-frame #"x" 255)))
    (check-equal? (car wrapped) 255)
    (check-false (xcp-eth-unframe (bytes 0 4 0 0 1)))      ; LEN longer than the datagram
    (check-false (xcp-eth-unframe (bytes 0 0 0 0)))          ; zero-length packet
    (check-false (xcp-eth-unframe (bytes 0))))               ; shorter than the header

  (test-case "session over UDP loopback matches the in-process link"
    (define ecu (udp-demo-ecu))
    (check-true (positive? (virtual-ecu-udp-port ecu)))
    (define sess (open-a2l (path->string demo-a2l) #:udp (udp-target ecu)))
    (define local (open-a2l (path->string demo-a2l)))
    (check-equal? (hash-ref (model-summary sess) 'transport)
                  (hasheq 'kind "udp" 'host "127.0.0.1" 'port (virtual-ecu-udp-port ecu)))
    (check-equal? (hash-ref (model-summary local) 'transport) (hasheq 'kind "virtual"))
    (check-false (session-ecu sess))
    (define gain-udp (hash-ref (characteristic-read sess "Demo.gain") 'cells))
    (define gain-local (hash-ref (characteristic-read local "Demo.gain") 'cells))
    (check-equal? gain-udp gain-local)
    ;; Write over UDP, read back over a second command: the DATAGRAM path
    ;; carries DOWNLOAD / UPLOAD exactly like the channel does.
    (characteristic-write! sess "Demo.gain" 1.25 '())
    (check-equal? (hash-ref (car (car (hash-ref (characteristic-read sess "Demo.gain") 'cells))) 'raw)
                  125)
    (check-not-equal? (hash-ref (cal-checksum sess "Demo.gain" 2 "work") 'checksum)
                      (hash-ref (cal-checksum sess "Demo.gain" 2 "reference") 'checksum))
    ;; The map takes many DOWNLOAD_NEXT round trips: the whole path.
    (define map-cells (hash-ref (characteristic-read sess "Demo.map") 'cells))
    (check-equal? (length map-cells) 3)
    (check-equal? (length (car map-cells)) 4)
    (check-equal? map-cells (hash-ref (characteristic-read local "Demo.map") 'cells))
    ;; No local ECU: flash bytes are not available directly.
    (check-exn exn:fail:vernier? (lambda () (cal-flash-bytes sess)))
    (close-session! sess)
    (close-session! local)
    (stop-virtual-ecu! ecu))

  (test-case "burn over UDP hands the flash image to the on-flash callback"
    (define flashes '())
    (define ecu (udp-demo-ecu (lambda (img) (set! flashes (cons img flashes)))))
    (define sess (open-a2l (path->string demo-a2l) #:udp (udp-target ecu)))
    (characteristic-write! sess "Demo.gain" 1.5 '())
    (define work (hash-ref (cal-checksum sess "Demo.gain" 2 "work") 'checksum))
    (check-not-equal? work (hash-ref (cal-checksum sess "Demo.gain" 2 "flash") 'checksum))
    (cal-page-copy! sess 0 0 1 0)
    (check-equal? (hash-ref (cal-checksum sess "Demo.gain" 2 "flash") 'checksum) work)
    (define flashed (let loop () (if (null? flashes) (begin (sleep 0.02) (loop)) (car flashes))))
    (check-equal? (subbytes flashed #x1000 #x1002) (integer->integer-bytes 150 2 #f))
    (close-session! sess)
    (stop-virtual-ecu! ecu))

  (test-case "DAQ streams over UDP and stops cleanly"
    (define ecu (udp-demo-ecu))
    (define sess (open-a2l (path->string demo-a2l) #:udp (udp-target ecu)))
    (hash-ref (daq-start! sess '("Demo.rpm" "Demo.torque") 5) 'running)
    (define frames
      (let loop ([n 0] [acc '()])
        (define got (append (reverse (hash-ref (daq-poll sess) 'frames)) acc))
        (if (>= (length got) 3) got (begin (sleep 0.05) (loop (add1 n) got)))))
    (check-true (>= (length frames) 3))
    (check-equal? (length (hash-ref (car frames) 'values)) 2)
    (define rpm (hash-ref (car (hash-ref (car frames) 'values)) 'raw))
    (check-true (and (>= rpm 800) (<= rpm 4000)))
    (hash-ref (daq-stop! sess) 'running)
    (check-false (virtual-ecu-daq-running? ecu))
    (close-session! sess)
    (stop-virtual-ecu! ecu))

  (test-case "disconnect releases the UDP peer for the next master"
    (define ecu (udp-demo-ecu))
    (define s1 (open-a2l (path->string demo-a2l) #:udp (udp-target ecu)))
    (check-true (string? (xcp-get-id (session-client s1) 0)))
    (xcp-disconnect (session-client s1))
    (close-session! s1)
    (define s2 (open-a2l (path->string demo-a2l) #:udp (udp-target ecu)))
    (check-true (string? (xcp-get-id (session-client s2) 0)))
    (close-session! s2)
    (stop-virtual-ecu! ecu))

  (test-case "an ECU that does not answer fails with the timeout key"
    ;; Bind, read the port, close: nothing listens there any more.
    (define sock (udp-open-socket))
    (udp-bind! sock "127.0.0.1" 0)
    (define port (call-with-values (lambda () (udp-addresses sock #t))
                  (lambda (_h p . _) p)))
    (udp-close sock)
    (define ex
      (with-handlers ([exn:fail:xcp? values])
        (open-a2l (path->string demo-a2l) #:udp (list "127.0.0.1" port))))
    (check-true (exn:fail:xcp? ex))
    (check-eq? (exn:fail:xcp-code ex) 'timeout))

  ;; ---- XCP on TCP ----------------------------------------------------------------
  ;; Same framing over a byte stream: the receiver must cut packets at
  ;; LEN, not at datagram boundaries, so one write carrying two packets
  ;; and a packet split across writes both have to come out whole.
  (define (tcp-demo-ecu [on-flash #f])
    (define ecu (start-virtual-ecu #:size 65536
                                  #:flash-image (demo-flash-bytes 65536)
                                  #:tcp-port 0
                                  #:on-flash on-flash))
    (demo-sim! ecu)
    ecu)

  (define (tcp-target ecu) (list "127.0.0.1" (virtual-ecu-tcp-port ecu)))

  (test-case "stream reader cuts packets at LEN whatever the write boundaries"
    (define two (bytes-append (xcp-eth-frame (bytes 255 1) 0) (xcp-eth-frame (bytes 254 2 3) 0)))
    (define in (open-input-bytes two))
    (check-equal? (read-eth-packet in) (bytes 255 1))
    (check-equal? (read-eth-packet in) (bytes 254 2 3))
    (check-false (read-eth-packet in))
    (define half (open-input-bytes (subbytes (xcp-eth-frame (bytes 255 9) 0) 0 5)))
    (check-false (read-eth-packet half)))

  (test-case "session over a loopback TCP connection matches the in-process link"
    (define ecu (tcp-demo-ecu))
    (check-true (positive? (virtual-ecu-tcp-port ecu)))
    (define sess (open-a2l (path->string demo-a2l) #:tcp (tcp-target ecu)))
    (define local (open-a2l (path->string demo-a2l)))
    (check-equal? (hash-ref (model-summary sess) 'transport)
                  (hasheq 'kind "tcp" 'host "127.0.0.1" 'port (virtual-ecu-tcp-port ecu)))
    (check-equal? (hash-ref (characteristic-read sess "Demo.map") 'cells)
                  (hash-ref (characteristic-read local "Demo.map") 'cells))
    (characteristic-write! sess "Demo.gain" 0.8 '())
    (check-equal? (hash-ref (car (car (hash-ref (characteristic-read sess "Demo.gain") 'cells))) 'raw) 80)
    (hash-ref (daq-start! sess '("Demo.rpm" "Demo.counter") 5) 'running)
    (define frames
      (let loop ([acc '()])
        (define got (append (reverse (hash-ref (daq-poll sess) 'frames)) acc))
        (if (>= (length got) 3) got (begin (sleep 0.05) (loop got)))))
    (check-true (>= (length frames) 3))
    (hash-ref (daq-stop! sess) 'running)
    (close-session! sess)
    (close-session! local)
    (stop-virtual-ecu! ecu))

  (test-case "a TCP slave serves the next master after the first one closes"
    (define ecu (tcp-demo-ecu))
    (define s1 (open-a2l (path->string demo-a2l) #:tcp (tcp-target ecu)))
    (check-true (string? (xcp-get-id (session-client s1) 0)))
    (close-session! s1)
    ;; The slave clears its peer when it sees EOF; the next connect is
    ;; accepted from the backlog right after.
    (let wait () (unless (not (virtual-ecu-tcp-peer ecu)) (sleep 0.02) (wait)))
    (define s2 (open-a2l (path->string demo-a2l) #:tcp (tcp-target ecu)))
    (check-true (string? (xcp-get-id (session-client s2) 0)))
    (close-session! s2)
    (stop-virtual-ecu! ecu))

  (test-case "a refused TCP connection fails with the connect key"
    ;; port 1 (tcpmux) is never served on a developer machine
    (define ex
      (with-handlers ([exn:fail:xcp? values])
        (open-a2l (path->string demo-a2l) #:tcp (list "127.0.0.1" 1))))
    (check-true (exn:fail:xcp? ex))
    (check-eq? (exn:fail:xcp-code ex) 'connect)))
