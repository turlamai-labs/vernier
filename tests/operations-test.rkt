#lang racket/base

;; Agent entry point contract (#6): the operation table is the whole agent
;; surface. The command line and the MCP server are generated from it, so
;; this file checks the table, then the CLI and MCP adapters over it.

(require json
         keel/cli
         keel/error
         keel/operation
         mcp-stdio/operations
         rackunit
         racket/port
         "../app/operations.rkt")

(define (ok-value name input)
  (define result (call-operation vernier-operations name input))
  (unless (call-result-ok? result)
    (fail "~a failed: ~a" name (call-result-value result)))
  (call-result-value result))

(define (error-code name input)
  (define result (call-operation vernier-operations name input))
  (check-false (call-result-ok? result) (format "~a unexpectedly succeeded" name))
  (app-error-code (call-result-value result)))

;; ---- table ------------------------------------------------------------------

(check-equal? (operation-table-names vernier-operations)
              '("a2l_demo" "a2l_open" "a2l_state" "cal_checksum" "cal_copy"
                "cal_page" "characteristic_read" "characteristic_write"
                "characteristics" "daq_poll" "daq_start" "daq_stop"
                "ecu_connect" "ecu_disconnect" "measurement_read" "measurements"))

(define state (ok-value "a2l_state" (hash)))
(check-equal? (hash-ref state "module") "DemoECU")
(check-equal? (hash-ref state "measurements") 6)
(check-false (hash-ref (hash-ref state "daq") "running"))

