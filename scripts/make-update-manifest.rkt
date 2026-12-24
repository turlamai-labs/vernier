#lang racket/base

;; Build update-manifest.json for a release and sign it — the glaze signed
;; wrapper format (schema, base64 payload, Ed25519 signature with a key id)
;; every installed Vernier verifies through glaze/update against the public
;; key embedded in shared/engine/updater.rkt.
;;
;;   racket scripts/make-update-manifest.rkt <tag> <dist-dir> <key-der>
;;
;;   <tag>       release tag, e.g. v0.1.0 (must match VERSION)
;;   <dist-dir>  directory holding the release payloads the pipeline built:
;;                 vernier-<ver>-macos-arm64.dmg      (what the updater installs)
;;                 vernier-<ver>-macos-arm64.zip     (portable download)
;;                 vernier-<ver>-windows-x64.msi     (what the updater installs)
;;                 vernier-<ver>-windows-x64.zip     (portable download)
;;                 vernier-<ver>-linux-x64.tar.gz   (what the updater installs)
;;   <key-der>   Ed25519 private key, PKCS#8 DER (CI decodes the
;;               UPDATE_ED25519_PRIVATE_KEY_B64 secret into a temp file).
;;
;; Fail-closed: the signing key must pair with the embedded public key, and
;; the written wrapper is verified through the client's own verification
;; path before the script reports success.

(require crypto
         (only-in crypto/libcrypto libcrypto-factory)
         glaze/update
         (only-in glaze/signing sha256-file)
         json
         net/base64
         racket/date
         racket/file
         racket/format
         racket/list
         racket/match
         racket/string
         (file "../shared/engine/updater.rkt"))

(crypto-factories (list libcrypto-factory))

(define (b64 value) (string-trim (bytes->string/utf-8 (base64-encode value #""))))

(define (fail . parts)
  (eprintf "::error::~a\n" (string-append* parts))
  (exit 1))

(define argv (vector->list (current-command-line-arguments)))
(unless (= 3 (length argv))
  (eprintf "usage: make-update-manifest.rkt <tag> <dist-dir> <key-der>\n")
  (exit 2))

(define tag (list-ref argv 0))
(define dist (path->complete-path (list-ref argv 1)))
(define key-path (path->complete-path (list-ref argv 2)))
(define (strip-prefix p s)
  (if (string-prefix? s p) (substring s (string-length p)) s))
(define version (string-trim (strip-prefix "v" tag)))

(unless (string=? version (string-trim (file->string "VERSION")))
  (fail "tag " tag " does not match VERSION"))

(define base-url
  (format "https://github.com/turlamai-labs/vernier/releases/download/~a" tag))

;; Trust-root guard: the key signing this manifest must be the pair of the
;; key installed clients trust, or the release would ship a feed every
;; client rejects.
(define private-key
  (with-handlers ([exn:fail? (lambda (_) (fail "signing key cannot be parsed"))])
    (datum->pk-key (file->bytes key-path) 'OneAsymmetricKey)))
(define signing-public
  (datum->pk-key (pk-key->datum private-key 'rkt-public) 'rkt-public))
(unless (string=? (b64 (pk-key->datum signing-public 'SubjectPublicKeyInfo))
                  update-public-key-b64)
  (fail "signing key does not match the public key embedded in shared/engine/updater.rkt"))

(define (payload-name platform arch installer)
  (format "vernier-~a-~a-~a.~a"
          version platform arch
          (case installer
            [(dmg) "dmg"]
            [(msi) "msi"]
            [(zip) "zip"]
            [(tar.gz) "tar.gz"])))

;; Every payload the updater may install for a platform, plus the portable
;; download next to it. All are the app component (no CLI/tool payloads).
(define payload-specs
  `((macos arm64 dmg) (macos arm64 zip)
    (windows x64 msi) (windows x64 zip)
    (linux x64 tar.gz)))

(define (sha256-hex path)
  (with-handlers ([exn:fail? (lambda (e) (fail "cannot hash " (path->string path) ": " (exn-message e)))])
    (string-downcase (sha256-file path))))

(define artifacts
  (for/list ([spec (in-list payload-specs)])
    (match-define (list platform arch installer) spec)
    (define name (payload-name platform arch installer))
    (define path (build-path dist name))
    (unless (file-exists? path)
      (fail "missing release payload " name " in " (path->string dist)))
    (update-artifact platform arch
                     (string-append base-url "/" name)
                     (string-downcase (sha256-hex path))
                     (file-size path)
                     installer
                     '()
                     #f
                     'app)))

;; published-at: RFC 3339, second precision, UTC.
(define (published-at)
  (define d (seconds->date (current-seconds) #f))
  (define (p2 n) (~r n #:min-width 2 #:pad-string "0"))
  (format "~a-~a-~aT~a:~a:~aZ"
          (date-year d) (p2 (date-month d)) (p2 (date-day d))
          (p2 (date-hour d)) (p2 (date-minute d)) (p2 (date-second d))))

(define manifest
  (update-manifest app-identifier
                   version
                   1
                   'stable
                   (published-at)
                   "0.0.0"
                   #f
                   #t
                   100
                   artifacts))

;; update-manifest->payload-bytes validates the struct against the
;; manifest schema, so a malformed manifest fails the release instead of
;; shipping something every client would reject.
(define payload
  (with-handlers ([exn:fail? (lambda (e) (fail "manifest rejected: " (exn-message e)))])
    (update-manifest->payload-bytes manifest)))
(define signature (b64 (pk-sign private-key payload)))
(define wrapper
  (hasheq 'schema update-manifest-schema-version
          'payload (b64 payload)
          'signature (hasheq 'algorithm "ed25519" 'key_id update-key-id 'value signature)))
(define out-bytes (string->bytes/utf-8 (jsexpr->string wrapper)))

;; Self-check through the client code path: parse the wrapper back and
;; verify the signature against the embedded key before writing it.
(define rechecked
  (with-handlers ([exn:fail? (lambda (e) (fail "self-check failed: " (exn-message e)))])
    (verify-signed-update-manifest (open-input-bytes out-bytes)
                                   (public-key-path)
                                   #:key-id update-key-id)))
(unless (equal? (update-manifest-version rechecked) version)
  (fail "self-check returned a different version"))

(call-with-output-file (build-path dist "update-manifest.json")
  #:exists 'truncate/replace
  (lambda (out) (write-bytes out-bytes out) (newline out)))
(printf "manifest: ~a (~a artifacts, application ~a, key-id ~a)\n"
        (build-path dist "update-manifest.json")
        (length artifacts) app-identifier update-key-id)
