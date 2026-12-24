module AgdaLsp.Snapshot
  ( Snapshot (..)
  , Token (..)
  , DefSite (..)
  , NameInfo (..)
  , Printed (..)
  , printedWith
  , Goal (..)
  , Meta (..)
  , Diag (..)
  , Fix (..)
  , Severity (..)
  , Symbol (..)
  , takeSnapshot
  , highlighting
  , warningDiag
  , shownIn
  , moduleText
  , moduleFiles
  , failedSnapshot
  , tokenAt
  , goalAt
  , boundType
  , nameType
  , Later (..)
  , LocalVariables (..)
  , scopeBefore
  , variablesAt
  , offsetsIn
  , rangeAt
  , importOffset
  , remapSnapshot
  , withWrittenHoles
  , editInsideGoal
  , withLastGood
  , goalContext
  , contextType
  ) where

import AgdaLsp.Agda.Compat (AbstractModule (..), AbstractName (..), callOf, mdOnlyAgdaBlocks, moduleToSource, parseModule, refreshInverseScope, warningNameString)
import Agda.Syntax.Parser (runPMIO)
import Agda.Utils.Lens ((^.))
import Agda.Utils.RangeMap (fromNonOverlappingNonEmptyAscendingList)
import Agda.Interaction.Base (CommandState (..))
import Agda.Interaction.Command (CommandM)
import Agda.Interaction.Highlighting.Range qualified as HR
import Agda.Interaction.Imports (CheckResult, Source (..), crInterface, crSource)
import Agda.Syntax.Concrete qualified as C (Declaration (..), Module (..))
import Agda.Syntax.Concrete.Generic (foldDecl)
import Agda.Syntax.Abstract.Name qualified as A
import Agda.Syntax.Common (InteractionId (..), NamedArg, namedArg, unArg)
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.Syntax.Common.Pretty (prettyShow, render)
import Agda.Syntax.Position qualified as P
import Agda.Syntax.Scope.Base
import Agda.TypeChecking.Errors (getAllWarningsOfTCErr, prettyError)
import Agda.TypeChecking.Monad
import Agda.TypeChecking.Pretty (prettyTCM, vcat)
import Agda.TypeChecking.Pretty.Warning (getAllWarnings)
import Agda.TypeChecking.Warnings (WhichWarnings (..), classifyWarning)
import Agda.Utils.FileName (filePath)
import Agda.Utils.Maybe.Strict qualified as Strict
import Agda.Interaction.Base (Rewrite (..))
import Agda.Interaction.BasicOps qualified as B
import Agda.Interaction.Response (ResponseContextEntry (..))
import Agda.Syntax.Abstract.Pretty (prettyATop)
import Data.List (sortOn)
import Control.Monad.IO.Class (liftIO)
import Agda.Syntax.Common.Pretty (Doc)
import AgdaLsp.Render (Segment, moveSegment, segmentsOf, siteKinds)
import AgdaLsp.Scope (LineStarts, Scopes, localVariables, scopeAt, scopesOf)
import AgdaLsp.SiteIndex (SiteIndex, definitionsAt, siteOf)
import Agda.Syntax.Internal (Abs, Clause (..), DBPatVar (..), DeBruijnPattern, Dom, PatOrigin (..), Pattern' (..), PatternInfo (..), Tele (..), Telescope, Term (Pi), Type, domName, telToList, unDom, unEl)
import Agda.TypeChecking.Substitute.Class (Subst)
import Agda.Syntax.Concrete.Name qualified as CN
import Agda.Syntax.Translation.InternalToAbstract (NamedClause (..))
import Agda.Utils.Null (empty)
import Data.List (nub, (!?))
import Agda.Interaction.Highlighting.Generate (generateTokenInfoFromSource, warningHighlighting)
import Agda.Interaction.Highlighting.Precise (HighlightingInfo, convert)
import Agda.Utils.FileName (absolute)
import Agda.Interaction.Options (CommandLineOptions (..))
import Agda.Utils.RangeMap (toList)
import AgdaLsp.Text
import Control.Applicative ((<|>))
import Control.Monad (forM, mfilter)
import Control.Monad.Except (catchError)
import Control.Monad.State (gets, lift)
import Data.HashMap.Strict qualified as HMap
import Data.IntMap.Strict qualified as IM
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, isJust, listToMaybe, mapMaybe, maybeToList)
import Data.Set qualified as Set
import Data.Text qualified as T
import Agda.TypeChecking.Errors.Names (typeErrorString)
import Control.DeepSeq (NFData (..), force)
import Control.Exception (evaluate)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import AgdaLsp.Agda.Session (inCopyOf, synchronous)
import Data.Foldable qualified as F
import GHC.Generics (Generic)
import Data.Int (Int32)

data DefSite = DefSite {dsModule :: T.Text, dsFile :: Maybe FilePath, dsPos :: Int}
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (NFData)