(define measurements (ok-value "measurements" (hash)))
(check-equal? (map (lambda (m) (hash-ref m "name")) measurements)
              '("Demo.rpm" "Demo.torque" "Demo.throttle" "Demo.temp" "Demo.counter" "Demo.state"))

(define gain (ok-value "characteristic_read" (hash "name" "Demo.gain")))
(check-equal? (hash-ref gain "name") "Demo.gain")

(define written (ok-value "characteristic_write" (hash "name" "Demo.gain" "value" 2.5)))
(define cells (hash-ref (hash-ref written "state") "cells"))
(check-equal? (hash-ref (car (car cells)) "raw") 250)

(define checksum (ok-value "cal_checksum" (hash "name" "Demo.gain")))
(check-equal? (hash-ref checksum "name") "Demo.gain")

(define copied (ok-value "cal_copy" (hash "srcSegment" 0 "srcPage" 0
                                          "dstSegment" 1 "dstPage" 0)))
(check-equal? (hash-ref (hash-ref copied "target") "segment") 1)

(define daq (ok-value "daq_start" (hash "names" "Demo.rpm,Demo.torque" "prescaler" 5)))
(check-true (hash-ref daq "running"))
(sleep 0.1)
(define polled (ok-value "daq_poll" (hash)))
(check-true (pair? (hash-ref polled "frames")))
(check-false (hash-ref (ok-value "daq_stop" (hash)) "running"))

;; ---- errors -----------------------------------------------------------------

(check-equal? (error-code "characteristic_write" (hash "name" "Demo.nope" "value" 1.0))
              "err-unknown-characteristic")
(check-equal? (error-code "measurement_read" (hash "name" "Demo.nope"))
              "err-unknown-measurement")
(check-equal? (error-code "daq_start" (hash "names" " "))
              "err-daq-empty")
(check-equal? (error-code "a2l_open" (hash "path" ""))
              "err-file-missing")
(check-equal? (error-code "characteristic_write" (hash "value" 1))
              "invalid-args")
(check-equal? (error-code "nope" (hash)) "unknown-operation")

;; ---- CLI --------------------------------------------------------------------

(define (cli . args)
  (define out (open-output-string))
  (define code (operations-cli vernier-operations args
                               #:program "vernier" #:version "test" #:out out))
  (cons code (with-input-from-string (get-output-string out) read-json)))

(define run (cli "a2l_demo"))
(check-equal? (car run) 0)
(check-equal? (hash-ref (cdr run) 'module) "DemoECU")

(define failed (cli "characteristic_write" "name=Demo.nope" "value=1"))
(check-equal? (car failed) 1)
(check-equal? (hash-ref (hash-ref (cdr failed) 'error) 'code) "err-unknown-characteristic")

(define usage (cli "no-such-operation"))
(check-equal? (car usage) 2)
(check-equal? (hash-ref (hash-ref (cdr usage) 'error) 'code) "usage")

(define listing (cli "--help"))
(check-equal? (car listing) 0)
(check-equal? (hash-ref (cdr listing) 'program) "vernier")
(check-equal? (length (hash-ref (cdr listing) 'operations)) 16)

;; ---- MCP: the real server over pipes ---------------------------------------

(define serve (dynamic-require 'mcp-stdio 'serve))
(define tools (tools-from-operations vernier-operations))

(define-values (client->server-in client->server-out) (make-pipe))
(define-values (server->client-in server->client-out) (make-pipe))
(void (thread (lambda () (serve #:name "vernier-test" #:version "0" #:tools tools
                                #:in client->server-in
                                #:out server->client-out))))

(define next-id (box 0))
(define (send! object)
  (write-json object client->server-out)
  (newline client->server-out)
  (flush-output client->server-out))
(define (reply)
  (unless (sync/timeout 30 server->client-in)
    (fail "no MCP reply within 30s"))
  (define message (with-handlers ([exn:fail? (lambda (_) #f)])
                    (string->jsexpr (read-line server->client-in))))
  (unless (hash? message) (fail "non-JSON MCP reply"))
  message)
(define (request method params)
  (define id (begin0 (unbox next-id) (set-box! next-id (add1 (unbox next-id)))))
  (send! (hasheq 'jsonrpc "2.0" 'id id 'method method 'params params))
  (define message (reply))
  (check-equal? (hash-ref message 'id) id)
  message)
(define (result-text message)
  (hash-ref (car (hash-ref (hash-ref message 'result) 'content)) 'text))

(define init (request "initialize" (hasheq 'protocolVersion "2024-11-05"
                                           'capabilities (hasheq)
                                           'clientInfo (hasheq 'name "test" 'version "0"))))
(check-equal? (hash-ref (hash-ref init 'result) 'protocolVersion) "2024-11-05")
(send! (hasheq 'jsonrpc "2.0" 'method "notifications/initialized" 'params (hasheq)))

(define listed (request "tools/list" (hasheq)))
(check-equal? (length (hash-ref (hash-ref listed 'result) 'tools)) 16)

;; The acceptance loop through MCP: write on the working page, burn it to
;; flash, and both pages answer the same checksum.
(void (result-text (request "tools/call" (hasheq 'name "characteristic_write"
                                                 'arguments (hasheq 'name "Demo.gain" 'value 2.0)))))
(void (result-text (request "tools/call" (hasheq 'name "cal_copy"
                                                 'arguments (hasheq 'srcSegment 0 'srcPage 0
                                                                    'dstSegment 1 'dstPage 0)))))
(define (checksum-text page)
  (string->jsexpr (result-text (request "tools/call"
                                        (hasheq 'name "cal_checksum"
                                                'arguments (hasheq 'name "Demo.gain" 'page page))))))
(check-equal? (hash-ref (checksum-text "work") 'checksum)
              (hash-ref (checksum-text "flash") 'checksum))

;; Keel errors surface as MCP tool errors carrying the same code.
(define bad (request "tools/call" (hasheq 'name "characteristic_write"
                                         'arguments (hasheq 'name "Demo.nope" 'value 1.0))))
(check-true (hash-ref (hash-ref bad 'result) 'isError))
(define bad-body (string->jsexpr (result-text bad)))
(check-equal? (hash-ref bad-body 'code) "err-unknown-characteristic")
