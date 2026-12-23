#lang racket/base

;; Fail closed unless the release Ed25519 private key matches the public
;; key embedded in shared/engine/updater.rkt. Runs in the release
;; pipeline's validate job BEFORE the expensive builds: a missing, corrupt
;; or rotated-away key must stop the release, not publish a feed no
;; installed client can verify.
;;
;;   UPDATE_ED25519_PRIVATE_KEY_B64=<der base64> racket scripts/check-release-signing-key.rkt
;;   racket scripts/check-release-signing-key.rkt <key-file>   ; DER or PEM
;;
;; Prints only the public key fingerprint, never key material.

(require crypto
         crypto/all
         net/base64
         racket/file
         racket/format
         racket/string
         (file "../shared/engine/updater.rkt"))

(use-all-factories!)

(define (main argv)
  (define der
    (cond
      [(pair? argv)
       (let ([bytes (file->bytes (string->path (car argv)))])
         (when (regexp-match? #"BEGIN" bytes)
           (error 'check-release-signing-key
                  "PEM keys are not accepted here; pass the DER file (CI decodes the secret first)"))
         bytes)]
      [else
       (let ([encoded (getenv "UPDATE_ED25519_PRIVATE_KEY_B64")])
         (unless (and encoded (non-empty-string? (string-trim encoded)))
           (error 'check-release-signing-key "UPDATE_ED25519_PRIVATE_KEY_B64 is not set"))
         (base64-decode (string->bytes/utf-8 (string-trim encoded))))]))
  (define private
    (with-handlers ([exn:fail?
                     (lambda (_)
                       (error 'check-release-signing-key "release private key cannot be parsed"))])
      (datum->pk-key der 'OneAsymmetricKey)))
  (define public (datum->pk-key (pk-key->datum private 'rkt-public) 'rkt-public))
  (define spki
    (bytes->string/utf-8 (base64-encode (pk-key->datum public 'SubjectPublicKeyInfo) #"")))
  (unless (string=? spki update-public-key-b64)
    (error 'check-release-signing-key
           "release Ed25519 key does not match the embedded updater trust root"))
  (printf "Ed25519 release key matches the embedded updater trust root (~a)\n"
          update-key-id)
  (void))

(with-handlers ([exn:fail? (lambda (e)
                             (eprintf "::error::~a\n" (exn-message e))
                             (exit 1))])
  (main (vector->list (current-command-line-arguments))))
