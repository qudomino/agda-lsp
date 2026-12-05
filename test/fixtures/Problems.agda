module Problems where

open import Nat

loop : ℕ → ℕ
loop n = loop n

postulate
  P : Set

h : ℕ
h = {! !}
