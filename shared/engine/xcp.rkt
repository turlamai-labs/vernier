#lang racket/base

;; xcp — ASAM XCP command codec, the master client and the virtual slave ECU.
;;
;; Framing shape: the slave announces MAX_CTO 8 / MAX_DTO 64 (the CAN and
;; CAN FD sizes), so every master path is exercised the way it would be on
;; a real bus: UPLOAD returns at most 7 bytes per command, DOWNLOAD carries
;; at most 6 data bytes, longer transfers loop over DOWNLOAD_NEXT.
;;
;; Master: xcp-command sends one CTO and waits for the DTO that answers
;; it. A reader thread sorts the slave→master stream into responses and
;; DAQ frames (first byte 0x00/0x01); an ERR packet (0xFE) raises
;; exn:fail:xcp with the stable code and its ASAM name, a timeout raises
;; it with code 'timeout.
;;
;; Slave: an in-process ECU with a flat byte memory and calibration pages
;; — segment 0 is RAM (page 0 = working, page 1 = reference), segment 1 is
;; flash. The XCP page (what the master reads/writes) and the ECU page
;; (what the simulated application uses) are selected separately with
;; SET_CAL_PAGE. A 1 ms tick runs the simulation hook and emits DAQ ODTs
;; for every running DAQ list whose prescaler window is due. COPY_CAL_PAGE
;; into segment 1 hands the flash bytes to the on-flash callback (the
;; application persists them); the ECU itself never touches the disk.
;;
;; Transport: a virtual in-process link (two async channels) or XCP on UDP
;; (ASAM XCP on Ethernet framing: every datagram carries a 4-byte header
;; — LEN, CTR, FILL — before the XCP packet). The command layer is shared:
;; a link is a pair of channels, and the UDP adapters bridge those channels
;; to a socket on both sides (make-udp-link for the master, the virtual
;; ECU's #:udp-port for the slave). TCP and CAN adapters are later slices.

(require racket/async-channel
         racket/bytes
         racket/format
         racket/list
         racket/match
         racket/tcp
         racket/udp)

(provide (struct-out exn:fail:xcp)
         (struct-out xcp-client)
         (struct-out virtual-ecu)
         xcp-error-name
         make-virtual-link
         (struct-out udp-link)
         xcp-eth-frame
         xcp-eth-unframe
         make-udp-link
         udp-link-link
         udp-link-close!
         (struct-out tcp-link)
         make-tcp-link
         tcp-link-link
         tcp-link-close!
         xcp-link-close!
         xcp-link-transport
         read-eth-packet
         xcp-connect
         xcp-command*
         xcp-get-status
         xcp-get-id
         xcp-disconnect
         xcp-stop-reader!
         xcp-set-mta
         xcp-short-upload
         xcp-upload
         xcp-download
         xcp-download-next
         xcp-download-max
         xcp-build-checksum
         xcp-set-cal-page
         xcp-get-cal-page
         xcp-copy-cal-page
         xcp-daq-free
         xcp-daq-alloc
         xcp-daq-write-entries
         xcp-daq-start
         xcp-daq-stop
         xcp-daq-clock
         xcp-daq-read
         start-virtual-ecu
         stop-virtual-ecu!
         virtual-ecu-link
         virtual-ecu-udp-port
         virtual-ecu-tcp-port
         virtual-ecu-mem-set!
         virtual-ecu-mem-get
         virtual-ecu-page-get
         virtual-ecu-set-sim!
         virtual-ecu-daq-running?
         xcp-crc16-ccitt
         xcp-crc32)

;; ---- error type -----------------------------------------------------------

(struct exn:fail:xcp exn:fail (code name) #:transparent
  #:extra-constructor-name make-exn:fail:xcp)

(define xcp-error-names
  (hasheq #x00 "crcCmdTimeout" #x01 "byteTimeout" #x02 "blockTimeout" #x03 "cmdPending"
          #x10 "errCmdSyntax" #x11 "errCmdUnknown" #x12 "errCmdBusy" #x13 "errDaqConfig"
          #x14 "outOfRange" #x15 "segmentOverflow" #x16 "resourceBusy" #x17 "resourceLocked"
          #x18 "pageNotValid" #x19 "pageModeNotValid" #x1A "segmentNotValid"
          #x1B "sequenceError" #x1C "daqState" #x1D "eventOverflow"
          #x20 "memoryAccessViolation" #x31 "genericError" #x40 "unknownDaqList"
          #x81 "pgNotSupported" #x91 "seedNumInvalid"))

(define (xcp-error-name code)
  (hash-ref xcp-error-names code (lambda () (format "0x~a" (number->string code 16)))))

(define (xcp-raise code)
  (raise (make-exn:fail:xcp (format "xcp: ~a (~a)" code (xcp-error-name code))
                            (current-continuation-marks) code (xcp-error-name code))))

;; ---- constants ----------------------------------------------------------------

(define PID-OK #xFF)
(define PID-ERR #xFE)
(define PID-EV #xFD)
(define PID-DAQ-REL #x00)
(define PID-DAQ-ABS #x01)

(define CMD-CONNECT #xFF)
(define CMD-DISCONNECT #xFE)
(define CMD-GET-STATUS #xFD)
(define CMD-GET-COMM-MODE-INFO #xFB)
(define CMD-GET-ID #xFA)
(define CMD-SET-MTA #xF6)
(define CMD-UPLOAD #xF5)
(define CMD-SHORT-UPLOAD #xF4)
(define CMD-BUILD-CHECKSUM #xF3)
(define CMD-DOWNLOAD #xF0)
(define CMD-DOWNLOAD-NEXT #xEF)
(define CMD-DOWNLOAD-MAX #xEE)
(define CMD-SET-CAL-PAGE #xEB)
(define CMD-GET-CAL-PAGE #xEA)
(define CMD-GET-PAG-PROCESSOR-INFO #xE9)
(define CMD-GET-SEGMENT-INFO #xE8)
(define CMD-GET-PAGE-INFO #xE7)
(define CMD-COPY-CAL-PAGE #xE3)
(define CMD-CLEAR-REQUEST #xE2)
(define CMD-GET-DAQ-PROCESSOR-INFO #xC7)
(define CMD-GET-DAQ-EVENT-INFO #xC6)
(define CMD-FREE-DAQ #xC5)
(define CMD-ALLOC-DAQ #xC4)
(define CMD-ALLOC-ODT #xC3)
(define CMD-ALLOC-ODT-ENTRY #xC2)
(define CMD-SET-DAQ-LIST-MODE #xC1)
(define CMD-SET-DAQ-PTR #xBF)
(define CMD-WRITE-DAQ #xBE)
(define CMD-START-STOP-DAQ-LIST #xBB)
(define CMD-START-STOP-SYNCH #xBA)
(define CMD-GET-DAQ-CLOCK #xB5)
(define CMD-READ-DAQ #xB6)

(define DEFAULT-TIMEOUT-MS 500)
(define MAX-CTO 8)
(define MAX-DTO 64)

;; ---- byte helpers -----------------------------------------------------------

(define (u16->bytes v) (bytes (bitwise-and (arithmetic-shift v -8) #xFF) (bitwise-and v #xFF)))
(define (u32->bytes v)
  (bytes (bitwise-and (arithmetic-shift v -24) #xFF) (bitwise-and (arithmetic-shift v -16) #xFF)
         (bitwise-and (arithmetic-shift v -8) #xFF) (bitwise-and v #xFF)))
(define (u64->bytes v) (bytes-append (u32->bytes (arithmetic-shift v -32)) (u32->bytes v)))
(define (bytes->u16 b i) (+ (* 256 (bytes-ref b i)) (bytes-ref b (add1 i))))
(define (bytes->u32 b i)
  (+ (* 16777216 (bytes-ref b i)) (* 65536 (bytes-ref b (add1 i)))
     (* 256 (bytes-ref b (+ i 2))) (bytes-ref b (+ i 3))))
(define (bytes->u64 b i)
  (+ (* 4294967296 (bytes->u32 b i)) (bytes->u32 b (+ i 4))))

;; ---- virtual link ----------------------------------------------------------

;; Two async channels: CTOs master→slave, DTOs slave→master. The CTO side
;; is bounded (a master that floods the slave gets backpressure); the
;; DTO side is unbounded so a DAQ stream never blocks the slave tick —
;; the master drains it by polling.
(define (make-virtual-link)
  (cons (make-async-channel 256) (make-async-channel)))

;; ---- XCP on Ethernet framing (UDP) ------------------------------------------
;;
;; ASAM XCP on Ethernet puts a 4-byte header in front of every packet:
;; LEN (2 bytes, big-endian: the length of the XCP packet), CTR (one byte
;; that increments with every packet a side sends, wrapping at 255) and
;; FILL (0x00). The counter lets a receiver notice lost datagrams; neither
;; side acts on it here, the master counts DAQ gaps by timestamps.

(define (xcp-eth-frame packet ctr)
  (define n (bytes-length packet))
  (bytes-append (bytes (arithmetic-shift n -8) (bitwise-and n #xFF)
                       (bitwise-and ctr #xFF) 0)
                packet))

;; Returns (cons ctr packet) for a well-formed datagram, #f otherwise.
(define (xcp-eth-unframe bs)
  (and (>= (bytes-length bs) 5)
       (let* ([len (+ (* 256 (bytes-ref bs 0)) (bytes-ref bs 1))]
              [have (- (bytes-length bs) 4)])
         (and (<= 1 len have)
              (cons (bytes-ref bs 2) (subbytes bs 4 (+ 4 len)))))))

;; The master side of a UDP link: the same pair of channels the command
;; layer already uses, bridged to one socket by two threads under a
;; per-link custodian. Every CTO taken off `to-slave` is framed with the
;; master counter and sent to the ECU; every datagram received is
;; unframed and lands on `to-master`, where the master reader sorts it
;; into a response or a DAQ frame.
(struct udp-link (to-slave to-master sock host port [ctr #:mutable] [custodian #:mutable])
  #:transparent)

(define (udp-ctr-next! ul)
  (define c (udp-link-ctr ul))
  (set-udp-link-ctr! ul (modulo (add1 c) 256))
  c)

;; Largest datagram the XCP slave can answer with (MAX_DTO + header),
;; padded for the UDP/IP headers a receiver never sees but a buffer
;; should not have to care about.
(define udp-buffer-size 1500)

(define (make-udp-link host port)
  (define sock (udp-open-socket))
  (udp-bind! sock "127.0.0.1" 0)
  (define to-slave (make-async-channel 256))
  (define to-master (make-async-channel))
  (define ul (udp-link to-slave to-master sock host port 0 #f))
  (define cust (make-custodian engine-custodian))
  (set-udp-link-custodian! ul cust)
  (parameterize ([current-custodian cust])
    (thread
     (lambda ()
       (let loop ()
         (define v (async-channel-get to-slave))
         (unless (eq? v 'eof)
           (with-handlers ([exn:fail? void])
             (udp-send-to sock host port (xcp-eth-frame v (udp-ctr-next! ul))))
           (loop)))))
    (thread
     (lambda ()
       (define buf (make-bytes udp-buffer-size))
       (let loop ()
         (with-handlers ([exn:fail? void])
           (define-values (n _src-host _src-port) (udp-receive! sock buf))
           (define framed (xcp-eth-unframe (subbytes buf 0 n)))
           (when framed (async-channel-put to-master (cdr framed))))
         (loop)))))
  ul)

;; The link pair the command layer connects through.
(define (udp-link-link ul) (cons (udp-link-to-slave ul) (udp-link-to-master ul)))

;; Ends the link: the sender stops, the receiver is shut down with its
;; custodian (it blocks in recv), then the socket is closed.
(define (udp-link-close! ul)
  (async-channel-put (udp-link-to-slave ul) 'eof)
  (define cust (udp-link-custodian ul))
  (when cust
    (custodian-shutdown-all cust)
    (set-udp-link-custodian! ul #f))
  (with-handlers ([exn:fail? void]) (udp-close (udp-link-sock ul))))

;; ---- XCP on TCP (master side) --------------------------------------------------
;;
;; Same Ethernet framing, but a byte stream: the receiver reads the
;; 4-byte header, then exactly LEN bytes. CTR stays 0 (TCP delivers in
;; order, so there is nothing to count). The command layer sees the
;; same channel pair as for UDP and the in-process link.
(struct tcp-link (to-slave to-master in out host port [custodian #:mutable]) #:transparent)

;; Reads one framed XCP packet from a stream; #f at end of stream.
(define (read-eth-packet in)
  (define header (read-bytes 4 in))
  (and (bytes? header) (= (bytes-length header) 4)
       (let* ([len (+ (* 256 (bytes-ref header 0)) (bytes-ref header 1))])
         (and (<= 1 len 65535)
              (let ([body (read-bytes len in)])
                (and (bytes? body) (= (bytes-length body) len) body))))))

(define (make-tcp-link host port)
  (define-values (in out)
    (with-handlers ([exn:fail:network?
                     (lambda (e)
                       (raise (make-exn:fail:xcp (format "xcp: tcp connect to ~a:~a failed: ~a" host port (exn-message e))
                                                  (current-continuation-marks) 'connect "connectFailed")))])
      (tcp-connect host port)))
  (define to-slave (make-async-channel 256))
  (define to-master (make-async-channel))
  (define tl (tcp-link to-slave to-master in out host port #f))
  (define cust (make-custodian engine-custodian))
  (set-tcp-link-custodian! tl cust)
  (parameterize ([current-custodian cust])
    (thread
     (lambda ()
       (let loop ()
         (define v (async-channel-get to-slave))
         (unless (eq? v 'eof)
           (with-handlers ([exn:fail? void])
             (write-bytes (xcp-eth-frame v 0) out)
             (flush-output out))
           (loop)))))
    (thread
     (lambda ()
       (let loop ()
         (define packet (with-handlers ([exn:fail? (lambda (_) #f)]) (read-eth-packet in)))
         (when packet
           (async-channel-put to-master packet)
           (loop))))))
  tl)

(define (tcp-link-link tl) (cons (tcp-link-to-slave tl) (tcp-link-to-master tl)))

;; Ends the link: the sender stops, the threads are shut down with their
;; custodian, then both ports are closed (the peer sees EOF).
(define (tcp-link-close! tl)
  (async-channel-put (tcp-link-to-slave tl) 'eof)
  (define cust (tcp-link-custodian tl))
  (when cust
    (custodian-shutdown-all cust)
    (set-tcp-link-custodian! tl #f))
  (with-handlers ([exn:fail? void]) (close-output-port (tcp-link-out tl)))
  (with-handlers ([exn:fail? void]) (close-input-port (tcp-link-in tl))))

;; Closes whichever transport the session holds (#f = in-process link).
(define (xcp-link-close! link)
  (cond
    [(not link) (void)]
    [(udp-link? link) (udp-link-close! link)]
    [(tcp-link? link) (tcp-link-close! link)]))

(define (xcp-link-transport link)
  (cond
    [(not link) (hasheq 'kind "virtual")]
    [(udp-link? link) (hasheq 'kind "udp" 'host (udp-link-host link) 'port (udp-link-port link))]
    [(tcp-link? link) (hasheq 'kind "tcp" 'host (tcp-link-host link) 'port (tcp-link-port link))]))

;; ---- master ------------------------------------------------------------------

(struct xcp-client (to-slave to-master resp-ch daq-frames max-cto max-dto timeout-ms)
  #:transparent
  #:extra-constructor-name make-xcp-client)

;; Thread lifecycle across API requests: every glaze request runs under
;; its own custodian, so a thread raised inside a handler dies with that
;; request. The master reader lives under this process-lifetime
;; custodian; each virtual ECU gets its own per-start custodian (see
;; start-virtual-ecu) so stop works from any context — kill-thread
;; demands the caller's custodian solely manage the thread, which a
;; later request cannot satisfy.
(define engine-custodian (make-custodian))

;; The reader thread owns the slave→master channel: responses go to
;; resp-ch, DAQ frames to daq-frames. It ends when 'eof arrives on the
;; link (xcp-stop-reader!).
(define (xcp-start-reader! client)
  (define to-master (xcp-client-to-master client))
  (define resp-ch (xcp-client-resp-ch client))
  (define frames (xcp-client-daq-frames client))
  (parameterize ([current-custodian engine-custodian])
    (thread
     (lambda ()
       (let loop ()
         (define v (sync to-master))
         (unless (eq? v 'eof)
           (when (and (bytes? v) (positive? (bytes-length v)))
             (async-channel-put (if (memq (bytes-ref v 0) (list PID-DAQ-REL PID-DAQ-ABS)) frames resp-ch) v))
           (loop)))))))

;; Ends the reader of a client whose ECU is gone (session replaced).
(define (xcp-stop-reader! client)
  (async-channel-put (xcp-client-to-master client) 'eof))

;; xcp-command*: one CTO in, the answering DTO out. DAQ frames never
;; reach resp-ch, so a measurement stream cannot stall a command.
(define (xcp-command* client cto)
  (async-channel-put (xcp-client-to-slave client) cto)
  (define v (sync/timeout (/ (xcp-client-timeout-ms client) 1000.0) (xcp-client-resp-ch client)))
  (cond
    [(not v)
     (raise (make-exn:fail:xcp (format "xcp: timeout after ~a ms" (xcp-client-timeout-ms client))
                               (current-continuation-marks) 'timeout "timeout"))]
    [(= (bytes-ref v 0) PID-ERR) (xcp-raise (if (> (bytes-length v) 1) (bytes-ref v 1) #x31))]
    [else v]))

;; The CONNECT handshake reads its own answer before the reader exists.
(define (xcp-connect #:link link #:timeout-ms [timeout-ms DEFAULT-TIMEOUT-MS])
  (define-values (to-slave to-master) (values (car link) (cdr link)))
  (async-channel-put to-slave (bytes CMD-CONNECT 0))
  (define v (sync/timeout (/ timeout-ms 1000.0) to-master))
  (cond
    [(not v)
     (raise (make-exn:fail:xcp "xcp: connect timeout" (current-continuation-marks) 'timeout "timeout"))]
    [(= (bytes-ref v 0) PID-ERR) (xcp-raise (bytes-ref v 1))]
    [else
     (define max-cto (bytes-ref v 5))
     (define max-dto (bytes->u16 v 6))
     (define client (make-xcp-client to-slave to-master (make-async-channel 4) (make-async-channel 4096)
                                     max-cto max-dto timeout-ms))
     (xcp-start-reader! client)
     client]))

;; ---- master command helpers -------------------------------------------------

(define (xcp-get-status client)
  (define r (xcp-command* client (bytes CMD-GET-STATUS)))
  (hash 'session (bytes-ref r 1) 'protection (bytes-ref r 2) 'config (bytes->u16 r 4)))

(define (xcp-get-id client [typ 0])
  (define r (xcp-command* client (bytes CMD-GET-ID typ)))
  (define n (bytes->u32 r 3))
  (bytes->string/utf-8 (subbytes r 7 (min (bytes-length r) (+ 7 n)))))

(define (xcp-disconnect client)
  (xcp-command* client (bytes CMD-DISCONNECT)))

;; SET_MTA: cmd, MTA number, address extension, reserved, address (4) = 8 bytes.
(define (xcp-set-mta client addr [mta 0])
  (xcp-command* client (bytes-append (bytes CMD-SET-MTA (if (zero? mta) 0 1) 0 0) (u32->bytes addr))))

(define (xcp-short-upload client addr n)
  (define r (xcp-command* client (bytes-append (bytes CMD-SHORT-UPLOAD n 0 0) (u32->bytes addr))))
  (subbytes r 1 (min (bytes-length r) (add1 n))))

(define (xcp-upload client addr n)
  (xcp-set-mta client addr)
  (define chunk (sub1 (xcp-client-max-cto client)))
  (let loop ([left n] [acc #""])
    (if (zero? left)
        acc
        (let* ([k (min left chunk)]
               [r (xcp-command* client (bytes CMD-UPLOAD k))]
               [data (subbytes r 1 (min (bytes-length r) (add1 k)))])
          (loop (- left k) (bytes-append acc data))))))

(define (xcp-download client addr data)
  (xcp-set-mta client addr)
  (xcp-download-next client 0 data))

;; DOWNLOAD (first block, MTA0 was set) then DOWNLOAD_NEXT blocks.
(define (xcp-download-next client addr-ext data)
  (define first-chunk (- (xcp-client-max-cto client) 2))
  (define next-chunk (- (xcp-client-max-cto client) 3))
  (cond
    [(zero? (bytes-length data)) (void)]
    [(<= (bytes-length data) first-chunk)
     (xcp-command* client (bytes-append (bytes CMD-DOWNLOAD (bytes-length data)) data))]
    [else
     (xcp-command* client (bytes-append (bytes CMD-DOWNLOAD first-chunk) (subbytes data 0 first-chunk)))
     (let loop ([rest (subbytes data first-chunk)])
       (unless (zero? (bytes-length rest))
         (define k (min (bytes-length rest) next-chunk))
         (xcp-command* client (bytes-append (bytes CMD-DOWNLOAD-NEXT k addr-ext) (subbytes rest 0 k)))
         (loop (subbytes rest k))))]))

(define (xcp-download-max client)
  (bytes-ref (xcp-command* client (bytes CMD-DOWNLOAD-MAX 0 0)) 1))

;; type: 0 = CRC16-CCITT-FALSE, 2 = CRC32 (ISO-HDLC). Returns the checksum.
;; The CRC occupies the last four bytes of the 8-byte answer (CRC16 in the
;; first two of them).
;; BUILD_CHECKSUM: cmd, type, reserved (2), length (4) = 8 bytes.
(define (xcp-build-checksum client addr n #:type [type 2])
  (xcp-set-mta client addr)
  (define r (xcp-command* client (bytes-append (bytes CMD-BUILD-CHECKSUM type 0 0) (u32->bytes n))))
  (if (= (bytes-ref r 1) 2)
      (bytes->u32 r 4)
      (bytes->u16 r 4)))

(define (xcp-set-cal-page client segment page #:mode [mode 1])
  (xcp-command* client (bytes CMD-SET-CAL-PAGE mode segment page)))

(define (xcp-get-cal-page client #:mode [mode 1])
  (define r (xcp-command* client (bytes CMD-GET-CAL-PAGE mode)))
  (cons (bytes-ref r 2) (bytes-ref r 3)))

(define (xcp-copy-cal-page client src-seg src-page dst-seg dst-page)
  (xcp-command* client (bytes CMD-COPY-CAL-PAGE src-seg src-page dst-seg dst-page)))

;; ---- master DAQ helpers -------------------------------------------------------

(define (xcp-daq-free client)
  (xcp-command* client (bytes CMD-FREE-DAQ)))

(define (xcp-daq-alloc client n)
  (xcp-command* client (bytes-append (bytes CMD-ALLOC-DAQ) (u16->bytes n))))

;; One ODT per DAQ list holds all entries (an ODT stays under MAX_DTO —
;; the caller sizes its entry list).
(define (xcp-daq-write-entries client daq entries #:timestamp? [timestamp? #t] #:prescaler [prescaler 1])
  (define n (length entries))
  (xcp-command* client (bytes-append (bytes CMD-ALLOC-ODT) (u16->bytes daq) (bytes 1)))
  (xcp-command* client (bytes-append (bytes CMD-ALLOC-ODT-ENTRY) (u16->bytes daq) (bytes 0) (bytes n)))
  (for ([en (in-list entries)] [i (in-naturals)])
    (xcp-command* client (bytes-append (bytes CMD-SET-DAQ-PTR) (u16->bytes daq) (bytes 0 i)))
    (xcp-command* client (bytes-append (bytes CMD-WRITE-DAQ 0 (cdr en) 0) (u32->bytes (car en)))))
  ;; SET_DAQ_LIST_MODE: cmd, mode, DAQ list (2), prescaler, event (2), priority.
  (xcp-command* client (bytes-append (bytes CMD-SET-DAQ-LIST-MODE (if timestamp? 2 0)) (u16->bytes daq)
                                    (bytes (max 1 prescaler)) (u16->bytes 0) (bytes 0))))

(define (xcp-daq-start client daq)
  (xcp-command* client (bytes-append (bytes CMD-START-STOP-DAQ-LIST 1 0) (u16->bytes daq) (bytes 0 0 0))))

(define (xcp-daq-stop client daq)
  (xcp-command* client (bytes-append (bytes CMD-START-STOP-DAQ-LIST 0 0) (u16->bytes daq) (bytes 0 0 0))))

(define (xcp-daq-clock client)
  (bytes->u64 (xcp-command* client (bytes CMD-GET-DAQ-CLOCK)) 1))

;; Drain the DAQ frames that arrived so far. `sizes` is the entry size
;; list of the DAQ list (in WRITE_DAQ order); timestamp? says whether the
;; list was configured with the timestamp header. Each frame decodes to
;; (hash 'odt 'timestamp(ms or #f) 'values(listof bytes)).
(define (xcp-daq-read client sizes #:timestamp? [timestamp? #t])
  (define ch (xcp-client-daq-frames client))
  (let loop ([acc '()])
    (define v (sync/timeout 0 ch))
    (if (not v)
        (reverse acc)
        (loop (cons (decode-daq-frame v sizes timestamp?) acc)))))

(define (decode-daq-frame frame sizes timestamp?)
  (define ts (if timestamp? (bytes->u32 frame 2) #f))
  (define payload (subbytes frame (if timestamp? 6 2)))
  (let loop ([remaining payload] [ss sizes] [acc '()])
    (if (or (null? ss) (not (first ss)) (< (bytes-length remaining) (first ss)))
        (hash 'odt (bytes-ref frame 1) 'timestamp ts 'values (reverse acc))
        (loop (subbytes remaining (first ss)) (rest ss)
              (cons (subbytes remaining 0 (first ss)) acc)))))

;; ---- slave ECU ------------------------------------------------------------------

(struct virtual-ecu (size pages mta0 mta1 xcp-page ecu-page daq-lists daq-ptr tick dropped flash-cb sim-cb to-slave to-master thread custodian
                        udp-sock udp-peer udp-ctr tcp-listener tcp-peer tcp-port)
  #:transparent
  #:mutable
  #:extra-constructor-name make-virtual-ecu)

(define (ecu-page-bytes e page)
  (hash-ref (virtual-ecu-pages e) page))

;; Reads on the XCP page (what the master addresses through the MTA).
(define (ecu-read-xcp e addr n)
  (define p (ecu-page-bytes e (virtual-ecu-xcp-page e)))
  (if (or (not p) (> (+ addr n) (bytes-length p)))
      (xcp-raise #x20)
      (subbytes p addr (+ addr n))))

(define (ecu-write-xcp! e addr data)
  (define p (ecu-page-bytes e (virtual-ecu-xcp-page e)))
  (if (or (not p) (> (+ addr (bytes-length data)) (bytes-length p)))
      (xcp-raise #x20)
      (bytes-copy! p addr data)))

;; Reads on the ECU page (what the simulated application uses); DAQ
;; entries sample this page so a page switch changes what the ECU sees.
(define (ecu-read-ecu e addr n)
  (define p (ecu-page-bytes e (virtual-ecu-ecu-page e)))
  (if (or (not p) (> (+ addr n) (bytes-length p)))
      (make-bytes n)
      (subbytes p addr (+ addr n))))

;; ---- slave dispatch ------------------------------------------------------------

;; A reply goes back the way the command came: the in-process channel,
;; or framed and sent to the UDP peer that is currently connected, or
;; written to the one accepted TCP connection.
(define (ecu-reply! e dto)
  (cond
    [(virtual-ecu-udp-sock e)
     => (lambda (sock)
          (define peer (virtual-ecu-udp-peer e))
          (when peer
            (define ctr (virtual-ecu-udp-ctr e))
            (set-virtual-ecu-udp-ctr! e (modulo (add1 ctr) 256))
            (with-handlers ([exn:fail? void])
              (udp-send-to sock (car peer) (cdr peer) (xcp-eth-frame dto ctr)))))]
    [(virtual-ecu-tcp-listener e)
     (define peer (virtual-ecu-tcp-peer e))
     (when peer
       (with-handlers ([exn:fail? void])
         (write-bytes (xcp-eth-frame dto 0) (cdr peer))
         (flush-output (cdr peer))))]
    [else (async-channel-put (virtual-ecu-to-master e) dto)]))

(define (ecu-ok! e [extra #""])
  (ecu-reply! e (bytes-append (bytes PID-OK) extra)))

(define (ecu-err! e code)
  (ecu-reply! e (bytes PID-ERR code)))

(define (ecu-page-exists? e seg page)
  (hash-has-key? (virtual-ecu-pages e) (cons seg page)))

(define (slave-handle! e cto)
  (define cmd (bytes-ref cto 0))
  (with-handlers ([exn:fail:xcp? (lambda (ex) (ecu-err! e (exn:fail:xcp-code ex)))])
    (match cmd
      [(== CMD-CONNECT)
       (ecu-ok! e (bytes 0 0 0 0 MAX-CTO (quotient MAX-DTO 256) (modulo MAX-DTO 256)))]
      [(== CMD-DISCONNECT)
       (ecu-ok! e)
       ;; The answer is on its way; a UDP slave answers the next master
       ;; that sends CONNECT, so the peer binding ends here.
       (set-virtual-ecu-udp-peer! e #f)]
      [(== CMD-GET-STATUS)
       (define running (for/or ([l (in-hash-values (virtual-ecu-daq-lists e))]) (hash-ref l 'running #f)))
       (ecu-ok! e (bytes (if running 4 0) 0 0 0 0 0))]
      [(== CMD-GET-COMM-MODE-INFO)
       (ecu-ok! e (bytes 0 0 0 0 0 0 0 0 1 0 1 0 0 0 0 0 0 0 0))]
      [(== CMD-GET-ID)
       (define typ (bytes-ref cto 1))
       (define text (case typ
                      [(0) #"Vernier virtual ECU (synthetic XCP slave)"]
                      [(1) #"vernier-demo"]
                      [else #""]))
       (ecu-ok! e (bytes-append (bytes 0 0) (u32->bytes (bytes-length text)) text))]
      [(== CMD-SET-MTA)
       (define addr (bytes->u32 cto 4))
       (if (bitwise-bit-set? (bytes-ref cto 1) 0)
           (set-virtual-ecu-mta1! e addr)
           (set-virtual-ecu-mta0! e addr))
       (ecu-ok! e)]
      [(== CMD-UPLOAD)
       (define n (bytes-ref cto 1))
       (define addr (virtual-ecu-mta0 e))
       (define data (ecu-read-xcp e addr n))
       (set-virtual-ecu-mta0! e (+ addr n))
       (ecu-ok! e data)]
      [(== CMD-SHORT-UPLOAD)
       (define n (bytes-ref cto 1))
       (define addr (bytes->u32 cto 4))
       (if (bitwise-bit-set? (bytes-ref cto 3) 0)
           (set-virtual-ecu-mta1! e addr)
           (set-virtual-ecu-mta0! e addr))
       (ecu-ok! e (ecu-read-xcp e addr n))]
      [(== CMD-DOWNLOAD)
       (define n (bytes-ref cto 1))
       (define data (subbytes cto 2 (+ 2 n)))
       (define addr (virtual-ecu-mta0 e))
       (ecu-write-xcp! e addr data)
       (set-virtual-ecu-mta0! e (+ addr n))
       (ecu-ok! e)]
      [(== CMD-DOWNLOAD-NEXT)
       (define n (bytes-ref cto 1))
       (define data (subbytes cto 3 (+ 3 n)))
       (define addr (virtual-ecu-mta0 e))
       (ecu-write-xcp! e addr data)
       (set-virtual-ecu-mta0! e (+ addr n))
       (ecu-ok! e)]
      [(== CMD-DOWNLOAD-MAX)
       (ecu-ok! e (bytes (sub1 MAX-CTO) 0))]
      [(== CMD-BUILD-CHECKSUM)
       (define typ (bytes-ref cto 1))
       (define n (bytes->u32 cto 4))
       (define addr (virtual-ecu-mta0 e))
       (define data (ecu-read-xcp e addr n))
       (define crc
         (case typ
           [(0) (xcp-crc16-ccitt data)]
           [(2) (xcp-crc32 data)]
           [else (xcp-raise #x11)]))
       (ecu-ok! e (bytes-append (bytes typ 0 0)
                                (if (= typ 2) (u32->bytes crc) (bytes-append (u16->bytes crc) (bytes 0 0)))))]
      [(== CMD-SET-CAL-PAGE)
       (define mode (bytes-ref cto 1))
       (define seg (bytes-ref cto 2))
       (define page (bytes-ref cto 3))
       (cond
         [(not (ecu-page-exists? e seg page)) (ecu-err! e #x18)]
         [(not (member mode '(0 1 2))) (ecu-err! e #x19)]
         [else
          (when (or (= mode 0) (= mode 2)) (set-virtual-ecu-ecu-page! e (cons seg page)))
          (when (or (= mode 1) (= mode 2)) (set-virtual-ecu-xcp-page! e (cons seg page)))
          (ecu-ok! e)])]
      [(== CMD-GET-CAL-PAGE)
       (define mode (bytes-ref cto 1))
       (cond
         [(not (member mode '(0 1))) (ecu-err! e #x19)]
         [else
          (define p (if (= mode 0) (virtual-ecu-ecu-page e) (virtual-ecu-xcp-page e)))
          (ecu-ok! e (bytes 0 (car p) (cdr p)))])]
      [(== CMD-GET-PAG-PROCESSOR-INFO)
       (ecu-ok! e (bytes-append (bytes 0 0 0 0 0) (u16->bytes 1) (u32->bytes (virtual-ecu-size e))))]
      [(== CMD-GET-SEGMENT-INFO)
       (define mode (bytes-ref cto 1))
       (define seg (bytes->u16 cto 2))
       (cond
         [(not (ecu-page-exists? e seg 0)) (ecu-err! e #x1A)]
         [(= mode 0)
          (ecu-ok! e (bytes-append (bytes 0 0 0 0 1 0) (u32->bytes 0) (u32->bytes (virtual-ecu-size e))))]
         [(= mode 2)
          (ecu-ok! e (bytes-append (bytes 0 0 0 0 1 0) (u32->bytes 0) (u32->bytes (virtual-ecu-size e))))]
         [else (ecu-err! e #x11)])]
      [(== CMD-GET-PAGE-INFO)
       (define seg (bytes->u16 cto 1))
       (define page (bytes-ref cto 3))
       (cond
         [(not (ecu-page-exists? e seg page)) (ecu-err! e #x18)]
         [else (ecu-ok! e (bytes 0 0 0 0 0 0 0 0 0 0 0 0))])]
      [(== CMD-COPY-CAL-PAGE)
       (define src (cons (bytes-ref cto 1) (bytes-ref cto 2)))
       (define dst (cons (bytes-ref cto 3) (bytes-ref cto 4)))
       (define srcp (hash-ref (virtual-ecu-pages e) src #f))
       (define dstp (hash-ref (virtual-ecu-pages e) dst #f))
       (cond
         [(not (and srcp dstp)) (ecu-err! e #x1A)]
         [else
          (bytes-copy! dstp 0 srcp 0)
          (when (and (= (car dst) 1) (virtual-ecu-flash-cb e))
            ((virtual-ecu-flash-cb e) (bytes-copy dstp)))
          (ecu-ok! e)])]
      [(== CMD-CLEAR-REQUEST) (ecu-ok! e)]
      [(== CMD-GET-DAQ-PROCESSOR-INFO)
       (ecu-ok! e (bytes-append (bytes 0) (u16->bytes 0) (u16->bytes 255) (u16->bytes 1)
                                (u16->bytes 255) (u16->bytes 255) (u16->bytes 255) (bytes 0 0 0 0)))]
      [(== CMD-GET-DAQ-EVENT-INFO)
       (define ev (bytes->u16 cto 1))
       (cond
         [(not (zero? ev)) (ecu-err! e #x14)]
         [else
          (define name #"Event_10ms")
          (ecu-ok! e (bytes-append (bytes 0 (bytes-length name)) (u16->bytes ev) (u32->bytes 10000000)
                                   (u16->bytes 255) (u16->bytes 255) (u16->bytes 1) (bytes 0 0) name))])]
      [(== CMD-FREE-DAQ)
       (set-virtual-ecu-daq-lists! e (hash))
       (ecu-ok! e)]
      [(== CMD-ALLOC-DAQ)
       (define n (bytes->u16 cto 1))
       (define first-odt
         (for/fold ([acc 0]) ([l (in-hash-values (virtual-ecu-daq-lists e))]) (+ acc (length (hash-ref l 'odts '())))))
       (let loop ([h (virtual-ecu-daq-lists e)] [next first-odt] [i 0])
         (if (>= i n)
             (set-virtual-ecu-daq-lists! e h)
             (loop (hash-set h (hash-count h) (hash 'odts '() 'running #f 'prescaler 1 'counter 0
                                                   'event 0 'timestamp #f 'abs #f 'first-odt next))
                   (add1 next) (add1 i))))
       (ecu-ok! e)]
      [(== CMD-ALLOC-ODT)
       (define daq (bytes->u16 cto 1))
       (define odt-count (bytes-ref cto 3))
       (define lst (hash-ref (virtual-ecu-daq-lists e) daq #f))
       (cond
         [(not lst) (ecu-err! e #x40)]
         [else
          (set-virtual-ecu-daq-lists! e (hash-set (virtual-ecu-daq-lists e) daq
                                                  (hash-set lst 'odts (make-list odt-count '()))))
          (ecu-ok! e)])]
      [(== CMD-ALLOC-ODT-ENTRY)
       (define daq (bytes->u16 cto 1))
       (define odt (bytes-ref cto 3))
       (define n (bytes-ref cto 4))
       (define lst (hash-ref (virtual-ecu-daq-lists e) daq #f))
       (cond
         [(not lst) (ecu-err! e #x40)]
         [(or (>= odt (length (hash-ref lst 'odts))) (positive? (length (list-ref (hash-ref lst 'odts) odt))))
          (xcp-raise #x13)]
         [else
          (set-virtual-ecu-daq-lists!
           e (hash-set (virtual-ecu-daq-lists e) daq
                       (hash-set lst 'odts (list-set (hash-ref lst 'odts) odt (make-list n #f)))))
          (ecu-ok! e)])]
      [(== CMD-SET-DAQ-LIST-MODE)
       (define daq (bytes->u16 cto 2))
       (define mode (bytes-ref cto 1))
       (define prescaler (bytes-ref cto 4))
       (define ev (bytes->u16 cto 5))
       (define lst (hash-ref (virtual-ecu-daq-lists e) daq #f))
       (cond
         [(not lst) (ecu-err! e #x40)]
         [(not (zero? ev)) (xcp-raise #x14)]
         [(bitwise-bit-set? mode 0) (xcp-raise #x13)] ; STIM is not supported by this slave
         [else
          (set-virtual-ecu-daq-lists!
           e (hash-set (virtual-ecu-daq-lists e) daq
                       (hash-set* lst 'prescaler (max 1 prescaler) 'event ev
                                 'timestamp (bitwise-bit-set? mode 1)
                                 'abs (bitwise-bit-set? mode 4))))
          (ecu-ok! e)])]
      [(== CMD-SET-DAQ-PTR)
       (set-virtual-ecu-daq-ptr! e (list (bytes->u16 cto 1) (bytes-ref cto 3) (bytes-ref cto 4)))
       (ecu-ok! e)]
      [(== CMD-WRITE-DAQ)
       (define size (bytes-ref cto 2))
       (define addr (bytes->u32 cto 4))
       (define ptr (virtual-ecu-daq-ptr e))
       (define lst (hash-ref (virtual-ecu-daq-lists e) (car ptr) #f))
       (define odts (and lst (hash-ref lst 'odts '())))
       (cond
         [(not lst) (ecu-err! e #x40)]
         [(or (>= (cadr ptr) (length odts))
              (>= (caddr ptr) (length (list-ref odts (cadr ptr)))))
          (xcp-raise #x13)]
         [else
          (define odt (list-ref odts (cadr ptr)))
          (set-virtual-ecu-daq-lists!
           e (hash-set (virtual-ecu-daq-lists e) (car ptr)
                       (hash-set lst 'odts (list-set odts (cadr ptr)
                                                     (list-set odt (caddr ptr) (cons addr size))))))
          (ecu-ok! e)])]
      [(== CMD-START-STOP-DAQ-LIST)
       (define start? (= (bytes-ref cto 1) 1))
       (define daq (bytes->u16 cto 3))
       (define lst (hash-ref (virtual-ecu-daq-lists e) daq #f))
       (cond
         [(not lst) (ecu-err! e #x40)]
         [else
          (set-virtual-ecu-daq-lists!
           e (hash-set (virtual-ecu-daq-lists e) daq
                       (hash-set* lst 'running start? 'counter 0)))
          (ecu-ok! e)])]
      [(== CMD-START-STOP-SYNCH) (ecu-ok! e)]
      [(== CMD-GET-DAQ-CLOCK)
       (ecu-ok! e (u64->bytes (virtual-ecu-tick e)))]
      [(== CMD-READ-DAQ) (ecu-ok! e (bytes 0))]
      [else (ecu-err! e #x11)])))

;; ---- slave tick ----------------------------------------------------------------

(define slave-tick-period-ms 1)

;; The simulation hook runs first (it writes the ECU page the way an ECU
;; application would), then every running DAQ list whose prescaler window
;; is due emits its ODTs. Frames the master has not drained are counted
;; in `dropped`, never silently lost.
(define (slave-tick! e)
  (set-virtual-ecu-tick! e (add1 (virtual-ecu-tick e)))
  (define sim (virtual-ecu-sim-cb e))
  (when sim
    (with-handlers ([exn:fail? void]) (sim (virtual-ecu-tick e))))
  (for ([daq (in-list (sort (hash-keys (virtual-ecu-daq-lists e)) <))])
    (define lst (hash-ref (virtual-ecu-daq-lists e) daq))
    (when (hash-ref lst 'running #f)
      (define counter (add1 (hash-ref lst 'counter 0)))
      (if (>= counter (hash-ref lst 'prescaler 1))
          (begin
            (set-virtual-ecu-daq-lists!
             e (hash-set (virtual-ecu-daq-lists e) daq (hash-set lst 'counter 0)))
            (emit-odts! e lst (virtual-ecu-tick e)))
          (set-virtual-ecu-daq-lists!
           e (hash-set (virtual-ecu-daq-lists e) daq (hash-set lst 'counter counter)))))))

(define (emit-odts! e lst tick)
  (define abs? (hash-ref lst 'abs #f))
  (define ts? (hash-ref lst 'timestamp #f))
  (define first-odt (hash-ref lst 'first-odt 0))
  (for ([odt (in-list (hash-ref lst 'odts '()))] [i (in-naturals)])
    (define entries (filter values odt))
    (unless (null? entries)
      (define frame
        (bytes-append (bytes (if abs? PID-DAQ-ABS PID-DAQ-REL) (if abs? (+ first-odt i) i))
                      (if ts? (u32->bytes (modulo tick #x100000000)) #"")
                      (bytes-append*
                       (for/list ([en (in-list entries)])
                         (ecu-read-ecu e (car en) (cdr en))))))
      (ecu-reply! e frame))))

;; ---- slave lifecycle --------------------------------------------------------

;; flash-image: the bytes of segment 1 page 0 at boot (or #f for zeros).
;; RAM page 0 (working) and page 1 (reference) start as copies of it.
(define (start-virtual-ecu #:size [size 65536]
                           #:link [link (make-virtual-link)]
                           #:flash-image [flash-image #f]
                           #:on-flash [on-flash #f]
                           #:udp-port [udp-port #f]
                           #:tcp-port [tcp-port #f])
  (define flash (if (and flash-image (= (bytes-length flash-image) size))
                    (bytes-copy flash-image)
                    (make-bytes size)))
  (define pages (hash (cons 0 0) (bytes-copy flash) (cons 0 1) (bytes-copy flash) (cons 1 0) flash))
  (define ecu
    (make-virtual-ecu size pages 0 0 (cons 0 0) (cons 0 0) (hash) (list 0 0 0) 0 0 on-flash #f
                      (car link) (cdr link) #f #f #f #f 0 #f #f 0))
  ;; Per-start custodian under the process-lifetime engine custodian: the
  ;; slave thread must outlive the request that created it, and stop must
  ;; work from any later request.
  (define cust (make-custodian engine-custodian))
  (set-virtual-ecu-custodian! ecu cust)
  (set-virtual-ecu-thread!
   ecu
   (parameterize ([current-custodian cust])
     (thread (lambda () (slave-loop! ecu)))))
  (when udp-port
    (define sock (udp-open-socket))
    (udp-bind! sock #f udp-port)
    (set-virtual-ecu-udp-sock! ecu sock)
    (parameterize ([current-custodian cust])
      (thread (lambda () (udp-receive-loop! ecu sock))))
    ;; A fresh slave has no peer until a CONNECT arrives.
    (set-virtual-ecu-udp-peer! ecu #f))
  (when tcp-port
    (define-values (listener port) (tcp-listen-free tcp-port))
    (set-virtual-ecu-tcp-listener! ecu listener)
    (set-virtual-ecu-tcp-port! ecu port)
    (parameterize ([current-custodian cust])
      (thread (lambda () (tcp-accept-loop! ecu listener)))))
  ecu)

;; Listens on `preferred`, or on the first free port above 49152 when
;; preferred is 0. Returns (listener port). The port is tracked here
;; instead of read back from tcp-addresses, whose port value is not
;; reliable on every Racket build.
(define (tcp-listen-free [preferred 0])
  (define (try p)
    (with-handlers ([exn:fail:network? (lambda (_) #f)]) (tcp-listen p 4 #t)))
  (if (positive? preferred)
      (values (try preferred) preferred)
      (let loop ([p (+ 49152 (random 10000))])
        (define l (try p))
        (if l (values l p) (loop (add1 p))))))


;; XCP on TCP serves one connection at a time: accept, read framed
;; packets from it until the master closes, then accept the next. While a
;; connection is open a second master waits in the backlog.
(define (tcp-accept-loop! e listener)
  (let loop ()
    (with-handlers ([exn:fail? void])
      (define-values (in out) (tcp-accept listener))
      (define peer (cons in out))
      (set-virtual-ecu-tcp-peer! e peer)
      (let read-loop ()
        (define packet (with-handlers ([exn:fail:network? (lambda (_) #f)]) (read-eth-packet in)))
        (cond
          [packet (async-channel-put (virtual-ecu-to-slave e) packet) (read-loop)]
          [else
           (when (eq? (virtual-ecu-tcp-peer e) peer) (set-virtual-ecu-tcp-peer! e #f))
           (with-handlers ([exn:fail? void]) (close-input-port in))
           (with-handlers ([exn:fail? void]) (close-output-port out))])))
    (loop)))

;; The port the slave's UDP socket is bound to (0 when not on UDP). The
;; 4-value form of udp-addresses is the one that reports the port.
(define (virtual-ecu-udp-port e)
  (define sock (virtual-ecu-udp-sock e))
  (if sock
      (call-with-values (lambda () (udp-addresses sock #t))
        (lambda (_h p . _) (if (number? p) p 0)))
      0))

;; Blocks on the socket, hands every well-formed XCP packet to the slave
;; loop through the command channel. The first datagram that reaches an
;; unconnected slave binds the peer (XCP on UDP: the slave answers the
;; address the CONNECT came from); while a peer is bound, datagrams from
;; any other address are dropped.
(define (udp-receive-loop! e sock)
  (define buf (make-bytes udp-buffer-size))
  (let loop ()
    (define-values (n src-host src-port) (udp-receive! sock buf))
    (define framed (xcp-eth-unframe (subbytes buf 0 n)))
    (when framed
      (define packet (cdr framed))
      (define peer (virtual-ecu-udp-peer e))
      (cond
        [(not peer)
         (set-virtual-ecu-udp-peer! e (cons src-host src-port))
         (async-channel-put (virtual-ecu-to-slave e) packet)]
        [(and (equal? (car peer) src-host) (equal? (cdr peer) src-port))
         (async-channel-put (virtual-ecu-to-slave e) packet)]
        [else (void)]))
    (loop)))

;; The slave sleeps on its command channel until the next tick boundary
;; and catches up the logical ticks that elapsed in one pass. The wait
;; never drops below `slave-min-wait-ms`: the OS timer granularity is
;; ~15 ms on Windows and a 1 ms wait would busy-spin a core (the first
;; acceptance run showed the virtual ECU at ~70% of a core). The DAQ
;; stream keeps its 1 ms prescaler semantics because catch-up ticks are
;; counted, not skipped; only command latency is bounded by the floor.
(define slave-min-wait-ms 16)

(define (slave-loop! e)
  (let loop ([next-at (current-inexact-milliseconds)])
    (define now (current-inexact-milliseconds))
    (define wait (max (/ slave-min-wait-ms 1000.0) (/ (- next-at now) 1000.0)))
    (define v (sync/timeout wait (virtual-ecu-to-slave e)))
    (cond
      [v
       (with-handlers ([exn:fail? (lambda (ex) (log-error "vernier: slave error: ~a" (exn-message ex)))])
         (slave-handle! e v))
       (loop next-at)]
      [else
       (define behind (max 0 (inexact->exact (floor (/ (- (current-inexact-milliseconds) next-at)
                                                    slave-tick-period-ms)))))
       (define due (max 1 (min behind 100)))
       (with-handlers ([exn:fail? (lambda (ex) (log-error "vernier: slave tick error: ~a" (exn-message ex)))])
         (for ([_ (in-range due)]) (slave-tick! e)))
       ;; Never accumulate a debt: a long GC pause runs one batch, then
       ;; the schedule resumes from now.
       (loop (max (+ next-at (* due slave-tick-period-ms))
                  (- (current-inexact-milliseconds) slave-tick-period-ms)))])))

(define (stop-virtual-ecu! e)
  (define cust (virtual-ecu-custodian e))
  (when cust
    (custodian-shutdown-all cust)
    (set-virtual-ecu-custodian! e #f)
    (set-virtual-ecu-thread! e #f))
  (define sock (virtual-ecu-udp-sock e))
  (when sock
    (with-handlers ([exn:fail:filesystem? void])
      (udp-close sock))
    (set-virtual-ecu-udp-sock! e #f))
  (define listener (virtual-ecu-tcp-listener e))
  (when listener
    (with-handlers ([exn:fail? void]) (tcp-close listener))
    (set-virtual-ecu-tcp-listener! e #f))
  (define peer (virtual-ecu-tcp-peer e))
  (when peer
    (with-handlers ([exn:fail? void]) (close-output-port (cdr peer)))
    (with-handlers ([exn:fail? void]) (close-input-port (car peer)))
    (set-virtual-ecu-tcp-peer! e #f)))

;; ---- memory helpers for the application ------------------------------------

(define (virtual-ecu-link e) (cons (virtual-ecu-to-slave e) (virtual-ecu-to-master e)))

;; Write bytes on the ECU page (what the simulated application uses) —
;; the simulation hook's write face.
(define (virtual-ecu-mem-set! e addr data)
  (bytes-copy! (hash-ref (virtual-ecu-pages e) (virtual-ecu-ecu-page e)) addr data))

(define (virtual-ecu-mem-get e addr n)
  (subbytes (hash-ref (virtual-ecu-pages e) (virtual-ecu-ecu-page e)) addr (+ addr n)))

;; Read a slice of a page by (segment . page) — the workbench compares the
;; working page against flash with it.
(define (virtual-ecu-page-get e seg page addr n)
  (subbytes (hash-ref (virtual-ecu-pages e) (cons seg page)) addr (+ addr n)))

(define (virtual-ecu-set-sim! e cb) (set-virtual-ecu-sim-cb! e cb))

(define (virtual-ecu-daq-running? e)
  (for/or ([l (in-hash-values (virtual-ecu-daq-lists e))]) (hash-ref l 'running #f)))

;; ---- checksums -----------------------------------------------------------

(define (xcp-crc16-ccitt data)
  (let loop ([crc #xFFFF] [i 0])
    (if (= i (bytes-length data))
        crc
        (loop (bitwise-and (bitwise-xor (arithmetic-shift crc 8)
                                         (hash-ref crc16-table (bitwise-xor (arithmetic-shift crc -8)
                                                                            (bytes-ref data i))))
                           #xFFFF)
              (add1 i)))))

(define (xcp-crc32 data)
  (bitwise-xor
   (let loop ([crc #xFFFFFFFF] [i 0])
     (if (= i (bytes-length data))
         crc
         (loop (bitwise-xor (arithmetic-shift crc -8) (hash-ref crc32-table (bitwise-and (bitwise-xor crc (bytes-ref data i)) #xFF)))
               (add1 i))))
   #xFFFFFFFF))

(define crc16-table
  (for/hash ([i (in-range 256)])
    (values i
            (let loop ([c (arithmetic-shift i 8)] [j 0])
              (if (= j 8)
                  c
                  (loop (if (bitwise-bit-set? c 15)
                            (bitwise-xor (bitwise-and (arithmetic-shift c 1) #xFFFF) #x1021)
                            (bitwise-and (arithmetic-shift c 1) #xFFFF))
                        (add1 j)))))))

(define crc32-table
  (for/hash ([i (in-range 256)])
    (values i
            (let loop ([c i] [j 0])
              (if (= j 8)
                  c
                  (loop (bitwise-xor (arithmetic-shift c -1)
                                     (if (odd? c) #xEDB88320 0))
                        (add1 j)))))))
