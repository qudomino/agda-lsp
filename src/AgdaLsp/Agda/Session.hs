module AgdaLsp.Agda.Session
  ( Session
  , newSession
  , inDocument
  , inLastGoodState
  , takeResponses
  , reportingProgress
  , takeHighlighting
  , peekHighlighting
  , forget
  , loadText
  , runInteractionCommand
  , withAgda
  , inCopyOf
  , synchronous
  , ProjectState
  , newProjectState
  , inProject
  , projectDirectories
  , importModule
  ) where

import AgdaLsp.Agda.Compat (TCStateRef, copyTCState, currentHighlighting, newTCStateRef, readTCStateRef, writeTCStateRef, getBackends, mdOnlyAgdaBlocks, parseModule, runningInfoText, setBackends, setCurrentFilePath)
import Agda.Utils.Lens (over, set, (^.))
import Agda.Compiler.Backend (parseBackendOptions)
import Agda.Compiler.Builtin (builtinBackends)
import Agda.Interaction.Base
import Agda.Interaction.Command (CommandM)
import Agda.Interaction.Imports (CheckResult, Source (..), getNonMainModuleInfo, parseSource, pattern TypeCheck, typeCheckMain)
import Agda.Interaction.FindFile (rootNameModule, toIFile)
import Agda.Interaction.InteractionTop (independent, runInteraction, sortInteractionPoints)
import Agda.Interaction.Options
import Agda.Interaction.Highlighting.Precise (HighlightingInfo)
import Agda.Interaction.Response (Response, Response_boot (..))
import Agda.Syntax.Concrete qualified as C
import Agda.Syntax.Parser (moduleNameParser, parse)
import Agda.Syntax.Position (beginningOfFile, getRange, mkRangeFile, rangeFromAbsolutePath)
import Agda.Syntax.TopLevelModuleName
import Agda.TypeChecking.Monad
import Agda.TypeChecking.Warnings (warning)
import Agda.Utils.FileName (absolute, filePath)
import Agda.Interaction.Library.Base (libIncludes)
import Agda.Syntax.Concrete.Name (isNoName)
import Agda.Utils.Singleton (singleton)
import Agda.Utils.Time (getClockTime)
import Agda.Utils.WithDefault (lensKeepDefault)
import Control.Concurrent.MVar
import Control.Concurrent.STM (newTChanIO, newTVarIO)
import Control.Exception (IOException, SomeAsyncException, SomeException, bracket_, finally, fromException, onException, throwIO, try)
import Control.Monad (mfilter, when)
import Data.ByteString qualified as BS
import AgdaLsp.Text (agdaText, readSourceText)
import Control.Monad.Except (catchError)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.State (gets, lift, modify, runStateT)
import Data.IORef
import Data.Maybe (isJust)
import Data.Map.Strict qualified as M
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Lazy qualified as TL
import System.Directory (doesFileExist, getModificationTime, removeFile, renameFile)
import System.FilePath (takeDirectory, takeFileName)
import System.IO (hClose, openBinaryTempFile)

data Session = Session
  { sesLock :: MVar ()
  , sesTC :: TCStateRef
  , sesFresh :: CommandState
  , sesSaved :: IORef (M.Map FilePath (TCState, CommandState))
  , sesGood :: IORef (M.Map FilePath (TCState, CommandState))
  , sesOutput :: IORef [Response]
  , sesHighlighting :: IORef HighlightingInfo
  , sesActive :: IORef (Maybe FilePath)
  , sesProgress :: IORef (M.Map FilePath (T.Text -> IO ()))
  , sesCaches :: IORef (M.Map FilePath LoadedFileCache)
  }

