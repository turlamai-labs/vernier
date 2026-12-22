#lang racket/base

;; a2l — a reader for ASAM MCD-2 MC (A2L) description files.
;;
;; An A2L file is not XML: it is a sequence of blocks opened with
;; /begin KEYWORD and closed with /end KEYWORD, carrying positional atoms
;; (identifiers, quoted strings, numbers) and nested vendor groups in
;; braces (IF_DATA). This module tokenizes that syntax into a block tree
;; and extracts the calibration-relevant entities:
;;
;;   MEASUREMENT, CHARACTERISTIC (VALUE / CURVE / MAP / VAL_BLK),
;;   AXIS_PTS, RECORD_LAYOUT, COMPU_METHOD, COMPU_VTAB, COMPU_VTAB_RANGE,
;;   GROUP.
;;
;; Unknown blocks stay in the tree and are ignored by the model walk, so a
;; file with vendor extensions still loads. Addresses are the logical ECU
;; addresses an XCP master puts into the MTA; the byte order comes from
;; the record layout (default MSB_LAST = little endian).
;;
;; Pure Racket: no FFI, no I/O beyond the string the caller hands in.

(require racket/format
         racket/list
         racket/match
         racket/string)

(provide (struct-out a2l-node)
         (struct-out a2l-model)
         (struct-out a2l-measurement)
         (struct-out a2l-characteristic)
         (struct-out a2l-axis-descr)
         (struct-out a2l-axis-pts)
         (struct-out a2l-record-layout)
         (struct-out a2l-compu-method)
         (struct-out a2l-compu-vtab)
         (struct-out a2l-group)
         parse-a2l
         parse-a2l-file
         a2l-find-measurement
         a2l-find-characteristic
         a2l-find-compu-method
         a2l-find-record-layout
         a2l-find-compu-vtab
         a2l-find-axis-pts
         a2l-find-group
         a2l-datatype-info
         a2l-item-size
         a2l-counts)

;; ---- block tree -----------------------------------------------------------

