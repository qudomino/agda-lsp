module Main (main) where

import Agda.Main (runAgda)
import AgdaLsp.Keywords (keywords)
import AgdaLsp.Server (run)
import Data.Text.IO qualified as T
import System.Environment (getArgs, withArgs)
import System.Exit (ExitCode (..), exitWith)

main :: IO ()
main =
  getArgs >>= \case
    "--agda" : args -> withArgs args (runAgda [])
    ["--print-keywords"] -> keywords >>= mapM_ T.putStrLn
    _ -> run >>= \c -> if c == 0 then pure () else exitWith (ExitFailure c)
