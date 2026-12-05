module Norm where

open import Nat

two : ℕ
two = suc (suc zero)

T : ℕ → Set
T zero = ℕ
T (suc n) = ℕ

g : T two
g = {! !}
