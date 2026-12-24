{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TemplateHaskell #-}

module Main (main) where

import Agda.Syntax.Parser qualified as AP
import Agda.Syntax.Parser.Tokens qualified as AT
import AgdaLsp.Keywords (keywordCandidates, keywords, lexedKeywords)
import AgdaLsp.Agda.Session qualified as Agda
import AgdaLsp.SiteIndex (newSiteIndex)
import AgdaLsp.Snapshot (importOffset, takeSnapshot)
import AgdaLsp.Agda.Compat (parseModule)
import Agda.Syntax.Position (mkRangeFile)
import Agda.Utils.FileName (absolute)
import Agda.Interaction.Response qualified as AR
import Agda.Syntax.Common qualified as AC
import AgdaLsp.Commands qualified as Commands
import AgdaLsp.Text qualified as Text
import Data.Set qualified as S
import Agda.Version qualified as Agda
import Control.Lens ((^.), (^..), (^?))
import Language.Haskell.TH qualified as TH
import Control.Applicative.Combinators (manyTill, manyTill_, skipManyTill)
import Control.Concurrent (threadDelay)
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (filterM, forM_, unless, when)
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson ((.=))
import Data.Aeson qualified as J
import Data.Aeson.Lens (key, values, _Bool, _Integer, _String)
import Data.Char (ord)
import Data.List (isInfixOf, isPrefixOf, sort)
import Data.Maybe (isJust)
import Data.Proxy (Proxy (..))
import Data.Map.Strict qualified as M
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Text.Encoding qualified as TE
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import GHC.TypeLits (symbolVal)
import Language.LSP.Protocol.Lens qualified as L
import Language.LSP.Protocol.Message
import Language.LSP.Protocol.Types
import Language.LSP.Test
import System.Directory
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import System.Environment (setEnv)
import System.FilePath (takeFileName, (</>))
import System.Mem (getAllocationCounter)
import System.Timeout (timeout)
import Test.Tasty
import Test.Tasty.HUnit
import Work (workTests)

main :: IO ()
main = do
  fixtures <- canonicalizePath "test/fixtures"
  tmp <- getTemporaryDirectory >>= canonicalizePath
  let root = tmp </> "agda-lsp-tests"
      agdaDir = tmp </> "agda-lsp-tests-agda-dir"
  removePathForcibly root
  removePathForcibly agdaDir
  createDirectoryIfMissing True root
  createDirectoryIfMissing True agdaDir
  forM_ ["fixtures.agda-lib", "Nat.agda", "Goals.agda", "Unicode.agda", "Solve.agda", "Warn.agda", "Importer.agda", "Problems.agda", "Split.agda", "LoadA.agda", "LoadB.agda", "Slow.agda", "Outline.agda", "Norm.agda", "Qualified.agda", "Metas.agda"] \f -> copyFile (fixtures </> f) (root </> f)
  let helper = root </> "installed" </> "helper.agda-lib"
  createDirectoryIfMissing True (root </> "installed" </> "src")
  TIO.writeFile helper "name: helper-1.0\ninclude: src\n"
  TIO.writeFile (agdaDir </> "libraries") (T.pack helper <> "\n")
  setEnv "AGDA_DIR" agdaDir
  defaultMain (localOption (mkTimeout 20000000) (tests root))

-- | Agda 2.8 prints names without their definition sites, so its printed
--   terms cannot be coloured by kind or linked.
printedNamesHaveSites :: Bool
printedNamesHaveSites = Agda.version >= "2.9"

allKeywords :: [AT.Keyword]
allKeywords =
  $( do
       TH.TyConI (TH.DataD _ _ _ _ constructors _) <- TH.reify ''AT.Keyword
       TH.listE [TH.conE n | TH.NormalC n [] <- constructors]
   )

pragmaKeyword :: AT.Keyword -> IO Bool
pragmaKeyword k = do
  let name = drop 2 (show k)
  (result, _) <- AP.runPMIO (AP.parse AP.tokensParser ("{-# " <> name <> " #-}"))
  pure case result of
    Right (_ : AT.TokKeyword k' _ : _, _) -> k' == k
    Left err -> AP.errPrevToken err == name
    _ -> False

session :: FilePath -> Session a -> IO a
session root = runSessionWithConfig defaultConfig {messageTimeout = 10} "agda-lsp" fullLatestClientCaps root

agda :: LanguageKind
agda = LanguageKind_Custom "agda"

agdaLib :: LanguageKind
agdaLib = LanguageKind_Custom "agda-lib"

utf16 :: T.Text -> Int
utf16 = T.foldl' (\n c -> n + if ord c > 0xFFFF then 2 else 1) 0

positionOf :: T.Text -> T.Text -> Position
positionOf needle text =
  let (before, _) = T.breakOn needle text
      ls = T.splitOn "\n" before
   in Position (fromIntegral (length ls - 1)) (fromIntegral (utf16 (last ls)))

openChecked :: FilePath -> Session (TextDocumentIdentifier, [Diagnostic])
openChecked file = do
  doc <- openDoc file agda
  diags <- waitForDiagnostics
  pure (doc, diags)

offeredAt :: TextDocumentIdentifier -> Position -> Session [T.Text]
offeredAt doc pos = map (^. L.label) <$> getCompletions doc pos

offers :: String -> [T.Text] -> [T.Text] -> [T.Text] -> Assertion
offers place found wanted unwanted = do
  assertEqual ("missing " <> place) [] (filter (`notElem` found) wanted)
  assertEqual ("offered " <> place) [] (filter (`elem` found) unwanted)

hoverText :: Maybe Hover -> T.Text
hoverText = \case
  Just h | InL (MarkupContent _ t) <- h ^. L.contents -> t
  _ -> ""

goals :: TextDocumentIdentifier -> Position -> Session J.Value
goals doc pos = do
  r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/goals")) (J.object ["textDocument" .= doc, "position" .= pos])
  either (fail . show) pure (r ^. L.result)

run :: TextDocumentIdentifier -> Position -> T.Text -> [(J.Key, J.Value)] -> Session J.Value
run doc pos cmd extra = do
  r <- request SMethod_WorkspaceExecuteCommand (ExecuteCommandParams Nothing "agda.run" (Just [J.object (["uri" .= (doc ^. L.uri), "position" .= pos, "command" .= cmd] <> extra)]))
  case r ^. L.result of
    Right (InL v) -> pure v
    other -> fail (show other)

sendCommand :: TextDocumentIdentifier -> T.Text -> [(J.Key, J.Value)] -> Session (LspId 'Method_WorkspaceExecuteCommand)
sendCommand doc cmd extra =
  sendRequest SMethod_WorkspaceExecuteCommand (ExecuteCommandParams Nothing "agda.run" (Just [J.object (["uri" .= (doc ^. L.uri), "position" .= Position 0 0, "command" .= cmd] <> extra)]))

sendCompute :: TextDocumentIdentifier -> T.Text -> Session (LspId 'Method_WorkspaceExecuteCommand)
sendCompute doc expr = sendCommand doc "computeToplevel" ["expr" .= expr]

cancelRequest :: LspId m -> Session ()
cancelRequest rid = sendNotification SMethod_CancelRequest . CancelParams $ case rid of
  IdInt n -> InL n
  IdString t -> InR t

isDisplay :: FromServerMessage -> Bool
isDisplay = \case
  FromServerMess (SMethod_CustomMethod p) _ -> symbolVal p == "agda/display"
  _ -> False

errorCode :: TResponseMessage m -> Maybe (LSPErrorCodes |? ErrorCodes)
errorCode out = either (Just . (^. L.code)) (const Nothing) (out ^. L.result)

publishedUri :: FromServerMessage -> [T.Text]
publishedUri = \case
  FromServerMess SMethod_TextDocumentPublishDiagnostics n -> [getUri (n ^. L.params . L.uri)]
  _ -> []

rendered :: J.Value -> String
rendered = T.unpack . TE.decodeUtf8 . BL.toStrict . J.encode

openSlowCheck :: Session TextDocumentIdentifier
openSlowCheck = do
  root <- liftIO (getTemporaryDirectory >>= canonicalizePath)
  stamp <- liftIO getCurrentTime
  let file = root </> "agda-lsp-tests" </> "Slower.agda"
  liftIO . TIO.writeFile file . T.unlines $
    [ "module Slower where"
    , ""
    , "open import Agda.Builtin.Nat"
    , "open import Agda.Builtin.Equality"
    , ""
    , "fib : Nat → Nat"
    , "fib zero = zero"
    , "fib (suc zero) = suc zero"
    , "fib (suc (suc n)) = fib n + fib (suc n)"
    , ""
    , "slow : fib 40 ≡ 102334155"
    , "slow = refl"
    , ""
    , "-- " <> T.pack (show stamp)
    ]
  openDoc "Slower.agda" agda

-- | Edits an open module, with a pause of five seconds, so that it imports a
--   module that has no interface file yet. Gives the path of that file, the
--   document and the time of the edit.
importWhileTyping :: FilePath -> String -> Bool -> Session (FilePath, TextDocumentIdentifier, UTCTime)
importWhileTyping root name early = do
  let imported = name <> "Import"
      interface = root </> "_build" </> Agda.version </> "agda" </> (imported <> ".agdai")
  liftIO do
    exists <- doesFileExist interface
    when exists (removeFile interface)
    TIO.writeFile (root </> (imported <> ".agda")) ("module " <> T.pack imported <> " where\n")
    TIO.writeFile (root </> (name <> ".agda")) ("module " <> T.pack name <> " where\n\n")
  doc <- openDoc (name <> ".agda") agda
  _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
  sendNotification SMethod_WorkspaceDidChangeConfiguration (DidChangeConfigurationParams (J.object ["agda-lsp" .= J.object ["debounce" .= (5000 :: Int), "checkWhileTyping" .= early]]))
  changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 2 0) (Position 2 0)) Nothing ("open import " <> T.pack imported <> "\n")))]
  sent <- liftIO getCurrentTime
  pure (interface, doc, sent)

waitForFile :: FilePath -> IO ()
waitForFile file = do
  exists <- doesFileExist file
  unless exists (threadDelay 50000 >> waitForFile file)

recheck :: Session [Diagnostic]
recheck = waitForDiagnostics

-- | A project of its own, under the tests' directory: a module defining a
--   name, and modules using it qualified, unqualified and under another name.
smallProject :: FilePath -> FilePath -> IO FilePath
smallProject root name = do
  let dir = root </> name
  createDirectoryIfMissing True dir
  TIO.writeFile (dir </> (name <> ".agda-lib")) ("name: " <> T.pack name <> "\ninclude: .\n")
  TIO.writeFile (dir </> "Thing.agda") "module Thing where\n\ndata T : Set where\n  thing : T\n"
  TIO.writeFile (dir </> "UsesThing.agda") "module UsesThing where\n\nopen import Thing\nimport Thing as Th\n\nx : T\nx = thing\n\ny : T\ny = Th.thing\n"
  TIO.writeFile (dir </> "UsesAlias.agda") "module UsesAlias where\n\nopen import Thing renaming (thing to alias)\n\nz : T\nz = alias\n"
  pure dir

-- | A directory of library files under the tests' directory, with a
--   directory @src@; the library @helper-1.0@ is installed for every test.
libraryProject :: FilePath -> IO FilePath
libraryProject root = do
  let dir = root </> "libs"
  createDirectoryIfMissing True (dir </> "src")
  pure dir

