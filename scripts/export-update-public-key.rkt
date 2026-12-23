#lang racket/base

;; Write the embedded Ed25519 update public key (44-byte SubjectPublicKeyInfo
;; DER) to a file, for tools that take a key file. Written to a file rather
;; than stdout because a redirected stdout on Windows translates newlines.
;;
;;   racket scripts/export-update-public-key.rkt <out.der>
;;   raco glaze verify-release-assets <manifest> <dir> <out.der> ...
;;
;; The key is public by design; the private half never lives in the repo.

(require racket/file
         (file "../shared/engine/updater.rkt"))

(define args (vector->list (current-command-line-arguments)))
(unless (= 1 (length args))
  (eprintf "usage: export-update-public-key.rkt <out.der>\n")
  (exit 2))
(with-output-to-file (string->path (car args))
  #:exists 'truncate/replace
  #:mode 'binary
  (lambda () (write-bytes (file->bytes (public-key-path)))))
