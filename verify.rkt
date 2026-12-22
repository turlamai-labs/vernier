#lang racket/base

;; Non-interactive native-UI acceptance check for Vernier.
;;
;; Beyond the family scaffold gate (page boots, title and URL commit,
;; window captures), this drives the FIRST-RUN TASK end to end through
;; the real WebView: it navigates to `index.html?connect=1` — the
;; bootstrap query the frontend understands (family product-acceptance
;; contract; never require a human click) — and asserts from inside the
;; engine that the page actually drove the session: the DAQ stream
;; delivers decoded frames. A second navigation opens the demo gain in
;; the editor (`&char=Demo.gain`) and a route-level round trip proves
;; the calibration loop: write on the working page, checksum differs
;; from flash, burn, checksum matches. Captures are the visual
;; evidence; engine prints feed the measurement record in DESIGN.md.

(require racket/file
         racket/format
         racket/list
         racket/set
         racket/string
         glaze
         "main.rkt"
         "shared/engine/main.rkt"
         "shared/engine/xcp.rkt"
         (prefix-in en: "shared/i18n/en.rkt")
         (prefix-in zh: "shared/i18n/zh.rkt"))

(define verdicts '())

;; Progress lines flushed immediately, so a hung run shows its last gate.
(define (trace fmt . args)
  (apply printf fmt args)
  (newline)
  (flush-output))

(define (shot-ok? path)
  (and path (file-exists? path) (> (file-size path) 0)))

(define (deadline-for ms)
  (+ (current-inexact-milliseconds) ms))

(define (wait-until ok? ms)
  (let loop ()
    (cond
      [(ok?) #t]
      [(>= (current-inexact-milliseconds) (deadline-for ms)) #f]
      [else (sleep 0.2) (loop)])))

(define (with-query url . params)
  (string-append url (if (regexp-match? #rx"\\?" url) "&" "?")
                 (string-join params "&")))

;; Gate 0: every key exists in both languages — the UI never shows a raw
;; key because a translation is missing.
(define i18n-aligned?
  (equal? (list->set (hash-keys en:strings))
          (list->set (hash-keys zh:strings))))

(define-values (_kind stop)
  (run-app #:public-dir public
           #:api api
           #:title "Vernier"
           #:width 1440
           #:height 900
           #:app-id vernier-app-id
           #:window-state #f
           #:on-ready
           (lambda (wv url)
             (trace "[verify] on-ready url=~a" url)
             ;; Gate 1: the shell commits in the real WebView.
             (define loaded? (wait-until
                               (lambda () (equal? (webview-title wv) "Vernier"))
                               15000))
             (trace "[verify] gate1 loaded=~a" loaded?)
             (define boot-url-ok? (and loaded? (equal? (webview-url wv) url)))

             ;; Gate 2: the first-run task. The page reloads with the
             ;; bootstrap query and starts the DAQ by itself; the engine
             ;; session must show frames arriving.
             (define daq-running? #f)
             (define daq-frames 0)
             (when loaded?
               (webview-navigate wv (with-query url "connect=1"))
               (trace "[verify] navigated connect=1")
               ;; Let the navigation finish before touching the WebView
               ;; again (the page sets its own title while booting).
               (sleep 1.5)
               (trace "[verify] settled; waiting for DAQ frames")
               (set! daq-running?
                     (wait-until
                       (lambda ()
                         (trace "[verify] poll attempt")
                         (define r
                           (engine
                            (lambda ()
                              (define sess (current-session))
                              (trace "[verify] worker: session ~a" (and sess 'ok))
                              (define p (daq-poll sess))
                              (trace "[verify] worker: running=~a frames=~a" (hash-ref p 'running) (length (hash-ref p 'frames '())))
                              p)))
                         (trace "[verify] poll returned")
                         (and (hash-ref r 'running #f)
                              (let ([n (length (hash-ref r 'frames '()))])
                                (set! daq-frames (+ daq-frames n))
                                (positive? daq-frames))))
                       10000)))
             (trace "[verify] gate2 daq-running=~a frames=~a" daq-running? daq-frames)

             ;; Steady state so the capture shows live numbers.
             (when daq-running? (sleep 1.5))
             (define shot (and daq-running? (webview-capture! wv)))
             (trace "[verify] gate3 shot=~a" shot)
             (when shot (printf "[verify] screenshot = ~a\n" shot))
             (when daq-running?
               (printf "[verify] daq frames decoded = ~a\n" daq-frames))

             ;; Gate 3: the editor face over the same session, opened on
             ;; the demo gain through the bootstrap query.
             (define editor-shot #f)
             (when daq-running?
               (webview-navigate wv (with-query url "connect=1" "char=Demo.gain"))
               (trace "[verify] navigated char=Demo.gain")
               (sleep 1.5)
               (set! editor-shot (webview-capture! wv)))
             (trace "[verify] gate4 editor-shot=~a" editor-shot)
             (when editor-shot
               (printf "[verify] editor screenshot = ~a\n" editor-shot))

             ;; Gate 4: the calibration loop through the engine the
             ;; routes call: write on the working page, the checksum
             ;; differs from flash until the page is burned.
             (define cal-loop-ok? #f)
             (when daq-running?
               (define result
                 (engine
                  (lambda ()
                    (define sess (current-session))
                    (define written (characteristic-write! sess "Demo.gain" 2.0 '()))
                    (define gain-after
                      (hash-ref (car (car (hash-ref (characteristic-read sess "Demo.gain" "work")
                                                 'cells)))
                                'phys))
                    (define crc-work (hash-ref (cal-checksum sess "Demo.gain" 2 "work") 'checksum))
                    (define crc-flash (hash-ref (cal-checksum sess "Demo.gain" 2 "flash") 'checksum))
                    (define differs? (not (= crc-work crc-flash)))
                    (cal-page-copy! sess 0 0 1 0)
                    (define crc-flash-2 (hash-ref (cal-checksum sess "Demo.gain" 2 "flash") 'checksum))
                    (hasheq 'written (hash-ref written 'written) 'gain gain-after
                            'differs differs? 'burned (= crc-work crc-flash-2)))))
               (trace "[verify] cal loop result = ~a" result)
               (set! cal-loop-ok?
                     (and (= (hash-ref result 'written) 1)
                          (= (hash-ref result 'gain) 2.0)
                          (hash-ref result 'differs)
                          (hash-ref result 'burned))))

             ;; Gate 6: the connect dialog's path over a real socket. A TCP
             ;; face on a second virtual ECU stands in for the real one;
             ;; the page connects through the same code the form submits,
             ;; the DAQ must restart on the new session, and `ecu=virtual`
             ;; returns to the built-in ECU.
             (define tcp-ok? #f)
             (define tcp-back-ok? #f)
             (define tcp-shot #f)
             (define dialog-shot #f)
             (when daq-running?
               (define slave (start-virtual-ecu #:tcp-port 0))
               (define port (virtual-ecu-tcp-port slave))
               (trace "[verify] tcp slave port=~a" port)
               (define (transport-kind)
                 (with-handlers ([exn:fail? (lambda (_) #f)])
                   (engine
                    (lambda ()
                      (hash-ref (hash-ref (model-summary (current-session)) 'transport) 'kind)))))
               ;; The dialog as the user opens it (capture only).
               (webview-navigate wv (with-query url "dialog=connect"))
               (sleep 1.5)
               (set! dialog-shot (webview-capture! wv))
               (trace "[verify] gate6 dialog-shot=~a" dialog-shot)
               (when dialog-shot
                 (printf "[verify] dialog screenshot = ~a\n" dialog-shot))
               (define (frames-arriving?)
                 (engine
                  (lambda ()
                    (define p (daq-poll (current-session)))
                    (and (hash-ref p 'running #f)
                         (pair? (hash-ref p 'frames '()))))))
               (webview-navigate wv (with-query url "connect=1"
                                      (format "ecu=127.0.0.1:~a/tcp" port)))
               (set! tcp-ok?
                     (wait-until
                       (lambda ()
                         (and (equal? (transport-kind) "tcp")
                              (with-handlers ([exn:fail? (lambda (_) #f)])
                                (frames-arriving?))))
                       15000))
               (trace "[verify] gate6 tcp-connected=~a" tcp-ok?)
               (when tcp-ok?
                 (sleep 1)
                 (set! tcp-shot (webview-capture! wv))
                 (trace "[verify] gate6 shot=~a" tcp-shot))
               (webview-navigate wv (with-query url "connect=1" "ecu=virtual"))
               (set! tcp-back-ok?
                     (wait-until (lambda () (equal? (transport-kind) "virtual")) 15000))
               (trace "[verify] gate6 back-to-virtual=~a" tcp-back-ok?)
               (stop-virtual-ecu! slave))

             ;; Gate 7: the Chinese face renders from the same engine
             ;; strings (the language comes from the WebView locale; the
             ;; route-level string table is what the page displays).
             (define zh-strings-ok?
               (and (hash-ref zh:strings 'action-burn #f)
                    (hash-ref en:strings 'action-burn #f)
                    i18n-aligned?))

             (set! verdicts
                   (list (cons 'page-loaded loaded?)
                         (cons 'url boot-url-ok?)
                         (cons 'daq-running daq-running?)
                         (cons 'daq-frames (and daq-running? (positive? daq-frames)))
                         (cons 'capture (shot-ok? shot))
                         (cons 'editor-capture (shot-ok? editor-shot))
                         (cons 'calibration-loop cal-loop-ok?)
                         (cons 'tcp-connect tcp-ok?)
                         (cons 'dialog-capture (shot-ok? dialog-shot))
                         (cons 'tcp-capture (shot-ok? tcp-shot))
                         (cons 'back-to-virtual tcp-back-ok?)
                         (cons 'i18n-aligned zh-strings-ok?)))
             (trace "[verify] closing window")
             (webview-close wv)
             (trace "[verify] window closed"))))

(void (stop))
(trace "[verify] app stopped")

(for ([verdict (in-list verdicts)])
  (printf "[verify] ~a = ~a\n" (car verdict) (cdr verdict)))

(unless (and (pair? verdicts) (andmap cdr verdicts))
  (eprintf "[verify] native UI verification failed\n")
  (exit 1))

(displayln "[verify] ALL PASS")
