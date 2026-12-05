module Qualified where

import Nat as N

double : N.ℕ → N.ℕ
double n = n N.+ n

{-# BUILTIN NATURAL N.ℕ #-}
