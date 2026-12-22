#lang racket/base

;; Vernier MCP server: a stdio JSON-RPC process an MCP client launches.
;; The tools are generated from the same operation table the command line
;; uses (app/operations.rkt), so the two agent entry points can never drift
;; apart (#6). Point an MCP client at it:
;;
;;   { "mcpServers": { "vernier": { "command": "racket",
;;                                  "args": ["app/mcp.rkt"] } } }
;;
;; stdout carries protocol frames only; diagnostics go to stderr.

(require keel/operation
         mcp-stdio
         mcp-stdio/operations
         "../shared/engine/main.rkt"
         "operations.rkt")

(module+ main
  (serve #:name "vernier"
         #:version app-version
         #:tools (tools-from-operations vernier-operations)))
