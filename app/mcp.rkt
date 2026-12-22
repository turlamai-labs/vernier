#lang racket/base

;; Vernier MCP server — the agent-facing surface over stdio JSON-RPC 2.0
;; (MCP stdio transport, family pattern). Exposes the SAME engine
;; operations the GUI and the CLI drive (app/face.rkt): one engine, one
;; truth. One process, sequential requests, exits on EOF; nothing is
;; written to stdout except protocol responses.
;;
;; Run: racket app/mcp.rkt  (an MCP client connects over stdio)

(require json
         "../shared/engine/main.rkt"
         "face.rkt")

(define PROTOCOL-VERSION "2024-11-05")

;; ---- tool schemas ----------------------------------------------------------

(define (schema-of properties required)
  (hasheq 'type "object"
          'properties properties
          'required required
          'additionalProperties #f))

(define (str-schema desc) (hasheq 'type "string" 'description desc))
(define (num-schema desc) (hasheq 'type "number" 'description desc))
(define (int-schema desc) (hasheq 'type "integer" 'description desc))

(define (tool-def name desc schema)
  (hasheq 'name name 'description desc 'inputSchema schema))

(define page-schema
  (str-schema "Page to read from: work (default), reference or flash"))

(define TOOL-DEFS
  (list
   (tool-def "vernier_a2l_state"
             "The loaded ECU description: path, module, counts of measurements / characteristics / conversions and the DAQ state."
             (schema-of (hasheq) '()))
   (tool-def "vernier_a2l_demo"
             "Load the synthetic demo description and boot the virtual ECU (hardware-free). Fresh session."
             (schema-of (hasheq) '()))
   (tool-def "vernier_a2l_open"
             "Open an A2L description file by path and boot the virtual ECU for it."
             (schema-of (hasheq 'path (str-schema "A2L file path")) '("path")))
   (tool-def "vernier_ecu_connect"
             "Connect the description (the loaded one, or `path`) to a real ECU over XCP; reads and writes then go to that ECU instead of the virtual one. `transport` is \"udp\" (default) or \"tcp\"."
             (schema-of (hasheq 'host (str-schema "ECU host name or IP address")
                                'port (int-schema "ECU XCP port (UDP or TCP)")
                                'transport (str-schema "udp (default) or tcp")
                                'path (str-schema "A2L file path (default: the loaded description)"))
                        '("host" "port")))
   (tool-def "vernier_ecu_disconnect"
             "Disconnect from the real ECU and boot the virtual ECU for the loaded description again."
             (schema-of (hasheq) '()))
   (tool-def "vernier_measurements"
             "Every measurement in the description: name, description, address, data type, size, unit and conversion."
             (schema-of (hasheq) '()))
   (tool-def "vernier_measurement_read"
             "Read one measurement now: raw value, physical value and the formatted text."
             (schema-of (hasheq 'name (str-schema "Measurement name") 'page page-schema)
                        '("name")))
   (tool-def "vernier_characteristics"
             "Every characteristic: name, type (VALUE / CURVE / MAP), address, data type, dimensions, unit, conversion and axes."
             (schema-of (hasheq) '()))
   (tool-def "vernier_characteristic_read"
             "Read a characteristic's cells (row-major), decoded physical and raw, with its axis points."
             (schema-of (hasheq 'name (str-schema "Characteristic name") 'page page-schema)
                        '("name")))
   (tool-def "vernier_characteristic_write"
             "Write a characteristic on the working page. VALUE: one `value`. CURVE / MAP: flat `values` in index order (physical values; tables that do not invert are written as raw values)."
             (schema-of (hasheq 'name (str-schema "Characteristic name")
                                'value (num-schema "Physical value for a VALUE")
                                'values (hasheq 'type "array" 'items (hasheq 'type "number")
                                                 'description "Flat list of values, row-major"))
                        '("name")))
   (tool-def "vernier_cal_page"
             "Which XCP page the master edits and which ECU page the application runs on."
             (schema-of (hasheq) '()))
   (tool-def "vernier_cal_copy"
             "Copy one calibration page onto another: working page to flash is the burn; reference to working is the restore."
             (schema-of (hasheq 'srcSegment (int-schema "Source segment (0 = RAM)")
                                'srcPage (int-schema "Source page (0 working, 1 reference)")
                                'dstSegment (int-schema "Target segment (1 = flash)")
                                'dstPage (int-schema "Target page"))
                        '()))
   (tool-def "vernier_cal_checksum"
             "Checksum of a characteristic on one page (CRC32 by default); compare work against flash to tell burned from not yet burned."
             (schema-of (hasheq 'name (str-schema "Characteristic name")
                                'type (int-schema "0 = CRC16-CCITT, 2 = CRC32 (default)")
                                'page page-schema)
                        '("name")))
   (tool-def "vernier_daq_start"
             "Start the DAQ stream on the named measurements with a prescaler in 1 ms ticks."
             (schema-of (hasheq 'names (hasheq 'type "array" 'items (hasheq 'type "string")
                                              'description "Measurement names")
                                'prescaler (int-schema "Period in 1 ms ticks (default 10)"))
                        '("names")))
   (tool-def "vernier_daq_poll"
             "Frames that arrived since the last poll: timestamp and every entry decoded (raw, physical, text)."
             (schema-of (hasheq) '()))
   (tool-def "vernier_daq_stop" "Stop the DAQ stream." (schema-of (hasheq) '()))))

;; Tool names are "vernier_<op>"; the op is the face-ops key.
(define (call-tool name args)
  (face-call (substring name (string-length "vernier_")) args))

;; ---- protocol loop ------------------------------------------------------------

(define (handle msg)
  (define id (hash-ref msg 'id #f))
  (define method (hash-ref msg 'method #f))
  (case method
    [("initialize")
     (hasheq 'jsonrpc "2.0" 'id id
             'result (hasheq 'protocolVersion PROTOCOL-VERSION
                             'capabilities (hasheq 'tools (hasheq))
                             'serverInfo (hasheq 'name "vernier"
                                                 'version app-version)))]
    [("notifications/initialized") (void)]
    [("tools/list")
     (hasheq 'jsonrpc "2.0" 'id id 'result (hasheq 'tools TOOL-DEFS))]
    [("tools/call")
     (define params (hash-ref msg 'params (hasheq)))
     (define name (hash-ref params 'name ""))
     (define args (hash-ref params 'arguments (hasheq)))
     (with-handlers
         ([exn:fail?
           (lambda (e)
             (hasheq 'jsonrpc "2.0" 'id id
                     'result (hasheq
                              'content
                              (list (hasheq 'type "text"
                                            'text (format "error: ~a" (exn-message e))))
                              'isError #t)))])
       (define payload (call-tool name args))
       (hasheq 'jsonrpc "2.0" 'id id
               'result (hasheq
                        'content
                        (list (hasheq 'type "text"
                                      'text (jsexpr->string payload)))
                        'isError (not (hash-ref payload 'ok #f)))))]
    [("ping") (hasheq 'jsonrpc "2.0" 'id id 'result (hasheq))]
    [else
     (if id
         (hasheq 'jsonrpc "2.0" 'id id
                 'error (hasheq 'code -32601 'message "method not found"))
         (void))]))

(define (serve)
  (let loop ()
    (define line (read-line))
    (unless (eof-object? line)
      (define msg
        (with-handlers ([exn:fail? (lambda (_e) #f)])
          (string->jsexpr line)))
      (when (hash? msg)
        (define response (handle msg))
        (when (hash? response)
          (write-json response)
          (newline)
          (flush-output)))
      (loop))))

(module+ main (serve))

(module+ test
  (require rackunit racket/list)
  ;; The protocol contract in process: initialize, list, and a real
  ;; calibration drive — demo, write, checksum, burn, poll, stop.
  (define (call method args)
    (handle (hasheq 'jsonrpc "2.0" 'id 1 'method method 'params args)))
  (define init (handle (hasheq 'jsonrpc "2.0" 'id 1 'method "initialize")))
  (check-equal? (hash-ref (hash-ref init 'result) 'protocolVersion) PROTOCOL-VERSION)
  (define listed (hash-ref (hash-ref (call "tools/list" (hasheq)) 'result) 'tools))
  (check-true (if (member "vernier_a2l_demo" (map (lambda (t) (hash-ref t 'name)) listed)) #t #f))
  (define (payload msg)
    (define content (hash-ref (hash-ref msg 'result) 'content))
    (string->jsexpr (hash-ref (first content) 'text)))
  (define demo (payload (call "tools/call" (hasheq 'name "vernier_a2l_demo" 'arguments (hasheq)))))
  (check-true (hash-ref demo 'ok))
  (define written (payload (call "tools/call"
                                 (hasheq 'name "vernier_characteristic_write"
                                         'arguments (hasheq 'name "Demo.gain" 'value 2.0)))))
  (check-true (hash-ref written 'ok))
  (define burned (payload (call "tools/call"
                                (hasheq 'name "vernier_cal_copy"
                                        'arguments (hasheq 'srcSegment 0 'srcPage 0
                                                           'dstSegment 1 'dstPage 0)))))
  (check-true (hash-ref burned 'ok))
  (define work (payload (call "tools/call" (hasheq 'name "vernier_cal_checksum"
                                                   'arguments (hasheq 'name "Demo.gain" 'page "work")))))
  (define flash (payload (call "tools/call" (hasheq 'name "vernier_cal_checksum"
                                                    'arguments (hasheq 'name "Demo.gain" 'page "flash")))))
  (check-equal? (hash-ref (hash-ref work 'result) 'checksum)
                 (hash-ref (hash-ref flash 'result) 'checksum))
  (check-true (hash-ref (face-call "daq_start" (hasheq 'names '("Demo.rpm") 'prescaler 5)) 'ok))
  (sleep 0.1)
  (define polled (payload (call "tools/call" (hasheq 'name "vernier_daq_poll" 'arguments (hasheq)))))
  (check-true (hash-ref polled 'ok))
  (check-true (pair? (hash-ref (hash-ref polled 'result) 'frames)))
  (check-true (hash-ref (payload (call "tools/call"
                                       (hasheq 'name "vernier_daq_stop" 'arguments (hasheq)))) 'ok))
  ;; An unknown tool answers isError, never a crash; the failure payload
  ;; carries the stable key as a JSON string.
  (define bad (call "tools/call" (hasheq 'name "nope" 'arguments (hasheq))))
  (check-true (hash-ref (hash-ref bad 'result) 'isError))
  (define bad-write (call "tools/call" (hasheq 'name "vernier_characteristic_write"
                                               'arguments (hasheq 'name "Demo.nope" 'value 1))))
  (check-equal? (hash-ref (payload bad-write) 'error-key) "err-unknown-characteristic")
  (check-true (hash? (call "ping" (hasheq))))
  (check-equal? (handle (hasheq 'jsonrpc "2.0" 'method "notifications/initialized")) (void)))
