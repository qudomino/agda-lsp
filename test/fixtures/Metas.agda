module Metas where

open import Nat

const : {A B : Set} → A → B → A
const x _ = x

unsolved : ℕ
unsolved = const zero _

hole : ℕ
hole = {! !}
