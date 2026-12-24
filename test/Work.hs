-- | How much work the server does for what the user waits for, in bytes
--   allocated, which hardly vary between runs. Time spent waiting does not count.
module Work (workTests) where

import Agda.Version qualified as Agda
import Control.Monad (void, when)
import Control.Monad.IO.Class (liftIO)
import Data.Foldable (for_)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Language.LSP.Protocol.Types
import Language.LSP.Test
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.FilePath ((</>))
import System.Process (CreateProcess (..))
import Test.Tasty
import Test.Tasty.HUnit
import Text.Printf (printf)

data Cost = Cost {starting, opening, editing, hovering, completing :: Integer}

-- | What each version of Agda needs, in bytes, by the name of the version.
expected :: M.Map String Cost
expected =
  M.fromList
    [ ("2.8.0", Cost {starting = 1_750_000, opening = 1_014_500_000, editing = 707_000_000, hovering = 35_000_000, completing = 76_400_000})
    , ("2.9.0", Cost {starting = 1_750_000, opening = 694_600_000, editing = 531_600_000, hovering = 41_000_000, completing = 52_400_000})
    ]

-- | How far a figure may exceed the expected one, besides 5%. While the server
--   first checks a file, it renews the colours every half second, so a slow
--   machine needs some megabytes more.
toStart, withFile :: Integer
toStart = 1_500_000
withFile = 10_000_000

workTests :: FilePath -> TestTree
workTests root = testCaseInfo "the server allocates no more than recorded for starting, opening, editing, hovering and completing" do
  _ <- allocatedBy root (void opened) -- writes the interfaces of the built-in modules
  start <- allocatedBy root (pure ())
  open <- allocatedBy root (void opened)
  edit <- allocatedBy root do
    doc <- opened
    changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument (wide "suc n")))]
    checked
  hover <- allocatedBy root do
    doc <- opened
    for_ [1 .. 12 :: Int] \i -> do
      let before = "f" <> T.pack (show i) <> " (c "
      found <- getHover doc (at (before <> "p1") (T.length before))
      liftIO (when (isNothing found) (assertFailure "a hover is empty"))
  complete <- allocatedBy root do
    doc <- opened
    items <- getCompletions doc (at "last n = n" 9)
    liftIO (when (null items) (assertFailure "nothing is offered"))
  let measured = Cost start (open - start) (edit - open) (hover - open) (complete - open)
      figures cost = [("starting", toStart, starting cost), ("opening", withFile, opening cost), ("editing", withFile, editing cost), ("hovering", withFile, hovering cost), ("completing", withFile, completing cost)] :: [(String, Integer, Integer)]
      megabytes n = printf "%.1f MB" (fromIntegral n / 1e6 :: Double) :: String
  for_ (M.lookup Agda.version expected) \known ->
    for_ (zip (figures measured) (figures known)) \((what, extra, now), (_, _, before)) ->
      when (now > before + before `div` 20 + extra) . assertFailure $
        what <> " allocates " <> megabytes now <> ", but " <> megabytes before <> " is expected"
  pure (unwords [what <> " " <> show n | (what, _, n) <- figures measured])
  where
    opened = openDoc "Wide.agda" (LanguageKind_Custom "agda") <* checked
    checked = waitForDiagnostics >>= liftIO . assertEqual "problems" []

-- | The bytes that a server allocates from its start to its end.
allocatedBy :: FilePath -> Session () -> IO Integer
allocatedBy root session = do
  let directory = root </> "work"
      inDirectory server = server {cwd = Just directory}
  removePathForcibly directory
  createDirectoryIfMissing True directory
  TIO.writeFile (directory </> "work.agda-lib") "name: work\ninclude: .\n"
  TIO.writeFile (directory </> "Wide.agda") (wide "n")
  runSessionWithConfigCustomProcess inDirectory defaultConfig {messageTimeout = 20} "agda-lsp +RTS -tstatistics --machine-readable -RTS" fullLatestClientCaps directory session
  fields <- read . unlines . drop 1 . lines <$> readFile (directory </> "statistics")
  maybe (assertFailure "GHC reports no allocation") (pure . read) (lookup "bytes allocated" (fields :: [(String, String)]))

at :: T.Text -> Int -> Position
at needle offset =
  let before = T.splitOn "\n" (fst (T.breakOn needle (wide "n")))
   in Position (fromIntegral (length before - 1)) (fromIntegral (T.length (last before) + offset))

-- | A module with many definitions, some of which bind many variables, given
--   the right-hand side of the last one.
wide :: T.Text -> T.Text
wide end =
  T.unlines $
    ["module Wide where", "", "open import Agda.Builtin.Nat", "open import Agda.Builtin.Equality", "", "record R : Set where", "  constructor c", "  field"]
      <> numbered 12 (\i -> "    p" <> i <> " : " <> law)
      <> concat (numbered 12 \i -> ["", "f" <> i <> " : R → Nat", "f" <> i <> " (c " <> T.unwords (numbered 12 ("p" <>)) <> ") = zero"])
      <> concat (numbered 6 \i -> ["", "module M" <> i <> " " <> T.unwords (numbered 12 \j -> "(p" <> j <> " : " <> law <> ")") <> " where", "  inner : Nat → Nat", "  inner zero = zero", "  inner (suc n) = suc (inner n)"])
      <> concat (numbered 60 \i -> ["", "g" <> i <> " : (m n : Nat) → m ≡ n → suc m ≡ suc n", "g" <> i <> " m n refl = refl"])
      <> ["", "last : Nat → Nat", "last n = " <> end]
  where
    law = "(x y z : Nat) → x ≡ y → y ≡ z → x ≡ z"
    numbered :: Int -> (T.Text -> a) -> [a]
    numbered count f = [f (T.pack (show i)) | i <- [1 .. count]]