data Token = Token
  { tokFrom :: Int
  , tokTo :: Int
  , tokAspect :: Maybe Asp.Aspect
  , tokOther :: Set.Set Asp.OtherAspect
  , tokNote :: T.Text
  , tokDef :: Maybe DefSite
  , tokHere :: Bool
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Printed = Printed {printedText :: T.Text, printedSegments :: [Segment]}
  deriving stock (Generic)
  deriving anyclass (NFData)

-- | A result that is computed when it is first asked for. It does not follow
--   edits: its positions are those of the checked text.
newtype Later a = Later {now :: IO a}

instance NFData (Later a) where
  rnf Later {} = ()

data NameInfo = NameInfo
  { niName :: T.Text
  , niQualified :: T.Text
  , niKind :: T.Text
  , niType :: Later Printed
  , niFile :: Maybe FilePath
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Goal = Goal
  { goalId :: Int
  , goalFrom :: Int
  , goalTo :: Int
  , goalType :: Printed
  , goalContext' :: [(T.Text, Printed)]
  , goalSites :: [(Int, Printed)]
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Meta = Meta
  { metaName :: T.Text
  , metaRange :: Maybe (Int, Int)
  , metaTyped :: Bool
  , metaPrinted :: Printed
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Severity = SevError | SevWarning | SevInfo
  deriving stock (Eq, Show, Generic)
  deriving anyclass (NFData)

data Diag = Diag
  { diagRange :: Maybe (Int, Int)
  , diagSeverity :: Severity
  , diagMessage :: T.Text
  , diagCode :: Maybe T.Text
  , diagFixes :: [Fix]
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

-- | A quick fix: replacements of the text from an offset to another.
data Fix = Fix
  { fixTitle :: T.Text
  , fixEdits :: [(Int, Int, T.Text)]
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Symbol = Symbol
  { symName :: T.Text
  , symKind :: T.Text
  , symType :: Later T.Text
  , symFrom :: Int
  , symTo :: Int
  , symChildren :: [Symbol]
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

-- | The variables of a clause: its extent, its number, and their names.
data LocalVariables = LocalVariables {localFrom :: Int, localTo :: Int, localClause :: Int, localNames :: [T.Text]}
  deriving stock (Generic)
  deriving anyclass (NFData)

data Snapshot = Snapshot
  { snapFile :: FilePath
  , snapVersion :: Int32
  , snapText :: TextIndex
  , snapLoaded :: Bool
  , snapTokens :: IM.IntMap Token
  , snapNames :: M.Map DefSite NameInfo
  , snapGoals :: [Goal]
  , snapMetas :: [Meta]
  , snapDiagnostics :: [Diag]
  , snapScopes :: Maybe CheckedScopes
  , snapSymbols :: [Symbol]
  , snapModuleFiles :: M.Map T.Text FilePath
  , snapImports :: Set.Set FilePath
  , snapClauses :: [LocalVariables]
  , snapInGoals :: M.Map Int Printed
  , snapBoundTypes :: Maybe BoundTypes
  , snapMoved :: Move
  , snapLastGood :: Bool
  , snapExported :: Maybe (Set.Set (T.Text, Int))
  , snapDeclarations :: [(Int, Int)]
  , snapIncludeDirs :: [FilePath]
  , snapModuleSites :: M.Map T.Text (FilePath, Int)
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

tokenAt :: Snapshot -> Int -> Maybe Token
tokenAt s off = case IM.lookupLE off (snapTokens s) of
  Just (_, t) | off < tokTo t -> Just t
  _ -> Nothing

remapSnapshot :: Move -> Int32 -> T.Text -> Snapshot -> Snapshot
remapSnapshot move = remapSnapshotWith (moveRange move) move

withWrittenHoles :: Move -> Int32 -> T.Text -> Snapshot -> Snapshot
withWrittenHoles move = remapSnapshotWith moveSpan move
  where
    moveSpan r = moveRange move r <|> written r
    written (from, _) = (\a -> (a, a + T.length "{! !}")) <$> moveEnd move from

remapSnapshotWith :: ((Int, Int) -> Maybe (Int, Int)) -> Move -> Int32 -> T.Text -> Snapshot -> Snapshot
remapSnapshotWith moveSpan move version text s =
  s
    { snapVersion = version
    , snapText = indexText text
    , snapTokens = IM.fromList [(tokFrom t', t') | t <- IM.elems (snapTokens s), Just t' <- [token t]]
    , snapNames = M.mapKeys site (snapNames s)
    , snapGoals =
        [ g {goalFrom = a, goalTo = b, goalType = printed (goalType g), goalContext' = [(x, printed ty) | (x, ty) <- goalContext' g], goalSites = [(p, printed ty) | (at, ty) <- goalSites g, Just p <- [moveStart move at]]}
        | g <- snapGoals s
        , Just (a, b) <- [moveSpan (goalFrom g, goalTo g)]
        ]
    , snapMetas = [m {metaRange = r, metaPrinted = printed (metaPrinted m)} | m <- snapMetas s, Just r <- [traverse range (metaRange m)]]
    , snapDiagnostics = [d {diagRange = r, diagFixes = mapMaybe fix (diagFixes d)} | d <- snapDiagnostics s, Just r <- [traverse range (diagRange d)]]
    , snapSymbols = mapMaybe symbol (snapSymbols s)
    , snapClauses = [vs {localFrom = a, localTo = b} | vs <- snapClauses s, Just (a, b) <- [range (localFrom vs, localTo vs)]]
    , snapInGoals = M.fromList [(a, printed ty) | (site, ty) <- M.toList (snapInGoals s), Just a <- [moveStart move site]]
    , snapMoved = snapMoved s `andThen` move
    , snapDeclarations = mapMaybe range (snapDeclarations s)
    , snapModuleSites = M.mapMaybe (\(f, off) -> if f == snapFile s then (f,) <$> moveStart move off else Just (f, off)) (snapModuleSites s)
    }
  where
    range = moveRange move
    here d = dsFile d == Just (snapFile s)
    site d = if here d then maybe d (\p -> d {dsPos = p}) (moveStart move (dsPos d)) else d
    printed = movePrinted (snapFile s) move
    token t = do
      (a, b) <- moveSpan (tokFrom t, tokTo t)
      Just t {tokFrom = a, tokTo = b, tokDef = site <$> tokDef t}
    fix f = do
      edits <- forM (fixEdits f) \(a, b, new) -> (\(a', b') -> (a', b', new)) <$> range (a, b)
      Just f {fixEdits = edits}
    symbol sym = do
      (a, b) <- range (symFrom sym, symTo sym)
      Just sym {symFrom = a, symTo = b, symChildren = mapMaybe symbol (symChildren sym)}

movePrinted :: FilePath -> Move -> Printed -> Printed
movePrinted file move p = p {printedSegments = map (moveSegment file (moveStart move)) (printedSegments p)}

withLastGood :: Snapshot -> Snapshot -> Snapshot
withLastGood good failed =
  failed
    { snapGoals = snapGoals good
    , snapMetas = snapMetas good
    , snapTokens = IM.union (IM.mapWithKey completed (snapTokens failed)) (IM.filter unclaimed (snapTokens good))
    , snapNames = M.union (snapNames good) (snapNames failed)
    , snapSymbols = snapSymbols good
    , snapDeclarations = snapDeclarations good
    , snapClauses = snapClauses good
    , snapInGoals = snapInGoals good
    , snapBoundTypes = snapBoundTypes good
    , snapScopes = snapScopes good
    , snapMoved = snapMoved good
    , snapExported = snapExported good
    , snapModuleSites = snapModuleSites good
    , snapLastGood = True
    }
  where
    completed from t = case IM.lookup from (snapTokens good) of
      Just g | isJust (tokDef g), Nothing <- tokDef t, tokTo g == tokTo t -> t {tokDef = tokDef g, tokAspect = tokAspect g <|> tokAspect t, tokHere = tokHere g}
      _ -> t
    unclaimed g = isJust (tokDef g) && not (overlaps (tokFrom g) (tokTo g))
    overlaps from to = case IM.lookupLT to (snapTokens failed) of
      Just (_, t) -> tokTo t > from
      Nothing -> False

editInsideGoal :: Int32 -> T.Text -> Snapshot -> Maybe Snapshot
editInsideGoal version text s = do
  let (move, (from, to)) = remapping (indexedText (snapText s)) (agdaText text)
  g <- case [g | g <- snapGoals s, goalFrom g + 2 <= from, to <= goalTo g - 2] of
    g : _ -> Just g
    [] -> Nothing
  (a, b) <- moveRange move (goalFrom g, goalTo g)
  let hole = T.take (b - a) (T.drop (a - 1) (agdaText text))
      inner = T.drop 2 (T.dropEnd 2 hole)
  if "{!" `T.isPrefixOf` hole && "!}" `T.isSuffixOf` hole && not ("{!" `T.isInfixOf` inner) && not ("!}" `T.isInfixOf` inner)
    then Just (remapSnapshot move version text s)
    else Nothing

-- | The type of a bound variable, from the binding sites of the clauses'
--   pattern variables, of the variables in goals' contexts, and of module
--   parameters.
boundType :: Snapshot -> Token -> IO (Maybe Printed)
boundType s t = case tokDef t of
  Just site
    | dsFile site /= Just (snapFile s) -> pure Nothing
    | Just ty <- M.lookup (dsPos site) (snapInGoals s) -> pure (Just ty)
    | Just checked <- moveStartBack (snapMoved s) (dsPos site) -> fmap (movePrinted (snapFile s) (snapMoved s)) <$> typeAtChecked s checked
  _ -> pure Nothing

nameType :: Snapshot -> NameInfo -> IO Printed
nameType s n = movePrinted (snapFile s) (snapMoved s) <$> now (niType n)

typeAtChecked :: Snapshot -> Int -> IO (Maybe Printed)
typeAtChecked s site = maybe (pure Nothing) (`typeBoundAt` site) (snapBoundTypes s)

-- | The scope at an offset, for a text whose lines start as given up to it.
scopeBefore :: Snapshot -> LineStarts -> Int -> IO (Maybe ScopeInfo)
scopeBefore s starts off = case snapScopes s of
  Just scopes -> (\found -> scopeAt found (snapMoved s) starts off) <$> checkedScopes scopes
  Nothing -> pure Nothing

-- | The variables of the clauses and goals around an offset, and those of the
--   scope there, each with its type if Agda can print it.
variablesAt :: Snapshot -> Maybe ScopeInfo -> Int -> IO [(T.Text, Maybe T.Text)]
variablesAt s scope off = do
  inClauses <- forM [vs | vs <- snapClauses s, localFrom vs <= off, off <= localTo vs] \vs -> do
    types <- maybe (pure []) (`typesInClause` localClause vs) (snapBoundTypes s)
    pure (zip (localNames vs) (map (Just . printedText) types <> repeat Nothing))
  inScope <- forM (maybe [] localVariables scope) \(x, r) -> do
    ty <- maybe (pure Nothing) (typeAtChecked s . fst) (offsetsIn (snapFile s) r)
    pure (x, printedText <$> ty)
  let inGoals = [(x, Just (printedText ty)) | g <- snapGoals s, goalFrom g <= off, off <= goalTo g, (x, ty) <- goalContext' g]
  pure (M.toList (M.fromListWith (<|>) (concat inClauses <> inGoals <> reverse inScope)))

goalAt :: Snapshot -> Int -> Maybe Goal
goalAt s off = case sortOn (\g -> goalTo g - goalFrom g) [g | g <- snapGoals s, goalFrom g <= off, off <= goalTo g] of
  g : _ -> Just g
  [] -> Nothing

takeSnapshot :: SiteIndex -> FilePath -> Int32 -> T.Text -> CheckResult -> M.Map Int Printed -> [Meta] -> CommandM Snapshot
takeSnapshot index file version text result printed metas = do
  ips <- gets theInteractionPoints
  lift do
    modules <- moduleFiles
    warnings <- filter (shownIn file) . Set.toList <$> getAllWarnings AllWarnings
    loadedFromInterface <- null . toList <$> useTC stSyntaxInfo
    let iface = crInterface result
        ti = indexText text
        inside = iInsideScope iface
        tokens = highlighting modules ((if loadedFromInterface then id else markedBy warnings) (iHighlighting iface))
        wanted = Set.fromList [d | t <- IM.elems tokens, Just d <- [tokDef t]]
    checked <- getSignature
    let signature = if HMap.null (checked ^. sigDefinitions) then iSignature iface else checked
        own = [(q, d) | (q, d) <- HMap.toList (signature ^. sigDefinitions), not (defCopy d)]
        clauses = [(from, to, cl) | (_, d) <- own, not (isField (theDef d)), Function {funClauses = cls} <- [theDef d], cl <- cls, Just (from, to) <- [offsetsIn file (clauseFullRange cl)]]
    let record = printedWith index modules
    (names, symbols, types) <- localScope do
      setScope inside
      refreshInverseScope
      found <- nameInfos record index modules own wanted
      renamed <- renamedNames record inside (Set.filter (not . (`M.member` found)) wanted)
      syms <- documentSymbols file ti (iModuleName iface) own
      types <- newBoundTypes record file (map snd own) (M.elems (signature ^. sigSections)) [cl | (_, _, cl) <- clauses]
      pure (found <> renamed, syms, types)
    scopes <- newCheckedScopes (crSource result)
    goals <- fmap catMaybes . forM ips $ \ii -> do
      ip <- lookupInteractionPoint ii
      ctx <- goalContext record file ii
      pure do
        (from, to) <- offsetsIn file (ipRange ip)
        let n = interactionId ii
        Just (Goal n from to (M.findWithDefault (Printed "" []) n printed) [(x, ty) | (x, ty, _) <- ctx] [(site, ty) | (_, ty, Just site) <- ctx])
    diags <- mapM (warningDiag file ti) warnings
    imports <- transitiveImports modules (map fst (iImportedModules iface))
    includeDirs <- includeDirectories
    pure
      Snapshot
        { snapFile = file
        , snapVersion = version
        , snapText = ti
        , snapLoaded = True
        , snapTokens = tokens
        , snapNames = names
        , snapGoals = goals
        , snapMetas = metas
        , snapDiagnostics = diags
        , snapScopes = Just scopes
        , snapSymbols = symbols
        , snapModuleFiles = modules
        , snapImports = imports
        , snapClauses = [LocalVariables from to n [T.pack (fst (unDom dom)) | dom <- telToList (clauseTel cl)] | (n, (from, to, cl)) <- zip [0 ..] clauses]
        , snapInGoals = M.fromList (concatMap goalSites goals)
        , snapBoundTypes = Just types
        , snapMoved = mempty
        , snapLastGood = False
        , snapExported = Just (exportedSites (iModuleName iface) inside)
        , snapDeclarations = foldDecl (\d -> maybeToList (offsetsIn file (P.getRange d))) (C.modDecls (srcModule (crSource result)))
        , snapIncludeDirs = includeDirs
        , snapModuleSites = moduleSites inside
        }

-- | The binding sites of the names other modules can use: those the
--   top-level module exports, and, recursively, those of its submodules
--   that it exports (named modules, and the modules of data types and
--   records).
exportedSites :: A.ModuleName -> ScopeInfo -> Set.Set (T.Text, Int)
exportedSites top scope = go Set.empty [top]
  where
    modules = scope ^. scopeModules
    go _ [] = Set.empty
    go seen (m : rest)
      | Set.member m seen = go seen rest
      | otherwise = case M.lookup m modules of
          Nothing -> go (Set.insert m seen) rest
          Just sc ->
            let names = [anameName a | as <- M.elems (exportedNamesInScope sc :: NamesInScope), a <- F.toList as]
                subs = [amodName a | as <- M.elems (exportedNamesInScope sc :: ModulesInScope), a <- F.toList as, amodName a `A.isLtChildModuleOf` top]
             in Set.fromList (mapMaybe site names) <> go (Set.insert m seen) (subs <> rest)
    site q = do
      let r = A.nameBindingSite (A.qnameName q)
      st <- P.rStart r
      m <- P.rangeModule r
      Just (T.pack (prettyShow m), fromIntegral (P.posPos st))

type Record = Doc -> TCM Printed

printedWith :: SiteIndex -> M.Map T.Text FilePath -> Record
printedWith index modules doc = do
  kinds <- siteKinds index [doc] `catchError` \_ -> pure M.empty
  pure (Printed (T.pack (render doc)) (segmentsOf modules kinds doc))

-- | The types of the variables that a checked module's signatures, sections
--   and clauses bind, each printed when it is first asked for, in the state
--   that the check ended in. Sites are offsets in the checked text, and
--   clauses are numbered as in 'snapClauses'.
data BoundTypes = BoundTypes
  { typeBoundAt :: Int -> IO (Maybe Printed)
  , typesInClause :: Int -> IO [Printed]
  }

instance NFData BoundTypes where
  rnf BoundTypes {} = ()

-- | The scopes in a checked module, found when they are first asked for.
newtype CheckedScopes = CheckedScopes {checkedScopes :: IO Scopes}

instance NFData CheckedScopes where
  rnf CheckedScopes {} = ()

newCheckedScopes :: Source -> TCM CheckedScopes
newCheckedScopes src = do
  checked <- getTC
  liftIO (CheckedScopes . ($ ()) <$> remembering (\() -> computedIn checked mempty (scopesOf src)))

-- | The result of some work in a copy of a state, or the given one if the
--   work fails.
computedIn :: NFData a => TCState -> a -> TCM a -> IO a
computedIn st failed act = either (const failed) id <$> synchronous (evaluate . force =<< inCopyOf st act)

later :: NFData a => TCState -> a -> TCM a -> TCM (Later a)
later st failed act = liftIO (Later . ($ ()) <$> remembering (\() -> computedIn st failed act))

newBoundTypes :: Record -> FilePath -> [Definition] -> [Section] -> [Clause] -> TCM BoundTypes
newBoundTypes record file defs sections clauses = do
  checked <- getTC
  liftIO $
    BoundTypes
      <$> remembering (computedIn checked Nothing . typeAtSite record file defs sections clauses)
      <*> remembering (\n -> computedIn checked [] (maybe (pure []) (telescopeTypes record . telToList . clauseTel) (clauses !? n)))

remembering :: Ord k => (k -> IO a) -> IO (k -> IO a)
remembering act = do
  results <- newIORef M.empty
  pure \k ->
    readIORef results >>= \known -> case M.lookup k known of
      Just a -> pure a
      Nothing -> do
        a <- act k
        atomicModifyIORef' results ((,a) . M.insert k a)

-- | The type of the variable bound at an offset. A variable of a clause's
--   left-hand side has the type it has there, and a parameter that several
--   definitions share the type it has in the last of them.
typeAtSite :: Record -> FilePath -> [Definition] -> [Section] -> [Clause] -> Int -> TCM (Maybe Printed)
typeAtSite record file defs sections clauses site =
  firstJust $
    map inClause (reverse clauses)
      <> map (inTopContext . inType . defType) (reverse defs)
      <> map (inTopContext . inTelescope . _secTelescope) (reverse sections)
  where
    boundHere r = fmap fst (offsetsIn file r) == Just site
    inClause cl =
      firstJust
        [ typeInTelescope record (telToList (clauseTel cl)) i
        | (x, i) <- reverse (writtenVariables (namedClausePats cl))
        , boundHere (A.nameBindingSite x)
        ]
    inType :: Type -> TCM (Maybe Printed)
    inType t = case unEl t of
      Pi dom b -> inBinding dom b inType
      _ -> pure Nothing
    inTelescope :: Telescope -> TCM (Maybe Printed)
    inTelescope = \case
      EmptyTel -> pure Nothing
      ExtendTel dom tel -> inBinding dom tel inTelescope
    inBinding :: Subst a => Dom Type -> Abs a -> (a -> TCM (Maybe Printed)) -> TCM (Maybe Printed)
    inBinding dom rest continue =
      firstJust
        [ underAbstraction dom rest continue
        , inType (unDom dom)
        , if maybe False (boundHere . P.getRange) (domName dom) then Just <$> (record =<< prettyTCM (unDom dom)) else pure Nothing
        ]

firstJust :: [TCM (Maybe a)] -> TCM (Maybe a)
firstJust = \case
  [] -> pure Nothing
  act : rest -> (act `catchError` \_ -> pure Nothing) >>= maybe (firstJust rest) (pure . Just)

writtenVariables :: [NamedArg DeBruijnPattern] -> [(A.Name, Int)]
writtenVariables = concatMap (variables . namedArg)
  where
    variables = \case
      VarP (PatternInfo (PatOVar x) _) v -> [(x, dbPatVarIndex v)]
      IApplyP (PatternInfo (PatOVar x) _) _ _ v -> [(x, dbPatVarIndex v)]
      ConP _ _ ps -> writtenVariables ps
      DefP _ _ ps -> writtenVariables ps
      _ -> []

-- | The type of the variable with the given de Bruijn index under a
--   telescope.
typeInTelescope :: Record -> [Dom (String, Type)] -> Int -> TCM (Maybe Printed)
typeInTelescope record tel i = case splitAt (length tel - 1 - i) tel of
  (before, dom : _) -> foldr addContext (Just <$> (record =<< prettyTCM (snd (unDom dom)))) before
  _ -> pure Nothing

telescopeTypes :: Record -> [Dom (String, Type)] -> TCM [Printed]
telescopeTypes record = \case
  [] -> pure []
  dom : rest -> (:) <$> (record =<< prettyTCM (snd (unDom dom))) <*> addContext dom (telescopeTypes record rest)

-- | A goal's context: each variable's name and type, and its binding site
--   when it is in this file.
goalContext :: Record -> FilePath -> InteractionId -> TCM [(T.Text, Printed, Maybe Int)]
goalContext record file ii =
  ( do
      entries <- B.getResponseContext Simplified ii
      forM entries \e -> do
        ty <- withInteractionId ii (prettyATop (unArg (respType e)))
        let site = fst <$> offsetsIn file (P.getRange (respOrigName e))
        (T.pack (prettyShow (respReifName e)),,site) <$> record ty
  )
    `catchError` \_ -> pure []

contextType :: SiteIndex -> FilePath -> InteractionId -> Int -> T.Text -> TCM (Maybe Printed)
contextType index file ii site name = do
  modules <- moduleFiles
  ctx <- goalContext (printedWith index modules) file ii
  pure (listToMaybe ([ty | (_, ty, Just at) <- ctx, at == site] <> [ty | (x, ty, _) <- reverse ctx, x == name]))

-- | Names whose binding site is not a definition's, such as the new name
--   of a renaming: each is the name in scope with that binding site.
renamedNames :: Record -> ScopeInfo -> Set.Set DefSite -> TCM (M.Map DefSite NameInfo)
renamedNames record scope unresolved = do
  let bindingSite a = do
        let r = A.nameBindingSite (A.qnameName (anameName a))
        f <- fileOf r
        st <- P.rStart r
        Just (f, fromIntegral (P.posPos st))
      bySite = M.fromList [(site, a) | as <- M.elems (nsNames (everythingInScope scope)), a <- F.toList as, Just site <- [bindingSite a]]
  checked <- getTC
  found <- forM (Set.toList unresolved) \site -> case (`M.lookup` bySite) . (,dsPos site) =<< dsFile site of
    Just a ->
      ( do
          d <- getConstInfo (anameName a)
          ty <- later checked (Printed "" []) (record =<< prettyTCM (defType d))
          pure (Just (site, NameInfo (T.pack (prettyShow (A.qnameName (anameName a)))) (T.pack (prettyShow (anameName a))) (kindOf (theDef d)) ty Nothing))
      )
        `catchError` \_ -> pure Nothing
    Nothing -> pure Nothing
  pure (M.fromList (catMaybes found))

failedSnapshot :: FilePath -> Int32 -> T.Text -> TCErr -> HighlightingInfo -> Maybe Snapshot -> TCM Snapshot
failedSnapshot file version text err shown previous = do
  modules <- moduleFiles
  fp <- liftIO (absolute file)
  lexical <- generateTokenInfoFromSource (P.mkRangeFile fp Nothing) (T.unpack (agdaText text)) `catchError` \_ -> pure mempty
  let unprintable = "Agda reported an error that could not be printed"
  msg <- (T.pack . render <$> prettyError err) `catchError` \_ -> pure unprintable
  body <- case err of
    TypeError _ atError cl -> (T.pack . render <$> withTCState (const atError) (vcat [prettyTCM cl, prettyTCM (callOf (clEnv cl))])) `catchError` \_ -> pure unprintable
    _ -> pure msg
  warnings <- filter (shownIn file) . Set.toList <$> (getAllWarningsOfTCErr err `catchError` \_ -> pure Set.empty)
  diags <- mapM (warningDiag file (indexText text)) warnings
  let tokens = highlighting modules (markedBy warnings (shown <> lexical))
  loaded <- case err of
    TypeError _ atError _ ->
      localTCState (putTC atError >> moduleFiles >>= \mods -> transitiveImports mods (Set.toList (atError ^. stImportedModules)))
        `catchError` \_ -> pure Set.empty
    _ -> pure Set.empty
  let failing = maybe Set.empty Set.singleton (mfilter (/= file) (fileOf (P.getRange err)))
  includeDirs <- includeDirectories `catchError` \_ -> pure []
  fixes <- case err of
    TypeError _ _ cl | NotInScope x <- clValue cl -> do
      mdOnly <- mdOnlyAgdaBlocks <$> commandLineOptions
      (parsed, _) <- liftIO (runPMIO (parseModule mdOnly (P.mkRangeFile fp Nothing) (T.unpack (agdaText text))))
      openImports (either (const Nothing) (Just . fst . fst) parsed) (indexText text) x `catchError` \_ -> pure []
    _ -> pure []
  let errDiag = case err of
        TypeError _ _ cl | not (isNonFatal (clValue cl)) -> (located file (P.getRange err) SevError (Just (T.pack (typeErrorString (clValue cl)))) body) {diagFixes = fixes}
        _ -> located file (P.getRange err) SevError Nothing msg
      isNonFatal = \case
        NonFatalErrors {} -> True
        _ -> False
  pure
    Snapshot
      { snapFile = file
      , snapVersion = version
      , snapText = indexText text
      , snapLoaded = False
      , snapTokens = tokens
      , snapNames = maybe M.empty snapNames previous
      , snapGoals = []
      , snapMetas = []
      , snapDiagnostics = errDiag : diags
      , snapScopes = Nothing
      , snapSymbols = maybe [] snapSymbols previous
      , snapModuleFiles = modules
      , snapImports = loaded <> failing <> maybe Set.empty snapImports previous
      , snapClauses = []
      , snapInGoals = maybe M.empty snapInGoals previous
      , snapBoundTypes = Nothing
      , snapMoved = mempty
      , snapLastGood = False
      , snapExported = snapExported =<< previous
      , snapDeclarations = maybe [] snapDeclarations previous
      , snapIncludeDirs = if null includeDirs then maybe [] snapIncludeDirs previous else includeDirs
      , snapModuleSites = maybe M.empty snapModuleSites previous
      }

moduleSites :: ScopeInfo -> M.Map T.Text (FilePath, Int)
moduleSites scope =
  M.fromList
    [ (T.pack (prettyShow m), (file, fromIntegral (P.posPos start)))
    | m <- M.keys (scope ^. scopeModules)
    , n : _ <- [reverse (A.mnameToList m)]
    , let site = A.nameBindingSite n
    , Just file <- [fileOf site]
    , Just start <- [P.rStart site]
    ]

includeDirectories :: TCM [FilePath]
includeDirectories = map filePath . optAbsoluteIncludePaths <$> commandLineOptions

moduleFiles :: TCM (M.Map T.Text FilePath)
moduleFiles = do
  m2s <- moduleToSource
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

rangeAt :: P.Range -> T.Text -> (Int, Int) -> P.Range
rangeAt like text (from, to) = P.posToRange' (P.rangeFile like) (at from) (at to)
  where
    at off =
      let before = T.take (off - 1) text
       in P.Pn () (fromIntegral off) (fromIntegral (1 + T.count "\n" before)) (fromIntegral (1 + T.length (T.takeWhileEnd (/= '\n') before)))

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

warningDiag :: FilePath -> TextIndex -> TCWarning -> TCM Diag
warningDiag file ti w = do
  let sev = case classifyWarning (tcWarning w) of
        ErrorWarnings -> SevError
        AllWarnings -> SevWarning
  fixes <- case tcWarning w of
    CoverageIssue f pss -> missingClauses file ti (tcWarningRange w) f (F.toList pss) `catchError` \_ -> pure []
    _ -> pure []
  pure (located file (tcWarningRange w) sev (Just (T.pack (warningNameString (warningName (tcWarning w))))) (afterHeader (T.pack (tcWarningString w)))) {diagFixes = fixes}

-- | The clauses that coverage checking found missing, as Agda prints them in
--   its warning, inserted after the function's last clause with a hole.
missingClauses :: FilePath -> TextIndex -> P.Range -> A.QName -> [(Telescope, [NamedArg DeBruijnPattern])] -> TCM [Fix]
missingClauses file ti r f pss = do
  defn <- theDef <$> getConstInfo f
  case (offsetsIn file r, P.rStart r) of
    (Just (_, to), Just start) | not (isExtendedLambda defn || isWithFunction defn) -> do
      cases <- forM pss \(tel, ps) -> T.pack . render <$> prettyTCM (NamedClause f True (empty {clauseTel = tel, namedClausePats = ps}))
      let indent = T.replicate (fromIntegral (P.posCol start) - 1) " "
          end = to + T.length (T.takeWhile (/= '\n') (T.drop (to - 1) (indexedText ti)))
          clause c = "\n" <> indent <> T.intercalate ("\n" <> indent <> "  ") (T.lines c) <> " = ?"
          title = case cases of
            [_] -> "Add the missing clause"
            _ -> "Add the " <> T.pack (show (length cases)) <> " missing clauses"
      pure [Fix title [(end, end, T.concat (map clause cases))]]
    _ -> pure []

-- | For a name that is not in scope, an @open import@ of each module that
--   Agda has loaded in this session and that exports the name, the modules
--   that define it first.
openImports :: Maybe C.Module -> TextIndex -> CN.QName -> TCM [Fix]
openImports parsed ti = \case
  CN.QName x -> do
    decoded <- getDecodedModules
    visited <- getVisitedModules
    let wanted = prettyShow x
        interfaces = M.elems (fmap miInterface (M.union visited decoded))
        exporting iface =
          [ (A.qnameModule (anameName a) == top, moduleText (iTopLevelModuleName iface))
          | Just sc <- [M.lookup top (iInsideScope iface ^. scopeModules)]
          , (n, as) <- M.toList (exportedNamesInScope sc :: NamesInScope)
          , prettyShow n == wanted
          , a <- take 1 (F.toList as)
          ]
          where
            top = iModuleName iface
        found = nub (map snd (sortOn (\(defines, m) -> (not defines, m)) (concatMap exporting interfaces)))
    pure case (`importOffset` indexedText ti) =<< parsed of
      Just at -> [Fix ("Add open import " <> m) [(at, at, "open import " <> m <> "\n")] | m <- take 8 found]
      Nothing -> []
  CN.Qual {} -> pure []

-- | Where a new import goes: on the line after the last import of the
--   module, or else after its header.
importOffset :: C.Module -> T.Text -> Maybe Int
importOffset parsed text = case (imports, headers) of
  (_ : _, _) -> lineAfter <$> P.rEnd (P.getRange (last imports))
  ([], header : _) -> lineAfter <$> P.rEnd header
  ([], []) -> Nothing
  where
    top = C.modDecls parsed
    headers = [P.fuseRange name tel | C.Module _ _ name tel _ <- top]
    imports = [d | d@C.Import {} <- top <> concat [ds | C.Module _ _ _ _ ds <- top]]
    offset = fromIntegral . P.posPos
    lineAfter p = maybe (T.length text + 1) (\i -> offset p + i + 1) (T.findIndex (== '\n') (T.drop (offset p - 1) text))

located :: FilePath -> P.Range -> Severity -> Maybe T.Text -> T.Text -> Diag
located file r sev code body =
  let place = offsetsIn file r
   in Diag place sev (if isJust place then body else withPlace file r body) code []

-- | The text of a warning or type error after its first line, the header
--   Agda puts above it (range, severity and name; 'Agda.TypeChecking.Warnings.warning'_'
--   and the 'PrettyTCM' instance of 'TCErr').
afterHeader :: T.Text -> T.Text
afterHeader = T.strip . T.drop 1 . snd . T.breakOn "\n"

-- | Highlighting with the marks of the given warnings only. For a declaration
--   that has not changed, Agda restores the highlighting of an earlier check,
--   with marks for problems that may be gone. The warnings of an interface
--   lack the positions that some marks need.
markedBy :: [TCWarning] -> HighlightingInfo -> HighlightingInfo
markedBy warnings info = unmarked <> convert (foldMap warningHighlighting warnings)
  where
    unmarked = fromNonOverlappingNonEmptyAscendingList [(r, a {Asp.otherAspects = Set.empty}) | (r, a) <- toList info]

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

nameInfos :: Record -> SiteIndex -> M.Map T.Text FilePath -> [(A.QName, Definition)] -> Set.Set DefSite -> TCM (M.Map DefSite NameInfo)
nameInfos record index modules own wanted = do
  let wantedSites = Set.map (\d -> (dsModule d, dsPos d)) wanted
      fromOwn = [(site, q, d) | (q, d) <- own, Just site <- [siteOf q], Set.member site wantedSites]
  found <- definitionsAt index wantedSites
  checked <- getTC
  fmap M.fromList . forM (M.elems (M.fromList [(site, (site, q, d)) | (site, q, d) <- found <> fromOwn])) $ \((m, pos), q, d) -> do
    ty <- later checked (Printed "" []) (record =<< prettyTCM (defType d))
    pure (DefSite m (M.lookup m modules) pos, NameInfo (T.pack (prettyShow (A.qnameName q))) (T.pack (prettyShow q)) (kindOf (theDef d)) ty (fileOf (A.nameBindingSite (A.qnameName q))))

isField :: Defn -> Bool
isField = \case
  Function {funProjection = Right p} -> isJust (projProper p)
  _ -> False

kindOf :: Defn -> T.Text
kindOf = \case
  Axiom {} -> "postulate"
  DataOrRecSig {} -> "data or record signature"
  GeneralizableVar {} -> "generalizable variable"
  AbstractDefn {} -> "abstract definition"
  d | isField d -> "field"
  Function {} -> "function"
  Datatype {} -> "data"
  Record {} -> "record"
  Constructor {} -> "constructor"
  Primitive {} -> "primitive"
  PrimitiveSort {} -> "primitive sort"

data Place = AtTop | Under A.QName | InModule A.ModuleName
  deriving stock (Eq, Ord)

documentSymbols :: FilePath -> TextIndex -> A.ModuleName -> [(A.QName, Definition)] -> TCM [Symbol]
documentSymbols file ti top defs = do
  checked <- getTC
  own <- fmap catMaybes . forM defs $ \(q, d) -> case offsetsIn file (A.nameBindingSite (A.qnameName q)) of
    Just (from, to)
      | sliceOffsets ti from to == T.pack (prettyShow (A.nameConcrete (A.qnameName q))) -> do
          ty <- later checked "" (T.pack . render <$> prettyTCM (defType d))
          pure (Just (q, d, Symbol (T.pack (prettyShow (A.qnameName q))) (kindOf (theDef d)) ty from to []))
    _ -> pure Nothing
  let defined = Set.fromList [q | (q, _, _) <- own]
      whereOwners = M.fromList [(m, f) | (f, d) <- defs, Function {funClauses = cls} <- [theDef d], cl <- cls, Just m <- [clauseWhereModule cl]]
      typeModules = M.fromList [(A.qnameToMName q, q) | (q, d, _) <- own, isType (theDef d)]
      isType = \case
        Datatype {} -> True
        Record {} -> True
        _ -> False
      parentOf d = case theDef d of
        Constructor {conData = p} -> Just p
        Function {funProjection = Right pr} | isJust (projProper pr) -> Just (unArg (projFromType pr))
        _ -> Nothing
      enclosing m = A.mnameFromList (init (A.mnameToList m))
      placeOfModule m
        | m == top || null (A.mnameToList m) = AtTop
        | Just f <- M.lookup m whereOwners, Set.member f defined = Under f
        | Just q <- M.lookup m typeModules = Under q
        | A.isNoName (last (A.mnameToList m)) = placeOfModule (enclosing m)
        | otherwise = InModule m
      placeOf q d = case parentOf d of
        Just p | Set.member p defined -> Under p
        _ -> placeOfModule (A.qnameModule q)
      placed = M.fromListWith (flip (<>)) [(placeOf q d, [(q, s)]) | (q, d, s) <- own]
      modules = closure Set.empty [m | InModule m <- M.keys placed]
      closure seen = \case
        [] -> seen
        m : rest
          | Set.member m seen -> closure seen rest
          | InModule outer <- placeOfModule (enclosing m) -> closure (Set.insert m seen) (outer : rest)
          | otherwise -> closure (Set.insert m seen) rest
      modulesAt = M.fromListWith (flip (<>)) [(placeOfModule (enclosing m), [m]) | m <- Set.toList modules]
      symbolsAt p =
        sortOn'
          ( [s {symChildren = symbolsAt (Under q)} | (q, s) <- M.findWithDefault [] p placed]
              <> [ Symbol (T.pack (prettyShow (last (A.mnameToList m)))) "module" (Later (pure "")) (minimum (map symFrom kids)) (maximum (map symTo kids)) kids
                 | m <- M.findWithDefault [] p modulesAt
                 , let kids = symbolsAt (InModule m)
                 , not (null kids)
                 ]
          )
  pure (symbolsAt AtTop)
  where
    sortOn' = M.elems . M.fromList . map (\s -> ((symFrom s, symName s), s))