tests :: FilePath -> TestTree
tests root =
  testGroup
    "agda-lsp"
    [ workTests root
    , testCase "a module with holes checks without errors, and its goals are listed" $ session root do
        (doc, diags) <- openChecked "Goals.agda"
        liftIO $ assertEqual "errors" [] [d | d <- diags, d ^. L.severity == Just DiagnosticSeverity_Error]
        g <- goals doc (Position 0 0)
        let types = g ^.. key "goals" . values . key "type" . _String
        liftIO $ assertEqual "goal types" ["ℕ", "ℕ", "ℕ", "ℕ"] types
        liftIO $ assertEqual "loaded" (Just True) (g ^? key "loaded" . _Bool)
    , testCase "errors are placed in UTF-16 columns, after characters outside the BMP" $ session root do
        (doc, diags) <- openChecked "Unicode.agda"
        text <- documentContents doc
        case [d | d <- diags, d ^. L.severity == Just DiagnosticSeverity_Error] of
          d : _ -> liftIO do
            assertEqual "error start" (positionOf "zeroo" text) (d ^. L.range . L.start)
            assertBool ("message names the identifier: " <> show (d ^. L.message)) ("zeroo" `T.isInfixOf` (d ^. L.message))
            assertBool ("no location before the message: " <> show (d ^. L.message)) (not ("/" `T.isPrefixOf` (d ^. L.message)))
            assertEqual "code" (Just (InR "NotInScope")) (d ^. L.code)
          [] -> liftIO (assertFailure ("expected an error, got " <> show diags))
    , testCase "the editor's unsaved text is checked, not the file" $ session root do
        liftIO (TIO.writeFile (root </> "Scratch.agda") "module Scratch where\n\nopen import Nat\n\nx : ℕ\nx = zero\n")
        doc <- createDoc "Scratch.agda" agda "module Scratch where\n\nopen import Nat\n\nx : ℕ\nx = suc nope\n"
        diags <- waitForDiagnostics
        text <- documentContents doc
        liftIO $ assertBool ("error at nope: " <> show diags) (any (\d -> d ^. L.range . L.start == positionOf "nope" text) diags)
    , testCase "diagnostics carry Agda's name for each error and warning, and the message without its header" $ session root do
        (_, warned) <- openChecked "Warn.agda"
        liftIO (TIO.writeFile (root </> "Scope.agda") "module Scope where\n\nx = y\n")
        (_, failed) <- openChecked "Scope.agda"
        let codeOf d = case d ^. L.code of
              Just (InR c) -> Just c
              _ -> Nothing
        liftIO do
          assertEqual "warning" [Just "EmptyAbstract"] (map codeOf warned)
          assertEqual "warning message" ["Empty abstract block."] (map (T.takeWhile (/= '\n') . (^. L.message)) warned)
          assertEqual "error" [Just "NotInScope"] (map codeOf failed)
          assertBool (show failed) (all (not . ("error:" `T.isInfixOf`) . (^. L.message)) failed)
    , testCase "a warning in an imported module is reported only in that module" $ session root do
        (_, importerDiags) <- openChecked "Importer.agda"
        (_, warnDiags) <- openChecked "Warn.agda"
        liftIO do
          assertEqual "importer" [] importerDiags
          assertBool (show warnDiags) (any ((== Just DiagnosticSeverity_Warning) . (^. L.severity)) warnDiags)
    , testCase "agda/hover gives the type as coloured segments" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= positionOf "plus-zero :" text])
        hover <- either (fail . show) pure (r ^. L.result)
        let segs = hover ^.. key "parts" . values . key "code" . values
        liftIO $ assertBool (rendered hover) (any (\s -> s ^? key "text" . _String == Just "ℕ" && (not printedNamesHaveSites || s ^? key "type" . _String == Just "type")) segs)
    , testCase "hover colours the modules of qualified names as modules, and links the name and its module" $ session root do
        (doc, _) <- openChecked "Qualified.agda"
        text <- documentContents doc
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= positionOf "double :" text])
        hover <- either (fail . show) pure (r ^. L.result)
        let segs = hover ^.. key "parts" . values . key "code" . values
            seg t ty = any (\x -> x ^? key "text" . _String == Just t && x ^? key "type" . _String == Just ty) segs
        liftIO do
          assertBool (rendered hover) (seg "Qualified" "namespace" && seg "double" "function")
          assertBool (rendered hover) (seg "N" "namespace" && (not printedNamesHaveSites || seg "ℕ" "type"))
          let linkedTo t file = any (\x -> x ^? key "text" . _String == Just t && maybe False (file `T.isSuffixOf`) (x ^? key "definition" . key "file" . _String)) segs
          assertBool (rendered hover) (linkedTo "double" "/Qualified.agda" && linkedTo "Qualified" "/Qualified.agda")
    , testCase "hover names the kind of a keyword, a pragma and a symbol" $ session root do
        (doc, _) <- openChecked "Qualified.agda"
        text <- documentContents doc
        keyword <- getHover doc (positionOf "import" text)
        pragma <- getHover doc (positionOf "BUILTIN" text)
        symbol <- getHover doc (positionOf "→ N" text)
        liftIO do
          assertEqual "keyword" "*keyword*" (hoverText keyword)
          assertEqual "pragma" "*pragma*" (hoverText pragma)
          assertEqual "symbol" "*symbol*" (hoverText symbol)
    , testCase "hover shows the type and kind of a name from another module" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "ℕ → ℕ" text)
        liftIO do
          assertBool ("type: " <> show (hoverText h)) ("Nat.ℕ : Set" `T.isInfixOf` hoverText h)
          assertBool ("kind: " <> show (hoverText h)) ("data" `T.isInfixOf` hoverText h)
    , testCase "hover shows the type of a name renamed when opened" $ session root do
        liftIO (TIO.writeFile (root </> "Renamed.agda") "module Renamed where\n\nopen import Nat renaming (ℕ to N; _+_ to _plus_)\n\nx : N\nx = zero plus zero\n")
        (doc, _) <- openChecked "Renamed.agda"
        text <- documentContents doc
        n <- getHover doc (positionOf "N\nx =" text)
        plus <- getHover doc (positionOf "plus zero\n" text)
        liftIO do
          assertBool (show (hoverText n)) ("Nat.ℕ : Set" `T.isInfixOf` hoverText n)
          assertBool (show (hoverText plus)) ("Nat._+_ : N → N → N" `T.isInfixOf` hoverText plus)
    , testCase "hover and the outline show a definition, not its copies made by applying its module" $ session root do
        liftIO (TIO.writeFile (root </> "Copies.agda") "module Copies where\n\nopen import Nat\n\nmodule N (A : Set) where\n  f : A → A\n  f x = x\n\nmodule M = N ℕ\n\ng : ℕ\ng = M.f zero\n")
        (doc, _) <- openChecked "Copies.agda"
        h <- hoverText <$> getHover doc (Position 5 2)
        x <- hoverText <$> getHover doc (Position 6 4)
        syms <- getDocumentSymbols doc
        let names = case syms of
              Right ss -> [(s ^. L.name, maybe [] (map (^. L.name)) (s ^. L.children)) | s <- ss]
              Left _ -> []
        liftIO do
          assertBool (show h) ("Copies.N.f : (A : Set) → A → A" `T.isInfixOf` h)
          assertBool (show x) ("x : A" `T.isInfixOf` x)
          assertEqual "outline" [("N", ["f"]), ("g", [])] names
    , testCase "the outline and hover know an unused definition of a where block" $ session root do
        liftIO (TIO.writeFile (root </> "UnusedWhere.agda") "module UnusedWhere where\n\nopen import Nat\n\nf : ℕ\nf = zero\n  where\n    h : ℕ\n    h = zero\n")
        (doc, _) <- openChecked "UnusedWhere.agda"
        syms <- getDocumentSymbols doc
        let names = case syms of
              Right ss -> [(s ^. L.name, maybe [] (map (^. L.name)) (s ^. L.children)) | s <- ss]
              Left _ -> []
        liftIO $ assertEqual "outline" [("f", ["h"])] names
    , testCase "the outline puts the definitions of an anonymous module at its own level" $ session root do
        liftIO (TIO.writeFile (root </> "Anonymous.agda") "module Anonymous where\n\nopen import Nat\n\nf : ℕ\nf = zero\n  where\n    h : ℕ\n    h = zero\n\nmodule _ (A : Set) where\n  g : A → A\n  g x = x\n")
        (doc, _) <- openChecked "Anonymous.agda"
        syms <- getDocumentSymbols doc
        let names = case syms of
              Right ss -> [(s ^. L.name, maybe [] (map (^. L.name)) (s ^. L.children)) | s <- ss]
              Left _ -> []
        liftIO $ assertEqual "outline" [("f", ["h"]), ("g", [])] names
    , testCase "the links of a hover's type follow the text after an edit that fails to check" $ session root do
        liftIO (TIO.writeFile (root </> "Follow.agda") "module Follow where\n\ndata T : Set where\n  t : T\n\nx : T\nx = t\n")
        (doc, _) <- openChecked "Follow.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "-- a new line\n"))]
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 8 0) (Position 8 0)) Nothing "y = nope\n"))]
        _ <- recheck
        text <- documentContents doc
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= positionOf "x = t" text])
        hover <- either (fail . show) pure (r ^. L.result)
        case [d | x <- hover ^.. key "parts" . values . key "code" . values, x ^? key "text" . _String == Just "T", Just d <- [x ^? key "definition"]] of
          d : _ -> do
            located <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/location")) (J.object ["uri" .= (doc ^. L.uri), "file" .= (d ^? key "file" . _String), "module" .= (d ^? key "module" . _String), "offset" .= (d ^? key "offset" . _Integer)])
            liftIO $ assertEqual (rendered hover) (Just (J.toJSON (positionOf "T : Set" text))) (either (const Nothing) (^? key "range" . key "start") (located ^. L.result))
          [] -> liftIO (assertFailure (rendered hover))
    , testCase "agda/goal finds the goal under the cursor in the current text while a check runs" $ session root do
        stamp <- liftIO getCurrentTime
        liftIO . TIO.writeFile (root </> "GoalMoved.agda") . T.unlines $
          [ "module GoalMoved where"
          , ""
          , "open import Agda.Builtin.Nat"
          , "open import Agda.Builtin.Equality"
          , ""
          , "fib : Nat → Nat"
          , "fib zero = zero"
          , "fib (suc zero) = suc zero"
          , "fib (suc (suc n)) = fib n + fib (suc n)"
          , ""
          , "slow : fib 30 ≡ 832040"
          , "slow = refl"
          , ""
          , "g : Nat"
          , "g = {! !}"
          , ""
          , "-- " <> T.pack (show stamp)
          ]
        (doc, _) <- openChecked "GoalMoved.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "-- one\n-- two\n"))]
        liftIO (threadDelay 400000)
        text <- documentContents doc
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/goal")) (J.object ["textDocument" .= doc, "position" .= positionOf "{! !}" text])
        detail <- either (fail . show) pure (r ^. L.result)
        liftIO $ assertEqual (rendered detail) (Just 0) (detail ^? key "goal" . _Integer)
    , testCase "checking on load checks a document only when it is loaded or a command edits it" $ session root do
        sendNotification SMethod_WorkspaceDidChangeConfiguration (DidChangeConfigurationParams (J.object ["agda-lsp" .= J.object ["checkOn" .= ("load" :: T.Text)]]))
        liftIO (TIO.writeFile (root </> "OnLoad.agda") "module OnLoad where\n\nopen import Nat\n\nf : ℕ → ℕ\nf n = {! suc !}\n\ng : ℕ\ng = ?\n")
        doc <- openDoc "OnLoad.agda" agda
        unchecked <- goals doc (Position 0 0)
        refused <- run doc (Position 5 9) "goalType" []
        loaded <- run doc (Position 0 0) "load" []
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "-- a comment\n"))]
        text <- documentContents doc
        afterEdit <- goals doc (Position 0 0)
        goalType <- run doc (positionOf "{! suc !}" text) "goalType" []
        stale <- goals doc (Position 0 0)
        _ <- run doc (positionOf "{! suc !}" text) "refine" []
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        refined <- documentContents doc
        after <- goals doc (Position 0 0)
        liftIO do
          assertEqual "unchecked" (Just True) (unchecked ^? key "unchecked" . _Bool)
          assertBool (rendered refused) ("load it first" `isInfixOf` rendered refused)
          assertEqual "loaded" (Just True) (loaded ^? key "loaded" . _Bool)
          assertEqual "not checked after an edit" (Just True, Just False) (afterEdit ^? key "outdated" . _Bool, afterEdit ^? key "checking" . _Bool)
          assertBool (rendered goalType) ("ℕ" `isInfixOf` rendered goalType)
          assertEqual "not checked for a command that does not edit" (Just True) (stale ^? key "outdated" . _Bool)
          assertBool (T.unpack refined) ("f n = suc {! !}" `T.isInfixOf` refined)
          assertEqual "checked after the edit" (Just False) (after ^? key "outdated" . _Bool)
          assertEqual "goals" ["ℕ", "ℕ"] (after ^.. key "goals" . values . key "type" . _String)
    , testCase "checking on load shows implicit arguments at once, without a check" $ session root do
        sendNotification SMethod_WorkspaceDidChangeConfiguration (DidChangeConfigurationParams (J.object ["agda-lsp" .= J.object ["checkOn" .= ("load" :: T.Text)]]))
        liftIO (TIO.writeFile (root </> "OnLoadImplicit.agda") "module OnLoadImplicit where\n\ndata _≡_ {A : Set} (x : A) : A → Set where\n  refl : x ≡ x\n\npostulate\n  N : Set\n  n : N\n\np : n ≡ n\np = {! !}\n")
        doc <- openDoc "OnLoadImplicit.agda" agda
        _ <- run doc (Position 0 0) "load" []
        text <- documentContents doc
        hidden <- run doc (positionOf "{! !}" text) "goalType" []
        sendNotification SMethod_WorkspaceDidChangeConfiguration (DidChangeConfigurationParams (J.object ["agda-lsp" .= J.object ["printing" .= J.object ["show-implicit" .= True]]]))
        shown <- run doc (positionOf "{! !}" text) "goalType" []
        state <- goals doc (Position 0 0)
        liftIO do
          assertBool (rendered hidden) (not ("{N}" `isInfixOf` rendered hidden))
          assertBool (rendered shown) ("{N}" `isInfixOf` rendered shown)
          assertEqual "not checked again" (Just False) (state ^? key "checking" . _Bool)
    , testCase "hover over a hole shows its goal" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "{! m + zero !}" text)
        liftIO $ assertBool (show (hoverText h)) ("ℕ" `T.isInfixOf` hoverText h && "Goal" `T.isInfixOf` hoverText h)
    , testCase "unsolved metas are listed with their types and places, and shown on hover" $ session root do
        (doc, _) <- openChecked "Metas.agda"
        text <- documentContents doc
        g <- goals doc (Position 0 0)
        let metas = g ^.. key "metas" . values
            names = metas ^.. traverse . key "name" . _String
            hoverAt needle = hoverText <$> getHover doc (positionOf needle text)
        implicit <- hoverAt "const zero _"
        underscore <- hoverAt "_\n\nhole"
        liftIO do
          assertEqual (rendered g) 2 (length metas)
          assertEqual "types" (["Set"] <> take 1 names) (metas ^.. traverse . key "type" . _String)
          assertEqual "places" [Just (positionOf "const zero _" text), Just (positionOf "_\n\nhole" text)] [m ^? key "range" . key "start" >>= J.decode . J.encode | m <- metas]
          assertEqual "goals" ["ℕ"] (g ^.. key "goals" . values . key "type" . _String)
          assertBool (show implicit) (all (`T.isInfixOf` implicit) ["const : ", "Unsolved meta", names !! 0 <> " : Set"])
          assertBool (show underscore) (all (`T.isInfixOf` underscore) ["Unsolved meta", names !! 1 <> " : " <> names !! 0])
    , testCase "hover over a hole lists its context in the order of the goal type and context" $ session root do
        liftIO (TIO.writeFile (root </> "Order.agda") "module Order where\n\nopen import Nat\n\nf : ℕ → Pair ℕ ℕ → ℕ\nf first second = {! !}\n")
        (doc, _) <- openChecked "Order.agda"
        text <- documentContents doc
        let hole = positionOf "{! !}" text
            cellText cell = T.concat (cell ^.. values . key "text" . _String)
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= hole])
        hover <- either (fail . show) pure (r ^. L.result)
        out <- run doc hole "goalTypeContext" []
        let hovered = [map cellText (row ^.. values) | row <- hover ^.. key "parts" . values . key "rows" . values]
            shown = [map cellText (row ^.. values) | row <- out ^.. key "responses" . values . key "rendered" . key "segments" . values . key "table" . values]
        liftIO do
          assertEqual (rendered hover) 2 (length hovered)
          assertEqual (rendered out) shown hovered
    , testCase "go to definition jumps into the defining module" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        defs <- getDefinitions doc (positionOf "ℕ → ℕ" text)
        natText <- liftIO (TIO.readFile (root </> "Nat.agda"))
        case defs of
          InL (Definition (InR [Location uri range])) -> liftIO do
            assertBool (show uri) ("Nat.agda" `T.isSuffixOf` getUri uri)
            assertEqual "position" (positionOf "ℕ : Set" natText) (range ^. L.start)
          other -> liftIO (assertFailure (show other))
    , testCase "go to definition finds its place in a file that starts with a byte order mark" $ session root do
        liftIO do
          BS.writeFile (root </> "Marked.agda") ("\xEF\xBB\xBF" <> TE.encodeUtf8 "module Marked where\n\ndata M : Set where\n  m : M\n")
          TIO.writeFile (root </> "UsesMarked.agda") "module UsesMarked where\n\nopen import Marked\n\nx : M\nx = m\n"
        (doc, _) <- openChecked "UsesMarked.agda"
        defs <- getDefinitions doc (Position 4 4)
        case defs of
          InL (Definition (InR [Location uri range])) -> liftIO do
            assertBool (show uri) ("Marked.agda" `T.isSuffixOf` getUri uri)
            assertEqual "position" (Position 2 5) (range ^. L.start)
          other -> liftIO (assertFailure (show other))
    , testCase "a definition in a module with unsaved edits is found in its current text" $ session root do
        (nat, _) <- openChecked "Nat.agda"
        changeDoc nat [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 0 0) (Position 0 0)) Nothing "-- unsaved\n-- lines\n"))]
        _ <- recheck
        natText <- documentContents nat
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        defs <- getDefinitions doc (positionOf "ℕ → ℕ" text)
        located <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/location")) (J.object ["uri" .= (doc ^. L.uri), "file" .= (root </> "Nat.agda"), "module" .= ("Nat" :: T.Text), "offset" .= (24 :: Int)])
        let expected = positionOf "ℕ : Set" natText
        liftIO do
          case defs of
            InL (Definition (InR [Location _ range])) -> assertEqual "definition" expected (range ^. L.start)
            other -> assertFailure (show other)
          assertEqual "agda/location" (Just (J.toJSON expected)) (either (const Nothing) (^? key "range" . key "start") (located ^. L.result))
    , testCase "references find the uses of a name in open documents" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        _ <- openChecked "Goals.agda"
        text <- documentContents doc
        refs <- getReferences doc (positionOf "ℕ : Set" text) True
        liftIO $ assertBool (show refs) (length refs >= 8 && any (("Goals.agda" `T.isSuffixOf`) . getUri . (^. L.uri)) refs)
    , testCase "document symbols nest constructors and fields" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        syms <- getDocumentSymbols doc
        case syms of
          Right ss -> liftIO do
            let named n = [s | s <- ss, s ^. L.name == n]
            assertBool (show (map (^. L.name) ss)) (not (null (named "ℕ")) && not (null (named "_+_")) && not (null (named "Pair")))
            assertEqual "constructors" ["zero", "suc"] (concat [maybe [] (map (^. L.name)) (s ^. L.children) | s <- named "ℕ"])
            assertBool "fields" (all (`elem` concat [maybe [] (map (^. L.name)) (s ^. L.children) | s <- named "Pair"]) ["fst", "snd"])
          Left other -> liftIO (assertFailure (show other))
    , testCase "the completion keywords are every keyword of the linked Agda outside pragmas" $ do
        lexed <- lexedKeywords keywordCandidates
        pragmas <- filterM pragmaKeyword allKeywords
        let missing = [k | k <- allKeywords, Just k `notElem` map snd lexed, k `notElem` pragmas]
            parsedOnly = [w | (w, Nothing) <- lexed]
        assertEqual "keywords that no candidate spells (to is lexed only where the parser expects it)" ["KwTo" | "to" `elem` parsedOnly] (map show missing)
        assertEqual "candidates that are not keywords" [] [w | w <- keywordCandidates, w `notElem` map fst lexed]
    , testCase "completion after a projection or a module path, with Unicode names" $ session root do
        let header =
              [ "module Complete where"
              , ""
              , "open import Agda.Builtin.Nat"
              , ""
              , "record Alg : Set where"
              , "  field"
              , "    ∧assoc : Nat"
              , "    ∧comm : Nat"
              , ""
              , "module Outer where"
              , "  module Inner where"
              , "    𝟘val : Nat"
              , "    𝟘val = zero"
              , ""
              ]
        liftIO (TIO.writeFile (root </> "Complete.agda") (T.unlines (header <> ["x : Alg → Nat", "x φ = φ .Alg.∧assoc"])))
        (doc, _) <- openChecked "Complete.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument (T.unlines (header <> ["x : Alg → Nat", "x φ = φ .Alg.∧a", "", "y : Nat", "y = Outer.Inner.𝟘"]))))]
        _ <- recheck
        let labels p = do
              items <- getCompletions doc p
              pure (map (^. L.label) items)
        projection <- labels (Position 15 15)
        nested <- labels (Position 18 18)
        liftIO do
          assertBool (show projection) ("∧assoc" `elem` projection && "∧comm" `elem` projection)
          assertBool (show nested) ("𝟘val" `elem` nested)
    , testCase "the TextMate grammar knows exactly the keywords of the linked Agda (scripts/grammar.sh writes them)" $ do
        grammar <- either fail pure . J.eitherDecodeStrict @J.Value =<< BS.readFile "editor/vscode/syntaxes/agda.tmLanguage.json"
        match <- case [m | p <- grammar ^.. key "patterns" . values, p ^? key "name" . _String == Just "keyword.other.agda", Just m <- [p ^? key "match" . _String]] of
          m : _ -> pure m
          [] -> assertFailure "the grammar has no keyword.other.agda rule"
        let inner = fst (T.breakOn ")(?!" (snd (T.breakOnEnd "])(" match)))
        lexed <- keywords
        assertEqual "keywords" (S.fromList lexed) (S.fromList (T.splitOn "|" inner))
    , testCase "completion offers keywords and names in scope" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        items <- getCompletions doc (Position 5 12)
        let labels = map (^. L.label) items
        liftIO $ forM_ ["data", "suc", "double", "_+_"] \l -> assertBool (T.unpack l) (l `elem` labels)
    , testCase "commands and goals still have their answers after a completion" $ session root do
        liftIO (TIO.writeFile (root </> "AfterCompletion.agda") "module AfterCompletion where\n\nopen import Nat\n\nf : ℕ → ℕ\nf n = {! suc !}\n")
        (doc, _) <- openChecked "AfterCompletion.agda"
        items <- getCompletions doc (Position 5 11)
        goalType <- run doc (Position 5 9) "goalType" []
        _ <- run doc (Position 5 9) "refine" []
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        refined <- documentContents doc
        after <- goals doc (Position 0 0)
        liftIO do
          assertBool "the completion offers suc" ("suc" `elem` map (^. L.label) items)
          assertBool (rendered goalType) ("ℕ" `isInfixOf` rendered goalType)
          assertBool (T.unpack refined) ("f n = suc {! !}" `T.isInfixOf` refined)
          assertBool (rendered after) ("ℕ" `isInfixOf` rendered after)
    , testCase "a document opened through a linked folder has the same answers, at its own address" $ do
        let folder = root </> "linked-target"
            link = root </> "linked"
        createDirectoryIfMissing True folder
        writeFile (folder </> "linked.agda-lib") "name: linked\ninclude: .\n"
        TIO.writeFile (folder </> "Linked.agda") "module Linked where\n\ndata N : Set where\n  z : N\n  s : N → N\n\nf : N → N\nf n = {! !}\n\ng : N → N\ng x = f x\n"
        createDirectoryLink folder link
        session link do
          (doc, _) <- openChecked "Linked.agda"
          found <- goals doc (Position 7 9)
          variable <- getHover doc (Position 10 2)
          definition <- getDefinitions doc (Position 10 6)
          uses <- getReferences doc (Position 10 6) True
          symbols <- getDocumentSymbols doc
          rename doc (Position 10 6) "k"
          renamed <- documentContents doc
          liftIO do
            assertEqual "goals" ["N"] (found ^.. key "goals" . values . key "type" . _String)
            assertBool "the hover of a variable has its type" ("x : N" `T.isInfixOf` hoverText variable)
            case definition of
              InL (Definition (InR [l])) -> assertEqual "definition" (doc ^. L.uri) (l ^. L.uri)
              other -> assertFailure (show other)
            assertEqual "references" (replicate 3 (doc ^. L.uri)) (map (^. L.uri) uses)
            assertEqual "outline" 3 (either length length symbols)
            assertBool (T.unpack renamed) ("g x = k x" `T.isInfixOf` renamed)
    , testCase "semantic tokens cover the document" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        toks <- getSemanticTokens doc
        case toks of
          InL (SemanticTokens _ ds) -> liftIO $ assertBool (show (length ds)) (length ds > 5 * 20)
          InR _ -> liftIO (assertFailure "no tokens")
    , testCase "a document with a scope error keeps its lexical highlighting" $ session root do
        liftIO (TIO.writeFile (root </> "Broken2.agda") "module Broken2 where\n\nopen import Nat\n\n-- a comment\nx : ℕ\nx = zero\n\ny : ℕ\ny = nope\n")
        doc <- createDoc "Broken2.agda" agda "module Broken2 where\n\nopen import Nat\n\n-- a comment\nx : ℕ\nx = zero\n\ny : ℕ\ny = nope\n"
        _ <- waitForDiagnostics
        toks <- getSemanticTokens doc
        case toks of
          InL (SemanticTokens _ ds) -> liftIO $ assertBool (show (length ds `div` 5) <> " tokens") (length ds `div` 5 >= 9)
          InR _ -> liftIO (assertFailure "no tokens")
    , testCase "a document with a type error keeps the highlighting of what was checked" $ session root do
        liftIO (TIO.writeFile (root </> "Broken3.agda") "module Broken3 where\n\nopen import Nat\n\nx : ℕ\nx = suc zero\n\ny : ℕ\ny = Set\n")
        doc <- createDoc "Broken3.agda" agda "module Broken3 where\n\nopen import Nat\n\nx : ℕ\nx = suc zero\n\ny : ℕ\ny = Set\n"
        _ <- waitForDiagnostics
        toks <- getSemanticTokens doc
        case toks of
          InL (SemanticTokens _ ds) -> liftIO do
            let types = [t | (i, t) <- zip [0 :: Int ..] ds, i `mod` 5 == 3]
            assertBool ("constructors: " <> show types) (10 `elem` types)
          InR _ -> liftIO (assertFailure "no tokens")
    , testCase "decorations mark Agda's problem categories and the holes" $ session root do
        (doc, _) <- openChecked "Problems.agda"
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/decorations")) (J.object ["textDocument" .= doc])
        kinds <- either (fail . show) (pure . (^.. values . key "kind" . _String)) (r ^. L.result)
        liftIO $ forM_ ["TerminationProblem", "Hole"] \k -> assertBool (T.unpack k <> " in " <> show kinds) (k `elem` kinds)
    , testCase "a module that is loaded from its interface has the marks of its warnings" $ do
        let marksOfWarn = session root do
              (doc, _) <- openChecked "Warn.agda"
              r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/decorations")) (J.object ["textDocument" .= doc])
              either (fail . show) (pure . (^.. values . key "kind" . _String)) (r ^. L.result)
        marksOfWarn >>= (@?= ["Deadcode"])
        marksOfWarn >>= (@?= ["Deadcode"])
    , testCase "the mark of a missing definition goes once the definition is there" $ session root do
        let signature = "module Undefined where\n\nopen import Nat\n\nidentity : ℕ → ℕ\n"
            marks doc = do
              r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/decorations")) (J.object ["textDocument" .= doc])
              either (fail . show) (pure . (^.. values . key "kind" . _String)) (r ^. L.result)
            edited doc text = changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument text))] >> waitForDiagnostics
        liftIO (TIO.writeFile (root </> "Undefined.agda") signature)
        doc <- createDoc "Undefined.agda" agda signature
        _ <- waitForDiagnostics
        before <- marks doc
        _ <- edited doc (signature <> "identity n = n\n")
        after <- marks doc
        _ <- edited doc (signature <> "identity n = n\n\nx : ℕ\nx = Set\n")
        failed <- marks doc
        liftIO do
          before @?= ["MissingDefinition"]
          after @?= []
          failed @?= []
    , testCase "postulates are told apart from functions by a token modifier" $ session root do
        (doc, _) <- openChecked "Problems.agda"
        toks <- getSemanticTokens doc
        case toks of
          InL (SemanticTokens _ ds) -> do
            let modifiers = [m | (i, m) <- zip [0 :: Int ..] ds, i `mod` 5 == 4]
            liftIO $ assertBool (show modifiers) (any (\m -> m `div` 1024 `mod` 2 == 1) modifiers)
          InR _ -> liftIO (assertFailure "no tokens")
    , testCase "code actions in a hole offer Agda's goal commands" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        let p = positionOf "{! !}" text
        actions <- getCodeActions doc (Range p p)
        let titles = [a ^. L.title | InR a <- actions]
        liftIO $ forM_ ["Give", "Refine", "Case split", "Auto"] \t -> assertBool (T.unpack t <> " in " <> show titles) (t `elem` titles)
    , testCase "a quick fix adds the clauses that coverage checking finds missing" $ session root do
        liftIO (TIO.writeFile (root </> "Partial.agda") "module Partial where\n\nopen import Nat\n\npred : ℕ → ℕ\npred (suc n) = n -- the successor case\n\nafter : ℕ\nafter = zero\n")
        (doc, diags) <- openChecked "Partial.agda"
        p <- case diags of
          d : _ -> pure (d ^. L.range . L.start)
          [] -> liftIO (assertFailure "expected a coverage warning")
        actions <- getCodeActions doc (Range p p)
        fix <- case [a | InR a <- actions, a ^. L.kind == Just CodeActionKind_QuickFix] of
          [a] -> pure a
          other -> liftIO (assertFailure ("one quick fix, got " <> show (map (^. L.title) other)))
        liftIO $ assertEqual "title" "Add the missing clause" (fix ^. L.title)
        executeCodeAction fix
        text <- documentContents doc
        liftIO $ assertBool (T.unpack text) ("pred (suc n) = n -- the successor case\npred zero = ?\n\nafter" `T.isInfixOf` text)
        after <- recheck
        liftIO $ assertBool (show after) (all ((/= Just (InR "CoverageIssue")) . (^. L.code)) after)
    , testCase "missing clauses in a parameterised module are printed without its parameters, at the clauses' indentation" $ session root do
        liftIO (TIO.writeFile (root </> "PartialIn.agda") "module PartialIn where\n\nopen import Nat\n\nmodule _ (A : Set) where\n  _⊝_ : ℕ → ℕ → ℕ\n  zero ⊝ n = zero\n")
        (doc, diags) <- openChecked "PartialIn.agda"
        p <- case diags of
          d : _ -> pure (d ^. L.range . L.start)
          [] -> liftIO (assertFailure "expected a coverage warning")
        actions <- getCodeActions doc (Range p p)
        mapM_ executeCodeAction [a | InR a <- actions, a ^. L.kind == Just CodeActionKind_QuickFix]
        text <- documentContents doc
        let added = drop 1 (dropWhile (/= "  zero ⊝ n = zero") (T.lines text))
        liftIO $ assertBool (T.unpack text) (case added of
          [l] -> "  suc " `T.isPrefixOf` l && " ⊝ " `T.isInfixOf` l && " = ?" `T.isSuffixOf` l
          _ -> False)
    , testCase "a quick fix opens the import of a module that exports a name not in scope" $ session root do
        _ <- openChecked "Goals.agda"
        liftIO (TIO.writeFile (root </> "Uses.agda") "module Uses where\n\nx = zero\n")
        (doc, diags) <- openChecked "Uses.agda"
        p <- case diags of
          d : _ -> pure (d ^. L.range . L.start)
          [] -> liftIO (assertFailure "expected a scope error")
        actions <- getCodeActions doc (Range p p)
        let fixes = [a | InR a <- actions, a ^. L.kind == Just CodeActionKind_QuickFix]
        liftIO $ assertEqual "titles" ["Add open import Nat"] (map (^. L.title) fixes)
        mapM_ executeCodeAction fixes
        text <- documentContents doc
        liftIO $ assertEqual "text" "module Uses where\nopen import Nat\n\nx = zero\n" text
        after <- recheck
        liftIO $ assertEqual "no errors" [] after
    , testCase "a new import goes after the last import and the lines that continue it" $ do
        let offsetIn text = do
              fp <- absolute "/agda-lsp-tests/M.agda"
              (parsed, _) <- AP.runPMIO (parseModule False (mkRangeFile fp Nothing) (T.unpack text))
              pure (either (const Nothing) (\((m, _), _) -> importOffset m text) parsed)
        continued <- offsetIn "module M where\n\nopen import A\n  using (x)\nopen import B using\n  ( y\n  ; z )\n\nf = y\n"
        commented <- offsetIn "module M where\n{-\nimport C\n-}\nf : Set₁\nf = Set\n"
        assertEqual "after the imports" (Just (1 + T.length "module M where\n\nopen import A\n  using (x)\nopen import B using\n  ( y\n  ; z )\n")) continued
        assertEqual "not after a comment" (Just (1 + T.length "module M where\n")) commented
    , testCase "checking the project reports problems in the modules that are not open" $ do
        dir <- smallProject root "checked"
        TIO.writeFile (dir </> "Broken.agda") "module Broken where\n\nx = y\n"
        session root do
          doc <- openDoc ("checked" </> "Thing.agda") agda
          _ <- waitForDiagnostics
          rid <- sendRequest SMethod_WorkspaceExecuteCommand (ExecuteCommandParams Nothing "agda.checkProject" (Just [J.object ["uri" .= (doc ^. L.uri)]]))
          messages <- manyTill anyMessage (responseForId SMethod_WorkspaceExecuteCommand rid)
          let diagnosticsIn :: FromServerMessage -> [(FilePath, Maybe (Int32 |? T.Text))]
              diagnosticsIn = \case
                FromServerMess SMethod_TextDocumentPublishDiagnostics n ->
                  [(takeFileName f, d ^. L.code) | Just f <- [uriToFilePath (n ^. L.params . L.uri)], d <- n ^. L.params . L.diagnostics]
                _ -> []
          liftIO $ assertEqual "problems" [("Broken.agda", Just (InR "NotInScope"))] (concatMap diagnosticsIn messages)
    , testCase "references include the uses in modules that are not open" $ do
        _ <- smallProject root "referenced"
        session root do
          doc <- openDoc ("referenced" </> "Thing.agda") agda
          _ <- waitForDiagnostics
          _ <- request SMethod_WorkspaceExecuteCommand (ExecuteCommandParams Nothing "agda.checkProject" (Just [J.object ["uri" .= (doc ^. L.uri)]]))
          text <- documentContents doc
          refs <- getReferences doc (positionOf "thing :" text) False
          liftIO $ assertEqual "files" ["UsesAlias.agda", "UsesThing.agda", "UsesThing.agda"] (sort [takeFileName f | l <- refs, Just f <- [uriToFilePath (l ^. L.uri)]])
    , testCase "after the defining module changes, the uses in modules that are not open are found where it now is" $ do
        dir <- smallProject root "moved"
        session root do
          other <- openDoc ("moved" </> "UsesAlias.agda") agda
          _ <- waitForDiagnostics
          _ <- request SMethod_WorkspaceExecuteCommand (ExecuteCommandParams Nothing "agda.checkProject" (Just [J.object ["uri" .= (other ^. L.uri)]]))
          liftIO (TIO.writeFile (dir </> "Thing.agda") "module Thing where\n\n-- moved\n-- down\n\ndata T : Set where\n  thing : T\n")
          doc <- openDoc ("moved" </> "Thing.agda") agda
          _ <- waitForDiagnostics
          text <- documentContents doc
          refs <- getReferences doc (positionOf "thing :" text) False
          liftIO $ assertEqual "files" ["UsesThing.agda", "UsesThing.agda"] (sort [takeFileName f | l <- refs, Just f <- [uriToFilePath (l ^. L.uri)]])
    , testCase "renaming a name defined in the project edits its uses in every module, but not other names for it" $ do
        dir <- smallProject root "renamed"
        session root do
          doc <- openDoc ("renamed" </> "Thing.agda") agda
          _ <- waitForDiagnostics
          text <- documentContents doc
          r <- request SMethod_TextDocumentRename (RenameParams Nothing doc (positionOf "thing :" text) "item")
          edit <- either (fail . show) pure (r ^. L.result)
          let changes = case edit of
                InL (WorkspaceEdit _ (Just docs) _) -> [(takeFileName f, e ^. L.range . L.start, e ^. L.newText) | InL d <- docs, Just f <- [uriToFilePath (d ^. L.textDocument . L.uri)], InL e <- d ^. L.edits]
                _ -> []
          usesThing <- liftIO (TIO.readFile (dir </> "UsesThing.agda"))
          usesAlias <- liftIO (TIO.readFile (dir </> "UsesAlias.agda"))
          liftIO $ assertEqual "edits"
            (sort [("Thing.agda", positionOf "thing :" text, "item"), ("UsesThing.agda", positionOf "thing\n" usesThing, "item"), ("UsesThing.agda", Position 9 7, "item"), ("UsesAlias.agda", positionOf "thing to" usesAlias, "item")])
            (sort changes)
    , testCase "renaming refuses a name defined outside the project" $ do
        _ <- smallProject root "outside"
        session root do
          doc <- openDoc ("outside" </> "Thing.agda") agda
          _ <- waitForDiagnostics
          text <- documentContents doc
          r <- request SMethod_TextDocumentRename (RenameParams Nothing doc (positionOf "Set" text) "Other")
          liftIO $ assertBool (show (r ^. L.result)) (either (const True) (const False) (r ^. L.result))
    , testCase "the later lines of text that replaces a hole are indented past the hole, as in the Emacs mode" $ do
        let ti = Text.indexText "f x = {! !}\n"
            goal n = if n == 0 then Just (7, 12) else Nothing
            edits = Commands.editsOf ti goal (const Nothing) (const Nothing) [AR.Resp_GiveAction (AC.InteractionId 0) (AR.Give_String "a ,\nb")]
        map Commands.editText edits @?= ["a ,\n        b"]
    , testCase "a library file shows Agda's errors in it, and the libraries and directories it names that do not exist" $ do
        dir <- libraryProject root
        TIO.writeFile (dir </> "broken.agda-lib") "name: broken\ninclude: src missing\ndepend: helper, absent\nincluded: x\n"
        TIO.writeFile (dir </> "unparsed.agda-lib") "name broken\n"
        session root do
          _ <- openDoc ("libs" </> "broken.agda-lib") agdaLib
          broken <- waitForDiagnostics
          _ <- openDoc ("libs" </> "unparsed.agda-lib") agdaLib
          unparsed <- waitForDiagnostics
          let summary ds = sort [(d ^. L.range . L.start . L.line, d ^. L.range . L.start . L.character, show (d ^. L.severity)) | d <- ds]
          liftIO do
            assertEqual
              "diagnostics"
              (sort [(1, 13, show (Just DiagnosticSeverity_Warning)), (2, 16, show (Just DiagnosticSeverity_Error)), (3, 0, show (Just DiagnosticSeverity_Warning))])
              (summary broken)
            assertEqual "parse error" [(0, 0, show (Just DiagnosticSeverity_Error))] (summary unparsed)
            assertBool (show unparsed) (all (T.isInfixOf "':'" . (^. L.message)) unparsed)
    , testCase "a library file links the libraries it depends on, and completes their names and its directories" $ do
        dir <- libraryProject root
        TIO.writeFile (dir </> "uses.agda-lib") "name: uses\ninclude: src\ndepend: helper\n"
        TIO.writeFile (dir </> "typing.agda-lib") "name: typing\ninclude: s\ndepend: hel\n\n"
        session root do
          uses <- openDoc ("libs" </> "uses.agda-lib") agdaLib
          defs <- getDefinitions uses (Position 2 10)
          links <- request SMethod_TextDocumentDocumentLink (DocumentLinkParams Nothing Nothing uses)
          described <- getHover uses (Position 2 2)
          typing <- openDoc ("libs" </> "typing.agda-lib") agdaLib
          depends <- getCompletions typing (Position 2 11)
          includes <- getCompletions typing (Position 1 10)
          fieldNames <- getCompletions typing (Position 3 0)
          liftIO do
            case defs of
              InL (Definition (InR [Location uri _])) -> assertBool (show uri) ("installed/helper.agda-lib" `T.isSuffixOf` getUri uri)
              other -> assertFailure (show other)
            let targets = case links ^. L.result of
                  Right (InL ls) -> [maybe "" getUri (l ^. L.target) | l <- ls]
                  _ -> []
            assertBool (show targets) (case targets of [t] -> "installed/helper.agda-lib" `T.isSuffixOf` t; _ -> False)
            assertBool (show described) ("libraries whose modules" `T.isInfixOf` hoverText described)
            assertEqual "depend" ["helper", "helper-1.0"] (sort (map (^. L.label) depends))
            assertEqual "include" ["src"] (map (^. L.label) includes)
            assertEqual "fields" ["flags"] (map (^. L.label) fieldNames)
    , testCase "code actions fill an empty library file, and create one for a module that no library file covers" $ do
        dir <- libraryProject root
        TIO.writeFile (dir </> "empty.agda-lib") "-- nothing yet\n"
        tmp <- getTemporaryDirectory >>= canonicalizePath
        let outside = tmp </> "agda-lsp-tests-outside"
        removePathForcibly outside
        createDirectoryIfMissing True (outside </> "Top" </> "Sub")
        TIO.writeFile (outside </> "Top" </> "Sub" </> "Mod.agda") "module Sub.Mod where\n"
        session root do
          empty <- openDoc ("libs" </> "empty.agda-lib") agdaLib
          fill <- getCodeActions empty (Range (Position 0 0) (Position 0 0))
          uncovered <- openDoc (outside </> "Top" </> "Sub" </> "Mod.agda") agda
          create <- getCodeActions uncovered (Range (Position 0 0) (Position 0 0))
          (covered, _) <- openChecked "Goals.agda"
          none <- getCodeActions covered (Range (Position 0 0) (Position 0 0))
          liftIO do
            let filled = [e ^. L.newText | InR a <- fill, a ^. L.title == "Fill in a minimal library file", Just w <- [a ^. L.edit], Just changes <- [w ^. L.changes], e <- concat (M.elems changes)]
            assertEqual "fill" ["name: empty\ninclude: .\n"] filled
            let created = [(c ^. L.uri, [e ^. L.newText | InL d <- changes, InL e <- d ^. L.edits]) | InR a <- create, Just w <- [a ^. L.edit], Just changes <- [w ^. L.documentChanges], InR (InL c) <- changes]
            case created of
              [(uri, texts)] -> do
                assertBool (show uri) ("Top/Top.agda-lib" `T.isSuffixOf` getUri uri)
                assertEqual "contents" ["name: Top\ninclude: .\n"] texts
              other -> assertFailure (show other)
            assertEqual "covered" [] [a ^. L.title | InR a <- none, "Create " `T.isPrefixOf` (a ^. L.title)]
    , testCase "the action creating a library file reads the module header of a literate file" $ do
        tmp <- getTemporaryDirectory >>= canonicalizePath
        let outside = tmp </> "agda-lsp-tests-literate"
        removePathForcibly outside
        createDirectoryIfMissing True (outside </> "Top" </> "Sub")
        TIO.writeFile (outside </> "Top" </> "Sub" </> "Lit.lagda.md") "module structure, in prose\n\n```agda\nmodule Sub.Lit where\n```\n"
        session root do
          doc <- openDoc (outside </> "Top" </> "Sub" </> "Lit.lagda.md") (LanguageKind_Custom "lagda-md")
          prose <- getCodeActions doc (Range (Position 0 0) (Position 0 0))
          header <- getCodeActions doc (Range (Position 3 0) (Position 3 0))
          liftIO do
            let created actions = [getUri (c ^. L.uri) | InR a <- actions, Just w <- [a ^. L.edit], Just changes <- [w ^. L.documentChanges], InR (InL c) <- changes]
            assertEqual "on the prose" [] (created prose)
            case created header of
              [uri] -> assertBool (show uri) ("Top/Top.agda-lib" `T.isSuffixOf` uri)
              other -> assertFailure (show other)
    , testCase "requests are answered while a command runs, and abort stops it" $ session root do
        (doc, _) <- openChecked "Slow.agda"
        rid <- sendCompute doc "fib 40"
        liftIO (threadDelay 300000)
        t0 <- liftIO getCurrentTime
        _ <- getHover doc (Position 4 1)
        t1 <- liftIO getCurrentTime
        _ <- sendRequest (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        out <- skipManyTill anyMessage (responseForId SMethod_WorkspaceExecuteCommand rid)
        t2 <- liftIO getCurrentTime
        liftIO do
          assertBool ("hover took " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 1)
          assertBool ("abort took " <> show (diffUTCTime t2 t1)) (diffUTCTime t2 t1 < 2)
          assertBool (show (out ^. L.result)) ("aborted" `isInfixOf` show (out ^. L.result))
          assertEqual "the answer to an aborted command" (Just (InL LSPErrorCodes_RequestCancelled)) (errorCode out)
    , testCase "cancelling a command stops it alone, and the next one runs in the state from before it" $ session root do
        (doc, _) <- openChecked "Slow.agda"
        slow <- sendCompute doc "fib 40"
        next <- sendCompute doc "here"
        liftIO (threadDelay 300000)
        t0 <- liftIO getCurrentTime
        cancelRequest slow
        (before, cancelled) <- manyTill_ anyMessage (responseForId SMethod_WorkspaceExecuteCommand slow)
        t1 <- liftIO getCurrentTime
        out <- skipManyTill anyMessage (responseForId SMethod_WorkspaceExecuteCommand next)
        liftIO do
          assertBool ("cancelling took " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 2)
          assertEqual "the answer" (Just (InL LSPErrorCodes_RequestCancelled)) (errorCode cancelled)
          assertEqual "displays of the cancelled command" 0 (length (filter isDisplay before))
          assertBool (show (out ^. L.result)) ("NormalForm" `isInfixOf` show (out ^. L.result))
    , testCase "cancelling a command that waits for a check leaves the check running" $ session root do
        let text = "module Waiting where\n\nopen import Agda.Builtin.Nat\nopen import Agda.Builtin.Equality\n\nfib : Nat → Nat\nfib zero = zero\nfib (suc zero) = suc zero\nfib (suc (suc n)) = fib n + fib (suc n)\n"
        liftIO (TIO.writeFile (root </> "Waiting.agda") text)
        (doc, _) <- openChecked "Waiting.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument (text <> "\nslow : fib 40 ≡ 102334155\nslow = refl\n")))]
        waiting <- sendCompute doc "fib 5"
        liftIO (threadDelay 500000)
        cancelRequest waiting
        out <- skipManyTill anyMessage (responseForId SMethod_WorkspaceExecuteCommand waiting)
        g <- goals doc (Position 0 0)
        _ <- sendRequest (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        liftIO do
          assertEqual "the answer" (Just (InL LSPErrorCodes_RequestCancelled)) (errorCode out)
          assertEqual "checking" (Just True) (g ^? key "checking" . _Bool)
    , testCase "cancelling a load stops the check that it started" $ session root do
        doc <- openSlowCheck
        liftIO (threadDelay 500000)
        _ <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        loading <- sendCommand doc "load" []
        liftIO (threadDelay 500000)
        cancelRequest loading
        out <- skipManyTill anyMessage (responseForId SMethod_WorkspaceExecuteCommand loading)
        g <- goals doc (Position 0 0)
        liftIO do
          assertEqual "the answer" (Just (InL LSPErrorCodes_RequestCancelled)) (errorCode out)
          assertEqual "checking" (Just False) (g ^? key "checking" . _Bool)
    , testCase "aborting a check answers the requests waiting for it at once" $ session root do
        doc <- openSlowCheck
        liftIO (threadDelay 1000000)
        _ <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        t0 <- liftIO getCurrentTime
        _ <- getHover doc (Position 4 1)
        goals <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/goals")) (J.object ["textDocument" .= doc])
        t1 <- liftIO getCurrentTime
        liftIO do
          assertBool ("answered after " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 2)
          assertEqual "checking" (Just False) (either (const Nothing) (^? key "checking" . _Bool) (goals ^. L.result))
    , testCase "a load can be aborted" $ session root do
        doc <- openSlowCheck
        liftIO (threadDelay 500000)
        _ <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        rid <- sendRequest SMethod_WorkspaceExecuteCommand (ExecuteCommandParams Nothing "agda.run" (Just [J.object ["uri" .= (doc ^. L.uri), "position" .= Position 0 0, "command" .= ("load" :: T.Text)]]))
        liftIO (threadDelay 1000000)
        t0 <- liftIO getCurrentTime
        _ <- sendRequest (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        out <- skipManyTill anyMessage (responseForId SMethod_WorkspaceExecuteCommand rid)
        t1 <- liftIO getCurrentTime
        liftIO do
          assertBool ("abort took " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 2)
          assertBool (show (out ^. L.result)) ("aborted" `isInfixOf` show (out ^. L.result))
    , testCase "after an edit, Agda's cache skips the declarations before it that did not change, though another file was checked in between" $ session root do
        let text after = T.unlines
              [ "module Cached where"
              , ""
              , "open import Agda.Builtin.Nat"
              , "open import Agda.Builtin.Equality"
              , ""
              , "fib : Nat → Nat"
              , "fib zero = zero"
              , "fib (suc zero) = suc zero"
              , "fib (suc (suc n)) = fib n + fib (suc n)"
              , ""
              , "slow : fib 31 ≡ 1346269"
              , "slow = refl"
              , ""
              , "after : Nat"
              , "after = " <> after
              ]
        liftIO (TIO.writeFile (root </> "Cached.agda") (text "1"))
        t0 <- liftIO getCurrentTime
        (doc, first) <- openChecked "Cached.agda"
        t1 <- liftIO getCurrentTime
        (other, _) <- openChecked "Goals.agda"
        _ <- run other (Position 0 0) "load" []
        changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument (text "2")))]
        t2 <- liftIO getCurrentTime
        second <- recheck
        t3 <- liftIO getCurrentTime
        let full = diffUTCTime t1 t0
            again = diffUTCTime t3 t2
        liftIO do
          assertEqual "no errors" ([], []) (first, second)
          assertBool ("the first check took " <> show full <> ", the second " <> show again) (again * 2 < full)
    , testCase "during a long check, requests are answered from the last check, moved to the new text" $ session root do
        liftIO . TIO.writeFile (root </> "Moving.agda") . T.unlines $
          [ "module Moving where"
          , ""
          , "open import Agda.Builtin.Nat"
          , "open import Agda.Builtin.Equality"
          , ""
          , "fib : Nat → Nat"
          , "fib zero = zero"
          , "fib (suc zero) = suc zero"
          , "fib (suc (suc n)) = fib n + fib (suc n)"
          ]
        (doc, _) <- openChecked "Moving.agda"
        changeDoc doc
          [ TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 9 0) (Position 9 0)) Nothing "\nslow : fib 40 ≡ 102334155\nslow = refl\n"))
          , TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 0 0) (Position 0 0)) Nothing "\n"))
          ]
        liftIO (threadDelay 1000000)
        t0 <- liftIO getCurrentTime
        defs <- getDefinitions doc (Position 9 21)
        keyword <- getHover doc (Position 1 0)
        goals <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/goals")) (J.object ["textDocument" .= doc])
        t1 <- liftIO getCurrentTime
        _ <- sendRequest (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        let field f = either (const Nothing) (^? key f . _Bool) (goals ^. L.result)
        liftIO do
          assertBool ("answered after " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 3)
          case defs of
            InL (Definition (InR [Location _ range])) -> assertEqual "definition of fib" (Position 6 0) (range ^. L.start)
            other -> assertFailure (show other)
          assertEqual "the keyword moved with the inserted line" (Just (Range (Position 1 0) (Position 1 6))) (keyword >>= (^. L.range))
          assertEqual "checking" (Just True) (field "checking")
          assertEqual "outdated" (Just True) (field "outdated")
    , testCase "after an edit, positions are answered for the new text" $ session root do
        (doc, _) <- openChecked "Slow.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 0 0) (Position 0 0)) Nothing "\n\n"))]
        defs <- getDefinitions doc (Position 12 9)
        case defs of
          InL (Definition (InR [Location _ range])) -> liftIO $ assertEqual "definition of fib" (Position 6 0) (range ^. L.start)
          other -> liftIO (assertFailure (show other))
    , testCase "saving a module checks again only the open modules importing it" $ session root do
        (_, _) <- openChecked "Nat.agda"
        (_, _) <- openChecked "Goals.agda"
        (_, _) <- openChecked "Slow.agda"
        warn <- openDoc "Warn.agda" agda
        _ <- waitForDiagnostics
        sendNotification SMethod_TextDocumentDidSave (DidSaveTextDocumentParams warn Nothing)
        let natUri = filePathToUri (root </> "Nat.agda")
        natDoc <- pure (TextDocumentIdentifier natUri)
        sendNotification SMethod_TextDocumentDidSave (DidSaveTextDocumentParams natDoc Nothing)
        liftIO (threadDelay 1500000)
        goalsDoc <- pure (TextDocumentIdentifier (filePathToUri (root </> "Goals.agda")))
        rid <- sendRequest SMethod_TextDocumentHover (HoverParams goalsDoc (Position 0 0) Nothing)
        msgs <- manyTill anyMessage (responseForId SMethod_TextDocumentHover rid)
        let published = concatMap publishedUri msgs
        liftIO $ assertBool (show published) (any ("Goals.agda" `T.isSuffixOf`) published && not (any ("Slow.agda" `T.isSuffixOf`) published))
    , testCase "a check reports Agda's progress, then that it is done" $ session root do
        stamp <- liftIO getCurrentTime
        liftIO (TIO.writeFile (root </> "Progress.agda") ("module Progress where\n\nopen import Nat\n\n-- " <> T.pack (show stamp) <> "\n"))
        _ <- openDoc "Progress.agda" agda
        msgs <- manyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        let progress = [p | m <- msgs, let v = J.toJSON m, v ^? key "method" . _String == Just "agda/progress", Just p <- [v ^? key "params"]]
            messages = progress ^.. traverse . key "message" . _String
        liftIO do
          assertBool (show messages) (any ("Checking Progress" `T.isInfixOf`) messages)
          assertEqual (show progress) (Just True) (last progress ^? key "done" . _Bool)
    , testCase "a check starts at an edit, and shows nothing until the edits pause" $ session root do
        (interface, doc, sent) <- importWhileTyping root "Early" True
        early <- liftIO (timeout 4000000 (waitForFile interface))
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "-- a comment\n"))]
        msgs <- manyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        shown <- liftIO getCurrentTime
        let progress = [p | m <- msgs, let v = J.toJSON m, v ^? key "method" . _String == Just "agda/progress", Just p <- [v ^? key "params"]]
            versions = progress ^.. traverse . key "version" . _Integer
        liftIO do
          assertEqual "the import was checked before the pause" (Just ()) early
          assertBool ("shown after " <> show (diffUTCTime shown sent)) (diffUTCTime shown sent >= 5)
          assertBool (show progress) (not (null versions) && all (== maximum versions) versions)
          assertEqual "documents with results" 1 (length (concatMap publishedUri msgs))
    , testCase "with checkWhileTyping off, a check starts when the edits pause" $ session root do
        (interface, _, _) <- importWhileTyping root "Late" False
        early <- liftIO (timeout 3000000 (waitForFile interface))
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        written <- liftIO (doesFileExist interface)
        liftIO do
          assertEqual "the import was checked before the pause" Nothing early
          assertBool "the import was checked after it" written
    , testCase "a change on disk to an imported module checks its importers again" $ session root do
        liftIO (TIO.writeFile (root </> "Dep.agda") "module Dep where\n\ndata D : Set where\n  d : D\n")
        liftIO (TIO.writeFile (root </> "User.agda") "module User where\n\nopen import Dep\n\nx : D\nx = d\n")
        (_, before) <- openChecked "User.agda"
        liftIO (TIO.writeFile (root </> "Dep.agda") "module Dep where\n\ndata D : Set where\n  e : D\n")
        sendNotification SMethod_WorkspaceDidChangeWatchedFiles (DidChangeWatchedFilesParams [FileEvent (filePathToUri (root </> "Dep.agda")) FileChangeType_Changed])
        after <- waitForDiagnostics
        liftIO do
          assertEqual "before" [] before
          assertBool (show after) (any (("d" `T.isInfixOf`) . (^. L.message)) after)
    , testCase "changing Agda's arguments checks the open documents again" $ session root do
        liftIO (TIO.writeFile (root </> "Postulated.agda") "module Postulated where\n\npostulate A : Set\n")
        (_, before) <- openChecked "Postulated.agda"
        sendNotification SMethod_WorkspaceDidChangeConfiguration (DidChangeConfigurationParams (J.object ["agda-lsp" .= J.object ["agdaArgs" .= ["--safe" :: T.Text]]]))
        after <- waitForDiagnostics
        liftIO do
          assertEqual "before" [] before
          assertBool (show after) (any ((== Just DiagnosticSeverity_Error) . (^. L.severity)) after)
    , testCase "the printing options are given to Agda and check the open documents again" $ session root do
        liftIO (TIO.writeFile (root </> "Printing.agda") "module Printing where\n\ndata _≡_ {A : Set} (x : A) : A → Set where\n  refl : x ≡ x\n\npostulate\n  N : Set\n  n : N\n\np : n ≡ n\np = ?\n")
        (doc, _) <- openChecked "Printing.agda"
        hidden <- goals doc (Position 0 0)
        sendNotification SMethod_WorkspaceDidChangeConfiguration (DidChangeConfigurationParams (J.object ["agda-lsp" .= J.object ["printing" .= J.object ["show-implicit" .= True]]]))
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        shown <- goals doc (Position 0 0)
        liftIO do
          assertEqual "by default" ["n ≡ n"] (hidden ^.. key "goals" . values . key "type" . _String)
          assertEqual "with show-implicit" ["_≡_ {N} n n"] (shown ^.. key "goals" . values . key "type" . _String)
    , testCase "after a module is saved, its importers load its new interface instead of checking it" $ session root do
        stamp <- liftIO getCurrentTime
        let depText v = "module SavedDep where\n\n-- " <> T.pack (show stamp) <> "\n\ndata D : Set where\n  " <> v <> " : D\n"
        liftIO (TIO.writeFile (root </> "SavedDep.agda") (depText "d"))
        liftIO (TIO.writeFile (root </> "SavedUser.agda") "module SavedUser where\n\nopen import SavedDep\n\nx : D\nx = e\n")
        (dep, _) <- openChecked "SavedDep.agda"
        _ <- openDoc "SavedUser.agda" agda
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        depBefore <- documentContents dep
        changeDoc dep [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument (T.replace "  d : D" "  e : D" depBefore)))]
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        after <- documentContents dep
        liftIO (TIO.writeFile (root </> "SavedDep.agda") after)
        sendNotification SMethod_TextDocumentDidSave (DidSaveTextDocumentParams dep Nothing)
        sendNotification SMethod_WorkspaceDidChangeWatchedFiles (DidChangeWatchedFilesParams [FileEvent (filePathToUri (root </> "SavedDep.agda")) FileChangeType_Changed])
        let checkedUser = do
              n <- customNotification (Proxy :: Proxy "agda/checked")
              let u = J.toJSON n ^? key "params" . key "uri" . _String
              if maybe False ("SavedUser.agda" `T.isSuffixOf`) u then pure n else checkedUser
        msgs <- manyTill anyMessage checkedUser
        diags <- getCurrentDiagnostics (TextDocumentIdentifier (filePathToUri (root </> "SavedUser.agda")))
        let progress = [(p ^? key "uri" . _String, p ^? key "message" . _String) | m <- msgs, let v = J.toJSON m, v ^? key "method" . _String == Just "agda/progress", Just p <- [v ^? key "params"]]
            userChecks = [msg | (Just u, Just msg) <- progress, "SavedUser.agda" `T.isSuffixOf` u, "Checking" `T.isInfixOf` msg]
        liftIO do
          assertEqual "the importer is checked again and now succeeds" [] (map (^. L.message) diags)
          assertBool (show userChecks) (not (any ("Checking SavedDep" `T.isInfixOf`) userChecks))
    , testCase "unsaved text leaves the module's interface file as it was" $ session root do
        liftIO (TIO.writeFile (root </> "Iface.agda") "module Iface where\n\nopen import Nat\n\nx : ℕ\nx = zero\n")
        (doc, _) <- openChecked "Iface.agda"
        let ifile = root </> "_build" </> Agda.version </> "agda" </> "Iface.agdai"
        before <- liftIO (BS.readFile ifile)
        changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument "module Iface where\n\nopen import Nat\n\nx : ℕ\nx = suc zero\n"))]
        _ <- waitForDiagnostics
        after <- liftIO (BS.readFile ifile)
        liftIO $ assertBool "interface unchanged" (before == after)
    , testCase "hover shows the types of variables bound in signatures, used or not" $ session root do
        liftIO . TIO.writeFile (root </> "Signatures.agda") . T.unlines $
          [ "module Signatures where"
          , ""
          , "open import Nat"
          , ""
          , "data Vec (A : Set) : ℕ → Set where"
          , "  []  : Vec A zero"
          , "  _∷_ : ∀ {n} (x : A) (xs : Vec A n) → Vec A (suc n)"
          , ""
          , "unused : (u : ℕ) → {v : Pair ℕ ℕ} → ℕ"
          , "unused _ = zero"
          ]
        (doc, _) <- openChecked "Signatures.agda"
        text <- documentContents doc
        let typeOf needle = hoverText <$> getHover doc (positionOf needle text)
        x <- typeOf "x : A"
        xs <- typeOf "xs : Vec"
        u <- typeOf "u : ℕ"
        v <- typeOf "v : Pair"
        liftIO do
          assertBool (show x) ("x : A" `T.isInfixOf` x)
          assertBool (show xs) ("xs : Vec A n" `T.isInfixOf` xs)
          assertBool (show u) ("u : ℕ" `T.isInfixOf` u)
          assertBool (show v) ("v : Pair ℕ ℕ" `T.isInfixOf` v)
    , testCase "a hover's type probe of one use of a variable does not decide the others" $ session root do
        liftIO . TIO.writeFile (root </> "LetProbe.agda") . T.unlines $
          [ "module LetProbe where"
          , ""
          , "open import Nat"
          , ""
          , "f : ℕ → ℕ"
          , "f n = let g : ℕ → ℕ"
          , "          g x = x"
          , "      in g n"
          ]
        (doc, _) <- openChecked "LetProbe.agda"
        _ <- getHover doc (Position 6 10)
        h <- getHover doc (Position 7 9)
        liftIO $ assertBool (show (hoverText h)) ("g : ℕ → ℕ" `T.isInfixOf` hoverText h)
    , testCase "a hover's type probe reads the type when a later part of the probe fails" $ session root do
        liftIO . TIO.writeFile (root </> "RewriteProbe.agda") . T.unlines $
          [ "module RewriteProbe where"
          , ""
          , "open import Nat"
          , "open import Agda.Builtin.Equality"
          , ""
          , "sym : (a b : ℕ) → a ≡ b → b ≡ a"
          , "sym a b e rewrite e = refl"
          ]
        (doc, _) <- openChecked "RewriteProbe.agda"
        h <- getHover doc (Position 5 18)
        liftIO $ assertBool (show (hoverText h)) ("a : ℕ" `T.isInfixOf` hoverText h)
    , testCase "agda/hover colours the type of a lambda-bound variable" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        text <- documentContents doc
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= positionOf "k → suc k" text])
        hover <- either (fail . show) pure (r ^. L.result)
        let segs = hover ^.. key "parts" . values . key "code" . values
        liftIO $ assertBool (rendered hover) (any (\x -> x ^? key "text" . _String == Just "ℕ" && (not printedNamesHaveSites || x ^? key "type" . _String == Just "type")) segs)
    , testCase "agda/hover gives a goal's context as rows of a name, a colon and a type" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= positionOf "m + zero !}" text])
        hover <- either (fail . show) pure (r ^. L.result)
        let rows = [[T.concat (cell ^.. values . key "text" . _String) | cell <- row ^.. values] | row <- hover ^.. key "parts" . values . key "rows" . values]
        liftIO $ assertEqual (rendered hover) [["m", ":", "ℕ"]] rows
    , testCase "hover gives a pattern variable the type of its own argument, not of a later one of the same name" $ session root do
        liftIO (TIO.writeFile (root </> "SameName.agda") "module SameName where\n\nopen import Nat\n\nf : ℕ → {x : Pair ℕ ℕ} → ℕ\nf x = x\n")
        (doc, _) <- openChecked "SameName.agda"
        pattern' <- hoverText <$> getHover doc (Position 5 2)
        use <- hoverText <$> getHover doc (Position 5 6)
        liftIO do
          assertBool (show pattern') ("x : ℕ" `T.isInfixOf` pattern')
          assertBool (show use) ("x : ℕ" `T.isInfixOf` use)
    , testCase "hover gives a module parameter its own type, after a module application" $ session root do
        liftIO (TIO.writeFile (root </> "Sections.agda") "module Sections where\n\nopen import Nat\n\nmodule P (A : Set) where\n  postulate a : A\n\nmodule Q (B : Set) = P B\n\ndata D (B : ℕ) : Set where\n  d : D B\n")
        (doc, _) <- openChecked "Sections.agda"
        inQ <- hoverText <$> getHover doc (Position 7 10)
        inD <- hoverText <$> getHover doc (Position 9 8)
        liftIO do
          assertBool (show inQ) ("B : Set" `T.isInfixOf` inQ)
          assertBool (show inD) ("B : ℕ" `T.isInfixOf` inD)
    , testCase "hover shows the type of a bound variable" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "m + n)" text)
        liftIO $ assertBool (show (hoverText h)) ("m : ℕ" `T.isInfixOf` hoverText h)
    , testCase "hover shows the type of a variable bound by a lambda, from the goal's context" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "k → {! !}" text)
        liftIO $ assertBool (show (hoverText h)) ("k : ℕ" `T.isInfixOf` hoverText h)
    , testCase "hover shows the type of a lambda-bound variable without a goal" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "k → suc k" text)
        liftIO $ assertBool (show (hoverText h)) ("k : ℕ" `T.isInfixOf` hoverText h)
    , testCase "an edit cancels a hover's type probe instead of waiting behind it" $ session root do
        stamp <- liftIO getCurrentTime
        liftIO . TIO.writeFile (root </> "Probe.agda") . T.unlines $
          [ "module Probe where"
          , ""
          , "open import Agda.Builtin.Nat"
          , "open import Agda.Builtin.Equality"
          , ""
          , "fib : Nat → Nat"
          , "fib zero = zero"
          , "fib (suc zero) = suc zero"
          , "fib (suc (suc n)) = fib n + fib (suc n)"
          , ""
          , "slow : fib 32 ≡ 2178309"
          , "slow = refl"
          , ""
          , "twice : (Nat → Nat) → Nat → Nat"
          , "twice f n = f (f n)"
          , ""
          , "four : Nat"
          , "four = twice (λ k → suc k) 2"
          , ""
          , "-- " <> T.pack (show stamp)
          ]
        doc <- openDoc "Probe.agda" agda
        _ <- skipManyTill anyMessage (customNotification (Proxy :: Proxy "agda/checked"))
        text <- documentContents doc
        rid <- sendRequest SMethod_TextDocumentHover (HoverParams doc (positionOf "k → suc k" text) Nothing)
        liftIO (threadDelay 300000)
        t0 <- liftIO getCurrentTime
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 0 0) (Position 0 0)) Nothing "\n"))]
        _ <- skipManyTill anyMessage (responseForId SMethod_TextDocumentHover rid)
        t1 <- liftIO getCurrentTime
        liftIO $ assertBool ("the hover was answered after " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 1)
    , testCase "hover tells apart variables of the same name by where they are bound" $ session root do
        liftIO . TIO.writeFile (root </> "Bound.agda") . T.unlines $
          [ "module Bound where"
          , ""
          , "open import Agda.Builtin.Nat"
          , "open import Agda.Builtin.Bool"
          , "open import Agda.Builtin.Sigma"
          , ""
          , "g : Σ (Nat → Nat) (λ _ → Bool → Bool)"
          , "g = (λ x → x) , (λ x → {! !})"
          , ""
          , "module M (A : Nat) where"
          , "  a : Nat"
          , "  a = A"
          , ""
          , "module N (A : Bool) where"
          , "  b : Bool"
          , "  b = A"
          , ""
          , "h : Nat → Nat"
          , "h zero = zero"
          , "h (suc n) ="
          , "  h n"
          ]
        (doc, _) <- openChecked "Bound.agda"
        let typeAt l c = hoverText <$> getHover doc (Position l c)
        first <- typeAt 7 7
        second <- typeAt 7 19
        inM <- typeAt 9 10
        inN <- typeAt 13 10
        n <- typeAt 19 7
        liftIO do
          assertBool (show first) ("x : Nat" `T.isInfixOf` first)
          assertBool (show second) ("x : Bool" `T.isInfixOf` second)
          assertBool (show inM) ("A : Nat" `T.isInfixOf` inM)
          assertBool (show inN) ("A : Bool" `T.isInfixOf` inN)
          assertBool (show n) ("n : Nat" `T.isInfixOf` n)
    , testCase "a hover's type probe leaves the goals as they were" $ session root do
        liftIO (TIO.writeFile (root </> "ProbeGoal.agda") "module ProbeGoal where\n\nopen import Agda.Builtin.Nat\nopen import Agda.Builtin.Bool\n\np : Nat → Nat\np = λ k → suc k\n\nq : Bool\nq = {! !}\n")
        (doc, _) <- openChecked "ProbeGoal.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "k → suc" text)
        out <- run doc (positionOf "{! !}" text) "goalType" []
        liftIO do
          assertBool (show (hoverText h)) ("k : Nat" `T.isInfixOf` hoverText h)
          assertBool (rendered out) ("Bool" `isInfixOf` rendered out && not ("Nat" `isInfixOf` rendered out))
    , testCase "hover shows the type of a module parameter" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        text <- documentContents doc
        h <- getHover doc (positionOf "a₀ : A)" text)
        liftIO $ assertBool (show (hoverText h)) ("a₀ : A" `T.isInfixOf` hoverText h)
    , testCase "hover and completion give the types of the last successful check after an edit that fails to check, and while a check runs" $ session root do
        let text = T.unlines
              [ "module BoundTypes where"
              , ""
              , "open import Agda.Builtin.Nat"
              , "open import Agda.Builtin.Equality"
              , ""
              , "module M (A : Set) (size : A → Nat) where"
              , "  double : (first : A) → Nat → Nat"
              , "  double x n = size x + n"
              , ""
              , "fib : Nat → Nat"
              , "fib zero = zero"
              , "fib (suc zero) = suc zero"
              , "fib (suc (suc n)) = fib n + fib (suc n)"
              ]
        liftIO (TIO.writeFile (root </> "BoundTypes.agda") text)
        (doc, _) <- openChecked "BoundTypes.agda"
        let answers = do
              current <- documentContents doc
              let typeOf needle = hoverText <$> getHover doc (positionOf needle current)
                  Position l c = positionOf "size x + n" current
              hovers <- mapM typeOf ["size : A", "first : A", "x n =", "n = size", "x + n"]
              items <- getCompletions doc (Position l (c + 9))
              pure (hovers, [(i ^. L.label, i ^. L.detail) | i <- items, i ^. L.kind == Just CompletionItemKind_Variable])
            insert at new = TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range at at) Nothing new))
        checked <- answers
        again <- answers
        changeDoc doc [insert (Position 0 0) "-- moved\n\n", insert (Position 8 0) "  wrong : nope\n"]
        diags <- recheck
        failed <- answers
        changeDoc doc [insert (Position 0 0) "\n", insert (Position 17 0) ("\nslow : fib 40 ≡ 102334155\nslow = refl\n")]
        liftIO (threadDelay 1500000)
        t0 <- liftIO getCurrentTime
        running <- answers
        t1 <- liftIO getCurrentTime
        _ <- sendRequest (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        liftIO do
          let types = [("A", Just "Set"), ("n", Just "Nat"), ("size", Just "A → Nat"), ("x", Just "A")]
              bound = map (\t -> "```agda\n" <> t <> "\n```\n\n*bound variable*") ["size : A → Nat", "first : A", "x : A", "n : Nat", "x : A"]
          assertEqual "after a check" (bound, types) checked
          assertEqual "asked again" checked again
          assertBool (show (map (^. L.message) diags)) (any ((== Just DiagnosticSeverity_Error) . (^. L.severity)) diags)
          assertEqual "after an error" checked failed
          assertEqual "during a check" checked running
          assertBool ("answered after " <> show (diffUTCTime t1 t0)) (diffUTCTime t1 t0 < 3)
    , testCase "taking a snapshot allocates less than a tenth of what the check does, however many variables the module binds" do
        let file = root </> "Wide.agda"
            numbered f = [f (T.pack (show i)) | i <- [1 .. 40 :: Int]]
            binding i = "p" <> i <> " : (x y z : Nat) → x ≡ y → y ≡ z → x ≡ z"
            text = T.unlines $
              ["module Wide where", "", "open import Agda.Builtin.Nat", "open import Agda.Builtin.Equality", "", "record R : Set where", "  constructor c", "  field"]
                <> numbered (\i -> "    " <> binding i)
                <> concat (numbered \i -> ["", "f" <> i <> " : R → Nat", "f" <> i <> " (c " <> T.unwords (numbered ("p" <>)) <> ") = zero"])
                <> concat (numbered \i -> ["", "module M" <> i <> " " <> T.unwords (numbered \j -> "(" <> binding j <> ")") <> " where"])
            allocated act = do
              before <- liftIO getAllocationCounter
              a <- act
              after <- liftIO getAllocationCounter
              pure (a, before - after)
        TIO.writeFile file text
        agdaSession <- Agda.newSession
        sites <- newSiteIndex
        (checking, copying) <- Agda.inDocument agdaSession file do
          (loaded, checking) <- allocated (Agda.loadText [] file text)
          case loaded of
            Left _ -> liftIO (assertFailure "the module does not check")
            Right result -> do
              (_, copying) <- allocated (liftIO . evaluate . force =<< takeSnapshot sites file 1 text result M.empty [])
              pure (checking, copying)
        assertBool ("bytes allocated by the check: " <> show checking <> ", by the snapshot: " <> show copying) (copying * 10 < checking)
    , testCase "the outline nests where blocks, submodules and record members" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        syms <- getDocumentSymbols doc
        case syms of
          Right ss -> liftIO do
            let childrenOf n = concat [maybe [] (map (^. L.name)) (s ^. L.children) | s <- ss, s ^. L.name == n]
            assertEqual "where" ["go"] (childrenOf "f")
            assertEqual "module" ["g"] (childrenOf "Inner")
            assertEqual "record" ["x", "y"] (childrenOf "R")
          Left other -> liftIO (assertFailure (show other))
    , testCase "generalizable variables carry their own modifier" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        toks <- getSemanticTokens doc
        case toks of
          InL (SemanticTokens _ ds) -> do
            let modifiers = [m | (i, m) <- zip [0 :: Int ..] ds, i `mod` 5 == 4]
            liftIO $ assertBool (show modifiers) (any (\m -> m `div` 8192 `mod` 2 == 1) modifiers)
          InR _ -> liftIO (assertFailure "no tokens")
    , testCase "agda/name gives the type of a name by its definition site" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        natText <- liftIO (TIO.readFile (root </> "Nat.agda"))
        let offset = 1 + T.length (fst (T.breakOn "ℕ : Set" natText))
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/name")) (J.object ["uri" .= (doc ^. L.uri), "module" .= ("Nat" :: T.Text), "offset" .= offset])
        liftIO $ assertBool (show (r ^. L.result)) ("Set" `isInfixOf` either show rendered (r ^. L.result))
    , testCase "completion offers the names of a module after its name and a dot" $ session root do
        liftIO (TIO.writeFile (root </> "Qualified.agda") "module Qualified where\n\nimport Nat as N\n\nx : N.ℕ\nx = N.zero\n")
        doc <- openDoc "Qualified.agda" agda
        _ <- waitForDiagnostics
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 5 6) (Position 5 10)) Nothing ""))]
        items <- getCompletions doc (Position 5 6)
        let labels = map (^. L.label) items
        liftIO $ assertBool (show labels) ("suc" `elem` labels && "_+_" `elem` labels && "data" `notElem` labels)
    , testCase "completion offers what is in scope at the cursor: not what is opened or defined elsewhere" $ session root do
        liftIO do
          TIO.writeFile (root </> "OpenedFrom.agda") "module OpenedFrom where\n\nopen import Nat\n\nfromOther : ℕ\nfromOther = zero\n"
          TIO.writeFile (root </> "Scoped.agda") . T.unlines $
            [ "module Scoped where"
            , ""
            , "open import Nat"
            , "import OpenedFrom"
            , ""
            , "module Inner (param : ℕ) where"
            , "  open OpenedFrom using (fromOther)"
            , "  early : ℕ"
            , "  early = {! !}"
            , "  late : ℕ"
            , "  late = zero"
            , ""
            , "record R (A : Set) : Set where"
            , "  field"
            , "    first : A"
            , "    second : A"
            , ""
            , "outer : ℕ → ℕ"
            , "outer n = helper"
            , "  where"
            , "  helper : ℕ"
            , "  helper = n"
            , ""
            , "final : ℕ"
            , "final = zero"
            ]
        (doc, _) <- openChecked "Scoped.agda"
        text <- documentContents doc
        inNested <- offeredAt doc (positionOf " !}" text)
        inField <- offeredAt doc (positionOf "A\n\nouter" text)
        inClause <- offeredAt doc (positionOf "helper\n  where" text)
        inWhere <- offeredAt doc (positionOf "n\n\nfinal" text)
        atEnd <- offeredAt doc (positionOf "zero\n\0" (text <> "\0"))
        liftIO do
          offers "in the nested module" inNested ["fromOther", "param", "early", "suc", "_+_"] ["late", "Inner", "R", "outer", "helper", "final"]
          offers "in a field's type" inField ["first", "A", "R", "Inner"] ["second", "fromOther", "param", "early", "outer"]
          offers "in a clause" inClause ["helper", "n", "outer", "R"] ["final", "first", "fromOther"]
          offers "in a where block" inWhere ["helper", "n", "outer"] ["final"]
          offers "at the end" atEnd ["final", "outer", "R", "Inner", "zero"] ["helper", "n", "fromOther", "param", "early"]
    , testCase "completion on a new line follows the layout: it is in the innermost block that the line belongs to" $ session root do
        liftIO . TIO.writeFile (root </> "Laid.agda") . T.unlines $
          [ "module Laid where"
          , ""
          , "open import Nat"
          , ""
          , "module Inner (param : ℕ) where"
          , "  private"
          , "    inner : ℕ"
          , "    inner = param"
          , "-- a comment at the margin"
          , ""
          , "after : ℕ"
          , "after = zero"
          ]
        (doc, _) <- openChecked "Laid.agda"
        let typed line = do
              changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 9 0) (Position 9 0)) Nothing line))]
              found <- offeredAt doc (Position 9 (fromIntegral (T.length line)))
              changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 9 0) (Position 9 (fromIntegral (T.length line)))) Nothing ""))]
              pure found
        indented <- typed "  new = in"
        liftIO (TIO.writeFile (root </> "Begun.agda") "module Begun (top : Set) where\n\nopen import Nat\n\nmodule Inner (param : ℕ) where\n\n  inner : ℕ\n  inner = param\n\nlast : ℕ\nlast = zero\n")
        (begun, _) <- openChecked "Begun.agda"
        first <- offeredAt begun (Position 1 0)
        changeDoc begun [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 5 0) (Position 5 0)) Nothing "  "))]
        nested <- offeredAt begun (Position 5 2)
        margin <- typed "new = in"
        liftIO do
          offers "indented" indented ["inner", "param"] ["after"]
          offers "at the margin" margin ["Inner"] ["inner", "param", "after"]
          offers "above the first declaration" first ["Set", "top"] ["zero", "Inner", "last"]
          offers "above the first declaration of a nested module" nested ["zero", "top", "param"] ["inner", "Inner", "last"]
    , testCase "completion offers the variables of the lambda that is being extended, but not after its closing bracket" $ session root do
        liftIO (TIO.writeFile (root </> "Lambda.agda") "module Lambda where\n\nopen import Nat\n\nf : (ℕ → ℕ) → ℕ → ℕ\nf g x = g x\n\ny : ℕ\ny = f (λ bound → suc bound) zero\n")
        (doc, _) <- openChecked "Lambda.agda"
        text <- documentContents doc
        let Position l c = positionOf ") zero" text
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position l c) (Position l c)) Nothing " + bo"))]
        inside <- offeredAt doc (Position l (c + 5))
        outside <- offeredAt doc (Position l (c + 11))
        liftIO do
          offers "inside" inside ["bound", "f"] ["g", "x"]
          offers "outside" outside ["f"] ["bound"]
    , testCase "completion in a mutual block offers the names whose definitions follow" $ session root do
        liftIO (TIO.writeFile (root </> "Mutually.agda") "module Mutually where\n\nopen import Nat\n\nmutual\n  f : ℕ → ℕ\n  f zero = zero\n  f (suc n) = g n\n\n  g : ℕ → ℕ\n  g n = n\n\nh : ℕ\nh = zero\n")
        (doc, _) <- openChecked "Mutually.agda"
        text <- documentContents doc
        found <- offeredAt doc (positionOf " n\n\n" text)
        liftIO (offers "in the block" found ["f", "g", "n"] ["h"])
    , testCase "completion after a module's name follows the scope at the cursor" $ session root do
        liftIO do
          TIO.writeFile (root </> "Under.agda") "module Under where\n\nopen import Nat\n\nmodule Deep where\n  deep : ℕ\n  deep = zero\n"
          TIO.writeFile (root </> "Aliased.agda") "module Aliased where\n\nimport Under\nimport Under as Whole\n\nmodule Inner where\n  module Alias = Under.Deep\n  x = Alias.deep\n\ny = Whole.Deep.deep\n"
        (doc, _) <- openChecked "Aliased.agda"
        text <- documentContents doc
        inside <- offeredAt doc (positionOf "deep\n\ny" text)
        nested <- offeredAt doc (positionOf "deep\n\0" (text <> "\0"))
        let Position l c = positionOf "Whole.Deep.deep" text
            replaced new = do
              changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position l c) (Position l 100)) Nothing new))]
              offeredAt doc (Position l (c + fromIntegral (T.length new)))
        whole <- replaced "Under."
        outside <- replaced "Alias."
        liftIO do
          assertEqual "inside" ["deep"] inside
          assertEqual "nested" ["deep"] nested
          offers "imported" whole ["Deep"] ["data", "Inner"]
          offers "outside" outside ["Inner"] ["deep"]
    , testCase "references in a document with an error use the last successful check" $ session root do
        liftIO do
          createDirectoryIfMissing True (root </> "broken")
          TIO.writeFile (root </> "broken" </> "broken.agda-lib") "name: broken\ninclude: .\n"
          TIO.writeFile (root </> "broken" </> "Broken.agda") "module Broken where\n\nrecord R : Set₁ where\n  field\n    cat : Set\n    of : cat → Set\n"
        (doc, _) <- openChecked ("broken" </> "Broken.agda")
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 2 0) (Position 2 0)) Nothing "-- moved\n")), TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 7 0) (Position 7 0)) Nothing "    bad : nope\n"))]
        diags <- recheck
        refs <- getReferences doc (Position 5 4) True
        renamed <- request SMethod_TextDocumentRename (RenameParams Nothing doc (Position 5 4) "dog")
        liftIO do
          assertBool (show (map (^. L.message) diags)) (any ((== Just DiagnosticSeverity_Error) . (^. L.severity)) diags)
          assertEqual "references" [Position 5 4, Position 6 9] (sort [r ^. L.range . L.start | r <- refs])
          assertBool "rename refuses" (either (const True) (const False) (renamed ^. L.result))
    , testCase "hover links every module of a qualified name" $ session root do
        liftIO (TIO.writeFile (root </> "Chain.agda") "module Chain where\n\nopen import Agda.Builtin.Equality\n\nrecord R : Set₁ where\n  field\n    f : Set\n\ng : (A : Set) → A ≡ A\ng A = refl\n")
        (doc, _) <- openChecked "Chain.agda"
        text <- documentContents doc
        let linksOf needle = do
              r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) (J.object ["textDocument" .= doc, "position" .= positionOf needle text])
              hover <- either (fail . show) pure (r ^. L.result)
              let segs = takeWhile (\x -> x ^? key "text" . _String /= Just " : ") (take 1 (hover ^.. key "parts" . values) ^.. traverse . key "code" . values)
              pure [(x ^? key "text" . _String, x ^? key "definition" . key "offset" . _Integer) | x <- segs, x ^? key "text" . _String /= Just "."]
        field <- linksOf "f : Set"
        equality <- linksOf "≡ A"
        liftIO do
          assertEqual "the record's field" [(Just "Chain", Just 8), (Just "R", Just (fromIntegral (1 + T.length (fst (T.breakOn "R : Set₁" text))))), (Just "f", Just (fromIntegral (1 + T.length (fst (T.breakOn "f : Set" text)))))] field
          assertBool (show equality) (length equality == 4 && all (isJust . snd) equality && all ((== snd (equality !! 2)) . snd) (take 3 equality))
    , testCase "completion after import offers the modules Agda can find" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "open import Agda.Builtin.Eq\nimport \n-- import \n"))]
        builtin <- map (^. L.label) <$> getCompletions doc (Position 1 27)
        top <- map (^. L.label) <$> getCompletions doc (Position 2 7)
        commented <- map (^. L.label) <$> getCompletions doc (Position 3 10)
        liftIO do
          assertBool (show builtin) ("Equality" `elem` builtin && "Nat" `elem` builtin && "data" `notElem` builtin)
          assertBool (show top) ("Nat" `elem` top && "Agda" `elem` top && "Goals" `elem` top)
          assertBool (show commented) ("Agda" `notElem` commented)
    , testCase "completion offers the variables of the clause and the local definitions" $ session root do
        (doc, _) <- openChecked "Outline.agda"
        text <- documentContents doc
        items <- getCompletions doc (positionOf "go n" text)
        let labels = map (^. L.label) items
        liftIO $ assertBool (show labels) ("n" `elem` labels && "go" `elem` labels)
    , testCase "the goal list gives the type of each goal as Agda prints it, with coloured names" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        listed <- goals doc (Position 0 0)
        let first = take 1 (listed ^.. key "goals" . values)
            segs = first ^.. traverse . key "segments" . values
            text = T.concat (segs ^.. traverse . key "text" . _String)
        liftIO do
          assertEqual "text" "ℕ" text
          assertBool (show segs) (not printedNamesHaveSites || any (\g -> g ^? key "text" . _String == Just "ℕ" && g ^? key "type" . _String == Just "type") segs)
    , testCase "inlay hints number the goals" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        hints <- request SMethod_TextDocumentInlayHint (InlayHintParams Nothing doc (Range (Position 0 0) (Position 100 0)))
        liftIO $ assertBool (show (hints ^. L.result)) ("?0" `isInfixOf` show (hints ^. L.result) && "?3" `isInfixOf` show (hints ^. L.result))
    , testCase "folding, highlights of a name and workspace symbols" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        text <- documentContents doc
        folds <- request SMethod_TextDocumentFoldingRange (FoldingRangeParams Nothing Nothing doc)
        lights <- request SMethod_TextDocumentDocumentHighlight (DocumentHighlightParams doc (positionOf "ℕ : Set" text) Nothing Nothing)
        syms <- request SMethod_WorkspaceSymbol (WorkspaceSymbolParams Nothing Nothing "suc")
        liftIO do
          assertBool (show (folds ^. L.result)) ("FoldingRange" `isInfixOf` show (folds ^. L.result))
          assertBool (show (lights ^. L.result)) (length (show (lights ^. L.result)) > 200)
          assertBool (show (syms ^. L.result)) ("\"suc\"" `isInfixOf` show (syms ^. L.result))
    , testCase "the outline and folds asked for during the first check come from that check" $ session root do
        stamp <- liftIO getCurrentTime
        liftIO . TIO.writeFile (root </> "FirstCheck.agda") . T.unlines $
          [ "module FirstCheck where"
          , ""
          , "open import Agda.Builtin.Nat"
          , "open import Agda.Builtin.Equality"
          , ""
          , "fib : Nat → Nat"
          , "fib zero = zero"
          , "fib (suc zero) = suc zero"
          , "fib (suc (suc n)) = fib n + fib (suc n)"
          , ""
          , "slow : fib 32 ≡ 2178309"
          , "slow = refl"
          , ""
          , "data D : Set where"
          , "  c : D"
          , "  d : D"
          , ""
          , "-- " <> T.pack (show stamp)
          ]
        doc <- openDoc "FirstCheck.agda" agda
        syms <- getDocumentSymbols doc
        folds <- request SMethod_TextDocumentFoldingRange (FoldingRangeParams Nothing Nothing doc)
        let names = case syms of
              Right ss -> map (^. L.name) ss
              Left ss -> map (^. L.name) ss
            spans = either (const []) (\case InL fs -> [(f ^. L.startLine, f ^. L.endLine) | f <- fs]; _ -> []) (folds ^. L.result)
        liftIO do
          assertBool (show names) (all (`elem` names) ["fib", "slow", "D"])
          assertBool (show spans) ((13, 15) `elem` spans)
    , testCase "folds follow the declarations Agda parsed" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        folds <- request SMethod_TextDocumentFoldingRange (FoldingRangeParams Nothing Nothing doc)
        let spans = either (const []) (\case InL fs -> [(f ^. L.startLine, f ^. L.endLine) | f <- fs]; _ -> []) (folds ^. L.result)
        liftIO $ assertEqual "folds" [(2, 4), (12, 16), (14, 16)] spans
    , testCase "rename changes a bound variable and refuses an operator" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        text <- documentContents doc
        _ <- rename doc (positionOf "m + n)" text) "k"
        after <- documentContents doc
        refused <- request SMethod_TextDocumentRename (RenameParams Nothing doc (positionOf "_+_ :" text) "plus")
        liftIO do
          assertBool (T.unpack after) ("suc k + n = suc (k + n)" `T.isInfixOf` after)
          assertBool (show (refused ^. L.result)) ("renaming operators is not supported" `isInfixOf` show (refused ^. L.result))
    , testCase "a name used in one file follows the same rules: operators and names of several tokens are refused" $ session root do
        liftIO (TIO.writeFile (root </> "OneFile.agda") "module OneFile where\n\nopen import Nat\n\nouter : ℕ → ℕ\nouter arg = apply _⊕_ arg\n  where\n  _⊕_ : ℕ → ℕ → ℕ\n  m ⊕ n = m + n\n  apply : (ℕ → ℕ → ℕ) → ℕ → ℕ\n  apply g n = n ⊕ g n n\n")
        (doc, _) <- openChecked "OneFile.agda"
        text <- documentContents doc
        let renaming needle new = do
              r <- request SMethod_TextDocumentRename (RenameParams Nothing doc (positionOf needle text) new)
              pure (either (^. L.message) (T.pack . show) (r ^. L.result))
            preparing needle = do
              r <- request SMethod_TextDocumentPrepareRename (PrepareRenameParams doc (positionOf needle text) Nothing)
              pure (either (^. L.message) (T.pack . show) (r ^. L.result))
        operator <- renaming "_⊕_ arg" "plus"
        infixUse <- preparing "⊕ g"
        library <- preparing "+ n"
        spaced <- renaming "arg =" "a b"
        keyword <- renaming "arg =" "where"
        underscored <- renaming "apply g" "_apply_"
        liftIO do
          assertEqual "a local operator" "renaming operators is not supported" operator
          assertEqual "before the new name is asked for" "renaming operators is not supported" infixUse
          assertEqual "an operator of another file" "renaming operators is not supported" library
          assertEqual "two names" "\"a b\" is not a name without dots, underscores or spaces" spaced
          assertEqual "a keyword" "\"where\" is not a name without dots, underscores or spaces" keyword
          assertEqual "an operator as the new name" "\"_apply_\" is not a name without dots, underscores or spaces" underscored
    , testCase "renaming a name used in one file keeps the qualifiers of its uses, and its other names" $ session root do
        liftIO (TIO.writeFile (root </> "Unexported.agda") "module Unexported where\n\nopen import Nat\n\nprivate\n  module M where\n    thing : ℕ\n    thing = zero\n\n  open M renaming (thing to other)\n\n  one : ℕ\n  one = M.thing\n\n  two : ℕ\n  two = other\n")
        (doc, _) <- openChecked "Unexported.agda"
        text <- documentContents doc
        prepared <- request SMethod_TextDocumentPrepareRename (PrepareRenameParams doc (positionOf "M.thing" text) Nothing)
        rename doc (positionOf "thing :" text) "item"
        after <- documentContents doc
        let Position l c = positionOf "M.thing" text
        liftIO do
          assertEqual "the edits" (T.replace "thing" "item" text) after
          case prepared ^. L.result of
            Right (InL (PrepareRenameResult (InL range))) -> assertEqual "the part that is renamed" (Range (Position l (c + 2)) (Position l (c + 7))) range
            other -> assertFailure (show other)
    , testCase "rename is offered for every name defined in a source file" $ session root do
        liftIO . TIO.writeFile (root </> "Renames.agda") . T.unlines $
          [ "module Renames where"
          , ""
          , "data D : Set where"
          , "  c : D"
          , ""
          , "module Inner where"
          , "  g : D"
          , "  g = c"
          , ""
          , "private"
          , "  hidden : D"
          , "  hidden = c"
          , ""
          , "f : D"
          , "f = helper"
          , "  where"
          , "  helper : D"
          , "  helper = hidden"
          ]
        (doc, _) <- openChecked "Renames.agda"
        text <- documentContents doc
        let offered needle = do
              r <- request SMethod_TextDocumentPrepareRename (PrepareRenameParams doc (positionOf needle text) Nothing)
              pure (either (const False) (const True) (r ^. L.result))
        constructor <- offered "c : D"
        inner <- offered "g : D"
        private <- offered "hidden : D"
        local <- offered "helper : D"
        top <- offered "f : D"
        liftIO do
          assertEqual "constructor" True constructor
          assertEqual "definition in a named module" True inner
          assertEqual "private definition" True private
          assertEqual "where definition" True local
          assertEqual "top-level definition" True top
    , testCase "typing inside a hole moves the goals without checking again" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        let Position l c = positionOf "{! m + zero !}" text
        before <- goals doc (Position l (c + 3))
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position l (c + 3)) (Position l (c + 3))) Nothing "suc "))]
        after <- goals doc (Position l (c + 3))
        let ends v = v ^.. key "goals" . values . key "range" . key "end" . key "character" . _Integer
        liftIO do
          assertEqual "same goal" (before ^? key "current") (after ^? key "current")
          assertBool (show (ends before, ends after)) (map (+ 4) (take 1 (drop 2 (ends before))) == take 1 (drop 2 (ends after)))
          assertEqual "still loaded" (Just True) (after ^? key "loaded" . _Bool)
    , testCase "an error elsewhere keeps the goals, and goal commands work" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        let end = Position (fromIntegral (length (T.lines text))) 0
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range end end) Nothing "\nbroken : ℕ\nbroken = nope\n"))]
        _ <- waitForDiagnostics
        broken <- documentContents doc
        g <- goals doc (positionOf "{! m + zero !}" broken)
        _ <- run doc (positionOf "{! m + zero !}" broken) "give" []
        _ <- waitForDiagnostics
        after <- documentContents doc
        liftIO do
          assertEqual "not loaded" (Just False) (g ^? key "loaded" . _Bool)
          assertBool (show g) (length (g ^.. key "goals" . values) >= 3)
          assertBool (T.unpack after) ("plus-zero m = m + zero" `T.isInfixOf` after)
    , testCase "the goal list follows the normalisation asked for" $ session root do
        (doc, _) <- openChecked "Norm.agda"
        plainGoals <- goals doc (Position 0 0)
        r <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/goals")) (J.object ["textDocument" .= doc, "position" .= Position 0 0, "rewrite" .= ("AsIs" :: T.Text)])
        asIs <- either (fail . show) pure (r ^. L.result)
        liftIO do
          assertEqual "simplified" ["ℕ"] (plainGoals ^.. key "goals" . values . key "type" . _String)
          assertEqual "as is" ["T two"] (asIs ^.. key "goals" . values . key "type" . _String)
    , testCase "positions are right in a file with CRLF line endings" $ session root do
        liftIO (TIO.writeFile (root </> "Crlf.agda") "module Crlf where\r\n\r\nopen import Nat\r\n\r\nbad : ℕ\r\nbad = zeroo\r\n")
        (_, diags) <- openChecked "Crlf.agda"
        liftIO $ assertBool (show diags) (any (\d -> d ^. L.range . L.start == Position 5 6) diags)
    , testCase "a definition in another CRLF file is found at its place" $ session root do
        liftIO (TIO.writeFile (root </> "CrA.agda") "module CrA where\r\n\r\ndata T : Set where\r\n\r\n  tt : T\r\n")
        liftIO (TIO.writeFile (root </> "CrB.agda") "module CrB where\r\n\r\nopen import CrA\r\n\r\nx : T\r\nx = tt\r\n")
        (doc, _) <- openChecked "CrB.agda"
        defs <- getDefinitions doc (Position 5 4)
        case defs of
          InL (Definition (InR [Location uri range])) -> liftIO do
            assertBool (show uri) ("CrA.agda" `T.isSuffixOf` getUri uri)
            assertEqual "position of tt" (Position 4 2) (range ^. L.start)
          other -> liftIO (assertFailure (show other))
    , testCase "the interface written for a CRLF file is accepted by Agda's command line" $ do
        TIO.writeFile (root </> "CrC.agda") "module CrC where\r\n\r\ndata U : Set where\r\n  u : U\r\n"
        session root (openChecked "CrC.agda" >> pure ())
        (_, out, err) <- readCreateProcessWithExitCode ((proc "agda-lsp" ["--agda", "CrC.agda"]) {cwd = Just root}) ""
        assertBool (out <> err) (not ("Checking CrC" `isInfixOf` out))
    , testCase "case split replaces the whole clause, wherever its parts are" $ session root do
        liftIO . TIO.writeFile (root </> "Split2.agda") . T.unlines $
          [ "module Split2 where"
          , ""
          , "open import Agda.Builtin.Nat"
          , ""
          , "h : Nat → Nat"
          , "h x ="
          , "  {! x !}"
          , ""
          , "record P : Set where"
          , "  field"
          , "    a b : Nat"
          , ""
          , "k : P → Nat"
          , "k = λ { record { a = x ; b = y } → {! y !} }"
          , ""
          , "w : Nat → Nat"
          , "w n = {! n !}"
          , "  where"
          , "  helper : Nat"
          , "  helper = zero"
          ]
        (doc, _) <- openChecked "Split2.agda"
        let splitAt needle = do
              text <- documentContents doc
              _ <- run doc (positionOf needle text) "makeCase" []
              recheck
        afterH <- splitAt "{! x !}"
        afterK <- splitAt "{! y !}"
        afterW <- splitAt "{! n !}"
        after <- documentContents doc
        let errors = filter ((== Just DiagnosticSeverity_Error) . (^. L.severity))
        liftIO do
          assertEqual "errors after splitting h" [] (map (^. L.message) (errors afterH))
          assertEqual "errors after splitting k" [] (map (^. L.message) (errors afterK))
          assertEqual "errors after splitting w" [] (map (^. L.message) (errors afterW))
          assertBool (T.unpack after) ("h zero" `T.isInfixOf` after && not ("h x =" `T.isInfixOf` after))
          assertBool (T.unpack after) ("b = zero" `T.isInfixOf` after && "b = (suc y)" `T.isInfixOf` after)
          assertBool (T.unpack after) ("w zero" `T.isInfixOf` after && "helper = zero" `T.isInfixOf` after)
    , testCase "case split in a document with an error moves the clause onto the current text" $ session root do
        liftIO (TIO.writeFile (root </> "Intro.agda") "module Intro where\n\ndata pol : Set where\n  ⊕ ⊖ : pol\n\ninv : pol → pol\ninv = {! !}\n\nnext : pol\nnext = ⊕\n")
        (doc, _) <- openChecked "Intro.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "-- a note\n")), TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 10 7) (Position 10 8)) Nothing "Set"))]
        _ <- recheck
        text <- documentContents doc
        _ <- run doc (positionOf "{! !}" text) "makeCase" []
        after <- documentContents doc
        liftIO (assertBool (T.unpack after) ("\ninv : pol → pol\ninv x = ?\n\nnext" `T.isInfixOf` after))
    , testCase "case split on a variable typed into the hole replaces the whole clause" $ session root do
        liftIO (TIO.writeFile (root </> "Typed.agda") "module Typed where\n\ndata pol : Set where\n  ⊕ ⊖ : pol\n\ninv : pol → pol\ninv x = {! !}\n")
        (doc, _) <- openChecked "Typed.agda"
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 6 11) (Position 6 11)) Nothing "x "))]
        text <- documentContents doc
        _ <- run doc (positionOf "{! x !}" text) "makeCase" []
        diags <- recheck
        after <- documentContents doc
        liftIO do
          assertEqual (T.unpack after) [] [d ^. L.message | d <- diags, d ^. L.severity == Just DiagnosticSeverity_Error]
          assertBool (T.unpack after) ("\ninv ⊕ = ?\ninv ⊖ = ?\n" `T.isSuffixOf` after)
    , testCase "case split in a clause with rewrite equations keeps them" $ session root do
        liftIO (TIO.writeFile (root </> "RewriteSplit.agda") "module RewriteSplit where\n\nopen import Nat\nopen import Agda.Builtin.Equality\n\nf : (a b : ℕ) → a ≡ b → ℕ\nf a b e rewrite e = {! a !}\n")
        (doc, _) <- openChecked "RewriteSplit.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! a !}" text) "makeCase" []
        diags <- recheck
        after <- documentContents doc
        liftIO do
          assertBool (T.unpack after) ("\nf zero b e rewrite e = ?\nf (suc a) b e rewrite e = ?\n" `T.isSuffixOf` after)
          assertEqual (T.unpack after) [] [d ^. L.message | d <- diags, d ^. L.severity == Just DiagnosticSeverity_Error]
    , testCase "case split keeps the indentation of the clause" $ session root do
        (doc, _) <- openChecked "Split.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! m !}" text) "makeCase" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("\n  f zero = " `T.isInfixOf` after && "\n  f (suc m) = " `T.isInfixOf` after)
    , testCase "case split in a lambda where puts the clauses on lines of their own" $ session root do
        (doc, _) <- openChecked "Split.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! n !}" text) "makeCase" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("h = λ where\n  zero → " `T.isInfixOf` after && "\n  (suc n) → " `T.isInfixOf` after)
    , testCase "refine on an empty hole of function type introduces a lambda" $ session root do
        (doc, _) <- openChecked "Split.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! !}" text) "refineOrIntro" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("k = λ x " `T.isInfixOf` after)
    , testCase "give with an expression typed in, not in the hole" $ session root do
        (doc, _) <- openChecked "Split.agda"
        text <- documentContents doc
        let Position l c = positionOf "d n = {! !}" text
        _ <- run doc (Position l (c + 6)) "give" ["expr" .= ("suc n" :: T.Text)]
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("d n = suc n" `T.isInfixOf` after)
    , testCase "question marks become holes one can type into" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("pred n = {! !}" `T.isInfixOf` after)
    , testCase "load checks again what changed on disk" $ session root do
        (doc, diags) <- openChecked "LoadB.agda"
        liftIO $ assertEqual "first" [] diags
        liftIO (TIO.writeFile (root </> "LoadA.agda") "module LoadA where\n\nopen import Nat\n\na : ℕ\na = Set\n")
        out <- run doc (Position 0 0) "load" []
        liftIO (TIO.writeFile (root </> "LoadA.agda") "module LoadA where\n\nopen import Nat\n\na : ℕ\na = zero\n")
        liftIO $ assertBool (rendered out) ("\"loaded\":false" `isInfixOf` rendered out)
    , testCase "case split replaces the clause with Agda's clauses" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "?" text) "makeCase" ["expr" .= ("n" :: T.Text)]
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("pred zero = " `T.isInfixOf` after && "pred (suc n) = " `T.isInfixOf` after)
    , testCase "give replaces the hole with its contents" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! m + zero !}" text) "give" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("plus-zero m = m + zero" `T.isInfixOf` after)
    , testCase "refine with a constructor leaves holes for its arguments" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! !}" text) "refine" ["expr" .= ("suc" :: T.Text)]
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("double n = suc ?" `T.isInfixOf` after || "double n = suc {!" `T.isInfixOf` after)
    , testCase "case split in an extended lambda splits that clause" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! n !}" text) "makeCase" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("λ { zero → " `T.isInfixOf` after && "; (suc n) → " `T.isInfixOf` after)
    , testCase "goal type and context show the bound variables" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        out <- run doc (positionOf "{! m + zero !}" text) "goalTypeContext" ["rewrite" .= ("Normalised" :: T.Text)]
        let shown = rendered out
        liftIO $ assertBool shown ("\"kind\":\"GoalType\"" `isInfixOf` rendered out && "\"originalName\":\"m\"" `isInfixOf` rendered out && "\"binding\":\"ℕ\"" `isInfixOf` rendered out)
        liftIO $ assertEqual "the display names the normalisation it ran with" (Just "Normalised") (out ^? key "rewrite" . _String)
    , testCase "goal commands: infer, compute, why in scope, helper function" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        let hole = positionOf "{! m + zero !}" text
        inferred <- run doc hole "infer" []
        computed <- run doc hole "compute" ["expr" .= ("suc zero + suc zero" :: T.Text)]
        why <- run doc hole "whyInScope" ["expr" .= ("suc" :: T.Text)]
        helper <- run doc hole "helperFunction" ["expr" .= ("help m" :: T.Text)]
        liftIO do
          assertBool (show inferred) ("\"kind\":\"InferredType\"" `isInfixOf` rendered inferred && "ℕ" `isInfixOf` rendered inferred)
          assertBool (show computed) ("suc (suc zero)" `isInfixOf` rendered computed)
          assertEqual "compute names its compute mode" (Just "DefaultCompute", Nothing) (computed ^? key "computeMode" . _String, computed ^? key "rewrite" . _String)
          assertEqual "infer names its normalisation" (Just "Simplified") (inferred ^? key "rewrite" . _String)
          assertEqual "why in scope has neither" (Nothing, Nothing) (why ^? key "rewrite" . _String, why ^? key "computeMode" . _String)
          assertBool (show why) ("WhyInScope" `isInfixOf` rendered why)
          assertBool (show helper) ("help" `isInfixOf` rendered helper)
    , testCase "global commands: infer, compute, module contents, search, constraints, metas, version" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        let p = Position 0 0
        inferred <- run doc p "inferToplevel" ["expr" .= ("double" :: T.Text)]
        computed <- run doc p "computeToplevel" ["expr" .= ("suc zero + zero" :: T.Text)]
        contents <- run doc p "moduleContentsToplevel" ["expr" .= ("Nat" :: T.Text)]
        searched <- run doc p "searchAbout" ["expr" .= ("ℕ" :: T.Text)]
        constraints <- run doc p "constraints" []
        metas <- run doc p "metas" []
        version <- run doc p "version" []
        implicit <- run doc p "toggleImplicit" []
        liftIO do
          assertBool (show inferred) ("ℕ → ℕ" `isInfixOf` rendered inferred)
          assertBool (show computed) ("suc zero" `isInfixOf` rendered computed)
          assertBool (show contents) ("_+_" `isInfixOf` rendered contents)
          assertBool (show searched) ("double" `isInfixOf` rendered searched)
          assertBool (show constraints) ("Constraints" `isInfixOf` rendered constraints)
          assertBool (show metas) ("AllGoalsWarnings" `isInfixOf` rendered metas)
          assertBool (show version) (Agda.version `isInfixOf` rendered version)
          assertBool (show implicit) (not ("Failure" `isInfixOf` rendered implicit))
    , testCase "solve fills a goal determined by unification, in all goals and in one" $ session root do
        (doc, _) <- openChecked "Solve.agda"
        _ <- run doc (Position 0 0) "solveAll" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("use = id′ ℕ zero" `T.isInfixOf` after)
    , testCase "solve lets Agda decide where a solution needs parentheses" $ session root do
        liftIO . TIO.writeFile (root </> "SolveParen.agda") . T.unlines $
          [ "module SolveParen where"
          , ""
          , "open import Agda.Builtin.Nat"
          , ""
          , "id′ : (A : Set) → A → A"
          , "id′ A x = x"
          , ""
          , "u : Nat → Nat"
          , "u = id′ {! !} suc"
          , ""
          , "h : {! !}"
          , "h = suc"
          ]
        (doc, _) <- openChecked "SolveParen.agda"
        _ <- run doc (Position 0 0) "solveAll" []
        _ <- recheck
        after <- documentContents doc
        liftIO do
          assertBool (T.unpack after) ("u = id′ (Nat → Nat) suc\n" `T.isInfixOf` after)
          assertBool (T.unpack after) ("h : Nat → Nat\n" `T.isInfixOf` after)
    , testCase "solve in one goal" $ session root do
        (doc, _) <- openChecked "Solve.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! !} zero" text) "solveOne" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("use = id′ ℕ zero" `T.isInfixOf` after)
    , testCase "introduce a function type gives a lambda" $ session root do
        (doc, _) <- openChecked "Solve.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! !}\n\ng" text) "intro" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("f = λ " `T.isInfixOf` after)
    , testCase "auto fills a goal" $ session root do
        (doc, _) <- openChecked "Solve.agda"
        text <- documentContents doc
        let Position l c = positionOf "g n = {! !}" text
        out <- run doc (Position l (c + 6)) "autoOne" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (rendered out <> "\n" <> T.unpack after) (not ("g n = {! !}" `T.isInfixOf` after) && "g n = " `T.isInfixOf` after)
    , testCase "elaborate and give replaces the hole with the elaborated term" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        _ <- run doc (positionOf "{! m + zero !}" text) "elaborateGive" []
        _ <- recheck
        after <- documentContents doc
        liftIO $ assertBool (T.unpack after) ("plus-zero m = m + zero" `T.isInfixOf` after)
    , testCase "displays carry Agda's highlighted rendering with definition sites" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        out <- run doc (positionOf "{! m + zero !}" text) "goalTypeContext" []
        let segs = out ^.. key "responses" . values . key "rendered" . key "segments" . values
            typed = [s | s <- segs, s ^? key "text" . _String == Just "ℕ"]
        liftIO do
          assertBool (rendered out) (not (null typed))
          when printedNamesHaveSites do
            assertBool (show typed) (all (\s -> s ^? key "type" . _String == Just "type") typed)
            assertBool (show typed) (all (\s -> maybe False ("Nat.agda" `T.isSuffixOf`) (s ^? key "definition" . key "file" . _String)) typed)
    , testCase "the context of a goal is a table of names and types" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        out <- run doc (positionOf "{! m + zero !}" text) "goalTypeContext" []
        let rows = out ^.. key "responses" . values . key "rendered" . key "segments" . values . key "table" . values
            cellText cell = T.concat (cell ^.. values . key "text" . _String)
        liftIO $ assertEqual (rendered out) [["m", ":", "ℕ"]] [map cellText (row ^.. values) | row <- rows]
    , testCase "goal display commands: goal type, context, with inferred and checked type, module contents" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        let hole = positionOf "{! m + zero !}" text
        goalType <- run doc hole "goalType" []
        ctx <- run doc hole "context" []
        withInfer <- run doc hole "goalTypeContextInfer" []
        withCheck <- run doc hole "goalTypeContextCheck" []
        contents <- run doc hole "moduleContents" ["expr" .= ("Nat" :: T.Text)]
        liftIO do
          assertBool (rendered goalType) ("\"kind\":\"CurrentGoal\"" `isInfixOf` rendered goalType)
          assertBool (rendered ctx) ("\"originalName\":\"m\"" `isInfixOf` rendered ctx)
          assertBool (rendered withInfer) ("GoalAndHave" `isInfixOf` rendered withInfer)
          assertBool (rendered withCheck) ("GoalAndElaboration" `isInfixOf` rendered withCheck)
          assertBool (rendered contents) ("_+_" `isInfixOf` rendered contents)
    , testCase "display toggles and compile" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        outs <- mapM (\(c, extra) -> run doc (Position 0 0) c extra) [("showImplicit", ["flag" .= True]), ("toggleIrrelevant", []), ("showIrrelevant", ["flag" .= False])]
        compiled <- run doc (Position 0 0) "compile" ["backend" .= ("LaTeX" :: T.Text)]
        liftIO do
          forM_ outs \o -> assertBool (rendered o) (not ("Failure" `isInfixOf` rendered o))
          assertBool (rendered compiled) ("CompilationOk" `isInfixOf` rendered compiled)
          written <- doesFileExist (root </> "latex" </> "Nat.tex")
          assertBool "LaTeX written next to the module" written
    , testCase "compile refuses unsaved text, and a failed compile leaves the goals usable" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        failed <- run doc (Position 0 0) "compile" ["backend" .= ("GHC" :: T.Text)]
        goal <- run doc (positionOf "{! m + zero !}" text) "goalType" []
        changeDoc doc [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "\n"))]
        _ <- recheck
        unsaved <- run doc (Position 0 0) "compile" ["backend" .= ("LaTeX" :: T.Text)]
        liftIO do
          assertBool (rendered failed) (not ("CompilationOk" `isInfixOf` rendered failed))
          assertBool (rendered goal) ("CurrentGoal" `isInfixOf` rendered goal)
          assertBool (rendered unsaved) ("save it first" `isInfixOf` rendered unsaved)
    , testCase "abort answers and the server goes on" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        _ <- request (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) J.Null
        out <- run doc (Position 0 0) "version" []
        liftIO $ assertBool (rendered out) (Agda.version `isInfixOf` rendered out)
    , testCase "a goal command outside a hole says so" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        out <- run doc (Position 0 0) "give" []
        liftIO $ assertBool (show out) ("no goal here" `isInfixOf` rendered out)
        liftIO $ assertEqual "the goal" (Just J.Null) (out ^? key "goal")
    , testCase "what a command displays names its goal, and a result the version of the text" $ session root do
        (doc, _) <- openChecked "Goals.agda"
        text <- documentContents doc
        failed <- run doc (positionOf "{! m + zero !}" text) "nonsense" []
        (other, _) <- openChecked "Slow.agda"
        changeDoc other [TextDocumentContentChangeEvent (InL (TextDocumentContentChangePartial (Range (Position 1 0) (Position 1 0)) Nothing "\n"))]
        VersionedTextDocumentIdentifier _ version <- getVersionedDoc other
        result <- run other (Position 0 0) "computeToplevel" ["expr" .= ("here" :: T.Text)]
        liftIO do
          assertEqual (rendered failed) (Just 2, Just "Failure") (failed ^? key "goal" . _Integer, failed ^? key "kind" . _String)
          assertEqual (rendered result) (Just (fromIntegral version)) (result ^? key "version" . _Integer)
    , testCase "rapid edits leave the diagnostics of the last text" $ session root do
        liftIO (TIO.writeFile (root </> "Rapid.agda") "module Rapid where\n\nopen import Nat\n\nx : ℕ\nx = zero\n")
        (doc, _) <- openChecked "Rapid.agda"
        let edit t = changeDoc doc [TextDocumentContentChangeEvent (InR (TextDocumentContentChangeWholeDocument t))]
        forM_ [1 :: Int .. 5] \i -> edit ("module Rapid where\n\nopen import Nat\n\nx : ℕ\nx = broken" <> T.pack (show i) <> "\n")
        edit "module Rapid where\n\nopen import Nat\n\nx : ℕ\nx = zero\n"
        let settle = do
              ds <- waitForDiagnostics
              current <- getCurrentDiagnostics doc
              if null current then pure ds else settle
        ds <- settle
        liftIO $ assertEqual "no diagnostics at the end" [] ds
    , testCase "a document with errors reports them, and goal commands are refused" $ session root do
        liftIO (TIO.writeFile (root </> "Broken.agda") "module Broken where\n\nopen import Nat\n\nx : ℕ\nx = {! !}\n\ny : ℕ\ny = suc\n")
        doc <- createDoc "Broken.agda" agda "module Broken where\n\nopen import Nat\n\nx : ℕ\nx = {! !}\n\ny : ℕ\ny = suc\n"
        diags <- waitForDiagnostics
        text <- documentContents doc
        out <- run doc (positionOf "{! !}" text) "give" []
        g <- goals doc (Position 0 0)
        liftIO do
          assertBool (show diags) (any ((== Just DiagnosticSeverity_Error) . (^. L.severity)) diags)
          assertBool (show out) ("Failure" `isInfixOf` rendered out)
          assertEqual "loaded" (Just False) (g ^? key "loaded" . _Bool)
    , testCase "requests about positions outside the text do not stop the server" $ session root do
        (doc, _) <- openChecked "Nat.agda"
        _ <- getHover doc (Position 1000 1000)
        _ <- getDefinitions doc (Position 1000 0)
        _ <- getCompletions doc (Position 1000 3)
        h <- getHover doc (Position 2 5)
        liftIO $ assertBool "still answering" (isJust h)
    ]
