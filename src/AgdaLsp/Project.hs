-- | The modules of a project that are not open: their uses of names, by
--   definition site, and their problems, as importing them finds them.
module AgdaLsp.Project (Indexed (..), Closed (..), sourceFiles, closedModule, isPlainName) where

import Agda.Syntax.Parser (parse, runPMIO, tokensParser)
import Agda.Syntax.Parser.Tokens (Token (TokEOF, TokId))
import Agda.TypeChecking.Monad
import Agda.Utils.Hash (Hash)
import AgdaLsp.Agda.Compat (sourceExtensions)
import AgdaLsp.Agda.Session (ProjectState, Session, importModule, inProject)
import AgdaLsp.Snapshot (Diag, Snapshot (..), failedSnapshot, highlighting, moduleFiles, shownIn, warningDiag)
import AgdaLsp.Snapshot qualified as Snapshot
import AgdaLsp.Text (TextIndex, indexText)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', readTVarIO)
import Control.DeepSeq (NFData, force)
import Control.Exception (evaluate)
import Control.Monad (forM)
import Control.Monad.Except (catchError)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as BS
import Data.Char (isSpace)
import Data.IntMap.Strict qualified as IM
import Data.List (isPrefixOf, isSuffixOf)
import Data.Map.Strict qualified as M
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Generics (Generic)
import System.Directory (canonicalizePath, doesDirectoryExist, listDirectory)
import System.FilePath ((</>))

data Indexed = Indexed
  { ixText :: TextIndex
  , ixTokens :: IM.IntMap Snapshot.Token
  , ixWarnings :: [Diag]
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

-- | A module that is not open: loaded as an import, or failed with errors.
data Closed = Fresh Indexed | Failed TextIndex [Diag]

-- | The modules under the directories, without build and hidden directories,
--   each directory visited once.
sourceFiles :: [FilePath] -> IO [FilePath]
sourceFiles = go Set.empty
  where
    go _ [] = pure []
    go seen (dir : rest) = do
      real <- canonicalizePath dir
      isDir <- doesDirectoryExist real
      if Set.member real seen || not isDir
        then go seen rest
        else do
          entries <- filter (\e -> not ("." `isPrefixOf` e) && e /= "_build") <$> listDirectory real
          kinds <- forM entries \e -> (e,) <$> doesDirectoryExist (real </> e)
          let files = [real </> e | (e, False) <- kinds, any (`isSuffixOf` e) sourceExtensions]
              dirs = [real </> e | (e, True) <- kinds]
          (files <>) <$> go (Set.insert real seen) (dirs <> rest)

-- | A module that is not open, as importing it finds it, in the state of the
--   piece of work it belongs to. Its uses of names are kept for each version
--   of its interface, by the interface's hash.
closedModule :: Session -> ProjectState -> [String] -> TVar (M.Map FilePath (Hash, Indexed)) -> FilePath -> IO Closed
closedModule session project args cache file = do
  known <- M.lookup file <$> readTVarIO cache
  outcome <- inProject session project do
    (Right <$> imported known) `catchError` \err -> do
      text <- liftIO (TE.decodeUtf8Lenient <$> BS.readFile file)
      snap <- failedSnapshot file 0 text err mempty Nothing
      pure (Left (snapText snap, snapDiagnostics snap))
  case outcome of
    Left (ti, ds) -> pure (Failed ti ds)
    Right (hash, ix) -> do
      ix' <- evaluate (force ix)
      atomically (modifyTVar' cache (M.insert file (hash, ix')))
      pure (Fresh ix')
  where
    imported known = do
      (text, mi) <- importModule session args file
      let iface = miInterface mi
          hash = iFullHash iface
      case known of
        Just (h, ix) | h == hash -> pure (hash, ix)
        _ -> do
          modules <- moduleFiles
          let ti = indexText text
          warnings <- mapM (warningDiag file ti) (filter (shownIn file) (Set.toList (miWarnings mi)))
          pure (hash, Indexed ti (highlighting modules (iHighlighting iface)) warnings)

-- | Whether the text is one name without dots or underscores, as Agda lexes it.
isPlainName :: T.Text -> IO Bool
isPlainName name
  | T.null name || T.any (\c -> c == '_' || c == '.' || isSpace c) name = pure False
  | otherwise = do
      (lexed, _) <- runPMIO (parse tokensParser (T.unpack name))
      pure case lexed of
        Right (tokens, _) | [TokId _] <- filter (not . isEOF) tokens -> True
        _ -> False
  where
    isEOF = \case
      TokEOF _ -> True
      _ -> False
