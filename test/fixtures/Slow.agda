module Slow where

open import Agda.Builtin.Nat

fib : Nat → Nat
fib zero = zero
fib (suc zero) = suc zero
fib (suc (suc n)) = fib n + fib (suc n)

here : Nat
here = fib 5
