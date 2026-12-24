#lang racket/base

;; Online update engine — glaze/managed-update on top of glaze/update.
;;
;; The engine fetches the Ed25519-signed update manifest published as a
;; release asset (releases/latest/download/update-manifest.json), verifies
;; the signature against the public key embedded here BEFORE parsing,
;; selects the artifact for this platform and installed package format,
;; downloads it through Waybill (HTTPS only, bounded transfer, signed size
;; + SHA-256 checked) and stages it under the data directory. Installation
;; is the user's action: the UI offers the staged installer; nothing runs
;; without confirmation.
;;
;; Shape: every route is non-blocking. `update-check!` / `update-download!`
;; reserve an operation on the controller and return the state snapshot;
;; the UI polls `update-state`. A failed check or download lands in phase
;; "error" with a reason string (never raw exception text) so the UI can
;; word "no update" and "cannot verify right now" differently.
;;
;; Note on crypto factories: glaze/update pins its provider set to
;; libcrypto at module load; do not require crypto/all here — factory
;; FFIs load at import time and the gmp factory kills packaged runtimes
;; on hosts without libgmp. Plain `crypto` is only for the rollout bucket.

(require crypto
         (only-in crypto/libcrypto libcrypto-factory)
         glaze/update
         (only-in glaze/managed-update
                  make-managed-updater
                  managed-updater-start-check!
                  managed-updater-start-download!
                  managed-updater-state)
         net/base64
         racket/file
         racket/list
         racket/path
         racket/string)

(crypto-factories (list libcrypto-factory))

(provide app-identifier
         update-key-id
         update-public-key-b64
         release-page-base
         manifest-url
         public-key-path
         write-spki-file!
         parent-directory
         platform-symbol
         architecture-symbol
         installed-installer
         current-data-dir
         updater-data-dir
         download-path
         rollout-bucket
         vernier-updater
         update-check!
         update-download!
         update-state)

;; ---------- release identity ---------------------------------------------

;; application_id inside the signed manifest; glaze build must be run with
;; the same --identifier.
(define app-identifier "com.turlamai.vernier")

;; YYYY-MM of the key's introduction; the signing script and the release
;; validate job refuse a key that does not pair with the public key below.
(define update-key-id "vernier-2026-12")

;; SubjectPublicKeyInfo DER, base64 — generated once by
;; scripts/update-keys.sh. The private half lives only in the keys vault
;; and the CI secret UPDATE_ED25519_PRIVATE_KEY_B64. Rotation: ship a build
;; that trusts the next key before releases stop being signed with this one.
(define update-public-key-b64
  "MCowBQYDK2VwAyEAyhqmNpYUlowltwajgS+JcoIaoGQ2UQyY4BDGvVqxWWA=")

(define release-page-base
  "https://github.com/turlamai-labs/vernier/releases")

