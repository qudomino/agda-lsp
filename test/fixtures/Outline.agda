module Outline where

open import Nat
open import Agda.Builtin.Equality

variable
  a : ℕ

f : ℕ → ℕ
f n = go n
  where
    go : ℕ → ℕ
    go m = m

module Inner where
  g : ℕ
  g = zero

record R : Set where
  field
    x : ℕ
  y : ℕ
  y = x

lam : ℕ → ℕ
lam = λ k → {! !}

gen : a ≡ a → ℕ
gen _ = zero

lam2 : ℕ → ℕ
lam2 = λ k → suc k

module Params (A : Set) (a₀ : A) where
  const : ℕ → A
  const _ = a₀
