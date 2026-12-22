; Run with infera run examples/lisp.infera examples/readings.lisp
; Calibrate a batch of sensor readings and count those over the limit.
(define map
  (lambda (f xs)
    (if (null? xs) '()
        (cons (f (car xs)) (map f (cdr xs))))))

(define count-if
  (lambda (p xs)
    (if (null? xs) 0
        (+ (if (p (car xs)) 1 0) (count-if p (cdr xs))))))

(define offset (lambda (n) (lambda (x) (+ x n))))
(define readings (map (offset -2) '(17 29 23 31 26)))
readings
(count-if (lambda (x) (< 25 x)) readings)