newSession :: IO Session
newSession = do
  ref <- newTCStateRef =<< initStateIO
  out <- newIORef []
  hl <- newIORef mempty
  queue <- CommandQueue <$> newTChanIO <*> newTVarIO Nothing
  saved <- newIORef M.empty
  good <- newIORef M.empty
  lock <- newMVar ()
  active <- newIORef Nothing
  progress <- newIORef M.empty
  caches <- newIORef M.empty
  let interactive = (initCommandState queue) {optionsOnReload = (optionsOnReload (initCommandState queue)) {optGHCiInteraction = True}}
      s = Session lock ref interactive saved good out hl active progress caches
  runTC s do
    setBackends builtinBackends
    setInteractionOutputCallback \r -> case r of
      _ | Just info <- currentHighlighting r -> liftIO (modifyIORef' hl (<> info))
      Resp_HighlightingInfo {} -> pure ()
      Resp_ClearHighlighting {} -> pure ()
      _ | Just msg <- runningInfoText r -> liftIO do
        reporter <- liftA2 (\file reporters -> file >>= (`M.lookup` reporters)) (readIORef active) (readIORef progress)
        mapM_ ($ msg) reporter
        modifyIORef' out (r :)
      _ -> liftIO (modifyIORef' out (r :))
  pure s

environment :: TCEnv
environment = set eHighlightingMethod Direct (set eHighlightingLevel NonInteractive initEnv)

runTC :: Session -> TCM a -> IO a
runTC s m = unTCM m (sesTC s) environment

takeResponses :: Session -> CommandM [Response]
takeResponses s = liftIO (reverse <$> atomicModifyIORef' (sesOutput s) ([],))

takeHighlighting :: Session -> CommandM HighlightingInfo
takeHighlighting s = liftIO (atomicModifyIORef' (sesHighlighting s) (mempty,))

peekHighlighting :: Session -> IO HighlightingInfo
peekHighlighting s = readIORef (sesHighlighting s)

inDocument :: Session -> FilePath -> CommandM a -> IO a
inDocument s = inState s (sesSaved s)

inLastGoodState :: Session -> FilePath -> CommandM a -> IO a
inLastGoodState s = inState s (sesGood s)

inState :: Session -> IORef (M.Map FilePath (TCState, CommandState)) -> FilePath -> CommandM a -> IO a
inState s states file act = withMVar (sesLock s) \_ -> (`finally` writeIORef (sesActive s) Nothing) do
  writeIORef (sesActive s) (Just file)
  before <- readTCStateRef (sesTC s)
  saved <- M.lookup file <$> readIORef states
  start <- case saved of
    Just (st, cs) -> do
      writeTCStateRef (sesTC s) (set lensPersistentState (before ^. lensPersistentState) st)
      pure cs
    Nothing -> pure (sesFresh s)
  cache <- M.lookup file <$> readIORef (sesCaches s)
  writeTCStateRef (sesTC s) . set stLoadedFileCache cache =<< readTCStateRef (sesTC s)
  writeIORef (sesOutput s) []
  (a, cs) <- runTC s (runStateT act start) `onException` writeTCStateRef (sesTC s) before
  after <- readTCStateRef (sesTC s)
  modifyIORef' (sesCaches s) (M.alter (const (mfilter (null . lfcCurrent) (after ^. stLoadedFileCache))) file)
  if isJust (theCurrentFile cs)
    then do
      modifyIORef' (sesSaved s) (M.insert file (after, cs))
      modifyIORef' (sesGood s) (M.insert file (after, cs))
    else do
      good <- M.lookup file <$> readIORef (sesGood s)
      modifyIORef' (sesSaved s) (M.insert file (maybe after fst good, cs))
  pure a

-- | Runs Agda work that belongs to no document, keeping only what it adds to
--   the persistent state, such as decoded interfaces.
withAgda :: Session -> TCM a -> IO a
withAgda s act = withMVar (sesLock s) \_ -> do
  before <- readTCStateRef (sesTC s)
  runTC s act `finally` do
    after <- readTCStateRef (sesTC s)
    writeTCStateRef (sesTC s) (set lensPersistentState (after ^. lensPersistentState) before)

-- | Runs Agda work in a copy of a state, without the session's lock, so that
--   it does not wait for a check. What the work does to the state is dropped,
--   and so are its messages.
inCopyOf :: TCState -> TCM a -> IO a
inCopyOf st act = do
  ref <- copyTCState st
  unTCM (setInteractionOutputCallback (const (pure ())) >> act) ref environment

-- | Runs an action and catches its exceptions, but not one thrown to cancel it.
synchronous :: IO a -> IO (Either SomeException a)
synchronous act =
  try act >>= \case
    Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
    r -> pure r

-- | The state of one piece of work across the modules of a project, such as
--   checking them all: it starts afresh and is kept between the calls of
--   'inProject', so that each module is loaded once, as in one run of Agda.
newtype ProjectState = ProjectState (IORef (Maybe TCState))

newProjectState :: IO ProjectState
newProjectState = ProjectState <$> newIORef Nothing

-- | Runs Agda work in the project state, under the session's lock, which is
--   released between calls.
inProject :: Session -> ProjectState -> TCM a -> IO a
inProject s (ProjectState ref) act = withMVar (sesLock s) \_ -> do
  before <- readTCStateRef (sesTC s)
  saved <- readIORef ref
  mapM_ (writeTCStateRef (sesTC s) . set lensPersistentState (before ^. lensPersistentState)) saved
  a <- runTC s (maybe resetState (const (pure ())) saved >> act) `onException` writeTCStateRef (sesTC s) before
  after <- readTCStateRef (sesTC s)
  writeIORef ref (Just after)
  writeTCStateRef (sesTC s) (set lensPersistentState (after ^. lensPersistentState) before)
  pure a

-- | The directories holding the modules of a file's project: the include
--   directories of its libraries, or its project root when it has none.
projectDirectories :: FilePath -> T.Text -> TCM [FilePath]
projectDirectories file text = do
  fp <- liftIO (absolute file)
  sf <- srcFromPath fp
  src <- parseSourceText fp sf (agdaText text)
  pure case srcProjectLibs src of
    [] -> [filePath (projectRoot fp (srcModuleName src))]
    libs -> concatMap (^. libIncludes) libs

reportingProgress :: Session -> FilePath -> (T.Text -> IO ()) -> IO a -> IO a
reportingProgress s file report =
  bracket_ (modifyIORef' (sesProgress s) (M.insert file report)) (modifyIORef' (sesProgress s) (M.delete file))

forget :: Session -> FilePath -> IO ()
forget s file = withMVar (sesLock s) \_ -> do
  modifyIORef' (sesSaved s) (M.delete file)
  modifyIORef' (sesGood s) (M.delete file)
  modifyIORef' (sesCaches s) (M.delete file)

loadText :: [String] -> FilePath -> T.Text -> CommandM (Either TCErr CheckResult)
loadText args file text = do
  modify \st -> st {theInteractionPoints = [], theCurrentFile = Nothing}
  fp <- liftIO (absolute file)
  setCurrentFilePath fp
  lift resetState
  opts0 <- gets optionsOnReload
  checked <- lift ((Right <$> checkText args fp opts0 text) `catchError` (pure . Left))
  case checked of
    Left err -> pure (Left err)
    Right (name, ok) -> do
      is <- lift (sortInteractionPoints =<< getInteractionPoints)
      stamp <- liftIO (stampOf (filePath fp))
      modify \st -> st {theInteractionPoints = is, theCurrentFile = Just (CurrentFile fp name args stamp)}
      pure (Right ok)
  where
    stampOf f = do
      exists <- doesFileExist f
      if exists then getModificationTime f else getClockTime

-- | Runs the action, and then the finaliser however it ends: with a result,
--   an Agda error, or an exception such as the cancellation of a check.
afterwards :: TCM a -> IO () -> TCM a
afterwards m finaliser = TCM \r e -> unTCM m r e `finally` finaliser

checkText :: [String] -> AbsolutePath -> CommandLineOptions -> T.Text -> TCM (TopLevelModuleName, CheckResult)
checkText args fp opts0 editorText = do
  sf <- srcFromPath fp
  iface <- filePath <$> toIFile sf
  onDisk <- liftIO (either (const Nothing) (fmap agdaText) <$> (try (readSourceText (filePath fp)) :: IO (Either IOException (Maybe T.Text))))
  previous <- liftIO (readIfPresent iface)
  let text = agdaText editorText
      restore = when (onDisk /= Just text) (putBack iface previous)
  check sf `afterwards` restore
  where
    readIfPresent f = do
      exists <- doesFileExist f
      if exists then Just <$> BS.readFile f else pure Nothing
    putBack f = \case
      Just bytes -> do
        (temporary, h) <- openBinaryTempFile (takeDirectory f) (takeFileName f)
        BS.hPut h bytes
        hClose h
        renameFile temporary f
      Nothing -> do
        exists <- doesFileExist f
        when exists (removeFile f)
    check sf = do
      src <- parseSourceText fp sf (agdaText editorText)
      warnings <- useTC stTCWarnings
      moduleOptions args opts0 fp src
      modifyTCLens stTCWarnings (Set.union warnings)
      ok <- typeCheckMain TypeCheck src
      pure (srcModuleName src, ok)

-- | Sets Agda's options for checking a module: the server's arguments and
--   the module's project root, with unsolved metas allowed.
moduleOptions :: [String] -> CommandLineOptions -> AbsolutePath -> Source -> TCM ()
moduleOptions args opts0 fp src = do
  backends <- getBackends
  let (z, warns) = runOptM (parseBackendOptions backends args opts0)
  mapM_ (warning . OptionWarning) warns
  case z of
    Left err -> typeError (OptionError err)
    Right (_, opts) -> do
      opts' <- addTrustedExecutables opts
      let allowUnsolved = over (lensOptAllowUnsolved . lensKeepDefault) (True &&)
          root = projectRoot fp (srcModuleName src)
      setCommandLineOptions' root (mapPragmaOptions allowUnsolved opts')

-- | A module as importing it loads it: from its interface when that and the
--   interfaces of its imports are up to date, or else checked, which writes
--   the interface unless the module has unsolved metas. The result has the
--   module's text on disk.
importModule :: Session -> [String] -> FilePath -> TCM (T.Text, ModuleInfo)
importModule s args file = do
  fp <- liftIO (absolute file)
  sf <- srcFromPath fp
  read <- liftIO (readSourceText file)
  (text, src) <- case read of
    Just text -> (text,) <$> parseSourceText fp sf (agdaText text)
    Nothing -> ("",) <$> parseSource sf
  moduleOptions args (optionsOnReload (sesFresh s)) fp src
  (text,) <$> getNonMainModuleInfo (srcModuleName src) (Just src)

-- | 'Agda.Interaction.Imports.parseSource', with the text given instead of
--   read from the file.
parseSourceText :: AbsolutePath -> SourceFile -> T.Text -> TCM Source
parseSourceText f sourceFile text = do
  let rf0 = mkRangeFile f Nothing
      txt = T.unpack text
  setCurrentRange (beginningOfFile rf0) do
    mdOnly <- mdOnlyAgdaBlocks <$> commandLineOptions
    name0 <- moduleNameOf f . fst . fst =<< runPMDropWarnings (parseModule mdOnly rf0 txt)
    let rf = mkRangeFile f (Just name0)
    setCurrentRange (beginningOfFile rf) do
      ((parsed, attrs), fileType) <- runPM (parseModule mdOnly rf txt)
      name <- moduleNameOf f parsed
      libs <- getAgdaLibFiles f name
      pure
        Source
          { srcText = TL.fromStrict (T.copy text)
          , srcFileType = fileType
          , srcOrigin = sourceFile
          , srcModule = parsed
          , srcModuleName = name
          , srcProjectLibs = libs
          , srcAttributes = attrs
          }

-- | 'Agda.Interaction.Imports.moduleName', which that module does not export.
moduleNameOf :: AbsolutePath -> C.Module -> TCM TopLevelModuleName
moduleNameOf file parsed = do
  let defaultName = rootNameModule file
      raw = rawTopLevelModuleNameForModule parsed
  topLevelModuleName =<< if isNoName raw
    then setCurrentRange (rangeFromAbsolutePath file) do
      m <- runPM (fst <$> parse moduleNameParser defaultName)
        `catchError` \_ -> typeError (InvalidFileName file DoesNotCorrespondToValidModuleName)
      case m of
        C.Qual {} -> typeError (InvalidFileName file (RootNameModuleNotAQualifiedModuleName (T.pack defaultName)))
        C.QName {} ->
          pure
            RawTopLevelModuleName
              { rawModuleNameRange = getRange m
              , rawModuleNameParts = singleton (T.pack defaultName)
              , rawModuleNameInferred = True
              }
    else pure raw

-- | Run one of Agda's interaction commands on the document, as the Emacs
--   mode does. Agda would load the file from disk for a command that needs
--   a loaded file when the document's last check failed; such a command is
--   refused instead.
runInteractionCommand :: FilePath -> Interaction -> CommandM Bool
runInteractionCommand file cmd = do
  fp <- liftIO (absolute file)
  loaded <- gets ((== Just fp) . fmap currentFilePath . theCurrentFile)
  if loaded || independent cmd
    then True <$ runInteraction (\_ -> IOTCM file NonInteractive Direct cmd)
    else pure False
