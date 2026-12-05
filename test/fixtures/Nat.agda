module Nat where

data ℕ : Set where
  zero : ℕ
  suc  : ℕ → ℕ

infixl 6 _+_

_+_ : ℕ → ℕ → ℕ
zero  + n = n
suc m + n = suc (m + n)

record Pair (A B : Set) : Set where
  constructor _,_
  field
    fst : A
    snd : B
