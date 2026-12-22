#lang racket/base

;; Vernier command line: one entry per operation of the agent operation
;; table (#6). Usage:
;;
;;   racket app/cli.rkt --help
;;   racket app/cli.rkt a2l_demo
;;   racket app/cli.rkt characteristic_write name=Demo.gain value=2.0
;;   racket app/cli.rkt daq_start names=Demo.rpm,Demo.torque prescaler=10
;;   racket app/cli.rkt daq_poll
;;
;; Results print as JSON; the exit code is 0 for success, 1 when the
;; operation reports an error (printed as JSON on stdout), 2 for usage
;; errors. The virtual ECU boots with the demo description; set
;; VERNIER_BOOT_A2L to boot with another description.

(require keel/cli
         "../shared/engine/main.rkt"
         "operations.rkt")

(module+ main
  (exit (operations-cli vernier-operations
                        (current-command-line-arguments)
                        #:program "vernier"
                        #:version app-version)))
