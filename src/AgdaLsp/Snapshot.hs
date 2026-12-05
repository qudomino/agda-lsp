module AgdaLsp.Snapshot
  ( Snapshot (..)
  , Token (..)
  , DefSite (..)
  , NameInfo (..)
  , Goal (..)
  , Diag (..)
  , Severity (..)
  , Symbol (..)
  , Entry (..)
  , takeSnapshot
  , highlighting
  , moduleFiles
  , failedSnapshot
  , tokenAt
  , goalAt
  ) where

import Agda.Interaction.Base (CommandState (..))
import Agda.Interaction.Command (CommandM)
import Agda.Interaction.Highlighting.Range qualified as HR
import Agda.Interaction.Imports (CheckResult, crInterface)
import Agda.Syntax.Abstract.Name qualified as A
import Agda.Syntax.Common (InteractionId (..), unArg)
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.Syntax.Common.Pretty (prettyShow, render)
import Agda.Syntax.Position qualified as P
import Agda.Syntax.Scope.Base
import Agda.TypeChecking.Errors (getAllWarningsOfTCErr, prettyError)
import Agda.TypeChecking.Monad
import Agda.TypeChecking.Pretty (prettyTCM)
import Agda.TypeChecking.Pretty.Warning (getAllWarnings)
import Agda.TypeChecking.Warnings (WhichWarnings (..), classifyWarning)
import Agda.Utils.FileName (filePath)
import Agda.Utils.Maybe.Strict qualified as Strict
import Agda.Interaction.Highlighting.Generate (generateTokenInfoFromSource)
import Agda.Interaction.Highlighting.Precise (HighlightingInfo)
import Agda.Utils.FileName (absolute)
import Control.Monad.IO.Class (liftIO)
import Agda.Utils.RangeMap (toList)
import AgdaLsp.Text
import Control.Monad (forM)
import Control.Monad.Except (catchError)
import Control.Monad.State (gets, lift)
import Data.HashMap.Strict qualified as HMap
import Data.IntMap.Strict qualified as IM
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Int (Int32)

data DefSite = DefSite {dsModule :: T.Text, dsFile :: Maybe FilePath, dsPos :: Int}
  deriving stock (Eq, Ord, Show)

data Token = Token
  { tokFrom :: Int
  , tokTo :: Int
  , tokAspect :: Maybe Asp.Aspect
  , tokOther :: Set.Set Asp.OtherAspect
  , tokNote :: T.Text
  , tokDef :: Maybe DefSite
  , tokHere :: Bool
  }

data NameInfo = NameInfo
  { niName :: T.Text
  , niQualified :: T.Text
  , niKind :: T.Text
  , niType :: T.Text
  , niFile :: Maybe FilePath
  }

data Goal = Goal
  { goalId :: Int
  , goalFrom :: Int
  , goalTo :: Int
  , goalType :: T.Text
  }

data Severity = SevError | SevWarning | SevInfo
  deriving stock (Eq, Show)

data Diag = Diag
  { diagRange :: Maybe (Int, Int)
  , diagSeverity :: Severity
  , diagMessage :: T.Text
  , diagCode :: Maybe T.Text
  }

data Symbol = Symbol
  { symName :: T.Text
  , symKind :: T.Text
  , symType :: T.Text
  , symFrom :: Int
  , symTo :: Int
  , symChildren :: [Symbol]
  }

data Entry = Entry {entryName :: T.Text, entryKind :: T.Text, entryQualified :: T.Text}

data Snapshot = Snapshot
  { snapFile :: FilePath
  , snapVersion :: Int32
  , snapText :: TextIndex
  , snapLoaded :: Bool
  , snapTokens :: IM.IntMap Token
  , snapNames :: M.Map DefSite NameInfo
  , snapGoals :: [Goal]
  , snapDiagnostics :: [Diag]
  , snapScope :: [Entry]
  , snapSymbols :: [Symbol]
  , snapModuleFiles :: M.Map T.Text FilePath
  , snapImports :: Set.Set FilePath
  }

