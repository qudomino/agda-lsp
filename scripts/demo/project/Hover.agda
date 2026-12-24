module Hover where

open import Agda.Builtin.Nat
open import Agda.Builtin.Equality

cong : {A B : Set} (f : A → B) {x y : A}
     → x ≡ y → f x ≡ f y
cong f refl = refl

assoc : (a b c : Nat) → (a + b) + c ≡ a + (b + c)
assoc zero b c = refl
assoc (suc a) b c = cong suc (assoc a b c)
