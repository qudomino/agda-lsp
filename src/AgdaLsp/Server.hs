{-# LANGUAGE MultiWayIf #-}

{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DuplicateRecordFields #-}

module AgdaLsp.Server (run) where

import Agda.Interaction.Base (ComputeMode (..), Interaction' (..), Rewrite (..), UseForce (..))
import Agda.Syntax.Common.Pretty (prettyShow, render)
import Control.Applicative ((<|>))
import Agda.Interaction.Command (CommandM, localStateCommandM)
import Agda.Syntax.Position qualified as P
import Agda.Syntax.Parser (runPMIO)
import Agda.Utils.FileName qualified as FileName
import Agda.Syntax.Parser.Tokens qualified as AT
import Agda.Interaction.JSON (encodeTCM)
import Agda.Interaction.JSONTop ()
import Agda.Interaction.Response (Response, Response_boot (..))
import Agda.Interaction.Response qualified as Response
import Agda.Syntax.Common (InteractionId (..))
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.TypeChecking.Monad (IPClause (..), InteractionPoint (..), TCErr (TypeError), getInteractionPoints, lookupInteractionPoint, putTC)
import Agda.Syntax.Abstract qualified as A
import AgdaLsp.Agda.Session
import AgdaLsp.Aspect qualified
import AgdaLsp.CaseSplit (rewriteClauses, rewriteEquations)
import AgdaLsp.Render (Block (..), Segment, blockDocs, displayDoc, fileModules, goalDocs, metaDocs, moveSegment, nameAt, nameSegments, plainSegment, segmentsOf, siteKinds, tableSegment)
import AgdaLsp.Commands
import AgdaLsp.Agda.Compat qualified as Compat
import AgdaLsp.Keywords (keywords)
import AgdaLsp.Library
import AgdaLsp.Project (Closed (..), Indexed (..), closedModule, isPlainName, sourceFiles)
import Agda.Utils.Hash (Hash)
import AgdaLsp.Scope (Entry (..), LineStarts, lineStarts, namesUnder, unqualifiedNames)
import AgdaLsp.SiteIndex (SiteIndex, newSiteIndex)
import AgdaLsp.Snapshot
import AgdaLsp.Text
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (Async, AsyncCancelled (..), async, asyncWithUnmask, cancel, wait, waitCatch, waitCatchSTM, withAsync)
import Control.Concurrent.MVar
import Control.Concurrent.STM hiding (check)
import Control.DeepSeq (NFData, force)
import Control.Exception (IOException, SomeException, displayException, evaluate, finally, fromException, mask, onException, throwIO, try)
import Data.Bifunctor (bimap)
import Data.Functor ((<&>))
import GHC.Generics (Generic)
import Control.Lens ((&), (.~), (?~), (^.), (^?), _Just)
import Control.Monad
import Control.Monad.IO.Class (MonadIO, liftIO)
import Control.Monad.Except (catchError)
import Control.Monad.State (lift)
import Data.Aeson ((.=))
import Data.Aeson qualified as J
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types qualified as J
import Data.IntMap.Strict qualified as IM
import Data.Char (isSpace)
import Data.List (isPrefixOf, isSuffixOf, sortOn, transpose)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, listToMaybe, mapMaybe, maybeToList)
import Data.Time (UTCTime, addUTCTime, diffUTCTime, getCurrentTime)
import Data.Proxy (Proxy (..))
import Data.Set qualified as S
import Data.Set qualified as Set
import Data.Text qualified as T
import Language.LSP.Protocol.Lens qualified as L
import Language.LSP.Protocol.Message hiding (Request)
import Language.LSP.Protocol.Types hiding (Edit)
import Language.LSP.Server
import Language.LSP.VFS (virtualFileText, virtualFileVersion)
import System.Directory (canonicalizePath, doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath (takeExtension, takeFileName, (</>))
import System.Timeout (timeout)

data Config = Config {cfgDebounce :: Int, cfgWhileTyping :: Bool, cfgAgdaArgs :: [String], cfgPrinting :: M.Map String Bool, cfgOnLoad :: Bool}

parseSettings :: Config -> J.Value -> Either T.Text Config
parseSettings old =
  either (Left . T.pack) Right . J.parseEither \v -> flip (J.withObject "agda-lsp") v \o ->
    Config
      <$> (fromMaybe (cfgDebounce old) <$> o J..:? "debounce")
      <*> (fromMaybe (cfgWhileTyping old) <$> o J..:? "checkWhileTyping")
      <*> (fromMaybe (cfgAgdaArgs old) <$> o J..:? "agdaArgs")
      <*> (fromMaybe (cfgPrinting old) <$> o J..:? "printing")
      <*> (maybe (cfgOnLoad old) (== ("load" :: T.Text)) <$> o J..:? "checkOn")

-- | Agda's command-line arguments: the printing options as flags, then the
--   arguments given, so that those and the file's own options take precedence.
agdaArguments :: Config -> [String]
agdaArguments c = [(if on then "--" else "--no-") <> name | (name, on) <- M.toList (cfgPrinting c)] <> cfgAgdaArgs c

data Server = Server
  { srvSession :: Session
  , srvSnapshots :: TVar (M.Map NormalizedUri Snapshot)
  , srvGoalInfo :: TVar (M.Map NormalizedUri J.Value)
  , srvChecks :: TVar (M.Map NormalizedUri (Async ()))
  , srvCommands :: TVar (M.Map (Int32 |? T.Text) (Async ()))
  , srvJobs :: TVar (M.Map T.Text (Async ()))
  , srvPartial :: TVar (M.Map NormalizedUri (TextIndex, IM.IntMap Token))
  , srvProbes :: TVar (M.Map (NormalizedUri, Int32, Int) (Maybe Printed))
  , srvGood :: TVar (M.Map NormalizedUri Snapshot)
  , srvWatching :: TVar Bool
  , srvDeadlines :: TVar (M.Map NormalizedUri UTCTime)
  , srvEdits :: TVar (M.Map NormalizedUri Edits)
  , srvArgs :: TVar [String]
  , srvSites :: SiteIndex
  , srvKeywords :: [T.Text]
  , srvIndex :: TVar (M.Map FilePath (Hash, Indexed))
  , srvProjectDiagnostics :: TVar (S.Set FilePath)
  , srvLibraryChecks :: TVar (M.Map NormalizedUri (Async ()))
  , srvFiles :: TVar (M.Map NormalizedUri FilePath)
  }



-- | A document's latest text and version, and the moves of the changes
--   that led to it, newest first, each from one version to the next.
data Edits = Edits {edText :: T.Text, edVersion :: Int32, edMoves :: [(Int32, Int32, Move)]}
  deriving stock (Generic)
  deriving anyclass (NFData)

type Lsp = LspM Config

run :: IO Int
run = do
  session <- newSession
  srv <- Server session <$> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO False <*> newTVarIO M.empty <*> newTVarIO M.empty <*> newTVarIO [] <*> newSiteIndex <*> keywords <*> newTVarIO M.empty <*> newTVarIO S.empty <*> newTVarIO M.empty <*> newTVarIO M.empty
  runServer
    ServerDefinition
      { defaultConfig = Config 300 True [] M.empty False
      , configSection = "agda-lsp"
      , parseConfig = parseSettings
      , onConfigChange = \new -> do
          old <- liftIO (atomically (swapTVar (srvArgs srv) (agdaArguments new)))
          when (agdaArguments new /= old) do
            open <- liftIO (M.keys <$> readTVarIO (srvSnapshots srv))
            unless (cfgOnLoad new) (mapM_ (schedule srv True) open)
            libraries <- liftIO (M.keys <$> readTVarIO (srvEdits srv))
            mapM_ (checkLibrary srv True) libraries
      , doInitialize = \env _ -> pure (Right env)
      , staticHandlers = const (handlers srv)
      , interpretHandler = \env -> Iso (runLspT env) liftIO
      , options =
          defaultOptions
            { optTextDocumentSync =
                Just (TextDocumentSyncOptions (Just True) (Just TextDocumentSyncKind_Incremental) Nothing Nothing (Just (InR (SaveOptions (Just False)))))
            , optCompletionTriggerCharacters = Just ['.']
            , optExecuteCommandCommands = Just ["agda.run", "agda.checkProject"]
            , optServerInfo = Just (ServerInfo "agda-lsp" Nothing)
            , optSemanticTokensLegend = Just legend
            }
      }

handlers :: Server -> Handlers Lsp
handlers srv =
  mconcat
    [ notificationHandler SMethod_Initialized \_ -> watchFiles srv
    , notificationHandler SMethod_WorkspaceDidChangeConfiguration \_ -> pure ()
    , notificationHandler SMethod_SetTrace \_ -> pure ()
    , notificationHandler SMethod_TextDocumentDidOpen \msg -> do
        let item = msg ^. L.params . L.textDocument
            nuri = toNormalizedUri (item ^. L.uri)
        file <- documentFile srv (item ^. L.uri)
        liftIO $ atomically do
          modifyTVar' (srvFiles srv) (M.alter (const file) nuri)
          modifyTVar' (srvEdits srv) (M.insert nuri (Edits (item ^. L.text) (item ^. L.version) []))
        onLoad <- cfgOnLoad <$> getConfig
        if isJust (libraryFile nuri) then checkLibrary srv True nuri else unless onLoad (void (schedule srv True nuri))
    , notificationHandler SMethod_TextDocumentDidChange \msg -> do
        let p = msg ^. L.params
            nuri = toNormalizedUri (p ^. L.textDocument . L.uri)
            change = \case
              TextDocumentContentChangeEvent (InL c) -> Left (c ^. L.range . L.start, c ^. L.range . L.end, c ^. L.text)
              TextDocumentContentChangeEvent (InR c) -> Right (c ^. L.text)
        liftIO do
          previous <- M.lookup nuri <$> readTVarIO (srvEdits srv)
          forM_ previous \e -> do
            let (text, move) = applyChanges (edText e) (map change (p ^. L.contentChanges))
                version = p ^. L.textDocument . L.version
            edits <- evaluate (force (Edits text version (take 1000 ((edVersion e, version, move) : edMoves e))))
            atomically (modifyTVar' (srvEdits srv) (M.insert nuri edits))
        if isJust (libraryFile nuri) then checkLibrary srv False nuri else changed srv nuri
    , notificationHandler SMethod_TextDocumentDidSave \msg -> do
        watching <- liftIO (readTVarIO (srvWatching srv))
        unless watching (mapM_ (changedOnDisk srv . pure) (uriToFilePath (msg ^. L.params . L.textDocument . L.uri)))
    , notificationHandler SMethod_TextDocumentDidClose \msg -> closed srv (msg ^. L.params . L.textDocument . L.uri)
    , requestHandler SMethod_TextDocumentHover \req respond -> do
        let p = req ^. L.params
            uri = p ^. L.textDocument . L.uri
        onLibrary srv uri (\args file ti -> liftIO (libraryHover args file ti (p ^. L.position)) >>= respond . Right . maybe (InR Null) InL) $ fromSnapshot srv uri \found -> case found of
          Nothing -> respond (Right (InR Null))
          Just s -> do
            let off = positionToOffset (snapText s) (p ^. L.position)
            inBackground do
              ty <- typeUnder srv uri s off
              respond (Right (maybe (InR Null) InL (hoverAt s ty off)))
    , requestHandler SMethod_TextDocumentDefinition \req respond -> do
        let p = req ^. L.params
        onLibrary srv (p ^. L.textDocument . L.uri) (\args _ ti -> liftIO (libraryDefinition args ti (p ^. L.position)) >>= respond . Right . InL . Definition . InR) $ fromSnapshot srv (p ^. L.textDocument . L.uri) \found -> do
          locs <- case found >>= \s -> (s,) <$> (tokenAt s (positionToOffset (snapText s) (p ^. L.position)) >>= tokDef) of
            Just (s, site) -> maybe [] pure <$> definitionLocation srv s site
            Nothing -> pure []
          respond (Right (InL (Definition (InR locs))))
    , requestHandler SMethod_TextDocumentReferences \req respond -> do
        let p = req ^. L.params
        fromSnapshot srv (p ^. L.textDocument . L.uri) \found -> do
          snaps <- liftIO (readTVarIO (srvSnapshots srv))
          own <- documentFile srv (p ^. L.textDocument . L.uri)
          let target = found >>= \s -> tokenAt s (positionToOffset (snapText s) (p ^. L.position)) >>= tokDef
              includeDecl = p ^. L.context . L.includeDeclaration
              wanted t site = sameSite (tokDef t) site && (includeDecl || not (tokHere t))
          case (target, found) of
            (Just site, Just s) | Just _ <- dsFile site, Just file <- own -> inBackground do
              closedUses <- liftIO (synchronous (closedModuleUses srv file (indexedText (snapText s))))
              respond . Right . InL $
                [ Location (fromNormalizedUri u) (rangeOfOffsets (snapText o) (tokFrom t) (tokTo t))
                | (u, o) <- M.toList snaps
                , t <- IM.elems (snapTokens o)
                , wanted t site
                ]
                  <> [ Location (filePathToUri f) (rangeOfOffsets (ixText ix) (tokFrom t) (tokTo t))
                     | Right uses <- [closedUses]
                     , (f, ix) <- uses
                     , t <- IM.elems (ixTokens ix)
                     , wanted t site
                     ]
            (Just site, _) ->
              respond . Right . InL $
                [ Location (fromNormalizedUri u) (rangeOfOffsets (snapText o) (tokFrom t) (tokTo t))
                | (u, o) <- M.toList snaps
                , t <- IM.elems (snapTokens o)
                , wanted t site
                ]
            _ -> respond (Right (InL []))
    , requestHandler SMethod_TextDocumentDocumentSymbol \req respond ->
        fromSnapshot srv (req ^. L.params . L.textDocument . L.uri) \found ->
          inBackground (liftIO (maybe (pure []) (\s -> mapM (documentSymbol s) (snapSymbols s)) found) >>= respond . Right . InR . InL)
    , requestHandler SMethod_TextDocumentCompletion \req respond -> do
        let p = req ^. L.params
            uri = p ^. L.textDocument . L.uri
        onLibrary srv uri (\args file ti -> liftIO (libraryCompletions args file ti (p ^. L.position)) >>= respond . Right . InL) $ anySnapshot srv uri \_ -> do
          found <- storedSnapshot srv uri
          own <- documentFile srv uri
          case (found, own) of
            (Just s, Just file) -> inBackground do
              cursor <- liftIO (cursorAt file (snapText s) (positionToOffset (snapText s) (p ^. L.position)))
              items <- liftIO case importedPrefix cursor of
                Just prefix -> moduleItems (snapIncludeDirs s) prefix
                Nothing -> completions (srvKeywords srv) s (cursorLines cursor) (p ^. L.position)
              respond (Right (InL items))
            _ -> respond (Right (InL (keywordItems (srvKeywords srv))))
    , requestHandler SMethod_TextDocumentSemanticTokensFull \req respond -> do
        let uri = req ^. L.params . L.textDocument . L.uri
        partial <- liftIO (M.lookup (toNormalizedUri uri) <$> readTVarIO (srvPartial srv))
        case partial of
          Just (ti, toks) -> respond (Right (InL (semanticTokens ti toks)))
          _ -> fromSnapshot srv uri \found ->
            respond . Right $ maybe (InR Null) (\s -> InL (semanticTokens (snapText s) (snapTokens s))) found
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/decorations")) \req respond ->
        case J.parseEither (J.withObject "agda/decorations" \o -> o J..: "textDocument" >>= (J..: "uri")) (req ^. L.params) of
          Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
          Right uri -> fromSnapshot srv uri \found -> respond (Right (J.toJSON (maybe [] decorations found)))
    , requestHandler SMethod_TextDocumentCodeAction \req respond -> do
        let p = req ^. L.params
            uri = p ^. L.textDocument . L.uri
            start = p ^. L.range . L.start
        onLibrary srv uri (\_ file ti -> respond (Right (InL (map InR (fillLibraryAction uri file ti))))) do
          vf <- getVirtualFile (toNormalizedUri uri)
          creating <- case (uriToFilePath uri, vf) of
            (Just file, Just f) -> liftIO (createLibraryAction file (indexText (virtualFileText f)) (p ^. L.range))
            _ -> pure []
          fromSnapshot srv uri \found ->
            respond . Right . InL $
              map InR creating <> case found of
                Just s ->
                  map InR (fixActions uri s (p ^. L.range))
                    <> [ InR (codeAction uri start c)
                       | snapLoaded s || snapLastGood s
                       , Just _ <- [goalAt s (positionToOffset (snapText s) start)]
                       , c <- commands
                       , csName c `elem` ["give", "refine", "makeCase", "autoOne", "elaborateGive", "solveOne", "intro"]
                       ]
                Nothing -> []
    , requestHandler SMethod_TextDocumentDocumentLink \req respond -> do
        let uri = req ^. L.params . L.textDocument . L.uri
        onLibrary srv uri (\args _ ti -> liftIO (libraryLinks args ti) >>= respond . Right . InL) (respond (Right (InL [])))
    , requestHandler SMethod_WorkspaceExecuteCommand \req respond -> do
        let p = req ^. L.params
        case (p ^. L.command, p ^. L.arguments) of
          ("agda.run", Just [arg]) -> case J.parseEither runParams arg of
            Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
            Right (uri, pos, r) -> cancellable srv (req ^. L.id) (runCommand srv uri pos r) \case
              Right finish -> finish >>= respond . Right . InL
              Left e
                | Just AsyncCancelled <- fromException e -> respond (Left (TResponseError (InL LSPErrorCodes_RequestCancelled) "the command was aborted" Nothing))
                | otherwise -> respond (Left (TResponseError (InR ErrorCodes_InternalError) (T.pack (displayException e)) Nothing))
          ("agda.checkProject", Just [arg]) -> case J.parseEither (J.withObject "agda.checkProject" (J..: "uri")) arg of
            Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
            Right uri -> inBackground (checkProject srv uri >>= respond . bimap (\msg -> TResponseError (InL LSPErrorCodes_RequestFailed) msg Nothing) InL)
          _ -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) "expected agda.run with one argument" Nothing))
    , requestHandler SMethod_TextDocumentInlayHint \req respond -> do
        let p = req ^. L.params
        fromSnapshot srv (p ^. L.textDocument . L.uri) \found ->
          respond . Right . InL $ case found of
            Nothing -> []
            Just s ->
              [ InlayHint (offsetToPosition (snapText s) (goalTo g)) (InL ("?" <> T.pack (show (goalId g)))) Nothing Nothing Nothing (Just True) Nothing Nothing
              | g <- snapGoals s
              ]
    , requestHandler SMethod_TextDocumentFoldingRange \req respond ->
        fromSnapshot srv (req ^. L.params . L.textDocument . L.uri) \found ->
          respond . Right . InL $ maybe [] foldingRanges found
    , requestHandler SMethod_TextDocumentDocumentHighlight \req respond -> do
        let p = req ^. L.params
        fromSnapshot srv (p ^. L.textDocument . L.uri) \found ->
          respond . Right . InL $ case found of
            Nothing -> []
            Just s -> case tokenAt s (positionToOffset (snapText s) (p ^. L.position)) >>= tokDef of
              Nothing -> []
              Just site ->
                [ DocumentHighlight (rangeOfOffsets (snapText s) (tokFrom t) (tokTo t)) (Just (if tokHere t then DocumentHighlightKind_Write else DocumentHighlightKind_Read))
                | t <- IM.elems (snapTokens s)
                , tokDef t == Just site
                ]
    , requestHandler SMethod_WorkspaceSymbol \req respond -> do
        snaps <- liftIO (readTVarIO (srvSnapshots srv))
        let query = T.toLower (req ^. L.params . L.query)
            flat sym = sym : concatMap flat (symChildren sym)
        respond . Right . InL $
          [ SymbolInformation (symName sym) (symbolKind (symKind sym)) Nothing Nothing Nothing (Location (fromNormalizedUri u) (rangeOfOffsets (snapText s) (symFrom sym) (symTo sym)))
          | (u, s) <- M.toList snaps
          , sym <- concatMap flat (snapSymbols s)
          , query `T.isInfixOf` T.toLower (symName sym)
          ]
    , requestHandler SMethod_TextDocumentPrepareRename \req respond -> do
        let p = req ^. L.params
        fromSnapshot srv (p ^. L.textDocument . L.uri) \found ->
          respond $ case found of
            Just s -> bimap refused (\(t, _) -> InL (PrepareRenameResult (InL (uncurry (rangeOfOffsets (snapText s)) (lastPart (snapText s) t))))) (renameable s (p ^. L.position))
            Nothing -> Left (refused nothingToRename)
    , requestHandler SMethod_TextDocumentRename \req respond -> do
        let p = req ^. L.params
            uri = p ^. L.textDocument . L.uri
        fromSnapshot srv uri \found -> do
          own <- documentFile srv uri
          case (found, own) of
            (Just s, Just file) -> inBackground (liftIO (renameIn srv file s (p ^. L.position) (p ^. L.newName)) >>= respond . bimap refused InL)
            _ -> respond (Left (refused nothingToRename))
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/goals")) \req respond ->
        case J.parseEither goalsParams (req ^. L.params) of
          Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
          Right (uri, pos, rw) -> fromSnapshot srv uri \found -> do
            checking <- liftIO (M.member (toNormalizedUri uri) <$> readTVarIO (srvChecks srv))
            version <- fmap virtualFileVersion <$> getVirtualFile (toNormalizedUri uri)
            stored <- liftIO (M.lookup (toNormalizedUri uri) <$> readTVarIO (srvSnapshots srv))
            let state = (checking, maybe True (\s -> maybe False (snapVersion s <) version) stored)
            own <- documentFile srv uri
            case (found, rw, own) of
              (Just s, Just r, Just file) | r /= Simplified, snapLoaded s || snapLastGood s -> inBackground do
                adjust <- stateMove srv (toNormalizedUri uri) file
                config <- getConfig
                outcome <- liftIO . latest srv "goals" . synchronous . (if snapLoaded s then inDocument else inLastGoodState) (srvSession srv) file $ do
                  shownArguments config file
                  _ <- takeResponses (srvSession srv)
                  _ <- runInteractionCommand file (Cmd_metas r)
                  rs <- takeResponses (srvSession srv)
                  (,,) <$> encodeDisplayed (srvSites srv) adjust rs <*> goalsPrinted (srvSites srv) adjust rs <*> metasPrinted (srvSites srv) adjust file rs
                let info = case outcome :: Maybe (Either SomeException ([J.Value], M.Map Int Printed, [Meta])) of
                      Just (Right (v : _, _, _)) -> Just v
                      _ -> Nothing
                    (printed, metas) = case outcome of
                      Just (Right (_, m, ms)) -> (m, M.fromList [(metaName n, n) | n <- ms])
                      _ -> (M.empty, M.empty)
                    again m = maybe m (\n -> m {metaTyped = metaTyped n, metaPrinted = metaPrinted n}) (M.lookup (metaName m) metas)
                    retyped =
                      s
                        { snapGoals = [maybe g (\ty -> g {goalType = ty}) (M.lookup (goalId g) printed) | g <- snapGoals s]
                        , snapMetas = map again (snapMetas s)
                        }
                respond (Right (goalsResult (Just retyped) info pos state))
              _ -> do
                info <- liftIO (M.lookup (toNormalizedUri uri) <$> readTVarIO (srvGoalInfo srv))
                respond (Right (goalsResult found info pos state))
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/goal")) \req respond ->
        case J.parseEither goalParams (req ^. L.params) of
          Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
          Right (uri, pos, rw) -> inBackground (goalDetails srv uri pos rw >>= respond . Right)
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/name")) \req respond ->
        case J.parseEither (J.withObject "agda/name" \o -> (,,) <$> o J..: "uri" <*> o J..: "module" <*> o J..: "offset") (req ^. L.params) of
          Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
          Right (uri, m, off) -> inBackground do
            snaps <- liftIO (readTVarIO (srvSnapshots srv))
            let known = [n | s <- M.elems snaps, (DefSite dm _ dp, n) <- M.toList (snapNames s), dm == m, dp == off]
            own <- documentFile srv uri
            case (known, own) of
              (n : _, _) -> do
                ty <- liftIO (now (niType n))
                respond (Right (J.object ["name" .= niQualified n, "type" .= printedText ty, "kind" .= niKind n]))
              ([], Just file) -> do
                found <- liftIO (latest srv "name" (synchronous (inDocument (srvSession srv) file (lift (nameAt (srvSites srv) m off)))))
                respond (Right (either (\(_ :: SomeException) -> J.Null) (fromMaybe J.Null) (fromMaybe (Right Nothing) found)))
              _ -> respond (Right J.Null)
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/hover")) \req respond ->
        case J.parseEither (J.withObject "agda/hover" \o -> (,) <$> (o J..: "textDocument" >>= (J..: "uri")) <*> o J..: "position") (req ^. L.params) of
          Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
          Right (uri, pos) -> fromSnapshot srv uri \case
            Nothing -> respond (Right J.Null)
            Just s -> do
              let off = positionToOffset (snapText s) pos
              inBackground do
                ty <- typeUnder srv uri s off
                respond (Right (richHover s ty off))
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/location")) \req respond ->
        case J.parseEither (J.withObject "agda/location" \o -> (,,,) <$> o J..: "uri" <*> o J..: "file" <*> o J..: "module" <*> o J..: "offset") (req ^. L.params) of
          Left err -> respond (Left (TResponseError (InR ErrorCodes_InvalidParams) (T.pack err) Nothing))
          Right (uri, file, m, off) -> fromSnapshot srv uri \found -> do
            let site = DefSite m (Just file) off
                known = listToMaybe [d | s <- maybeToList found, d@(DefSite dm _ dp) <- M.keys (snapNames s), dm == m, dp == off]
            location <- case found of
              Just s -> definitionLocation srv s (fromMaybe site known)
              Nothing -> siteLocation srv Nothing False site
            respond (Right (maybe J.Null J.toJSON location))
    , notificationHandler SMethod_CancelRequest \msg -> liftIO do
        command <- M.lookup (msg ^. L.params . L.id) <$> readTVarIO (srvCommands srv)
        mapM_ (forkIO . cancel) command
    , requestHandler SMethod_Shutdown \_ respond -> do
        abort srv
        respond (Right Null)
    , requestHandler (SMethod_CustomMethod (Proxy :: Proxy "agda/abort")) \_ respond -> do
        abort srv
        respond (Right J.Null)
    ]

-- | Whether a token refers to the definition at a site, whichever way the
--   site's file was found.
sameSite :: Maybe DefSite -> DefSite -> Bool
sameSite d site = fmap (\x -> (dsModule x, dsPos x)) d == Just (dsModule site, dsPos site)

-- | The extent of the last part of a possibly qualified name's token.
lastPart :: TextIndex -> Token -> (Int, Int)
lastPart ti t = (tokTo t - T.length (T.takeWhileEnd (/= '.') (sliceOffsets ti (tokFrom t) (tokTo t))), tokTo t)

diagnosticIn :: TextIndex -> Diag -> Diagnostic
diagnosticIn ti d =
  Diagnostic
    (maybe (Range (Position 0 0) (Position 0 0)) (\(a, b) -> rangeOfOffsets ti a (max b a)) (diagRange d))
    (Just case diagSeverity d of SevError -> DiagnosticSeverity_Error; SevWarning -> DiagnosticSeverity_Warning; SevInfo -> DiagnosticSeverity_Information)
    (InR <$> diagCode d)
    Nothing
    (Just "agda")
    (diagMessage d)
    Nothing
    Nothing
    Nothing

-- | A module that is not open, as importing it finds it.
upToDate :: Server -> ProjectState -> FilePath -> IO Closed
upToDate srv project file = do
  args <- readTVarIO (srvArgs srv)
  closedModule (srvSession srv) project args (srvIndex srv) file

-- | The source files of the project of a file, and of those the ones open
--   as documents.
projectFiles :: Server -> FilePath -> T.Text -> IO ([FilePath], M.Map FilePath Snapshot)
projectFiles srv file text = do
  files <- sourceFiles =<< withAgda (srvSession srv) (projectDirectories file text)
  snaps <- readTVarIO (srvSnapshots srv)
  opened <- readTVarIO (srvFiles srv)
  pure (files, M.fromList (M.elems (M.intersectionWith (,) opened snaps)))

-- | The uses of names in the modules of a file's project that are not open,
--   for those without errors.
closedModuleUses :: Server -> FilePath -> T.Text -> IO [(FilePath, Indexed)]
closedModuleUses srv file text = do
  (files, open) <- projectFiles srv file text
  project <- newProjectState
  found <- forM [f | f <- files, M.notMember f open] \f ->
    synchronous (upToDate srv project f) <&> \case
      Right (Fresh ix) -> Just (f, ix)
      _ -> Nothing
  pure (catMaybes found)

-- | Checks the modules of a document's project that are not open, as far as
--   their interfaces are out of date, and reports their errors and warnings.
checkProject :: Server -> Uri -> Lsp (Either T.Text J.Value)
checkProject srv uri = documentFile srv uri >>= \case
  Nothing -> pure (Left "the document is not a file")
  Just file -> do
    vf <- getVirtualFile (toNormalizedUri uri)
    text <- maybe (liftIO (fromMaybe "" <$> readSourceText file)) (pure . virtualFileText) vf
    (files, open) <- liftIO (projectFiles srv file text)
    let closedFiles = [f | f <- files, M.notMember f open]
        total = max 1 (length closedFiles)
    project <- liftIO newProjectState
    withProgress "Checking the project" Nothing Cancellable \update -> do
      reported <- forM (zip [0 :: Int ..] closedFiles) \(i, f) -> do
        update (ProgressAmount (Just (fromIntegral (i * 100 `div` total))) (Just (T.pack (takeFileName f))))
        outcome <- liftIO (synchronous (upToDate srv project f))
        let ds = case outcome of
              Right (Fresh ix) -> map (diagnosticIn (ixText ix)) (ixWarnings ix)
              Right (Failed ti problems) -> map (diagnosticIn ti) problems
              Left e -> [Diagnostic (Range (Position 0 0) (Position 0 0)) (Just DiagnosticSeverity_Error) Nothing Nothing (Just "agda") ("agda-lsp: this module could not be checked: " <> T.pack (displayException e)) Nothing Nothing Nothing]
        publish (filePathToUri f) Nothing ds
        pure (f, ds)
      let withProblems = S.fromList [f | (f, ds) <- reported, not (null ds)]
      previous <- liftIO (atomically (swapTVar (srvProjectDiagnostics srv) withProblems))
      forM_ (S.toList (previous S.\\ withProblems)) \f -> unless (M.member f open) (publish (filePathToUri f) Nothing [])
      pure (Right (J.object ["modules" .= length closedFiles, "withProblems" .= S.size withProblems]))

refused :: T.Text -> TResponseError m
refused msg = TResponseError (InL LSPErrorCodes_RequestFailed) msg Nothing

nothingToRename :: T.Text
nothingToRename = "there is no name here that is defined in a source file"

-- | The name at a position and where it is defined, unless it is already
--   known that it cannot be renamed.
renameable :: Snapshot -> Position -> Either T.Text (Token, DefSite)
renameable s pos = case tokenAt s (positionToOffset (snapText s) pos) of
  Just t | Just site <- tokDef t, Just _ <- dsFile site -> do
    mapM_ notOperator (definedAt site (snapText s) (snapTokens s) <|> (niName <$> M.lookup site (snapNames s)))
    Right (t, site)
  _ -> Left nothingToRename

notOperator :: T.Text -> Either T.Text ()
notOperator name = when (T.any (== '_') name) (Left "renaming operators is not supported")

-- | A name as it is written where it is defined.
definedAt :: DefSite -> TextIndex -> IM.IntMap Token -> Maybe T.Text
definedAt site ti toks = listToMaybe [written ti t | t <- IM.elems toks, tokHere t, sameSite (tokDef t) site]

written :: TextIndex -> Token -> T.Text
written ti t = sliceOffsets ti (tokFrom t) (tokTo t)

-- | A file in which a name is used.
data UsedIn = UsedIn {usedUri :: Uri, usedVersion :: Maybe Int32, usedText :: TextIndex, usedTokens :: IM.IntMap Token}

inSnapshot :: Uri -> Snapshot -> UsedIn
inSnapshot uri s = UsedIn uri (Just (snapVersion s)) (snapText s) (snapTokens s)

renameIn :: Server -> FilePath -> Snapshot -> Position -> T.Text -> IO (Either T.Text WorkspaceEdit)
renameIn srv file s pos new = case renameable s pos of
  Left problem -> pure (Left problem)
  Right (t, site) -> do
    plain <- isPlainName new
    if
      | not plain -> pure (Left ("\"" <> new <> "\" is not a name without dots, underscores or spaces"))
      | snapLoaded s && usedOnlyHere s t site -> do
          here <- (`inSnapshot` s) <$> fileUri srv file
          pure (renameEdits site new here [here])
      | otherwise -> (>>= uncurry (renameEdits site new)) <$> projectUses srv file s site

-- | The edits that rename a name, given the file that defines it and all the
--   files that may use it. Uses through another name, given by @renaming@,
--   are kept.
renameEdits :: DefSite -> T.Text -> UsedIn -> [UsedIn] -> Either T.Text WorkspaceEdit
renameEdits site new defining files = do
  old <- maybe (Left "the definition of the name was not found") Right (definedAt site (usedText defining) (usedTokens defining))
  notOperator old
  Right $
    WorkspaceEdit
      Nothing
      ( Just
          [ InL (TextDocumentEdit (OptionalVersionedTextDocumentIdentifier (usedUri f) (maybe (InR Null) InL (usedVersion f))) edits)
          | f <- files
          , let edits =
                  [ InL (TextEdit (rangeOfOffsets (usedText f) (tokTo t - T.length old) (tokTo t)) new)
                  | t <- IM.elems (usedTokens f)
                  , sameSite (tokDef t) site
                  , let w = written (usedText f) t
                  , w == old || ("." <> old) `T.isSuffixOf` w
                  ]
          , not (null edits)
          ]
      )
      Nothing

-- | The file that defines a name and all the files of its project, after
--   bringing the modules that are not open up to date. It fails when the uses
--   in some module are unknown.
projectUses :: Server -> FilePath -> Snapshot -> DefSite -> IO (Either T.Text (UsedIn, [UsedIn]))
projectUses srv file s site = do
  (files, open) <- projectFiles srv file (indexedText (snapText s))
  project <- newProjectState
  defining <- traverse canonicalizePath (dsFile site)
  let uses f = case M.lookup f open of
        Just snap
          | snapLoaded snap -> Right . (`inSnapshot` snap) <$> fileUri srv f
          | otherwise -> pure (unknownUses f)
        Nothing ->
          synchronous (upToDate srv project f) <&> \case
            Right (Fresh ix) -> Right (UsedIn (filePathToUri f) Nothing (ixText ix) (ixTokens ix))
            _ -> unknownUses f
      unknownUses f = Left (T.pack (takeFileName f) <> " has errors, so its uses of the name are unknown")
  case defining of
    Nothing -> pure (Left "the name is not defined in a source file")
    Just d
      | d `notElem` files -> pure (Left "the name is defined outside this project")
      | otherwise -> do
          unsaved <- maybe (pure False) (differsFromDisk d . indexedText . snapText) (M.lookup d open)
          if unsaved
            then pure (Left ("save " <> T.pack (takeFileName d) <> " first"))
            else do
              definition <- uses d
              case definition of
                Left problem -> pure (Left problem)
                Right found -> fmap (found,) . sequence <$> mapM uses files

-- | The quick fixes of the diagnostics that overlap the range.
fixActions :: Uri -> Snapshot -> Range -> [CodeAction]
fixActions uri s (Range from to) =
  [ CodeAction (fixTitle f) (Just CodeActionKind_QuickFix) (Just [diagnostic s d]) (Just (length (diagFixes d) == 1)) Nothing (Just (edit f)) Nothing Nothing
  | d <- snapDiagnostics s
  , Just (a, b) <- [diagRange d]
  , a <= positionToOffset ti to && positionToOffset ti from <= b
  , f <- diagFixes d
  ]
  where
    ti = snapText s
    edit f =
      WorkspaceEdit
        Nothing
        (Just [InL (TextDocumentEdit (OptionalVersionedTextDocumentIdentifier uri (InL (snapVersion s))) [InL (TextEdit (rangeOfOffsets ti a b) new) | (a, b, new) <- fixEdits f])])
        Nothing

codeAction :: Uri -> Position -> CommandSpec -> CodeAction
codeAction uri pos c =
  CodeAction
    (csTitle c)
    (Just CodeActionKind_RefactorRewrite)
    Nothing
    Nothing
    Nothing
    Nothing
    (Just (Command (csTitle c) "agda.run" (Just [J.object ["uri" .= uri, "position" .= pos, "command" .= csName c]])))
    Nothing

schedule :: Server -> Bool -> NormalizedUri -> Lsp (Async ())
schedule srv now nuri = do
  env <- getLspEnv
  config <- getConfig
  let delay = if now then 0 else fromIntegral (cfgDebounce config) / 1000
  liftIO do
    settled <- addUTCTime delay <$> getCurrentTime
    atomically (modifyTVar' (srvDeadlines srv) (M.insert nuri (addUTCTime 1 settled)))
    start <- newEmptyMVar
    a <- asyncWithUnmask \unmask -> unmask do
      takeMVar start
      unless (cfgWhileTyping config) (waitUntil settled)
      runLspT env (check srv nuri settled)
    previous <- atomically (stateTVar (srvChecks srv) \checks -> (M.lookup nuri checks, M.insert nuri a checks))
    jobs <- atomically (swapTVar (srvJobs srv) M.empty)
    mapM_ (forkIO . cancel) jobs
    mapM_ cancel previous
    putMVar start ()
    void . forkIO $ do
      _ <- waitCatch a
      dropCheck srv nuri a
    pure a

waitUntil :: UTCTime -> IO ()
waitUntil time = do
  now <- getCurrentTime
  threadDelay (max 0 (ceiling (diffUTCTime time now * 1000000)))

dropCheck :: Server -> NormalizedUri -> Async () -> IO ()
dropCheck srv nuri a = atomically (modifyTVar' (srvChecks srv) (M.update (\b -> if a == b then Nothing else Just b) nuri))

changed :: Server -> NormalizedUri -> Lsp ()
changed srv nuri = do
  onLoad <- cfgOnLoad <$> getConfig
  if onLoad then followEdits srv nuri else checkChanged srv nuri

holesWritten :: Server -> NormalizedUri -> Int32 -> Lsp ()
holesWritten srv nuri version = inBackground do
  liftIO . atomically $ do
    e <- M.lookup nuri <$> readTVar (srvEdits srv)
    unless (maybe True ((> version) . edVersion) e) retry
  vf <- getVirtualFile nuri
  stored <- liftIO (M.lookup nuri <$> readTVarIO (srvSnapshots srv))
  forM_ ((,) <$> vf <*> stored) \(f, s) -> when (snapVersion s == version) do
    move <- liftIO (moveSince srv nuri (virtualFileVersion f) (virtualFileText f) s)
    moved <- liftIO (evaluate (force (withWrittenHoles move (virtualFileVersion f) (virtualFileText f) s)))
    kept <- liftIO . atomically $ do
      now <- M.lookup nuri <$> readTVar (srvSnapshots srv)
      let unchanged = maybe False ((== version) . snapVersion) now
      when unchanged (modifyTVar' (srvSnapshots srv) (M.insert nuri moved))
      pure unchanged
    when kept do
      publish (fromNormalizedUri nuri) (Just (snapVersion moved)) (map (diagnostic moved) (snapDiagnostics moved))
      sendNotification (SMethod_CustomMethod (Proxy :: Proxy "agda/checked")) (J.object ["uri" .= fromNormalizedUri nuri, "version" .= snapVersion moved, "loaded" .= snapLoaded moved])

shownArguments :: Config -> FilePath -> CommandM ()
shownArguments config file =
  when (cfgOnLoad config) $
    forM_ [(ShowImplicitArgs, "show-implicit"), (ShowIrrelevantArgs, "show-irrelevant")] \(command, option) ->
      forM_ (M.lookup option (cfgPrinting config)) \on -> runInteractionCommand file (command on)

followEdits :: Server -> NormalizedUri -> Lsp ()
followEdits srv nuri = do
  vf <- getVirtualFile nuri
  stored <- liftIO (M.lookup nuri <$> readTVarIO (srvSnapshots srv))
  forM_ ((,) <$> vf <*> stored) \(f, s) -> do
    moved <- liftIO (movedTo srv nuri (virtualFileVersion f) (virtualFileText f) s)
    publish (fromNormalizedUri nuri) (Just (snapVersion moved)) (map (diagnostic moved) (snapDiagnostics moved))
    refreshTokens

checkChanged :: Server -> NormalizedUri -> Lsp ()
checkChanged srv nuri = do
  vf <- getVirtualFile nuri
  snaps <- liftIO (readTVarIO (srvSnapshots srv))
  pending <- liftIO (M.member nuri <$> readTVarIO (srvChecks srv))
  case (vf, M.lookup nuri snaps) of
    (Just f, Just s)
      | not pending
      , snapLoaded s
      , Just moved <- editInsideGoal (virtualFileVersion f) (virtualFileText f) s -> do
          s' <- liftIO (evaluate (force moved))
          liftIO (atomically (modifyTVar' (srvSnapshots srv) (M.insert nuri s')))
          publish (fromNormalizedUri nuri) (Just (snapVersion s')) (map (diagnostic s') (snapDiagnostics s'))
          refreshTokens
    _ -> void (schedule srv False nuri)

watchFiles :: Server -> Lsp ()
watchFiles srv = do
  let watcher glob = FileSystemWatcher (GlobPattern (InL (Pattern glob))) Nothing
      globs = ["**/*.agda", "**/*.lagda", "**/*.lagda.md", "**/*.lagda.tex", "**/*.lagda.rst", "**/*.lagda.org", "**/*.lagda.typ", "**/*.lagda.tree", "**/*.agda-lib"]
  token <- registerCapability mempty SMethod_WorkspaceDidChangeWatchedFiles (DidChangeWatchedFilesRegistrationOptions (map watcher globs)) \msg ->
    changedOnDisk srv (mapMaybe (uriToFilePath . (^. L.uri)) (msg ^. L.params . L.changes))
  liftIO (atomically (writeTVar (srvWatching srv) (isJust token)))

-- | Checks again the open documents whose files changed on disk, at once,
--   and after them the open documents importing those files; a change to a
--   library file checks every open document again.
changedOnDisk :: Server -> [FilePath] -> Lsp ()
changedOnDisk srv files = do
  canonical <- liftIO (Set.fromList . concat <$> mapM (\f -> (\c -> [f, c]) <$> canonicalizePath f) files)
  snaps <- liftIO (readTVarIO (srvSnapshots srv))
  documents <- liftIO (readTVarIO (srvFiles srv))
  let library = any ((== ".agda-lib") . takeExtension) files
      own u = maybe False (`Set.member` canonical) (M.lookup u documents)
      changed = [u | u <- M.keys snaps, library || own u]
      importers = [u | (u, s) <- M.toList snaps, not (own u), not library, not (Set.disjoint canonical (snapImports s))]
  onLoad <- cfgOnLoad <$> getConfig
  unless onLoad do
    mapM_ (schedule srv True) changed
    mapM_ (schedule srv False) importers
  when library do
    opened <- liftIO (M.keys <$> readTVarIO (srvEdits srv))
    mapM_ (checkLibrary srv True) opened

-- | The file of a document, by the path that Agda knows it by, in which links
--   are resolved.
documentFile :: MonadIO m => Server -> Uri -> m (Maybe FilePath)
documentFile srv uri = liftIO do
  opened <- M.lookup (toNormalizedUri uri) <$> readTVarIO (srvFiles srv)
  maybe (traverse canonicalizePath (uriToFilePath uri)) (pure . Just) opened

-- | The address of a file, which is the editor's own if it has the file open.
fileUri :: MonadIO m => Server -> FilePath -> m Uri
fileUri srv file = liftIO do
  opened <- readTVarIO (srvFiles srv)
  pure (maybe (filePathToUri file) fromNormalizedUri (listToMaybe [u | (u, f) <- M.toList opened, f == file]))

libraryFile :: NormalizedUri -> Maybe FilePath
libraryFile nuri = mfilter isLibraryFile (uriToFilePath (fromNormalizedUri nuri))

-- | Answers a request on a library file from its text in the editor, or else
--   leaves it to the request's handler for Agda files.
onLibrary :: Server -> Uri -> ([String] -> FilePath -> TextIndex -> Lsp ()) -> Lsp () -> Lsp ()
onLibrary srv uri k other = case libraryFile (toNormalizedUri uri) of
  Nothing -> other
  Just file -> do
    vf <- getVirtualFile (toNormalizedUri uri)
    inBackground do
      args <- liftIO (readTVarIO (srvArgs srv))
      text <- maybe (liftIO (fromMaybe "" <$> readSourceText file)) (pure . virtualFileText) vf
      k args file (indexText text)

-- | Publishes the diagnostics of an open library file, after the debounce
--   delay unless @now@.
checkLibrary :: Server -> Bool -> NormalizedUri -> Lsp ()
checkLibrary srv now nuri = forM_ (libraryFile nuri) \file -> do
  env <- getLspEnv
  delay <- if now then pure 0 else cfgDebounce <$> getConfig
  liftIO do
    a <- async do
      threadDelay (delay * 1000)
      runLspT env do
        vf <- getVirtualFile nuri
        args <- liftIO (readTVarIO (srvArgs srv))
        forM_ vf \f -> do
          ds <- liftIO (libraryDiagnostics args file (indexText (virtualFileText f)))
          publish (fromNormalizedUri nuri) (Just (virtualFileVersion f)) ds
    previous <- atomically (stateTVar (srvLibraryChecks srv) \checks -> (M.lookup nuri checks, M.insert nuri a checks))
    mapM_ cancel previous

closed :: Server -> Uri -> Lsp ()
closed srv uri = do
  let nuri = toNormalizedUri uri
  file <- documentFile srv uri
  liftIO do
    running <- atomically (stateTVar (srvChecks srv) \checks -> (M.lookup nuri checks, M.delete nuri checks))
    library <- atomically (stateTVar (srvLibraryChecks srv) \checks -> (M.lookup nuri checks, M.delete nuri checks))
    jobs <- atomically (swapTVar (srvJobs srv) M.empty)
    mapM_ cancel running
    mapM_ cancel library
    mapM_ cancel jobs
    atomically do
      modifyTVar' (srvSnapshots srv) (M.delete nuri)
      modifyTVar' (srvGoalInfo srv) (M.delete nuri)
      modifyTVar' (srvGood srv) (M.delete nuri)
      modifyTVar' (srvEdits srv) (M.delete nuri)
      modifyTVar' (srvFiles srv) (M.delete nuri)
      modifyTVar' (srvDeadlines srv) (M.delete nuri)
      modifyTVar' (srvProbes srv) (M.filterWithKey \(u, _, _) _ -> u /= nuri)
    mapM_ (forget (srvSession srv)) file
  publish uri Nothing []

-- | Checks a document, and shows the progress and the results of the check from
--   the given time on, when the edits have paused.
check :: Server -> NormalizedUri -> UTCTime -> Lsp ()
check srv nuri settled = do
  let uri = fromNormalizedUri nuri
  vf <- getVirtualFile nuri
  own <- documentFile srv uri
  forM_ ((,) <$> vf <*> own) \(f, file) -> do
    let text = virtualFileText f
        version = virtualFileVersion f
    previous <- liftIO (M.lookup nuri <$> readTVarIO (srvSnapshots srv))
    env <- getLspEnv
    let showProgress = runLspT env (progressiveHighlighting srv nuri (indexText text))
    args <- agdaArguments <$> getConfig
    messages <- liftIO newTQueueIO
    let run = reportingProgress (srvSession srv) file (atomically . writeTQueue messages) (synchronous (checkText (srvSession srv) (srvSites srv) args file version text previous))
    result <- liftIO $ withAsync run \running -> do
      waitUntil settled
      runLspT env $ withIndefiniteProgress ("Checking " <> T.pack (takeFileName file)) Nothing NotCancellable \update -> do
        let progress fields = runLspT env (sendNotification (SMethod_CustomMethod (Proxy :: Proxy "agda/progress")) (J.object (["uri" .= uri, "version" .= version] <> fields)))
            follow = do
              next <- atomically ((Just <$> readTQueue messages) `orElse` (Nothing <$ waitCatchSTM running))
              forM_ next \message -> do
                runLspT env (update (T.strip message))
                progress ["message" .= message]
                follow
        liftIO $ (`finally` progress ["done" .= True]) case previous of
          Nothing -> withAsync showProgress (const follow)
          Just _ -> follow
        liftIO (wait running)
    liftIO (atomically (modifyTVar' (srvPartial srv) (M.delete nuri)))
    good <- liftIO (M.lookup nuri <$> readTVarIO (srvGood srv))
    case result of
      Left e -> publish uri (Just version) [internalError e]
      Right (checked, info) -> do
        assembled <- case good of
          Just g | not (snapLoaded checked) -> do
            moved <- liftIO (movedTo srv nuri version text g)
            pure (withLastGood moved checked)
          _ -> pure checked
        snap <- liftIO (evaluate (force assembled))
        info' <- liftIO (evaluate (force info))
        superseded <- liftIO $ atomically do
          stored <- M.lookup nuri <$> readTVar (srvSnapshots srv)
          let newer = maybe False ((> version) . snapVersion) stored
          unless newer do
            when (snapLoaded snap) (modifyTVar' (srvGood srv) (M.insert nuri snap))
            modifyTVar' (srvSnapshots srv) (M.insert nuri snap)
            modifyTVar' (srvGoalInfo srv) (M.insert nuri info')
            modifyTVar' (srvProbes srv) (M.filterWithKey \(u, v, _) _ -> u /= nuri || v >= version)
          pure newer
        unless superseded $ publish uri (Just version) (map (diagnostic snap) (snapDiagnostics snap))
        sendNotification (SMethod_CustomMethod (Proxy :: Proxy "agda/checked")) (J.object ["uri" .= uri, "version" .= version, "loaded" .= snapLoaded snap])
        refreshTokens
        let ti = snapText snap
            questionMarks = [Edit (goalFrom g) (goalTo g) "{! !}" | g <- snapGoals snap, sliceOffsets ti (goalFrom g) (goalTo g) == "?"]
        current <- fmap virtualFileVersion <$> getVirtualFile nuri
        onLoad <- cfgOnLoad <$> getConfig
        unless (null questionMarks || current /= Just version) $
          applyEdits uri version ti "Goals" questionMarks \applied -> when (applied && onLoad) (holesWritten srv nuri version)
  where
    internalError e =
      Diagnostic (Range (Position 0 0) (Position 0 0)) (Just DiagnosticSeverity_Error) Nothing Nothing (Just "agda") ("agda-lsp: internal error: " <> T.pack (displayException e)) Nothing Nothing Nothing

checkText :: Session -> SiteIndex -> [String] -> FilePath -> Int32 -> T.Text -> Maybe Snapshot -> IO (Snapshot, J.Value)
checkText session sites args file version text previous = inDocument session file do
  _ <- takeHighlighting session
  r <- loadText args file text
  case r of
    Right result -> do
      _ <- takeResponses session
      _ <- runInteractionCommand file (Cmd_metas Simplified)
      rs <- takeResponses session
      encoded <- encodeDisplayed sites id rs
      printed <- goalsPrinted sites id rs
      metas <- metasPrinted sites id file rs
      let info = case encoded of
            v : _ -> v
            [] -> J.Null
      snap <- takeSnapshot sites file version text result printed metas
      pure (snap, info)
    Left err -> do
      shown <- takeHighlighting session
      snap <- lift (failedSnapshot file version text err shown previous)
      pure (snap, J.Null)

-- | The goals of a goal list, each printed as Agda prints it there.
goalsPrinted :: SiteIndex -> (Segment -> Segment) -> [Response] -> CommandM (M.Map Int Printed)
goalsPrinted sites adjust rs = lift do
  modules <- moduleFiles
  docs <- concat <$> forM [i | Resp_DisplayInfo i <- rs] \i -> goalDocs i `catchError` \_ -> pure []
  kinds <- siteKinds sites (map snd docs) `catchError` \_ -> pure M.empty
  pure (M.fromList [(n, Printed (T.pack (render d)) (map adjust (segmentsOf modules kinds d))) | (n, d) <- docs])

metasPrinted :: SiteIndex -> (Segment -> Segment) -> FilePath -> [Response] -> CommandM [Meta]
metasPrinted sites adjust file rs = lift do
  modules <- moduleFiles
  docs <- concat <$> forM [i | Resp_DisplayInfo i <- rs] \i -> metaDocs i `catchError` \_ -> pure []
  kinds <- siteKinds sites [d | (_, _, _, d) <- docs] `catchError` \_ -> pure M.empty
  pure [Meta name (offsetsIn file r) typed (Printed (T.pack (render d)) (map adjust (segmentsOf modules kinds d))) | (name, r, typed, d) <- docs]

encodeDisplayed :: SiteIndex -> (Segment -> Segment) -> [Response] -> CommandM [J.Value]
encodeDisplayed sites adjust rs = lift do
  modules <- moduleFiles
  forM (filter displayed rs) \r -> do
    v <- encodeTCM r
    case (r, v) of
      (Resp_DisplayInfo info, J.Object o) -> do
        rendered <- (Just <$> displayDoc info) `catchError` \_ -> pure Nothing
        case rendered of
          Just (title, blocks) -> do
            kinds <- siteKinds sites (blockDocs blocks)
            let segments = \case
                  Flow doc -> segmentsOf modules kinds doc
                  Table rows -> [tableSegment [[segmentsOf modules kinds name, segmentsOf modules kinds separator, segmentsOf modules kinds rest] | (name, separator, rest) <- rows]]
            pure (J.Object (KM.insert "rendered" (J.object ["title" .= title, "segments" .= map adjust (concatMap segments blocks)]) o))
          Nothing -> pure v
      _ -> pure v
  where
    displayed = \case
      Resp_DisplayInfo {} -> True
      Resp_RunningInfo {} -> True
      Resp_Mimer {} -> True
      _ -> False

progressiveHighlighting :: Server -> NormalizedUri -> TextIndex -> Lsp ()
progressiveHighlighting srv nuri ti = go 0
  where
    go shown = do
      liftIO (threadDelay 500000)
      info <- liftIO (peekHighlighting (srvSession srv))
      let toks = highlighting M.empty info
      if IM.size toks > shown
        then do
          liftIO (atomically (modifyTVar' (srvPartial srv) (M.insert nuri (ti, toks))))
          refreshTokens
          go (IM.size toks)
        else go shown

publish :: Uri -> Maybe Int32 -> [Diagnostic] -> Lsp ()
publish uri version ds = sendNotification SMethod_TextDocumentPublishDiagnostics (PublishDiagnosticsParams uri version ds)

refreshTokens :: Lsp ()
refreshTokens = do
  caps <- getClientCapabilities
  when (caps ^? L.workspace . _Just . L.semanticTokens . _Just . L.refreshSupport . _Just == Just True) $
    void (sendRequest SMethod_WorkspaceSemanticTokensRefresh Nothing (const (pure ())))

diagnostic :: Snapshot -> Diag -> Diagnostic
diagnostic s = diagnosticIn (snapText s)

-- | The document's snapshot for its current text. While a check of the
--   document is pending this waits for it a little, and then, like after an
--   aborted or failed check, gives the last snapshot moved onto the current
--   text; before the first check of the document ends there is none, so it
--   waits for that check, as clients ask for some things, such as the
--   outline, only once per text.
fromSnapshot :: Server -> Uri -> (Maybe Snapshot -> Lsp ()) -> Lsp ()
fromSnapshot srv uri k = do
  let nuri = toNormalizedUri uri
  vf <- getVirtualFile nuri
  let wanted = virtualFileVersion <$> vf
      ready snaps checks = case (M.lookup nuri snaps, wanted) of
        (Just s, Just v) | snapVersion s >= v -> Just (Just s)
        (Just s, Nothing) -> Just (Just s)
        (found, _) | not (M.member nuri checks) -> Just found
        _ -> Nothing
      current = traverse \s -> case vf of
        Just f | snapVersion s < virtualFileVersion f -> liftIO (movedTo srv nuri (virtualFileVersion f) (virtualFileText f) s)
        _ -> pure s
  now <- liftIO (ready <$> readTVarIO (srvSnapshots srv) <*> readTVarIO (srvChecks srv))
  case now of
    Just found -> k =<< current found
    Nothing -> inBackground do
      deadline <- liftIO (M.lookup nuri <$> readTVarIO (srvDeadlines srv))
      earlier <- liftIO (M.member nuri <$> readTVarIO (srvSnapshots srv))
      wait <- liftIO (maybe (pure 0) (\d -> diffUTCTime d <$> getCurrentTime) deadline)
      let limit = if earlier then max 0 (round (wait * 1000000)) else -1
      found <- liftIO . timeout limit . atomically $ do
        r <- ready <$> readTVar (srvSnapshots srv) <*> readTVar (srvChecks srv)
        maybe retry pure r
      stored <- liftIO (M.lookup nuri <$> readTVarIO (srvSnapshots srv))
      k =<< current (fromMaybe stored found)

-- | A snapshot moved onto a later version of its document's text, through
--   the edits made since, or by comparing the texts when those are not
--   known.
movedTo :: Server -> NormalizedUri -> Int32 -> T.Text -> Snapshot -> IO Snapshot
movedTo srv nuri version text s = do
  move <- moveSince srv nuri version text s
  pure (remapSnapshot move version text s)

moveSince :: Server -> NormalizedUri -> Int32 -> T.Text -> Snapshot -> IO Move
moveSince srv nuri version text s = do
  edits <- M.lookup nuri <$> readTVarIO (srvEdits srv)
  let chain from = \case
        _ | from == version -> Just mempty
        (a, b, m) : rest | a == from, b <= version -> andThen m <$> chain b rest
        _ -> Nothing
      consistent e = edVersion e /= version || edText e == text
      tracked = do
        e <- edits
        if consistent e then chain (snapVersion s) (dropWhile (\(a, _, _) -> a /= snapVersion s) (reverse (edMoves e))) else Nothing
  pure (fromMaybe (fst (remapping (indexedText (snapText s)) (agdaText text))) tracked)

stateSnapshot :: Server -> NormalizedUri -> Lsp (Maybe Snapshot)
stateSnapshot srv nuri = liftIO (M.lookup nuri <$> readTVarIO (srvGood srv))

stateMove :: Server -> NormalizedUri -> FilePath -> Lsp (Segment -> Segment)
stateMove srv nuri file = do
  vf <- getVirtualFile nuri
  checked <- stateSnapshot srv nuri
  case (vf, checked) of
    (Just f, Just s) | snapVersion s < virtualFileVersion f -> do
      move <- liftIO (moveSince srv nuri (virtualFileVersion f) (virtualFileText f) s)
      pure (moveSegment file (moveStart move))
    _ -> pure id

anySnapshot :: Server -> Uri -> (Maybe Snapshot -> Lsp ()) -> Lsp ()
anySnapshot srv uri k = do
  found <- liftIO (M.lookup (toNormalizedUri uri) <$> readTVarIO (srvSnapshots srv))
  maybe (fromSnapshot srv uri k) (k . Just) found

inBackground :: Lsp () -> Lsp ()
inBackground act = do
  env <- getLspEnv
  void (liftIO (forkIO (runLspT env act)))

-- | The type of the name at an offset, outside the goals.
typeUnder :: Server -> Uri -> Snapshot -> Int -> Lsp (Maybe Printed)
typeUnder srv uri s off = case tokenAt s off of
  Just t | Nothing <- goalAt s off -> case (tokDef t >>= (`M.lookup` snapNames s), tokAspect t) of
    (Just n, _) -> Just <$> liftIO (nameType s n)
    (Nothing, Just (Asp.Name (Just Asp.Bound) _)) -> variableType srv uri s t
    _ -> pure Nothing
  _ -> pure Nothing

variableType :: Server -> Uri -> Snapshot -> Token -> Lsp (Maybe Printed)
variableType srv uri s t = liftIO (boundType s t) >>= maybe (probeType srv uri s t) (pure . Just)

probeType :: Server -> Uri -> Snapshot -> Token -> Lsp (Maybe Printed)
probeType srv uri s t = documentFile srv uri >>= \own -> case (own, tokDef t) of
  (Just file, Just site) -> do
    let name = sliceOffsets (snapText s) (tokFrom t) (tokTo t)
        uses = [u | u <- IM.elems (snapTokens s), tokDef u == Just site, not (tokHere u)]
        key u = (toNormalizedUri uri, snapVersion s, tokFrom u)
    probes <- liftIO (readTVarIO (srvProbes srv))
    pending <- liftIO (M.member (toNormalizedUri uri) <$> readTVarIO (srvChecks srv))
    case if tokHere t then take 1 uses else [t] of
      u : _
        | Just ty <- M.lookup (key u) probes -> pure ty
        | not pending -> do
        args <- agdaArguments <$> getConfig
        let text = indexedText (snapText s)
        found <- liftIO . latest srv "probe" . synchronous . inDocument (srvSession srv) file . localStateCommandM $ do
          r <- loadText args file (T.take (tokFrom u - 1) text <> "{! " <> name <> " !}" <> T.drop (tokTo u - 1) text)
          let typeAt = lift do
                ips <- getInteractionPoints
                hits <- fmap concat . forM ips $ \ii -> do
                  ip <- lookupInteractionPoint ii
                  pure [ii | Just (from, _) <- [offsetsIn file (ipRange ip)], from == tokFrom u]
                case hits of
                  ii : _ -> contextType (srvSites srv) file ii (dsPos site) name
                  [] -> pure Nothing
          case r of
            Right _ -> typeAt
            Left (TypeError _ atError _) -> lift (putTC atError) >> typeAt
            Left _ -> pure Nothing
        case found of
          Nothing -> pure Nothing
          Just outcome -> do
            let ty = either (\(_ :: SomeException) -> Nothing) id outcome
            liftIO (atomically (modifyTVar' (srvProbes srv) (M.insert (key u) ty)))
            pure ty
      _ -> pure Nothing
  _ -> pure Nothing

data Part = Code [Piece] | Rows [[[Piece]]] | Prose T.Text

data Piece = Plain T.Text | Typed Printed | Named (Maybe Asp.Aspect) (Maybe (FilePath, Int, T.Text)) T.Text

hoverParts :: Snapshot -> Maybe Printed -> Int -> Maybe (Range, [Part])
hoverParts s ty off = case goalAt s off of
  Just g ->
    Just
      ( rangeOfOffsets (snapText s) (goalFrom g) (goalTo g)
      , Prose ("**Goal** ?" <> T.pack (show (goalId g)))
          : Code [Typed (goalType g)]
          : [Rows [[[Plain x], [Plain ":"], [Typed ty]] | (x, ty) <- reverse (goalContext' g)] | not (null (goalContext' g))]
      )
  Nothing -> case (named, metasAt s off) of
    (Just (range, parts), metas) -> Just (range, parts <> metaParts (map fst metas))
    (Nothing, metas@((_, (from, to)) : _)) -> Just (rangeOfOffsets (snapText s) from to, metaParts (map fst metas))
    (Nothing, []) -> Nothing
  where
    named = do
      t <- tokenAt s off
      let name = sliceOffsets (snapText s) (tokFrom t) (tokTo t)
          noteText = [Prose (tokNote t) | not (T.null (tokNote t))]
          linked known = do
            site <- tokDef t
            file <- known <|> dsFile site
            Just (file, dsPos site, dsModule site)
          nameText = case tokDef t >>= (`M.lookup` snapNames s) of
            Just n -> [Code [Named (tokAspect t) (linked (niFile n)) (niQualified n), Plain " : ", Typed (fromMaybe (Printed "" []) ty)], Prose ("*" <> niKind n <> "*")]
            Nothing -> case tokAspect t of
              Just (Asp.Name (Just Asp.Bound) _)
                | Just bound <- ty -> [Code [Named (tokAspect t) (linked Nothing) name, Plain " : ", Typed bound], Prose "*bound variable*"]
              Just (Asp.Name (Just k) _) -> [Prose ("*" <> nameKindLabel k <> "*")]
              Just Asp.Keyword | "{-#" `T.isSuffixOf` T.stripEnd (sliceOffsets (snapText s) 1 (tokFrom t)) -> [Prose "*pragma*"]
              aspect -> [Prose ("*" <> label <> "*") | Just label <- [aspect >>= aspectLabel]]
          parts = nameText <> noteText
      if null parts then Nothing else Just (rangeOfOffsets (snapText s) (tokFrom t) (tokTo t), parts)

metasAt :: Snapshot -> Int -> [(Meta, (Int, Int))]
metasAt s off = sortOn (\(_, (from, to)) -> to - from) [(m, (from, to)) | m <- snapMetas s, Just (from, to) <- [metaRange m], from <= off, off < max to (from + 1)]

metaParts :: [Meta] -> [Part]
metaParts = \case
  [] -> []
  metas ->
    Prose (if length metas == 1 then "**Unsolved meta**" else "**Unsolved metas**")
      : [Rows [[[Plain (metaName m)], [Plain ":"], [Typed (metaPrinted m)]] | m <- typed] | not (null typed)]
        <> [Code [Typed (metaPrinted m)] | m <- metas, not (metaTyped m)]
    where
      typed = filter metaTyped metas

hoverAt :: Snapshot -> Maybe Printed -> Int -> Maybe Hover
hoverAt s ty off = do
  (range, parts) <- hoverParts s ty off
  let markdown = \case
        Prose t -> t
        Code pieces -> code (T.concat (map pieceText pieces))
        Rows rows ->
          let cells = map (map (T.concat . map pieceText)) rows
              widths = map (maximum . map T.length) (transpose (map init cells))
              row cs = T.intercalate " " (zipWith (\w c -> T.justifyLeft w ' ' c) widths (init cs) <> [indented (sum widths + length widths) (last cs)])
           in code (T.intercalate "\n" (map row cells))
      code t = "```agda\n" <> t <> "\n```"
      indented n = T.intercalate ("\n" <> T.replicate n " ") . T.splitOn "\n"
      pieceText = \case
        Plain t -> t
        Typed p -> printedText p
        Named _ _ t -> t
  Just (Hover (InL (MarkupContent MarkupKind_Markdown (T.intercalate "\n\n" (map markdown parts)))) (Just range))

richHover :: Snapshot -> Maybe Printed -> Int -> J.Value
richHover s ty off = case hoverParts s ty off of
  Nothing -> J.Null
  Just (range, parts) ->
    J.object
      [ "range" .= range
      , "parts"
          .= [ case part of
                 Prose t -> J.object ["text" .= t]
                 Code pieces -> J.object ["code" .= concatMap segments pieces]
                 Rows rows -> J.object ["rows" .= map (map (concatMap segments)) rows]
             | part <- parts
             ]
      ]
  where
    named = M.fromListWith (\_ a -> a) [(niQualified n, (file, dsPos d, dsModule d)) | (d, n) <- M.toList (snapNames s), Just file <- [niFile n <|> dsFile d]]
    links m = ((\(file, off) -> (file, off, m)) <$> M.lookup m (snapModuleSites s)) <|> M.lookup m named <|> fileModules (snapModuleFiles s) m
    segments = \case
      Plain t -> [plainSegment t]
      Typed (Printed t []) -> [plainSegment t]
      Typed p -> printedSegments p
      Named aspect definition t -> nameSegments links aspect definition t

aspectLabel :: Asp.Aspect -> Maybe T.Text
aspectLabel = \case
  Asp.Comment -> Just "comment"
  Asp.Keyword -> Just "keyword"
  Asp.String -> Just "string"
  Asp.Number -> Just "number"
  Asp.Hole -> Just "hole"
  Asp.Symbol -> Just "symbol"
  Asp.PrimitiveType -> Just "primitive type"
  Asp.Name Nothing _ -> Just "name"
  Asp.Name (Just k) _ -> Just (nameKindLabel k)
  Asp.Pragma -> Just "pragma"
  Asp.Background -> Nothing
  Asp.Markup -> Nothing
  other -> Compat.aspectLabel other

nameKindLabel :: Asp.NameKind -> T.Text
nameKindLabel = \case
  Asp.Bound -> "bound variable"
  Asp.Generalizable -> "generalizable variable"
  Asp.Constructor _ -> "constructor"
  Asp.Datatype -> "data"
  Asp.Field -> "field"
  Asp.Function -> "function"
  Asp.Module -> "module"
  Asp.Postulate -> "postulate"
  Asp.Primitive -> "primitive"
  Asp.Record -> "record"
  Asp.Argument -> "named argument"
  Asp.Macro -> "macro"

-- | Where a name that a snapshot refers to is defined, in the current text
--   of its file.
definitionLocation :: Server -> Snapshot -> DefSite -> Lsp (Maybe Location)
definitionLocation srv s site = do
  let info = M.lookup site (snapNames s)
      file = maybe (dsFile site) Just (info >>= niFile)
  siteLocation srv (niQualified <$> info) (file == Just (snapFile s)) site {dsFile = file}

-- | The location of a binding site. Sites in the requesting document are
--   already in its current text. Sites in other files come from interfaces,
--   which Agda builds from the files on disk: when such a file is open, the
--   name is looked up in its own snapshot, or else the offset is moved from
--   the text on disk to the editor's text.
siteLocation :: Server -> Maybe T.Text -> Bool -> DefSite -> Lsp (Maybe Location)
siteLocation srv qualified own site = case dsFile site of
  Nothing -> pure Nothing
  Just file -> do
    uri <- fileUri srv file
    let nuri = toNormalizedUri uri
        at ti off = let p = offsetToPosition ti off in Location uri (Range p p)
    vf <- getVirtualFile nuri
    stored <- liftIO (M.lookup nuri <$> readTVarIO (srvSnapshots srv))
    disk <- liftIO do
      exists <- doesFileExist file
      if exists then fmap indexText <$> readSourceText file else pure Nothing
    case vf of
      Nothing -> pure (flip at (dsPos site) <$> disk)
      Just f -> do
        let current = indexText (virtualFileText f)
        named <- case (qualified, stored) of
          (Just q, Just t) | not own -> do
            moved <- liftIO (movedTo srv nuri (virtualFileVersion f) (virtualFileText f) t)
            pure (listToMaybe [dsPos d | (d, n) <- M.toList (snapNames moved), niQualified n == q, dsModule d == dsModule site])
          _ -> pure Nothing
        pure . Just . at current $ case (own, named, disk) of
          (True, _, _) -> dsPos site
          (_, Just off, _) -> off
          (_, _, Just d)
            | indexedText d /= indexedText current
            , Just off <- moveStart (fst (remapping (indexedText d) (indexedText current))) (dsPos site) ->
                off
          _ -> dsPos site

-- | Folds of the declarations Agda parsed, at every level, and of comments
--   spanning lines.
foldingRanges :: Snapshot -> [FoldingRange]
foldingRanges s =
  [ FoldingRange (fromIntegral l1) Nothing (fromIntegral l2) Nothing kind Nothing
  | ((l1, l2), kind) <- M.toList (M.fromList (declarations <> comments))
  , l2 > l1
  ]
  where
    ti = snapText s
    lineOf off = case offsetToPosition ti off of Position l _ -> fromIntegral l :: Int
    lines' (from, to) = (lineOf from, lineOf (max from (to - 1)))
    declarations = [(lines' d, Nothing) | d <- snapDeclarations s]
    comments = [(lines' (tokFrom t, tokTo t), Just FoldingRangeKind_Comment) | t <- IM.elems (snapTokens s), tokAspect t == Just Asp.Comment]

-- | Whether other modules cannot refer to a name of a snapshot.
usedOnlyHere :: Snapshot -> Token -> DefSite -> Bool
usedOnlyHere s t site = isJust (definedAt site (snapText s) (snapTokens s)) && (bound || maybe False (Set.notMember (dsModule site, dsPos site)) (snapExported s))
  where
    bound = case tokAspect t of
      Just (Asp.Name (Just Asp.Bound) _) -> True
      _ -> False

documentSymbol :: Snapshot -> Symbol -> IO DocumentSymbol
documentSymbol s sym = do
  ty <- now (symType sym)
  children <- mapM (documentSymbol s) (symChildren sym)
  pure
    ( DocumentSymbol
        (symName sym)
        (if T.null ty then Nothing else Just ty)
        (symbolKind (symKind sym))
        Nothing
        Nothing
        r
        r
        (if null children then Nothing else Just children)
    )
  where
    r = rangeOfOffsets (snapText s) (symFrom sym) (symTo sym)

symbolKind :: T.Text -> SymbolKind
symbolKind = \case
      "data" -> SymbolKind_Enum
      "record" -> SymbolKind_Struct
      "constructor" -> SymbolKind_EnumMember
      "field" -> SymbolKind_Field
      "postulate" -> SymbolKind_Constant
      "module" -> SymbolKind_Module
      _ -> SymbolKind_Function

blankItem :: T.Text -> CompletionItem
blankItem label = CompletionItem label Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing

keywordItems :: [T.Text] -> [CompletionItem]
keywordItems ks = [blankItem k & L.kind ?~ CompletionItemKind_Keyword | k <- ks]

-- | What is typed before an offset: the text since the last space, and the
--   tokens before it, or none if that text cannot be split into tokens.
data Cursor = Cursor T.Text [AT.Token] T.Text

cursorAt :: FilePath -> TextIndex -> Int -> IO Cursor
cursorAt file ti offset = do
  let before = T.take (offset - 1) (indexedText ti)
      part = T.takeWhileEnd (not . isSpace) before
      preceding = T.dropEnd (T.length part) before
  fp <- FileName.absolute file
  (lexed, _) <- runPMIO (Compat.parseTokens False (P.mkRangeFile fp Nothing) (T.unpack preceding))
  pure (Cursor part (either (const []) (filter (not . eof) . fst . fst) lexed) preceding)
  where
    eof = \case
      AT.TokEOF {} -> True
      _ -> False

importedPrefix :: Cursor -> Maybe T.Text
importedPrefix (Cursor part tokens preceding) = case reverse tokens of
  AT.TokKeyword AT.KwImport i : _ | T.all isSpace (T.drop (fromIntegral (P.posPos (P.iEnd i)) - 1) preceding) -> Just part
  _ -> Nothing

-- | Where the lines typed so far start, the last one with the part being
--   typed if nothing comes before that.
cursorLines :: Cursor -> LineStarts
cursorLines (Cursor _ tokens preceding)
  | T.all isSpace line = lineStarts tokens <> [(T.length preceding + 1, T.length line + 1)]
  | otherwise = lineStarts tokens
  where
    line = T.takeWhileEnd (/= '\n') preceding

moduleItems :: [FilePath] -> T.Text -> IO [CompletionItem]
moduleItems dirs prefix = do
  let qualifier = map T.unpack (init (T.splitOn "." prefix))
  found <- forM dirs \dir -> do
    let here = foldl (</>) dir qualifier
    entries <- either (const []) id <$> (try (listDirectory here) :: IO (Either IOException [FilePath]))
    forM [e | e <- entries, not ("." `isPrefixOf` e), e /= "_build"] \e -> do
      isDir <- doesDirectoryExist (here </> e)
      pure case [take (length e - length ext) e | ext <- Compat.sourceExtensions, ext `isSuffixOf` e] of
        name : _ | not isDir -> [(T.pack name, True)]
        _ | isDir, '.' `notElem` e -> [(T.pack e, False)]
        _ -> []
  pure
    [ blankItem name & L.kind ?~ CompletionItemKind_Module & L.detail ?~ (if isModule then "module" else "directory of modules")
    | (name, isModule) <- M.toList (M.fromListWith (||) (concat (concat found)))
    , not (T.null name)
    ]

completions :: [T.Text] -> Snapshot -> LineStarts -> Position -> IO [CompletionItem]
completions ks s starts pos = do
  scope <- scopeBefore s starts offset
  qualified <- maybe (pure Nothing) (uncurry namesUnder) ((,) <$> qualifier <*> scope)
  case qualified of
    Just names -> pure (map completionItem names)
    Nothing -> do
      variables <- variablesAt s scope offset
      pure (keywordItems ks <> maybe defined (map completionItem . unqualifiedNames) scope <> map variableItem variables)
  where
    ti = snapText s
    offset = positionToOffset ti pos
    Position l _ = pos
    before = sliceOffsets ti (positionToOffset ti (Position l 0)) offset
    word = T.dropWhile (== '.') (T.takeWhileEnd (\ch -> ch /= ' ' && ch `notElem` ("(){}[];@\"" :: String)) before)
    qualifier = if "." `T.isInfixOf` word then Just (T.dropWhileEnd (/= '.') word & T.dropEnd 1) else Nothing
    variableItem (x, ty) = blankItem x & L.kind ?~ CompletionItemKind_Variable & L.detail .~ ty
    defined =
      [ blankItem x & L.kind ?~ CompletionItemKind_Function
      | x <- S.toList (S.fromList [sliceOffsets ti (tokFrom t) (tokTo t) | t <- IM.elems (snapTokens s), tokHere t, Just (Asp.Name (Just k) _) <- [tokAspect t], k /= Asp.Bound])
      ]

completionItem :: Entry -> CompletionItem
completionItem e = blankItem (entryName e) & L.kind ?~ kind & L.detail ?~ (entryKind e <> " " <> entryQualified e)
  where
    kind = case entryKind e of
      "constructor" -> CompletionItemKind_EnumMember
      "field" -> CompletionItemKind_Field
      "data" -> CompletionItemKind_Enum
      "record" -> CompletionItemKind_Struct
      "module" -> CompletionItemKind_Module
      "postulate" -> CompletionItemKind_Constant
      _ -> CompletionItemKind_Function

legend :: SemanticTokensLegend
legend =
  SemanticTokensLegend
    (defaultSemanticTokensLegend ^. L.tokenTypes)
    (defaultSemanticTokensLegend ^. L.tokenModifiers <> ["postulate", "primitive", "coinductive", "generalizable"])

semanticTokens :: TextIndex -> IM.IntMap Token -> SemanticTokens
semanticTokens ti toks = either (const (SemanticTokens Nothing [])) id (makeSemanticTokens legend absolute)
  where
    absolute =
      sortOn
        (\t -> (t ^. L.line, t ^. L.startChar))
        [ SemanticTokenAbsolute l c len ty mods
        | t <- IM.elems toks
        , Just ty <- [tokenType t]
        , let mods =
                [SemanticTokenModifiers_Declaration | tokHere t]
                  <> [SemanticTokenModifiers_DefaultLibrary | isBuiltin t]
                  <> map SemanticTokenModifiers_Custom (agdaModifiers t)
        , (l, c, len) <- pieces (tokFrom t) (tokTo t)
        , len > 0
        ]
    pieces from to =
      let Position l1 c1 = offsetToPosition ti from
          Position l2 c2 = offsetToPosition ti to
          width l = fromIntegral (utf16Length (lineText ti (fromIntegral l)))
       in if l1 == l2
            then [(l1, c1, c2 - c1)]
            else (l1, c1, width l1 - c1) : [(l, 0, width l) | l <- [l1 + 1 .. l2 - 1]] <> [(l2, 0, c2)]
    agdaModifiers = AgdaLsp.Aspect.agdaModifiers . tokAspect
    isBuiltin = AgdaLsp.Aspect.isBuiltin . tokAspect
    tokenType = AgdaLsp.Aspect.tokenType . tokAspect

decorations :: Snapshot -> [J.Value]
decorations s =
  [ J.object ["kind" .= T.pack (show o), "range" .= rangeOfOffsets ti (tokFrom t) (tokTo t)]
  | t <- IM.elems (snapTokens s)
  , o <- S.toList (tokOther t)
  , o `notElem` [Asp.Error, Asp.ErrorWarning, Asp.TypeChecks]
  ]
    <> [J.object ["kind" .= ("Hole" :: T.Text), "range" .= rangeOfOffsets ti from to] | (from, to) <- holes]
  where
    ti = snapText s
    holes
      | (snapLoaded s || snapLastGood s) = [(goalFrom g, goalTo g) | g <- snapGoals s]
      | otherwise = [(tokFrom t, tokTo t) | t <- IM.elems (snapTokens s), tokAspect t == Just Asp.Hole]

runParams :: J.Value -> J.Parser (Uri, Maybe Position, Request)
runParams = J.withObject "agda.run" \o -> do
  uri <- o J..: "uri"
  pos <- o J..:? "position"
  cmd <- o J..: "command"
  rw <- maybe Simplified rewriteOf <$> o J..:? "rewrite"
  cm <- maybe DefaultCompute computeModeOf <$> o J..:? "computeMode"
  expr <- o J..:? "expr"
  backend <- o J..:? "backend"
  flag <- fromMaybe False <$> o J..:? "flag"
  pure (uri, pos, Request cmd rw cm expr backend flag)

rewriteOf :: T.Text -> Rewrite
rewriteOf = \case
  "AsIs" -> AsIs
  "Instantiated" -> Instantiated
  "HeadNormal" -> HeadNormal
  "Normalised" -> Normalised
  _ -> Simplified

computeModeOf :: T.Text -> ComputeMode
computeModeOf = \case
  "HeadCompute" -> HeadCompute
  "IgnoreAbstract" -> IgnoreAbstract
  "UseShowInstance" -> UseShowInstance
  _ -> DefaultCompute

-- | The extent of an interaction point's clause without its where
--   declarations, which case split does not print again.
clauseOffsets :: FilePath -> IPClause -> Maybe (Int, Int)
clauseOffsets file = \case
  IPClause {ipcClause = c} -> offsetsIn file (P.fuseRange (A.clauseLHS c) (A.clauseRHS c))
  IPNoClause -> Nothing

-- | The solutions of solve and auto, which are given to their goals as
--   the Emacs mode does, so that Agda decides on parentheses.
solutions :: [Response] -> [(Int, T.Text)]
solutions rs =
  [(n, T.pack (prettyShow e)) | Resp_SolveAll sols <- rs, (InteractionId n, e) <- sols]
    <> [(n, T.pack str) | Resp_Mimer (InteractionId n) (Just str) <- rs]

differsFromDisk :: FilePath -> T.Text -> IO Bool
differsFromDisk file text = do
  disk <- try (readSourceText file) :: IO (Either IOException (Maybe T.Text))
  pure case disk of
    Right (Just t) -> agdaText t /= text
    _ -> True

data Ran = Ran (Either T.Text ()) [Response] [J.Value] (Maybe (Int, Int)) (M.Map Int T.Text)

-- | Runs a command and gives what then remains to be done: to make its edits
--   and to display its result. Only the first part can be cancelled, since
--   the editor may already have made an edit that it was sent.
runCommand :: Server -> Uri -> Maybe Position -> Request -> Lsp (Lsp J.Value)
runCommand srv uri pos r = do
  let nuri = toNormalizedUri uri
  own <- documentFile srv uri
  case (lookupCommand (reqCommand r), own) of
    (Nothing, _) -> failure ("unknown command " <> reqCommand r)
    (_, Nothing) -> failure "this document is not a file"
    (Just spec, Just file) -> do
      snap <- checkedSnapshot srv nuri (reqCommand r == "load")
      case snap of
        Nothing -> failure "this document is not open"
        Just Nothing -> do
          onLoad <- cfgOnLoad <$> getConfig
          failure if onLoad then "the document has not been loaded: load it first" else "the check of this document was aborted; edit it or load it again"
        Just (Just s)
          | reqCommand r == "load" -> pure (display (J.object ["kind" .= ("Loaded" :: T.Text), "loaded" .= snapLoaded s]))
          | not (snapLoaded s || snapLastGood s) -> failure "the document has errors and has not been checked successfully yet"
          | otherwise -> do
              let ti = snapText s
                  goal = pos >>= goalAt s . positionToOffset ti
                  input = case goal of
                    Just g -> fromMaybe (holeContents (sliceOffsets ti (goalFrom g) (goalTo g))) (reqExpr r)
                    Nothing -> fromMaybe "" (reqExpr r)
              let compiling = reqCommand r == "compile"
              unsaved <- if compiling then liftIO (differsFromDisk file (indexedText ti)) else pure False
              if
                | csGoal spec && null goal -> failure "there is no goal here: put the cursor in a hole ({! !} or ?)"
                | unsaved -> failure "compiling reads the file from disk: save it first"
                | otherwise -> do
                  let inState = if snapLoaded s then inDocument else inLastGoodState
                      isolated = if compiling then localStateCommandM else id
                  checkedText <- stateSnapshot srv nuri
                  toCurrent <- case checkedText of
                    Just g | snapVersion g /= snapVersion s -> liftIO (moveRange <$> moveSince srv nuri (snapVersion s) (indexedText ti) g)
                    _ -> pure Just
                  adjust <- stateMove srv nuri file
                  let currentRange n ip = maybe (ipRange ip) (rangeAt (ipRange ip) (indexedText ti) . (\g -> (goalFrom g, goalTo g))) (lookupGoal s n)
                  config <- getConfig
                  outcome <- liftIO . try . inState (srvSession srv) file $ do
                    shownArguments config file
                    _ <- takeResponses (srvSession srv)
                    (range, clause) <- case goal of
                      Just g -> lift do
                        ip <- lookupInteractionPoint (InteractionId (goalId g))
                        pure (Just (currentRange (goalId g) ip), clauseOffsets file (ipClause ip) >>= toCurrent)
                      Nothing -> pure (Nothing, Nothing)
                    rewritten <- case (reqCommand r, goal, range) of
                      ("makeCase", Just g, Just rng) -> lift do
                        equations <- rewriteEquations file (indexedText ti) (goalFrom g) `catchError` \_ -> pure []
                        if null equations then pure Nothing else
                          fmap (Resp_MakeCase (InteractionId (goalId g)) Response.Function) <$> rewriteClauses equations (InteractionId (goalId g)) rng (T.unpack input) `catchError` \_ -> pure Nothing
                      _ -> pure Nothing
                    case interactionFor r file ((,) . goalId <$> goal <*> range) input of
                      Left msg -> pure (Ran (Left msg) [] [] Nothing M.empty)
                      Right cmd -> do
                        (ran, rs) <- case rewritten of
                          Just response -> pure (True, [response])
                          Nothing -> (,) <$> isolated (runInteractionCommand file cmd) <*> takeResponses (srvSession srv)
                        encoded <- encodeDisplayed (srvSites srv) adjust rs
                        given <- forM (solutions rs) \(n, e) -> do
                          ip <- lift (lookupInteractionPoint (InteractionId n))
                          _ <- runInteractionCommand file (Cmd_give WithoutForce (InteractionId n) (currentRange n ip) (T.unpack e))
                          takeResponses (srvSession srv)
                        pure (Ran (if ran then Right () else Left "the document is not loaded") (rs <> concat given) encoded clause (M.fromList (solutions rs)))
                  case outcome of
                    Left e
                      | Just AsyncCancelled <- fromException e -> liftIO (throwIO e)
                      | otherwise -> failure ("the command failed: " <> T.pack (displayException (e :: SomeException)))
                    Right (Ran (Left msg) _ _ _ _) -> failure msg
                    Right (Ran (Right ()) responses encoded clause solved) -> pure do
                      let goalOffsets n = (\g -> (goalFrom g, goalTo g)) <$> lookupGoal s n
                          sent n = M.lookup n solved <|> if Just n == (goalId <$> goal) then Just input else Nothing
                          clauseOf n = if Just n == (goalId <$> goal) then clause else Nothing
                          edits = editsOf ti goalOffsets clauseOf sent responses
                      applied <- if null edits then pure False else do
                        answer <- liftIO newEmptyMVar
                        applyEdits uri (snapVersion s) ti (csTitle spec) edits (liftIO . putMVar answer)
                        liftIO (takeMVar answer)
                      onLoad <- cfgOnLoad <$> getConfig
                      when (applied && onLoad) do
                        liftIO . atomically $ do
                          e <- M.lookup nuri <$> readTVar (srvEdits srv)
                          unless (maybe True ((> snapVersion s) . edVersion) e) retry
                        void (schedule srv False nuri)
                      display (J.object (["kind" .= ("Responses" :: T.Text), "command" .= csTitle spec, "name" .= reqCommand r, "goal" .= (goalId <$> goal), "version" .= snapVersion s, "responses" .= encoded, "edited" .= applied] <> [Key.fromText k .= v | (k, v) <- modeOf r]))
  where
    lookupGoal s n = case [g | g <- snapGoals s, goalId g == n] of
      g : _ -> Just g
      [] -> Nothing
    display :: J.Value -> Lsp J.Value
    display v = do
      sendNotification (SMethod_CustomMethod (Proxy :: Proxy "agda/display")) (J.object ["uri" .= uri, "display" .= v])
      pure v
    failure :: T.Text -> Lsp (Lsp J.Value)
    failure msg = pure do
      snap <- storedSnapshot srv uri
      let goal = goalId <$> (snap >>= \s -> pos >>= goalAt s . positionToOffset (snapText s))
      display (J.object ["kind" .= ("Failure" :: T.Text), "message" .= msg, "goal" .= goal])

applyEdits :: Uri -> Int32 -> TextIndex -> T.Text -> [Edit] -> (Bool -> Lsp ()) -> Lsp ()
applyEdits uri version ti label edits done =
  void $
    sendRequest
      SMethod_WorkspaceApplyEdit
      (ApplyWorkspaceEditParams (Just label) (WorkspaceEdit Nothing (Just [InL document]) Nothing))
      (done . either (const False) (^. L.applied))
  where
    document =
      TextDocumentEdit
        (OptionalVersionedTextDocumentIdentifier uri (InL version))
        [InL (TextEdit (rangeOfOffsets ti (editFrom e) (editTo e)) (editText e)) | e <- sortOn (negate . editFrom) edits]

-- | Runs a command on a thread of its own, which cancelling its request or
--   'abort' cancels; then the result is 'AsyncCancelled'.
cancellable :: Server -> LspId m -> Lsp a -> (Either SomeException a -> Lsp ()) -> Lsp ()
cancellable srv rid act k = do
  env <- getLspEnv
  liftIO do
    a <- async (runLspT env act)
    atomically (modifyTVar' (srvCommands srv) (M.insert key (void a)))
    void . forkIO $ do
      outcome <- waitCatch a
      atomically (modifyTVar' (srvCommands srv) (M.delete key))
      runLspT env (k outcome)
  where
    key = case rid of
      IdInt n -> InL n
      IdString t -> InR t

-- | Runs session work as the latest job of its kind: a newer job of the
--   same kind, or a check, cancels it, and then the result is 'Nothing'.
latest :: Server -> T.Text -> IO a -> IO (Maybe a)
latest srv kind act = do
  start <- newEmptyMVar
  a <- async (takeMVar start >> act)
  previous <- atomically (stateTVar (srvJobs srv) \jobs -> (M.lookup kind jobs, M.insert kind (void a) jobs))
  mapM_ cancel previous
  putMVar start ()
  outcome <- waitCatch a
  atomically (modifyTVar' (srvJobs srv) (M.update (\b -> if b == void a then Nothing else Just b) kind))
  case outcome of
    Left e | Just AsyncCancelled <- fromException e -> pure Nothing
    Left e -> throwIO e
    Right x -> pure (Just x)

abort :: Server -> Lsp ()
abort srv = liftIO do
  mapM_ cancel =<< atomically (swapTVar (srvCommands srv) M.empty)
  checks <- atomically (swapTVar (srvChecks srv) M.empty)
  jobs <- atomically (swapTVar (srvJobs srv) M.empty)
  mapM_ cancel jobs
  mapM_ cancel checks

-- | The snapshot of the document's current text, checking it first if it is
--   out of date, or always when asked to; 'Just Nothing' when the check was
--   aborted. A check started here is cancelled together with the caller.
checkedSnapshot :: Server -> NormalizedUri -> Bool -> Lsp (Maybe (Maybe Snapshot))
checkedSnapshot srv nuri always = do
  vf <- getVirtualFile nuri
  forM vf \f -> do
    let version = virtualFileVersion f
    (stored, pending) <- liftIO $ atomically do
      (,) <$> (M.lookup nuri <$> readTVar (srvSnapshots srv)) <*> (M.member nuri <$> readTVar (srvChecks srv))
    onLoad <- cfgOnLoad <$> getConfig
    let upToDate = maybe False ((>= version) . snapVersion) stored
    env <- getLspEnv
    found <- liftIO $ mask \restore -> do
      own <- if not pending && (always || not (upToDate || onLoad)) then Just <$> runLspT env (schedule srv True nuri) else pure Nothing
      let result = atomically do
            checks <- readTVar (srvChecks srv)
            when (M.member nuri checks) retry
            M.lookup nuri <$> readTVar (srvSnapshots srv)
      restore result `onException` forM_ own \a -> cancel a >> dropCheck srv nuri a
    if onLoad
      then forM found \s -> if snapVersion s < version then liftIO (movedTo srv nuri version (virtualFileText f) s) else pure s
      else pure (mfilter ((>= version) . snapVersion) found)

goalsParams :: J.Value -> J.Parser (Uri, Maybe Position, Maybe Rewrite)
goalsParams = J.withObject "agda/goals" \o ->
  (,,) <$> (o J..: "textDocument" >>= (J..: "uri")) <*> o J..:? "position" <*> (fmap rewriteOf <$> o J..:? "rewrite")

goalParams :: J.Value -> J.Parser (Uri, Position, Rewrite)
goalParams = J.withObject "agda/goal" \o ->
  (,,) <$> (o J..: "textDocument" >>= (J..: "uri")) <*> o J..: "position" <*> (maybe Simplified rewriteOf <$> o J..:? "rewrite")

goalsResult :: Maybe Snapshot -> Maybe J.Value -> Maybe Position -> (Bool, Bool) -> J.Value
goalsResult found info pos (checking, outdated) = case found of
  Nothing -> J.object ["goals" .= ([] :: [J.Value]), "current" .= J.Null, "loaded" .= False, "checking" .= checking, "outdated" .= outdated, "unchecked" .= True]
  Just s ->
    J.object
      [ "goals" .= [J.object ["id" .= goalId g, "range" .= rangeOfOffsets (snapText s) (goalFrom g) (goalTo g), "type" .= printedText (goalType g), "segments" .= printedSegments (goalType g)] | g <- snapGoals s]
      , "metas"
          .= [ J.object
                 [ "name" .= metaName m
                 , "typed" .= metaTyped m
                 , "range" .= (uncurry (rangeOfOffsets (snapText s)) <$> metaRange m)
                 , "type" .= printedText (metaPrinted m)
                 , "segments" .= printedSegments (metaPrinted m)
                 ]
             | m <- snapMetas s
             ]
      , "current" .= (goalId <$> (pos >>= goalAt s . positionToOffset (snapText s)))
      , "loaded" .= snapLoaded s
      , "checking" .= checking
      , "outdated" .= outdated
      , "info" .= fromMaybe J.Null info
      , "diagnostics"
          .= [ J.object
                 [ "severity" .= T.pack (show (diagSeverity d))
                 , "message" .= diagMessage d
                 , "range" .= (uncurry (rangeOfOffsets (snapText s)) <$> diagRange d)
                 ]
             | d <- snapDiagnostics s
             ]
      ]

-- | The snapshot of the last check of a document, moved onto its current text.
storedSnapshot :: Server -> Uri -> Lsp (Maybe Snapshot)
storedSnapshot srv uri = do
  let nuri = toNormalizedUri uri
  stored <- liftIO (M.lookup nuri <$> readTVarIO (srvSnapshots srv))
  vf <- getVirtualFile nuri
  forM stored \s -> case vf of
    Just f | snapVersion s < virtualFileVersion f -> liftIO (movedTo srv nuri (virtualFileVersion f) (virtualFileText f) s)
    _ -> pure s

goalDetails :: Server -> Uri -> Position -> Rewrite -> Lsp J.Value
goalDetails srv uri pos rw = do
  snap <- storedSnapshot srv uri
  own <- documentFile srv uri
  case (snap, own) of
    (Just s, Just file)
      | snapLoaded s || snapLastGood s
      , Just g <- goalAt s (positionToOffset (snapText s) pos) -> do
          adjust <- stateMove srv (toNormalizedUri uri) file
          config <- getConfig
          outcome <- liftIO . latest srv "goal" . synchronous . (if snapLoaded s then inDocument else inLastGoodState) (srvSession srv) file $ do
            shownArguments config file
            _ <- takeResponses (srvSession srv)
            let ii = InteractionId (goalId g)
            range <- lift (ipRange <$> lookupInteractionPoint ii)
            _ <- runInteractionCommand file (Cmd_goal_type_context rw ii range "")
            encodeDisplayed (srvSites srv) adjust =<< takeResponses (srvSession srv)
          pure case outcome of
            Nothing -> J.object ["goal" .= goalId g, "pending" .= True]
            Just (Left (e :: SomeException)) -> J.object ["goal" .= goalId g, "error" .= displayException e]
            Just (Right encoded) -> J.object ["goal" .= goalId g, "responses" .= encoded, "rewrite" .= show rw]
    _ -> pure J.Null