tokenAt :: Snapshot -> Int -> Maybe Token
tokenAt s off = case IM.lookupLE off (snapTokens s) of
  Just (_, t) | off < tokTo t -> Just t
  _ -> Nothing

goalAt :: Snapshot -> Int -> Maybe Goal
goalAt s off = case [g | g <- snapGoals s, goalFrom g <= off, off <= goalTo g] of
  g : _ -> Just g
  [] -> Nothing

takeSnapshot :: FilePath -> Int32 -> T.Text -> CheckResult -> [(Int, T.Text)] -> CommandM Snapshot
takeSnapshot file version text result goalTypes = do
  ips <- gets theInteractionPoints
  lift do
    modules <- moduleFiles
    let iface = crInterface result
        tokens = highlighting modules (iHighlighting iface)
        own = HMap.toList (iSignature iface ^. sigDefinitions)
        wanted = Set.fromList [d | t <- IM.elems tokens, Just d <- [tokDef t]]
    names <- nameInfos modules own wanted
    goals <- fmap catMaybes . forM ips $ \ii -> do
      ip <- lookupInteractionPoint ii
      pure do
        (from, to) <- offsetsIn file (ipRange ip)
        let n = interactionId ii
        Just (Goal n from to (fromMaybe "" (lookup n goalTypes)))
    warnings <- getAllWarnings AllWarnings
    diags <- mapM (warningDiag file) (filter (shownIn file) (Set.toList warnings))
    let scope = scopeEntries (iInsideScope (crInterface result))
    symbols <- documentSymbols file (indexText text) own
    imports <- transitiveImports modules (map fst (iImportedModules iface))
    pure
      Snapshot
        { snapFile = file
        , snapVersion = version
        , snapText = indexText text
        , snapLoaded = True
        , snapTokens = tokens
        , snapNames = names
        , snapGoals = goals
        , snapDiagnostics = diags
        , snapScope = scope
        , snapSymbols = symbols
        , snapModuleFiles = modules
        , snapImports = imports
        }

failedSnapshot :: FilePath -> Int32 -> T.Text -> TCErr -> HighlightingInfo -> Maybe Snapshot -> TCM Snapshot
failedSnapshot file version text err shown previous = do
  modules <- moduleFiles
  fp <- liftIO (absolute file)
  lexical <- generateTokenInfoFromSource (P.mkRangeFile fp Nothing) (T.unpack text) `catchError` \_ -> pure mempty
  let tokens = highlighting modules (shown <> lexical)
  msg <- (T.pack . render <$> prettyError err) `catchError` \_ -> pure "Agda reported an error that could not be printed"
  warnings <- getAllWarningsOfTCErr err `catchError` \_ -> pure Set.empty
  diags <- mapM (warningDiag file) (filter (shownIn file) (Set.toList warnings))
  let errDiag = located file (P.getRange err) SevError msg
  pure
    Snapshot
      { snapFile = file
      , snapVersion = version
      , snapText = indexText text
      , snapLoaded = False
      , snapTokens = tokens
      , snapNames = maybe M.empty snapNames previous
      , snapGoals = []
      , snapDiagnostics = errDiag : diags
      , snapScope = maybe [] snapScope previous
      , snapSymbols = maybe [] snapSymbols previous
      , snapModuleFiles = modules
      , snapImports = maybe Set.empty snapImports previous
      }

moduleFiles :: TCM (M.Map T.Text FilePath)
moduleFiles = do
  m2s <- useSession lensModuleToSourceId
  M.fromList <$> forM (M.toList m2s) \(m, sf) -> (moduleText m,) . filePath <$> srcFilePath sf

