module Main (main) where

import Agda.Main (runAgda)
import AgdaLsp.Server (run)
import System.Environment (getArgs, withArgs)
import System.Exit (ExitCode (..), exitWith)

main :: IO ()
main =
  getArgs >>= \case
    "--agda" : args -> withArgs args (runAgda [])
    _ -> run >>= \c -> if c == 0 then pure () else exitWith (ExitFailure c)
