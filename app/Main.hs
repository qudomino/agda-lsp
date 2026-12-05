module Main (main) where

import AgdaLsp.Server (run)
import System.Exit (exitWith, ExitCode (..))

main :: IO ()
main = run >>= \c -> if c == 0 then pure () else exitWith (ExitFailure c)