transitiveImports :: M.Map T.Text FilePath -> [TopLevelModuleName] -> TCM (Set.Set FilePath)
transitiveImports modules direct = do
  visited <- getVisitedModules
  let go seen [] = seen
      go seen (m : rest)
        | Set.member m seen = go seen rest
        | otherwise = go (Set.insert m seen) (maybe [] (map fst . iImportedModules . miInterface) (M.lookup m visited) <> rest)
  pure (Set.fromList [f | m <- Set.toList (go Set.empty direct), Just f <- [M.lookup (moduleText m) modules]])

moduleText :: TopLevelModuleName -> T.Text
moduleText = T.pack . prettyShow

offsetsIn :: FilePath -> P.Range -> Maybe (Int, Int)
offsetsIn file r = do
  f <- fileOf r
  if f == file
    then do
      s <- P.rStart r
      e <- P.rEnd r
      Just (fromIntegral (P.posPos s), fromIntegral (P.posPos e))
    else Nothing

fileOf :: P.Range -> Maybe FilePath
fileOf r = case P.rangeFile r of
  Strict.Just rf -> Just (filePath (P.rangeFilePath rf))
  Strict.Nothing -> Nothing

withPlace :: FilePath -> P.Range -> T.Text -> T.Text
withPlace file r msg = case (offsetsIn file r, fileOf r) of
  (Nothing, Just other) | other /= file -> T.pack other <> ":\n" <> msg
  _ -> msg

shownIn :: FilePath -> TCWarning -> Bool
shownIn file w = case tcWarning w of
  UnsolvedInteractionMetas {} -> False
  _ -> isJust (offsetsIn file (tcWarningRange w))

warningDiag :: FilePath -> TCWarning -> TCM Diag
warningDiag file w = do
  let sev = case classifyWarning (tcWarning w) of
        ErrorWarnings -> SevError
        AllWarnings -> SevWarning
  pure (located file (tcWarningRange w) sev (T.pack (tcWarningString w)))

located :: FilePath -> P.Range -> Severity -> T.Text -> Diag
located file r sev msg =
  let (code, body) = splitMessage msg
      place = offsetsIn file r
   in Diag place sev (if isJust place then body else withPlace file r body) code

splitMessage :: T.Text -> (Maybe T.Text, T.Text)
splitMessage msg =
  let (first, rest) = T.breakOn "\n" msg
      body = T.strip (T.drop 1 rest)
      after marker = snd (T.breakOnEnd marker first)
      header
        | ": error: " `T.isInfixOf` first = Just (after ": error: ")
        | ": warning: " `T.isInfixOf` first = Just (after ": warning: ")
        | otherwise = Nothing
   in case header of
        Just h
          | Just named <- T.stripPrefix "[" h
          , (code, close) <- T.breakOn "]" named
          , not (T.null close) ->
              (Just code, T.strip (T.drop 1 close <> "\n" <> body))
          | Just named <- T.stripPrefix "-W[no]" h -> (Just (T.strip named), body)
          | otherwise -> (Nothing, T.strip (h <> "\n" <> body))
        Nothing -> (Nothing, msg)

highlighting :: M.Map T.Text FilePath -> HighlightingInfo -> IM.IntMap Token
highlighting modules info =
  IM.fromList
    [ (HR.from r, Token (HR.from r) (HR.to r) (Asp.aspect a) (Asp.otherAspects a) (T.pack (Asp.note a)) (defSite <$> Asp.definitionSite a) (maybe False Asp.defSiteHere (Asp.definitionSite a)))
    | (r, a) <- toList info
    ]
  where
    defSite d =
      let m = moduleText (Asp.defSiteModule d)
       in DefSite m (M.lookup m modules) (Asp.defSitePos d)

