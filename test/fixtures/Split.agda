module Split where

open import Nat

module M where
  f : ℕ → ℕ
  f m = {! m !}

h : ℕ → ℕ
h = λ where
  n → {! n !}

k : ℕ → ℕ → ℕ
k = {! !}

d : ℕ → ℕ
d n = {! !}
