#lang racket/base

;; conv — raw bytes ↔ raw values ↔ physical values, the A2L way.
;;
;; A measurement or characteristic is a run of bytes at an ECU address.
;; The record layout says how those bytes are laid out (datatype, byte
;; order, index order for 1-D/2-D arrays); the COMPU_METHOD (or
;; COMPU_VTAB / COMPU_VTAB_RANGE) says how the raw value becomes a
;; physical number or a text. This module owns both halves and the
;; printf-style FORMAT string the A2L declares for display.
;;
;; Pure Racket: bytes in, numbers and strings out.

(require racket/format
         racket/list
         racket/match
         racket/string)

(require "a2l.rkt")

(provide raw-bytes->value
         value->raw-bytes
         raw->physical
         physical->raw
         format-physical
         physical-unit
         layout-index-offset
         layout-byte-order
         char-dims
         axis-pts-spec
         find-conversion
         conv->jsexpr)

;; ---- raw bytes ↔ raw integer/float ------------------------------------------

;; Big-endian (MSB_FIRST) is the XCP wire order; A2L BYTE_ORDER names the
;; ECU memory order (MSB_LAST = little endian, the default).
(define (byte-order->endian bo)
  (if (eq? bo 'MSB_FIRST) 'big 'little))

;; raw-bytes->value : bytes datatype endian -> exact integer or flonum
(define (raw-bytes->value b dt [endian 'little])
  (define-values (size signed? float?) (apply values (a2l-datatype-info dt)))
  (cond
    [float?
     (define v
       (case size
         [(4) (if (eq? endian 'big) (floating-point-bytes->real b 4 #t) (floating-point-bytes->real b 4 #f))]
         [(8) (if (eq? endian 'big) (floating-point-bytes->real b 8 #t) (floating-point-bytes->real b 8 #f))]))
     v]
    [else
     (define n (integer-bytes->integer b signed? (eq? endian 'big)))
     n]))

;; value->raw-bytes : number datatype endian -> bytes
(define (value->raw-bytes v dt [endian 'little])
  (define size (first (a2l-datatype-info dt)))
  (define float? (third (a2l-datatype-info dt)))
  (if float?
      (if (= size 4)
          (real->floating-point-bytes (exact->inexact v) 4 (eq? endian 'big))
          (real->floating-point-bytes (exact->inexact v) 8 (eq? endian 'big)))
      (integer->integer-bytes (inexact->exact (round v)) size (eq? endian 'big))))

;; ---- conversion ---------------------------------------------------------------

;; find-conversion : a2l-model name-string -> (or a2l-compu-method a2l-compu-vtab #f)
;; A2L names a conversion by its COMPU_METHOD / COMPU_VTAB block name.
(define (find-conversion model name)
  (or (a2l-find-compu-method model name)
      (a2l-find-compu-vtab model name)))

(define (conv-kind c)
  (cond
    [(a2l-compu-method? c) (a2l-compu-method-kind c)]
    [(a2l-compu-vtab? c)
     (if (and (pair? (a2l-compu-vtab-pairs c))
              (= 3 (length (first (a2l-compu-vtab-pairs c)))))
         'COMPU_VTAB_RANGE
         'COMPU_VTAB)]
    [else 'IDENTICAL]))

(define (linear-coeffs c)
  (define cs (if (a2l-compu-method? c) (a2l-compu-method-coeffs c) '()))
  (list (if (pair? cs) (first cs) 1)
        (if (and (pair? cs) (pair? (rest cs))) (second cs) 0)))

;; raw->physical : conversion raw-number -> number or text
(define (raw->physical c raw)
  (define kind (conv-kind c))
  (match kind
    ['IDENTICAL raw]
    ['LINEAR
     (+ (* raw (first (linear-coeffs c))) (second (linear-coeffs c)))]
    ['RAT_FUNC
     (define cs (a2l-compu-method-coeffs c))
     (if (= 5 (length cs))
         (let ([a (list-ref cs 0)] [b (list-ref cs 1)] [c0 (list-ref cs 2)]
               [d (list-ref cs 3)] [e (list-ref cs 4)])
           (/ (+ (* a raw raw) (* b raw) c0) (+ (* d raw) e)))
         raw)]
    ['TAB_INTP
     (define pairs (a2l-compu-method-pairs c))
     (tab-interpolate pairs raw)]
    [(or 'TAB_VERB 'COMPU_VTAB)
     (define pairs (if (a2l-compu-vtab? c) (map (lambda (p) (cons (first p) (second p))) (a2l-compu-vtab-pairs c))
                       (a2l-compu-method-pairs c)))
     (define hit (findf (lambda (p) (= (car p) raw)) pairs))
     (cond
       [hit (cdr hit)]
       [(and (a2l-compu-method? c) (a2l-compu-method-default c)) (a2l-compu-method-default c)]
       [(and (a2l-compu-vtab? c) (a2l-compu-vtab-default c)) (a2l-compu-vtab-default c)]
       [else (number->string raw)])]
    ['COMPU_VTAB_RANGE
     (define triples (a2l-compu-vtab-pairs c))
     (define hit (findf (lambda (t) (and (>= raw (first t)) (< raw (second t)))) triples))
     (cond
       [hit (third hit)]
       [(a2l-compu-vtab-default c) (a2l-compu-vtab-default c)]
       [else (number->string raw)])]
    [_ raw]))

(define (tab-interpolate pairs raw)
  (define sorted (sort pairs < #:key car))
  (cond
    [(null? sorted) raw]
    [(<= raw (caar sorted)) (cdar sorted)]
    [(>= raw (car (last sorted))) (cdr (last sorted))]
    [else
     (define lower (findf (lambda (p) (>= (car p) raw)) sorted))
     (define upper (findf (lambda (p) (<= (car p) raw)) (reverse sorted)))
     (if (and lower upper)
         (let ([x0 (car upper)] [y0 (cdr upper)] [x1 (car lower)] [y1 (cdr lower)])
           (if (= x1 x0) y0 (+ y0 (/ (* (- raw x0) (- y1 y0)) (- x1 x0)))))
         raw)]))

;; physical->raw : conversion physical-number -> exact raw integer or #f
;; Only the numeric kinds are invertible; tables answer #f (the user must
;; type the raw number).
(define (physical->raw c phys)
  (define kind (conv-kind c))
  (match kind
    ['IDENTICAL phys]
    ['LINEAR
     (define f (first (linear-coeffs c)))
     (and (not (zero? f)) (/ (- phys (second (linear-coeffs c))) f))]
    ['RAT_FUNC #f]
    ['TAB_INTP #f]
    [_ #f]))

;; ---- display --------------------------------------------------------------------

;; A2L FORMAT strings are printf-style; the type letter is optional
;; ("%6.2" means "%6.2f"). Unknown formats fall back to a readable number.
(define format-rx
  #px"^%([-+0 ]*)([0-9]*)(?:\\.([0-9]+))?([diouxXeEfgG]?)$")

(define (physical-unit c)
  (cond
    [(a2l-compu-method? c) (or (a2l-compu-method-unit c) "")]
    [else ""]))

;; format-physical : conversion number -> string (no unit)
(define (format-physical c v)
  (define fmt (if (a2l-compu-method? c) (a2l-compu-method-format c) "%.4g"))
  (define m (regexp-match format-rx fmt))
  (cond
    [(and (string? v)) v]
    [(not m) (number->string v)]
    [else
     (define flags (list-ref m 1))
     (define width (list-ref m 2))
     (define prec (list-ref m 3))
     (define type (list-ref m 4))
     (define p (if prec (string->number prec) (if (equal? type "") 4 #f)))
     (define number
       (cond
         [(or (equal? type "d") (equal? type "i") (equal? type "u"))
          (number->string (inexact->exact (round v)))]
         [(or (equal? type "x") (equal? type "X") (equal? type "o"))
          (number->string (inexact->exact (round v))
                          (cond [(equal? type "x") 16] [(equal? type "X") 16] [else 8]))]
         [(equal? type "e") (~r v #:precision (or p 6))]
         [(equal? type "E") (string-upcase (~r v #:precision (or p 6)))]
         ;; "%f" prints a fixed number of decimals: precision '("= n").
         [else (if p (~r v #:precision (list '= p)) (~a v))]))
     (define padded
       (if (and (string? width) (positive? (string-length width)))
           (let ([w (string->number width)])
             (if (string-contains? flags "-")
                 (~a number #:min-width w #:align 'left)
                 (if (string-contains? flags "0")
                     (~a number #:min-width w #:pad-string "0" #:align 'right)
                     (~a number #:min-width w #:align 'right))))
           number))
     (if (and (string? flags) (string-contains? flags "+") (number? v) (>= v 0) (not (string-prefix? padded " ")))
         (string-append "+" padded)
         padded)]))

;; ---- layout addressing ----------------------------------------------------------

(define (layout-byte-order model char)
  (define layout (a2l-find-record-layout model (a2l-characteristic-layout char)))
  (if layout (a2l-record-layout-byte-order layout) 'MSB_LAST))

;; layout-index-offset : layout nx ny x y elem-size -> byte offset of (x, y)
;; INDEX_INCR: the X index increments first (x-major: y rows of nx values).
;; INDEX_DECR: the Y index increments first (y-major: x columns of ny values).
(define (layout-index-offset layout nx ny x y elem-size)
  (define order (if (and layout (a2l-record-layout-fnc layout))
                    (cdr (a2l-record-layout-fnc layout))
                    'INDEX_INCR))
  (* elem-size
     (if (eq? order 'INDEX_INCR)
         (+ (* y nx) x)
         (+ (* x ny) y))))

;; char-dims : a2l-model characteristic -> (list nx ny) — element counts
;; from the AXIS_PTS blocks the AXIS_DESCR blocks reference.
(define (char-dims model char)
  (define axes (a2l-characteristic-axes char))
  (define counts
    (for/list ([ax (in-list axes)])
      (define ap (a2l-find-axis-pts model (a2l-axis-descr-axis-pts-ref ax)))
      (if ap (a2l-axis-pts-count ap) (a2l-axis-descr-max-axis-points ax))))
  (match counts
    ['() '(1 1)]
    [(list nx) (list nx 1)]
    [(list nx ny) (list nx ny)]))

;; axis-pts-spec : a2l-model axis-descr -> (list address count conversion-name) or #f
;; The axis points live in their own AXIS_PTS block (fixed axis); an axis
;; without one is a COM_AXIS / RES_AXIS handled by the record layout and
;; is read as the characteristic's own column.
(define (axis-pts-spec model ax)
  (define ap (a2l-find-axis-pts model (a2l-axis-descr-axis-pts-ref ax)))
  (and ap
       (list (a2l-axis-pts-address ap)
             (a2l-axis-pts-count ap)
             (a2l-axis-pts-conversion ap))))

;; ---- JSON view of a conversion (for the workbench) ------------------------------

(define (conv->jsexpr c)
  (cond
    [(not c) (hasheq 'kind "IDENTICAL" 'unit "" 'format "%.4g")]
    [(a2l-compu-vtab? c)
     (hasheq 'kind (symbol->string (conv-kind c))
             'unit ""
             'format "%.4g"
             'pairs (for/list ([p (in-list (a2l-compu-vtab-pairs c))])
                      (map (lambda (v) (if (number? v) v v)) p))
             'default (a2l-compu-vtab-default c))]
    [else
     (hasheq 'kind (symbol->string (a2l-compu-method-kind c))
             'unit (or (a2l-compu-method-unit c) "")
             'format (or (a2l-compu-method-format c) "%.4g")
             'coeffs (a2l-compu-method-coeffs c)
             'pairs (for/list ([p (in-list (a2l-compu-method-pairs c))])
                      (hasheq 'raw (car p) 'text (cdr p)))
             'default (a2l-compu-method-default c))]))