nameInfos :: M.Map T.Text FilePath -> [(A.QName, Definition)] -> Set.Set DefSite -> TCM (M.Map DefSite NameInfo)
nameInfos modules own wanted = do
  current <- useTC (stSignature . sigDefinitions)
  imported <- useTC (stImports . sigDefinitions)
  let candidates = own <> HMap.toList current <> HMap.toList imported
      hits = mapMaybe (\(q, d) -> (,q,d) <$> siteOf q) candidates
  fmap M.fromList . forM hits $ \(site, q, d) -> do
    ty <- (T.pack . render <$> inTopContext (prettyTCM (defType d))) `catchError` \_ -> pure ""
    pure (site, NameInfo (T.pack (prettyShow (A.qnameName q))) (T.pack (prettyShow q)) (kindOf (theDef d)) ty (fileOf (A.nameBindingSite (A.qnameName q))))
  where
    siteOf q = do
      let r = A.nameBindingSite (A.qnameName q)
      s <- P.rStart r
      m <- P.rangeModule r
      let site = DefSite (moduleText m) (M.lookup (moduleText m) modules) (fromIntegral (P.posPos s))
      if Set.member site wanted then Just site else Nothing

kindOf :: Defn -> T.Text
kindOf = \case
  Axiom {} -> "postulate"
  DataOrRecSig {} -> "data or record signature"
  GeneralizableVar {} -> "generalizable variable"
  AbstractDefn {} -> "abstract definition"
  Function {funProjection = Right _} -> "field"
  Function {} -> "function"
  Datatype {} -> "data"
  Record {} -> "record"
  Constructor {} -> "constructor"
  Primitive {} -> "primitive"
  PrimitiveSort {} -> "primitive sort"

scopeEntries :: ScopeInfo -> [Entry]
scopeEntries scope =
  [ Entry (T.pack (prettyShow c)) (nameKindText (A.anameKind a)) (T.pack (prettyShow (A.anameName a)))
  | (c, as) <- M.toList (nsNames (everythingInScope scope))
  , a <- take 1 (foldr (:) [] as)
  ]
    <> [ Entry (T.pack (prettyShow c)) "module" (T.pack (prettyShow (A.amodName m)))
       | (c, ms) <- M.toList (nsModules (everythingInScope scope))
       , m <- take 1 (foldr (:) [] ms)
       ]

nameKindText :: A.KindOfName -> T.Text
nameKindText = \case
  A.ConName -> "constructor"
  A.CoConName -> "constructor"
  A.FldName -> "field"
  A.PatternSynName -> "pattern synonym"
  A.GeneralizeName -> "generalizable variable"
  A.DisallowedGeneralizeName -> "generalizable variable"
  A.MacroName -> "macro"
  A.QuotableName -> "name"
  A.DataName -> "data"
  A.RecName -> "record"
  A.FunName -> "function"
  A.AxiomName -> "postulate"
  A.PrimName -> "primitive"
  A.OtherDefName -> "definition"

documentSymbols :: FilePath -> TextIndex -> [(A.QName, Definition)] -> TCM [Symbol]
documentSymbols file ti defs = do
  own <- fmap catMaybes . forM defs $ \(q, d) -> case offsetsIn file (A.nameBindingSite (A.qnameName q)) of
    Just (from, to)
      | sliceOffsets ti from to == T.pack (prettyShow (A.nameConcrete (A.qnameName q))) -> do
          ty <- (T.pack . render <$> inTopContext (prettyTCM (defType d))) `catchError` \_ -> pure ""
          pure (Just (q, d, Symbol (T.pack (prettyShow (A.qnameName q))) (kindOf (theDef d)) ty from to []))
    _ -> pure Nothing
  let byName = M.fromList [(q, s) | (q, _, s) <- own]
      parentOf d = case theDef d of
        Constructor {conData = p} -> Just p
        Function {funProjection = Right pr} -> Just (unArg (projFromType pr))
        _ -> Nothing
      children = M.fromListWith (flip (<>)) [(p, [s]) | (_, d, s) <- own, Just p <- [parentOf d], M.member p byName]
      nested q s = s {symChildren = sortOn' (M.findWithDefault [] q children)}
      top = [nested q s | (q, d, s) <- own, maybe True (not . (`M.member` byName)) (parentOf d)]
  pure (sortOn' top)
  where
    sortOn' = M.elems . M.fromList . map (\s -> ((symFrom s, symName s), s))
