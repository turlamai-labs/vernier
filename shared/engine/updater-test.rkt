#lang racket/base

;; Update engine tests (glaze/managed-update, transport via Waybill):
;; the offline trust chain — sign a manifest with a throwaway Ed25519 key
;; the way the release pipeline does, verify and select through the same
;; code the live checker uses — plus the feed-URL contract, the rollout
;; bucket's one-key whitelist, the fail-closed contracts of the managed
;; controller (HTTPS only, installed package format), and the failed-check
;; contract against an unreachable feed. Waybill only speaks HTTPS, so the
;; download happy path is exercised by the release pipeline's upgrade
;; qualification against the real signed feed.

(require crypto
         crypto/all
         glaze/update
         glaze/managed-update
         json
         net/base64
         (prefix-in u: "updater.rkt")
         rackunit
         racket/file
         racket/path)

(use-all-factories!)

;; Every state-file touch lands in a throwaway data dir.
(define test-data-dir (make-temporary-file "vernier-updater-home-~a" 'directory))

(test-case "embedded identity is coherent and the key is configured"
  (check-equal? u:app-identifier "com.turlamai.vernier")
  (check-equal? u:update-key-id "vernier-2026-12")
  (define embedded-der (base64-decode (string->bytes/utf-8 u:update-public-key-b64)))
  (parameterize ([u:current-data-dir test-data-dir])
    (define path (u:public-key-path))
    (check-equal? (file->bytes path) embedded-der)
    ;; same key -> same file, no rewrite churn
    (check-equal? (u:public-key-path) path)
    ;; a hand-edited trust file is replaced by the embedded key
    (with-output-to-file path #:exists 'truncate/replace
      (lambda () (write-bytes #"tampered")))
    (void (u:public-key-path))
    (check-equal? (file->bytes path) embedded-der))
  (check-equal? (u:manifest-url)
                "https://github.com/turlamai-labs/vernier/releases/latest/download/update-manifest.json")
  (check-not-false (memq (u:platform-symbol) '(macos windows linux)))
  (check-not-false (memq (u:architecture-symbol) '(arm64 x64)))
  (check-not-false (memq (u:installed-installer) '(dmg msi tar.gz))))

(test-case "VERNIER_UPDATE_MANIFEST overrides the feed url; empty counts as unset"
  (putenv "VERNIER_UPDATE_MANIFEST" "https://feed.test/vernier/")
  (check-equal? (u:manifest-url) "https://feed.test/vernier/update-manifest.json")
  (putenv "VERNIER_UPDATE_MANIFEST" "")
  (check-equal? (u:manifest-url)
                "https://github.com/turlamai-labs/vernier/releases/latest/download/update-manifest.json"))

(test-case "data dir, download path and rollout bucket live under the data dir"
  (parameterize ([u:current-data-dir test-data-dir])
    (check-equal? (u:updater-data-dir) test-data-dir)
    (define bucket0 (u:rollout-bucket))
    (check-true (exact-integer? bucket0))
    (check-true (<= 0 bucket0 99))
    (check-equal? (u:rollout-bucket) bucket0)
    (define doc
      (with-input-from-file (build-path test-data-dir "updater-state.json") read))
    (check-equal? (hash-ref doc 'rollout-bucket) bucket0)
    (check-equal? (length (hash-keys doc)) 1)
    (define path (u:download-path))
    (check-equal? (u:parent-directory path) (build-path test-data-dir "updates"))
    (check-not-false (regexp-match? #px"vernier-update\\.(msi|dmg|tar\\.gz)$"
                                    (path->string path)))))

(test-case "updater-state whitelist: one integer key, nothing else"
  (parameterize ([u:current-data-dir test-data-dir])
    (define path (build-path test-data-dir "updater-state.json"))
    (with-output-to-file path #:exists 'truncate
      (lambda () (write (hasheq 'evil "x"))))
    (define bucket (u:rollout-bucket))
    (define doc (with-input-from-file path read))
    (check-false (hash-has-key? doc 'evil))
    (check-equal? (hash-ref doc 'rollout-bucket) bucket)))

;; ---- offline trust chain ----------------------------------------------------

(define priv (generate-private-key 'eddsa '((curve ed25519))))
;; glaze verifies against a key file: the throwaway public key lands in the
;; same data dir as the updater state.
(define pub (u:write-spki-file! (pk-key->datum priv 'SubjectPublicKeyInfo) test-data-dir))

(define (signed-bytes #:component [component 'app] #:platform [platform #f])
  (define manifest
    (update-manifest
     u:app-identifier "9.9.9" 7 'stable
     "2026-12-01T00:00:00Z" "0.0.0" #f #t 100
     (list (update-artifact (or platform (u:platform-symbol))
                            (u:architecture-symbol)
                            "https://dl.example/vernier-9.9.9"
                            (make-string 64 #\0)
                            1234
                            (u:installed-installer)
                            '()
                            #f
                            component))))
  ;; Same wrapper shape glaze's signing command writes: schema, base64
  ;; payload, Ed25519 signature over the exact payload bytes.
  (define payload (update-manifest->payload-bytes manifest))
  (define (b64 v) (bytes->string/utf-8 (base64-encode v #"")))
  (define signature (b64 (pk-sign priv payload)))
  (string->bytes/utf-8
   (jsexpr->string
    (hasheq 'schema update-manifest-schema-version
            'payload (b64 payload)
            'signature (hasheq 'algorithm "ed25519" 'key_id "vernier-test" 'value signature)))))

(define (config-for version)
  (updater-config u:app-identifier version 'stable
                  (u:platform-symbol) (u:architecture-symbol)
                  pub "vernier-test" 0 (* 800 1024 1024)))

(test-case "signed manifest verifies with the expected key id; other keys fail closed"
  (define verified
    (verify-signed-update-manifest (open-input-bytes (signed-bytes))
                                   pub #:key-id "vernier-test"))
  (check-equal? (update-manifest-version verified) "9.9.9")
  (check-exn exn:fail?
             (lambda ()
               (verify-signed-update-manifest (open-input-bytes (signed-bytes))
                                              pub #:key-id "some-other-key")))
  (check-exn exn:fail?
             (lambda ()
               (verify-signed-update-manifest (open-input-bytes #"{}")
                                              (u:public-key-path)))))

(test-case "select-update needs the installed format and the app component"
  (define config
    (updater-config u:app-identifier "0.0.1" 'stable
                    (u:platform-symbol) (u:architecture-symbol)
                    pub "vernier-test" 0 (* 800 1024 1024)))
  (define verified
    (verify-signed-update-manifest (open-input-bytes (signed-bytes))
                                   pub #:key-id "vernier-test"))
  (define candidate (select-update config verified #:installer (u:installed-installer)))
  (check-true (update-candidate? candidate))
  (check-equal? (update-artifact-component (update-candidate-artifact candidate)) 'app)
  (check-false (select-update (config-for "9.9.9") verified #:installer (u:installed-installer)))
  ;; a manifest for a different installed format selects nothing (no
  ;; fallback between package formats)
  (define other-format
    (if (eq? (u:installed-installer) 'msi) 'zip 'msi))
  (check-false (select-update config
                              (verify-signed-update-manifest
                               (open-input-bytes
                                (signed-bytes #:component 'app))
                               pub #:key-id "vernier-test")
                              #:installer other-format))
  ;; a CLI component never satisfies the app's selection
  (check-false (select-update config
                              (verify-signed-update-manifest
                               (open-input-bytes (signed-bytes #:component 'cli))
                               pub #:key-id "vernier-test")
                              #:installer (u:installed-installer))))

;; ---- managed controller contracts -------------------------------------------

(test-case "controller refuses a non-HTTPS feed url"
  (check-exn exn:fail?
             (lambda ()
               (make-managed-updater (config-for "0.0.1")
                                     "http://127.0.0.1:9/update-manifest.json"
                                     (build-path test-data-dir "updates" "x.msi")
                                     #:installer (u:installed-installer)))))

(test-case "check against an unreachable feed lands on the error phase"
  (parameterize ([u:current-data-dir test-data-dir])
    (putenv "VERNIER_UPDATE_MANIFEST" "https://127.0.0.1:9/vernier/update-manifest.json")
    (define st (u:update-check! "0.0.1"))
    (check-true (hash? st))
    ;; non-blocking: the first snapshot is checking; poll to a terminal phase
    (define deadline (+ (current-seconds) 60))
    (let loop ()
      (when (and (not (member (hash-ref st 'phase) '("available" "up-to-date" "error" "cancelled")))
                 (< (current-seconds) deadline))
        (sleep 0.1)
        (set! st (u:update-state "0.0.1"))
        (loop)))
    (check-equal? (hash-ref st 'phase) "error")
    (check-true (string? (hash-ref st 'error)))
    (check-false (hash-ref st 'availableVersion))
    ;; a download without a candidate is refused and reported, not raised
    (define st2 (u:update-download! "0.0.1"))
    (check-true (hash? st2))
    (putenv "VERNIER_UPDATE_MANIFEST" "")))

(delete-directory/files test-data-dir)