;; keyword : string — upper-cased keyword of a /begin block ("" for the root)
;; args    : (listof string) — positional atoms in order (strings unquoted)
;; children : (listof a2l-node) — nested /begin blocks
;; raw     : (listof (listof string)) — brace groups ({ ... }) in order
(struct a2l-node (keyword args children raw) #:transparent)

;; Atoms keep their string form; numeric interpretation happens in the
;; model walk where the context says which atom is a number.
(define (atom->number s)
  (or (string->number s)
      (and (regexp-match? #rx"^[+-]?0[xX][0-9A-Fa-f]+$" s)
           (string->number (regexp-replace #rx"0[xX]" s "") 16))))

(define (atom->symbol s)
  (string->symbol (string-upcase s)))

;; ---- tokenizer --------------------------------------------------------------

(define (skip-line-comment in)
  (let loop ()
    (define c (peek-char in))
    (when (and (char? c) (not (char=? c #\newline)))
      (read-char in)
      (loop))))

(define (skip-block-comment in)
  ;; the opening "/*" is consumed by the caller
  (let loop ()
    (define c (read-char in))
    (cond
      [(eof-object? c) (void)]
      [(and (char=? c #\*) (eq? (peek-char in) #\/)) (read-char in)]
      [else (loop)])))

(define (read-quoted in)
  ;; the opening quote is consumed by the caller
  (let loop ([acc '()])
    (define c (read-char in))
    (cond
      [(eof-object? c) (list->string (reverse acc))]
      [(char=? c #\") (list->string (reverse acc))]
      [(char=? c #\\)
       (define n (read-char in))
       (loop (cons (if (eof-object? n) #\\ n) acc))]
      [else (loop (cons c acc))])))

(define (read-atom in)
  (let loop ([acc '()])
    (define c (peek-char in))
    (cond
      [(or (eof-object? c)
           (char-whitespace? c)
           (char=? c #\{) (char=? c #\}) (char=? c #\"))
       (list->string (reverse acc))]
      [else (read-char in) (loop (cons c acc))])))

;; tokens: (atom String) (str String) (marker String) 'open 'close
(define (tokenize in)
  (let loop ([acc '()])
    (define c (peek-char in))
    (cond
      [(eof-object? c) (reverse acc)]
      [(char-whitespace? c) (read-char in) (loop acc)]
      [(and (char=? c #\/) (eq? (peek-char in 1) #\/))
       (read-char in) (read-char in) (skip-line-comment in) (loop acc)]
      [(and (char=? c #\/) (eq? (peek-char in 1) #\*))
       (read-char in) (read-char in) (skip-block-comment in) (loop acc)]
      [(char=? c #\")
       (read-char in) (loop (cons (list 'str (read-quoted in)) acc))]
      [(char=? c #\{) (read-char in) (loop (cons 'open acc))]
      [(char=? c #\}) (read-char in) (loop (cons 'close acc))]
      [(char=? c #\/)
       (read-char in)
       (loop (cons (list 'marker (string-downcase (read-atom in))) acc))]
      [else (loop (cons (list 'atom (read-atom in)) acc))])))

;; ---- parser -----------------------------------------------------------------

(define (read-brace-group toks)
  ;; collects atoms until the matching close; nested braces flatten
  (let loop ([depth 1] [acc '()] [rest toks])
    (match rest
      ['() (values (reverse acc) '())]
      [(list 'close more ...)
       (if (= depth 1) (values (reverse acc) more) (loop (sub1 depth) acc more))]
      [(list 'open more ...) (loop (add1 depth) acc more)]
      [(list (list _ v) more ...) (loop depth (cons v acc) more)])))

;; Parses one /begin block (the marker and keyword are already consumed).
(define (parse-block keyword rest)
  (let loop ([args '()] [children '()] [raw '()] [rest rest])
    (match rest
      ['() (values (a2l-node keyword (reverse args) (reverse children) (reverse raw)) '())]
      [(list (list 'marker "begin") (list _ kw2) more ...)
       (define-values (child more2) (parse-block (string-upcase kw2) more))
       (loop args (cons child children) raw more2)]
      [(list (list 'marker "end") more ...)
       (values (a2l-node keyword (reverse args) (reverse children) (reverse raw)) more)]
      [(list 'open more ...)
       (define-values (group more2) (read-brace-group more))
       (loop args children (cons group raw) more2)]
      [(list (list _ v) more ...) (loop (cons v args) children raw more)])))

(define (parse-tokens toks)
  (let loop ([rest toks] [top '()])
    (match rest
      ['() (a2l-node "" '() (reverse top) '())]
      [(list (list 'marker "begin") (list _ kw) more ...)
       (define-values (node more2) (parse-block (string-upcase kw) more))
       (loop more2 (cons node top))]
      [(list _ more ...) (loop more top)])))

;; ---- public parse entry -------------------------------------------------------

;; parse-a2l: string -> a2l-model (the module tree is internal).
(define (parse-a2l str)
  (build-model (parse-tokens (tokenize (open-input-string str)))))

(define (parse-a2l-file path)
  (build-model (parse-tokens (tokenize (open-input-file path)))))

;; ---- model -------------------------------------------------------------------

(struct a2l-model (name desc measurements characteristics compu-methods compu-vtabs record-layouts axis-pts groups)
  #:transparent)

(struct a2l-measurement (name desc datatype conversion address resolution lower upper bit-mask array-size)
  #:transparent)

(struct a2l-characteristic (name desc type address layout maxdiff conversion lower upper axes)
  #:transparent)

;; One axis of a CURVE (1) or MAP (2). axis-pts-ref names an AXIS_PTS block
;; (fixed axis points); axis-type is STD_AXIS / FIX_AXIS / RES_AXIS / CURVE_AXIS.
(struct a2l-axis-descr (attribute index-name conversion axis-type max-axis-points axis-pts-ref)
  #:transparent)

(struct a2l-axis-pts (name desc input-quantity datatype address maxdiff conversion count lower upper)
  #:transparent)

;; fnc / axis-x / axis-y / axis-z : (cons datatype index-order) or #f
(struct a2l-record-layout (name byte-order fnc axis-x axis-y axis-z)
  #:transparent)

;; kind: 'LINEAR 'IDENTICAL 'RAT_FUNC 'TAB_INTP 'TAB_VERB 'COMPU_VTAB 'COMPU_VTAB_RANGE
;; coeffs: LINEAR (factor offset); RAT_FUNC (a b c d e)
;; pairs: TAB_INTP ((raw . phys) ...); TAB_VERB / VTAB ((raw . text) ...)
;;        VTAB_RANGE ((min max text) ...)
(struct a2l-compu-method (name kind unit format coeffs pairs default)
  #:transparent)

(struct a2l-compu-vtab (name pairs default)
  #:transparent)

(struct a2l-group (name desc root measurement-refs characteristic-refs function-refs)
  #:transparent)

;; ---- node helpers -------------------------------------------------------------

(define (node-child node kw)
  (findf (lambda (c) (equal? (a2l-node-keyword c) kw)) (a2l-node-children node)))

(define (node-children node kw)
  (filter (lambda (c) (equal? (a2l-node-keyword c) kw)) (a2l-node-children node)))

(define (node-child-number node kw [default #f])
  (define c (node-child node kw))
  (if (and c (pair? (a2l-node-args c)))
      (atom->number (first (a2l-node-args c)))
      default))

(define (arg args i [default #f])
  (if (< i (length args)) (list-ref args i) default))

(define (arg-num args i [default #f])
  (define v (arg args i))
  (if v (atom->number v) default))

;; Keyword parameters that sit in a block's atom list (ECU_ADDRESS 0x1000,
;; RESOLUTION 1, LOWER_LIMIT -40, ...): the atom after the keyword, or #f.
;; A sub-block with the same name wins when the file uses the block form.
(define (arg-keyword args kw)
  (define i (index-of args kw))
  (and i (< (add1 i) (length args)) (list-ref args (add1 i))))

(define (arg-keyword-number args kw [default #f])
  (define v (arg-keyword args kw))
  (if v (atom->number v) default))

;; ---- collectors ---------------------------------------------------------------

(define (collect-compu-methods nodes)
  (for/list ([n (in-list (node-children* nodes "COMPU_METHOD"))])
    (define args (a2l-node-args n))
    (define kind (atom->symbol (arg args 2 "IDENTICAL")))
    (define n-args (length args))
    ;; COEFFS is a keyword inside the COMPU_METHOD argument list, not a
    ;; sub-block: LINEAR takes two values after it, RAT_FUNC five.
    (define coeffs
      (let ([i (index-of args "COEFFS")])
        (if i (map atom->number (take (drop args (add1 i)) (if (equal? kind 'LINEAR) 2 5))) '())))
    ;; Positional pairs for the table kinds:
    ;;   name desc KIND format unit count raw text raw text ...
    (define pairs
      (if (member kind '(TAB_INTP TAB_VERB))
          (let ([count (or (arg-num args 5) 0)])
            (for/list ([i (in-range count)])
              (cons (atom->number (arg args (+ 6 (* 2 i))))
                    (arg args (+ 7 (* 2 i))))))
          '()))
    ;; DEFAULT_VALUE keyword: the second-to-last atom is the keyword itself.
    (define default
      (and (member kind '(TAB_VERB TAB_INTP))
           (> n-args 1) (equal? (arg args (- n-args 2)) "DEFAULT_VALUE")
           (arg args (- n-args 1))))
    (a2l-compu-method (first args) kind (arg args 4 "") (arg args 3 "%.4g") coeffs pairs default)))

(define (collect-compu-vtabs nodes)
  (define (vtab-pairs args)
    (for/list ([i (in-range 4 (length args) 2)]
               #:when (< (add1 i) (length args)))
      (list (atom->number (list-ref args i)) (list-ref args (add1 i)))))
  (define (range-pairs args)
    (for/list ([i (in-range 4 (length args) 3)]
               #:when (< (+ i 2) (length args)))
      (list (atom->number (list-ref args i))
            (atom->number (list-ref args (add1 i)))
            (list-ref args (+ i 2)))))
  (for/list ([n (in-list (append (node-children* nodes "COMPU_VTAB")
                                (node-children* nodes "COMPU_VTAB_RANGE")))])
    (define args (a2l-node-args n))
    (define kind (atom->symbol (arg args 2 "TAB_VERB")))
    (define n-args (length args))
    (a2l-compu-vtab (first args)
                    (if (equal? kind 'TAB_VERB_RANGE) (range-pairs args) (vtab-pairs args))
                    (and (> n-args 1) (equal? (arg args (- n-args 2)) "DEFAULT_VALUE")
                         (arg args (- n-args 1))))))

;; node-children* searches a list of nodes (flat), not the children of one node.
(define (node-children* nodes kw)
  (filter (lambda (n) (equal? (a2l-node-keyword n) kw)) nodes))

(define (collect-record-layouts nodes)
  (for/list ([n (in-list (node-children* nodes "RECORD_LAYOUT"))])
    (define name (first (a2l-node-args n)))
    (define byte-order
      (match (node-child n "BYTE_ORDER")
        [(a2l-node _ (list bo) _ _) (atom->symbol bo)]
        [_ 'MSB_LAST]))
    ;; FNC_VALUES / AXIS_PTS_* positional atoms: position, datatype, index
    ;; mode (INDEX_INCR / INDEX_DECR), then the keyword parameters.
    (define (sub kw)
      (match (node-child n kw)
        [(a2l-node _ (list _ dt idx _ ...) _ _) (cons (atom->symbol dt) (atom->symbol idx))]
        [_ #f]))
    (a2l-record-layout name byte-order (sub "FNC_VALUES") (sub "AXIS_PTS_X") (sub "AXIS_PTS_Y") (sub "AXIS_PTS_Z"))))

(define (collect-axis-pts nodes)
  (for/list ([n (in-list (node-children* nodes "AXIS_PTS"))])
    ;; AXIS_PTS positional atoms: name desc input-quantity datatype address
    ;; conversion maxdiff count lower upper
    (define args (a2l-node-args n))
    (a2l-axis-pts (first args) (arg args 1) (arg args 2) (atom->symbol (arg args 3 "UWORD"))
                  (arg-num args 4) (arg args 5) (arg-num args 6 1)
                  (arg-num args 7) (arg-num args 8) (arg-num args 9))))

(define (axis-descrs-of node)
  (for/list ([c (in-list (node-children node "AXIS_DESCR"))])
    (define a (a2l-node-args c))
    (a2l-axis-descr (atom->symbol (arg a 0 "STD_AXIS")) (arg a 1) (arg a 2 "NO_COMPU")
                    (atom->symbol (arg a 3 "STD_AXIS")) (arg-num a 4 0) (arg a 5))))

(define (collect-characteristics nodes)
  (for/list ([n (in-list (node-children* nodes "CHARACTERISTIC"))])
    (define args (a2l-node-args n))
    (a2l-characteristic (first args) (arg args 1) (atom->symbol (arg args 2 "VALUE"))
                        (or (arg-keyword-number args "ECU_ADDRESS") (arg-num args 3)) (arg args 4) (arg-num args 5 0)
                        (arg args 6 "NO_COMPU") (arg-num args 7) (arg-num args 8)
                        (axis-descrs-of n))))

(define (collect-measurements nodes)
  (for/list ([n (in-list (node-children* nodes "MEASUREMENT"))])
    (define args (a2l-node-args n))
    ;; Positional extras after CONVERSION follow the A2L order
    ;; RESOLUTION, ACCURACY, LOWER_LIMIT, UPPER_LIMIT; keyword blocks override.
    (define res (or (node-child-number n "RESOLUTION") (arg-keyword-number args "RESOLUTION") (arg-num args 4)))
    (define low (or (node-child-number n "LOWER_LIMIT") (arg-keyword-number args "LOWER_LIMIT") (arg-num args 6)))
    (define up (or (node-child-number n "UPPER_LIMIT") (arg-keyword-number args "UPPER_LIMIT") (arg-num args 7)))
    (a2l-measurement (first args) (arg args 1) (atom->symbol (arg args 2 "UBYTE"))
                     (arg args 3 "NO_COMPU")
                     (or (node-child-number n "ECU_ADDRESS") (arg-keyword-number args "ECU_ADDRESS"))
                     res low up
                     (or (node-child-number n "BIT_MASK") (arg-keyword-number args "BIT_MASK"))
                     (or (node-child-number n "ARRAY_SIZE") (arg-keyword-number args "ARRAY_SIZE") 1))))

(define (collect-groups nodes)
  (for/list ([n (in-list (node-children* nodes "GROUP"))])
    (define args (a2l-node-args n))
    (define (refs kw)
      (apply append
             (for/list ([c (in-list (node-children n kw))])
               (a2l-node-args c))))
    (a2l-group (first args) (arg args 1) (equal? (string-upcase (arg args 2 "")) "ROOT")
               (refs "REF_MEASUREMENT") (refs "REF_CHARACTERISTIC") (refs "REF_FUNCTION"))))

;; A2L nests MODULE inside PROJECT when a project block exists and at
;; the top level otherwise; find the first MODULE either way. Files
;; written by configuration tools often list their blocks with no
;; MODULE wrapper at all; the root then stands in for the module so
;; nothing in the file is silently dropped.
(define (find-module node)
  (define (search n)
    (or (node-child n "MODULE")
        (for/or ([c (in-list (a2l-node-children n))])
          (search c))))
  (or (search node) node))

(define (build-model root)
  (define mod (find-module root))
  (define nodes (a2l-node-children mod))
  (define args (a2l-node-args mod))
  (a2l-model (arg args 0 "") (arg args 1 "")
             (collect-measurements nodes)
             (collect-characteristics nodes)
             (collect-compu-methods nodes)
             (collect-compu-vtabs nodes)
             (collect-record-layouts nodes)
             (collect-axis-pts nodes)
             (collect-groups nodes)))

;; ---- lookups ---------------------------------------------------------------

(define (find-by pred items)
  (findf pred items))

(define (a2l-find-measurement m name)
  (find-by (lambda (i) (equal? (a2l-measurement-name i) name)) (a2l-model-measurements m)))

(define (a2l-find-characteristic m name)
  (find-by (lambda (i) (equal? (a2l-characteristic-name i) name)) (a2l-model-characteristics m)))

(define (a2l-find-compu-method m name)
  (find-by (lambda (i) (equal? (a2l-compu-method-name i) name)) (a2l-model-compu-methods m)))

(define (a2l-find-compu-vtab m name)
  (find-by (lambda (i) (equal? (a2l-compu-vtab-name i) name)) (a2l-model-compu-vtabs m)))

(define (a2l-find-record-layout m name)
  (find-by (lambda (i) (equal? (a2l-record-layout-name i) name)) (a2l-model-record-layouts m)))

(define (a2l-find-axis-pts m name)
  (find-by (lambda (i) (equal? (a2l-axis-pts-name i) name)) (a2l-model-axis-pts m)))

(define (a2l-find-group m name)
  (find-by (lambda (i) (equal? (a2l-group-name i) name)) (a2l-model-groups m)))

;; ---- datatypes ------------------------------------------------------------------

;; (list size-in-bytes signed? ieee-float?)
(define (a2l-datatype-info dt)
  (match dt
    [(or 'UBYTE 'UINTEGER8 'UNSIGNED8) (list 1 #f #f)]
    [(or 'SBYTE 'INTEGER8 'SIGNED8) (list 1 #t #f)]
    [(or 'UWORD 'UINTEGER16 'UNSIGNED16) (list 2 #f #f)]
    [(or 'SWORD 'INTEGER16 'SIGNED16) (list 2 #t #f)]
    [(or 'ULONG 'UDWORD 'UINTEGER32 'UNSIGNED32) (list 4 #f #f)]
    [(or 'SLONG 'SDWORD 'INTEGER32 'SIGNED32) (list 4 #t #f)]
    ['FLOAT32_IEEE (list 4 #f #t)]
    ['FLOAT64_IEEE (list 8 #f #t)]
    [else (raise-arguments-error 'a2l-datatype-info "unknown A2L datatype" "datatype" dt)]))

;; Size in bytes of one element of a measurement or characteristic.
(define (a2l-item-size m item)
  (cond
    [(a2l-measurement? item) (first (a2l-datatype-info (a2l-measurement-datatype item)))]
    [(a2l-characteristic? item)
     (define layout (a2l-find-record-layout m (a2l-characteristic-layout item)))
     (if (and layout (a2l-record-layout-fnc layout))
         (first (a2l-datatype-info (car (a2l-record-layout-fnc layout))))
         #f)]
    [else #f]))

;; ---- summary ---------------------------------------------------------------------

(define (a2l-counts model)
  (hasheq 'module (a2l-model-name model)
          'description (a2l-model-desc model)
          'measurements (length (a2l-model-measurements model))
          'characteristics (length (a2l-model-characteristics model))
          'compuMethods (length (a2l-model-compu-methods model))
          'recordLayouts (length (a2l-model-record-layouts model))
          'axisPts (length (a2l-model-axis-pts model))
          'groups (length (a2l-model-groups model))))
