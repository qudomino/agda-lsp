module Solve where

open import Nat

id′ : (A : Set) → A → A
id′ A x = x

use : ℕ
use = id′ {! !} zero

f : ℕ → ℕ
f = {! !}

g : ℕ → ℕ
g n = {! !}
