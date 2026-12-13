(module
  (memory (export "memory") 1)

  (func $fib (export "fib") (param $n i32) (result i32)
    (if (result i32) (i32.lt_s (local.get $n) (i32.const 2))
      (then (local.get $n))
      (else
        (i32.add
          (call $fib (i32.sub (local.get $n) (i32.const 1)))
          (call $fib (i32.sub (local.get $n) (i32.const 2)))))))

  (func $ack (export "ack") (param $m i32) (param $n i32) (result i32)
    (if (result i32) (i32.eqz (local.get $m))
      (then (i32.add (local.get $n) (i32.const 1)))
      (else
        (if (result i32) (i32.eqz (local.get $n))
          (then (call $ack (i32.sub (local.get $m) (i32.const 1)) (i32.const 1)))
          (else
            (call $ack
              (i32.sub (local.get $m) (i32.const 1))
              (call $ack (local.get $m) (i32.sub (local.get $n) (i32.const 1)))))))))

  ;; C = A * B for n x n i32 matrices (n <= 40). A at 0, B at 4*n*n, C at 8*n*n.
  ;; Inputs are generated from the element index; returns C[n*n-1] + C[0].
  (func $matmul (export "matmul") (param $n i32) (result i32)
    (local $i i32) (local $j i32) (local $k i32) (local $acc i32) (local $nn i32) (local $idx i32)
    (local.set $nn (i32.mul (local.get $n) (local.get $n)))
    (local.set $idx (i32.const 0))
    (block $init_done
      (loop $init
        (br_if $init_done (i32.ge_u (local.get $idx) (local.get $nn)))
        (i32.store
          (i32.shl (local.get $idx) (i32.const 2))
          (i32.add (i32.and (local.get $idx) (i32.const 7)) (i32.const 1)))
        (i32.store
          (i32.add (i32.shl (local.get $nn) (i32.const 2)) (i32.shl (local.get $idx) (i32.const 2)))
          (i32.add (i32.and (local.get $idx) (i32.const 3)) (i32.const 1)))
        (local.set $idx (i32.add (local.get $idx) (i32.const 1)))
        (br $init)))
    (local.set $i (i32.const 0))
    (block $i_done
      (loop $i_loop
        (br_if $i_done (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $j (i32.const 0))
        (block $j_done
          (loop $j_loop
            (br_if $j_done (i32.ge_u (local.get $j) (local.get $n)))
            (local.set $acc (i32.const 0))
            (local.set $k (i32.const 0))
            (block $k_done
              (loop $k_loop
                (br_if $k_done (i32.ge_u (local.get $k) (local.get $n)))
                (local.set $acc
                  (i32.add (local.get $acc)
                    (i32.mul
                      (i32.load
                        (i32.shl (i32.add (i32.mul (local.get $i) (local.get $n)) (local.get $k)) (i32.const 2)))
                      (i32.load
                        (i32.add (i32.shl (local.get $nn) (i32.const 2))
                          (i32.shl (i32.add (i32.mul (local.get $k) (local.get $n)) (local.get $j)) (i32.const 2)))))))
                (local.set $k (i32.add (local.get $k) (i32.const 1)))
                (br $k_loop)))
            (i32.store
              (i32.add (i32.shl (local.get $nn) (i32.const 3))
                (i32.shl (i32.add (i32.mul (local.get $i) (local.get $n)) (local.get $j)) (i32.const 2)))
              (local.get $acc))
            (local.set $j (i32.add (local.get $j) (i32.const 1)))
            (br $j_loop)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $i_loop)))
    (i32.add
      (i32.load (i32.shl (local.get $nn) (i32.const 3)))
      (i32.load
        (i32.add (i32.shl (local.get $nn) (i32.const 3))
          (i32.shl (i32.sub (local.get $nn) (i32.const 1)) (i32.const 2)))))))