;; The manifest lives at the moving "latest" location; artifact URLs inside
;; it are pinned to the concrete tag by the release pipeline.
;; VERNIER_UPDATE_MANIFEST overrides the URL for tests (must be https; an
;; empty value counts as unset because putenv cannot delete entries).
(define (manifest-url)
  (define override (getenv "VERNIER_UPDATE_MANIFEST"))
  (string-append
   (string-trim
    (if (and override (non-empty-string? (string-trim override)))
        override
        (string-append release-page-base "/latest/download"))
    "/" #:right? #t)
   "/update-manifest.json"))

(define (base64-string->bytes value)
  (base64-decode (string->bytes/utf-8 value)))

;; ---------- trust root -------------------------------------------------------

;; Glaze verifies against a public-key FILE (PEM or raw 44-byte
;; SubjectPublicKeyInfo DER), so the embedded key is materialized once
;; under the updater data dir and the controller receives that path. The
;; file is rewritten only when its bytes drift, so a stale or hand-edited
;; copy can never redirect trust.
;; path-only returned the same directory (trailing separator added) for a
;; path that already ends in a directory name on this Racket/Windows
;; host, so a parent walk never terminated. Derive the parent from the
;; path components instead, and treat a lost race (another thread created
;; the level first) as success.
(define (parent-directory dir)
  (define parts (explode-path dir))
  (and (>= (length parts) 2)
       (apply build-path (take parts (sub1 (length parts))))))

(define (ensure-directory* dir)
  (unless (directory-exists? dir)
    (define parent (parent-directory dir))
    (when parent (ensure-directory* parent))
    (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
      (unless (directory-exists? dir)
        (make-directory dir)))))

(define (write-spki-file! der [directory (build-path (updater-data-dir) "keys")])
  (define path (build-path directory (format "~a.der" update-key-id)))
  (ensure-directory* directory)
  (unless (and (file-exists? path)
               (equal? (with-handlers ([exn:fail? (lambda (_) #f)]) (file->bytes path)) der))
    (define temporary (make-temporary-file "vernier-key~a" #f directory))
    (with-output-to-file temporary #:exists 'truncate/replace
      (lambda () (write-bytes der)))
    (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
      (rename-file-or-directory temporary path #t)))
  path)

;; Path to the embedded Ed25519 public key in the form glaze consumes.
(define (public-key-path)
  (write-spki-file! (base64-string->bytes update-public-key-b64)))

;; ---------- platform identity --------------------------------------------

;; Symbols as glaze release manifests spell them.
(define (platform-symbol)
  (case (system-type 'os)
    [(macosx) 'macos]
    [(windows) 'windows]
    [else 'linux]))

(define (architecture-symbol)
  (case (system-type 'arch)
    [(aarch64 arm64) 'arm64]
    [else 'x64]))

;; The package format this installation was installed from: the updater
;; selects exactly that artifact (no fallback between formats, glaze rule).
;; Windows ships the MSI, macOS the DMG, Linux the portable archive.
(define (installed-installer)
  (case (system-type 'os)
    [(macosx) 'dmg]
    [(windows) 'msi]
    [else 'tar.gz]))

;; ---------- data dir and rollout bucket ------------------------------------

;; Resolution order: current-data-dir (tests and tools inject a temp dir),
;; $VERNIER_DATA_DIR, then the per-user cache directory.
(define current-data-dir (make-parameter #f))

(define (updater-data-dir)
  (or (current-data-dir)
      (let ([from-env (getenv "VERNIER_DATA_DIR")])
        (if (and from-env (non-empty-string? from-env))
            (simple-form-path from-env)
            (build-path (find-system-path 'cache-dir) "vernier")))))

;; The controller takes one destination path fixed at construction; the
;; staged file is renamed to the versioned name by the UI once downloaded.
(define (download-path)
  (build-path (updater-data-dir) "updates"
              (format "vernier-update.~a"
                      (case (installed-installer)
                        [(msi) "msi"]
                        [(dmg) "dmg"]
                        [else "tar.gz"]))))

;; Stable 0..99 bucket per installation so staged rollouts do not flap.
;; Only `rollout-bucket` is persisted: a corrupt or hand-edited state file
;; must not grow into product data.
(define (updater-state-path)
  (build-path (updater-data-dir) "updater-state.json"))

(define (read-updater-state)
  (define path (updater-state-path))
  (if (file-exists? path)
      (with-handlers ([exn:fail? (lambda (_) (hasheq))])
        (define doc (with-input-from-file path read))
        (if (hash? doc) doc (hasheq)))
      (hasheq)))

(define (rollout-bucket)
  (define existing (hash-ref (read-updater-state) 'rollout-bucket #f))
  (if (and existing (exact-integer? existing) (<= 0 existing 99))
      existing
      (let ([bucket
             (modulo (integer-bytes->integer (crypto-random-bytes 4) #t #t)
                     100)])
        (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
          (ensure-directory* (parent-directory (updater-state-path)))
          (call-with-output-file (updater-state-path)
            #:exists 'truncate/replace
            (lambda (out) (write (hasheq 'rollout-bucket bucket) out))))
        bucket)))

;; ---------- controller -------------------------------------------------------

(define (make-config current-version)
  (updater-config app-identifier
                  current-version
                  'stable
                  (platform-symbol)
                  (architecture-symbol)
                  (public-key-path)
                  update-key-id
                  (rollout-bucket)
                  (* 800 1024 1024)))

;; One controller per installed version; it is rebuilt after an update
;; (the version changes) and on demand for tests.
(define controller-box (box #f))

(define (vernier-updater current-version)
  (define existing (unbox controller-box))
  (if (and existing
           (equal? (car existing) current-version))
      (cdr existing)
      (let ([c (make-managed-updater (make-config current-version)
                                     (manifest-url)
                                     (download-path)
                                     #:installer (installed-installer)
                                     #:component 'app)])
        (ensure-directory* (parent-directory (download-path)))
        (set-box! controller-box (cons current-version c))
        c)))

;; Reserve a check. A conflicting start (operation already running) is
;; reported as state, not raised on the engine thread.
(define (update-check! current-version)
  (define c (vernier-updater current-version))
  (with-handlers ([exn:fail? (lambda (_) (void))])
    (managed-updater-start-check! c))
  (managed-updater-state c))

(define (update-download! current-version)
  (define c (vernier-updater current-version))
  (with-handlers ([exn:fail? (lambda (_) (void))])
    (managed-updater-start-download! c))
  (managed-updater-state c))

(define (update-state current-version)
  (managed-updater-state (vernier-updater current-version)))
