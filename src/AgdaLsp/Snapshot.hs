module AgdaLsp.Snapshot
  ( Snapshot (..)
  , Token (..)
  , DefSite (..)
  , NameInfo (..)
  , Goal (..)
  , Diag (..)
  , Fix (..)
  , Severity (..)
  , Symbol (..)
  , Entry (..)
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
  , offsetsIn
  , importOffset
  , remapSnapshot
  , editInsideGoal
  , withLastGood
  , goalContext
  , contextType
  ) where

import AgdaLsp.Agda.Compat (AbstractModule (..), AbstractName (..), KindOfName (..), moduleToSource, refreshInverseScope, warningNameString)
import Agda.Utils.Lens ((^.))
import Agda.Interaction.Base (CommandState (..))
import Agda.Interaction.Command (CommandM)
import Agda.Interaction.Highlighting.Range qualified as HR
import Agda.Interaction.Imports (CheckResult, Source (..), crInterface, crSource)
import Agda.Syntax.Concrete qualified as C (Module (..))
import Agda.Syntax.Concrete.Generic (foldDecl)
import Agda.Syntax.Abstract.Name qualified as A
import Agda.Syntax.Common (InteractionId (..), NamedArg, namedArg, unArg)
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
import Agda.Interaction.Base (Rewrite (..))
import Agda.Interaction.BasicOps qualified as B
import Agda.Interaction.Response (ResponseContextEntry (..))
import Agda.Syntax.Abstract.Pretty (prettyATop)
import Data.List (sortOn)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson qualified as J
import Agda.Syntax.Common.Pretty (Doc)
import AgdaLsp.Render (segmentsJSON, siteKinds)
import AgdaLsp.SiteIndex (SiteIndex, definitionsAt, siteOf)
import Agda.Syntax.Internal (Clause (..), DBPatVar (..), DeBruijnPattern, Dom, PatOrigin (..), Pattern' (..), PatternInfo (..), Telescope, Term (Pi), Type, domName, telToList, unDom, unEl)
import Agda.Syntax.Concrete.Name qualified as CN
import Agda.Syntax.Translation.InternalToAbstract (NamedClause (..))
import Agda.Utils.Null (empty)
import Data.List (nub, (!?))
import Agda.Interaction.Highlighting.Generate (generateTokenInfoFromSource)
import Agda.Interaction.Highlighting.Precise (HighlightingInfo)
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
import Data.Maybe (catMaybes, isJust, mapMaybe, maybeToList)
import Data.Set qualified as Set
import Data.Text qualified as T
import Agda.TypeChecking.Errors.Names (typeErrorString)
import Control.DeepSeq (NFData)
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

data NameInfo = NameInfo
  { niName :: T.Text
  , niQualified :: T.Text
  , niKind :: T.Text
  , niType :: T.Text
  , niFile :: Maybe FilePath
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Goal = Goal
  { goalId :: Int
  , goalFrom :: Int
  , goalTo :: Int
  , goalType :: T.Text
  , goalRendered :: [J.Value]
  , goalContext' :: [(T.Text, T.Text)]
  , goalSites :: [(Int, T.Text)]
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
  , symType :: T.Text
  , symFrom :: Int
  , symTo :: Int
  , symChildren :: [Symbol]
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

data Entry = Entry {entryName :: T.Text, entryKind :: T.Text, entryQualified :: T.Text}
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
  , snapDiagnostics :: [Diag]
  , snapScope :: [Entry]
  , snapQualified :: M.Map T.Text [Entry]
  , snapSymbols :: [Symbol]
  , snapModuleFiles :: M.Map T.Text FilePath
  , snapImports :: Set.Set FilePath
  , snapClauses :: [(Int, Int, [(T.Text, T.Text)])]
  , snapBound :: M.Map Int T.Text
  , snapLastGood :: Bool
  , snapRendered :: M.Map T.Text [J.Value]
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
remapSnapshot move version text s =
  s
    { snapVersion = version
    , snapText = indexText text
    , snapTokens = IM.fromList [(tokFrom t', t') | t <- IM.elems (snapTokens s), Just t' <- [token t]]
    , snapNames = M.fromList [(site d, n) | (d, n) <- M.toList (snapNames s)]
    , snapGoals = [g {goalFrom = a, goalTo = b} | g <- snapGoals s, Just (a, b) <- [range (goalFrom g, goalTo g)]]
    , snapDiagnostics = [d {diagRange = r, diagFixes = mapMaybe fix (diagFixes d)} | d <- snapDiagnostics s, Just r <- [traverse range (diagRange d)]]
    , snapSymbols = mapMaybe symbol (snapSymbols s)
    , snapClauses = [(a, b, vs) | (f, t, vs) <- snapClauses s, Just (a, b) <- [range (f, t)]]
    , snapBound = M.fromList [(a, ty) | (site, ty) <- M.toList (snapBound s), Just a <- [moveStart move site]]
    , snapDeclarations = mapMaybe range (snapDeclarations s)
    , snapModuleSites = M.mapMaybe (\(f, off) -> if f == snapFile s then (f,) <$> moveStart move off else Just (f, off)) (snapModuleSites s)
    }
  where
    range = moveRange move
    here d = dsFile d == Just (snapFile s)
    site d = if here d then maybe d (\p -> d {dsPos = p}) (moveStart move (dsPos d)) else d
    token t = do
      (a, b) <- range (tokFrom t, tokTo t)
      Just t {tokFrom = a, tokTo = b, tokDef = site <$> tokDef t}
    fix f = do
      edits <- forM (fixEdits f) \(a, b, new) -> (\(a', b') -> (a', b', new)) <$> range (a, b)
      Just f {fixEdits = edits}
    symbol sym = do
      (a, b) <- range (symFrom sym, symTo sym)
      Just sym {symFrom = a, symTo = b, symChildren = mapMaybe symbol (symChildren sym)}

withLastGood :: Snapshot -> Snapshot -> Snapshot
withLastGood good failed =
  failed
    { snapGoals = snapGoals good
    , snapTokens = IM.union (IM.mapWithKey completed (snapTokens failed)) (IM.filter unclaimed (snapTokens good))
    , snapNames = M.union (snapNames good) (snapNames failed)
    , snapSymbols = snapSymbols good
    , snapDeclarations = snapDeclarations good
    , snapClauses = snapClauses good
    , snapBound = snapBound good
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
boundType :: Snapshot -> Token -> Maybe T.Text
boundType s t = case tokDef t of
  Just site | dsFile site == Just (snapFile s) -> M.lookup (dsPos site) (snapBound s)
  _ -> Nothing

goalAt :: Snapshot -> Int -> Maybe Goal
goalAt s off = case sortOn (\g -> goalTo g - goalFrom g) [g | g <- snapGoals s, goalFrom g <= off, off <= goalTo g] of
  g : _ -> Just g
  [] -> Nothing

takeSnapshot :: SiteIndex -> FilePath -> Int32 -> T.Text -> CheckResult -> M.Map Int (T.Text, [J.Value]) -> CommandM Snapshot
takeSnapshot index file version text result printed = do
  ips <- gets theInteractionPoints
  lift do
    modules <- moduleFiles
    let iface = crInterface result
        ti = indexText text
        inside = iInsideScope iface
        tokens = highlighting modules (iHighlighting iface)
        own = HMap.toList (iSignature iface ^. sigDefinitions)
        wanted = Set.fromList [d | t <- IM.elems tokens, Just d <- [tokDef t]]
    recorded <- liftIO (newIORef M.empty)
    let record doc = do
          let txt = T.pack (render doc)
          liftIO (modifyIORef' recorded (M.insert txt doc))
          pure txt
    (names, symbols, (clauses, declared)) <- localScope do
      setScope inside
      refreshInverseScope
      found <- nameInfos record index modules own wanted
      let here = moduleText (iTopLevelModuleName iface)
          writtenAt d = do
            t <- if dsModule d == here then IM.lookup (dsPos d) tokens else Nothing
            Just (sliceOffsets ti (tokFrom t) (tokTo t))
      renamed <- renamedNames record inside [(d, written) | t <- IM.elems tokens, Just d <- [tokDef t], not (M.member d found), Just written <- [writtenAt d]]
      syms <- documentSymbols file ti (iModuleName iface) own
      checked <- HMap.toList . (^. sigDefinitions) <$> getSignature
      cls <- clauseVariables record file checked
      params <- moduleParameters record file ti tokens (M.toList (iSignature iface ^. sigSections))
      binders <- typeBinders record file checked
      pure (found <> renamed, syms, (cls, binders <> params))
    goals <- fmap catMaybes . forM ips $ \ii -> do
      ip <- lookupInteractionPoint ii
      ctx <- goalContext record file ii
      pure do
        (from, to) <- offsetsIn file (ipRange ip)
        let n = interactionId ii
            (ty, segments) = M.findWithDefault ("", []) n printed
        Just (Goal n from to ty segments [(x, ty) | (x, ty, _) <- ctx] [(site, ty) | (_, ty, Just site) <- ctx])
    warnings <- getAllWarnings AllWarnings
    diags <- mapM (warningDiag file ti) (filter (shownIn file) (Set.toList warnings))
    imports <- transitiveImports modules (map fst (iImportedModules iface))
    docs <- liftIO (readIORef recorded)
    kinds <- siteKinds index (M.elems docs) `catchError` \_ -> pure M.empty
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
        , snapDiagnostics = diags
        , snapScope = scopeEntries inside
        , snapQualified = qualifiedEntries inside
        , snapSymbols = symbols
        , snapModuleFiles = modules
        , snapImports = imports
        , snapClauses = [(from, to, vars) | (from, to, vars, _) <- clauses]
        , snapBound = M.fromList (declared <> concat [sites | (_, _, _, sites) <- clauses] <> concatMap goalSites goals)
        , snapLastGood = False
        , snapRendered = M.map (segmentsJSON modules kinds) docs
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

type Record = Doc -> TCM T.Text

-- | Each clause's extent and variables, with the types of the pattern
--   variables bound in its left-hand side by their binding sites.
clauseVariables :: Record -> FilePath -> [(A.QName, Definition)] -> TCM [(Int, Int, [(T.Text, T.Text)], [(Int, T.Text)])]
clauseVariables record file defs =
  fmap concat . forM defs $ \(_, d) -> case theDef d of
    Function {funClauses = cls} -> fmap catMaybes . forM cls $ \cl ->
      case offsetsIn file (clauseFullRange cl) of
        Just (from, to) -> do
          vars <- telescopeVariables record (telToList (clauseTel cl)) `catchError` \_ -> pure []
          let sites =
                [ (at, ty)
                | (x, i) <- writtenVariables (namedClausePats cl)
                , Just (at, _) <- [offsetsIn file (A.nameBindingSite x)]
                , Just (_, ty) <- [vars !? (length vars - 1 - i)]
                ]
          pure (Just (from, to, vars, sites))
        Nothing -> pure Nothing
    _ -> pure []

writtenVariables :: [NamedArg DeBruijnPattern] -> [(A.Name, Int)]
writtenVariables = concatMap (variables . namedArg)
  where
    variables = \case
      VarP (PatternInfo (PatOVar x) _) v -> [(x, dbPatVarIndex v)]
      IApplyP (PatternInfo (PatOVar x) _) _ _ v -> [(x, dbPatVarIndex v)]
      ConP _ _ ps -> writtenVariables ps
      DefP _ _ ps -> writtenVariables ps
      _ -> []

typeBinders :: Record -> FilePath -> [(A.QName, Definition)] -> TCM [(Int, T.Text)]
typeBinders record file defs = concat <$> forM defs \(_, d) -> inTopContext (binders (defType d)) `catchError` \_ -> pure []
  where
    binders :: Type -> TCM [(Int, T.Text)]
    binders t = case unEl t of
      Pi dom b -> do
        here <- case domName dom >>= offsetsIn file . P.getRange of
          Just (from, _) -> (\ty -> [(from, ty)]) <$> (record =<< prettyTCM (unDom dom))
          Nothing -> pure []
        inner <- binders (unDom dom)
        rest <- underAbstraction dom b binders
        pure (here <> inner <> rest)
      _ -> pure []

-- | The types of module parameters by their binding sites: the bound
--   variables between a module's name and the @where@ ending its header.
moduleParameters :: Record -> FilePath -> TextIndex -> IM.IntMap Token -> [(A.ModuleName, Section)] -> TCM [(Int, T.Text)]
moduleParameters record file ti tokens sections =
  fmap concat . forM sections $ \(m, sec) -> case A.mnameToList m of
    [] -> pure []
    names -> case offsetsIn file (A.nameBindingSite (last names)) of
      Nothing -> pure []
      Just (_, nameEnd) -> do
        vars <- telescopeVariables record (telToList (_secTelescope sec)) `catchError` \_ -> pure []
        let after = IM.elems (snd (IM.split (nameEnd - 1) tokens))
            header = takeWhile (\t -> not (tokAspect t == Just Asp.Keyword && sliceOffsets ti (tokFrom t) (tokTo t) == "where")) after
        pure [(tokFrom t, ty) | t <- header, tokHere t, isBound t, Just ty <- [lookup (sliceOffsets ti (tokFrom t) (tokTo t)) (reverse vars)]]

isBound :: Token -> Bool
isBound t = case tokAspect t of
  Just (Asp.Name (Just Asp.Bound) _) -> True
  _ -> False

telescopeVariables :: Record -> [Dom (String, Type)] -> TCM [(T.Text, T.Text)]
telescopeVariables record = \case
  [] -> pure []
  dom : rest -> do
    let (x, t) = unDom dom
    ty <- record =<< prettyTCM t
    later <- addContext dom (telescopeVariables record rest)
    pure ((T.pack x, ty) : later)

-- | A goal's context: each variable's name and type, and its binding site
--   when it is in this file.
goalContext :: Record -> FilePath -> InteractionId -> TCM [(T.Text, T.Text, Maybe Int)]
goalContext record file ii =
  ( do
      entries <- B.getResponseContext Simplified ii
      forM entries \e -> do
        ty <- withInteractionId ii (prettyATop (unArg (respType e)))
        let site = fst <$> offsetsIn file (P.getRange (respOrigName e))
        (T.pack (prettyShow (respReifName e)),,site) <$> record ty
  )
    `catchError` \_ -> pure []

contextType :: SiteIndex -> FilePath -> InteractionId -> Int -> T.Text -> TCM (Maybe (T.Text, [J.Value]))
contextType index file ii site name = do
  docs <- liftIO (newIORef M.empty)
  let record doc = do
        let txt = T.pack (render doc)
        liftIO (modifyIORef' docs (M.insert txt doc))
        pure txt
  ctx <- goalContext record file ii
  case [ty | (_, ty, Just at) <- ctx, at == site] <> [ty | (x, ty, _) <- reverse ctx, x == name] of
    ty : _ -> do
      doc <- M.lookup ty <$> liftIO (readIORef docs)
      modules <- moduleFiles
      kinds <- siteKinds index (maybeToList doc) `catchError` \_ -> pure M.empty
      pure (Just (ty, maybe [J.object ["text" J..= ty]] (segmentsJSON modules kinds) doc))
    [] -> pure Nothing

-- | Names whose binding site is not a definition's, such as the new name
--   of a renaming: each is resolved in the scope by the full name written at
--   that site, when the scope has exactly one name for it.
renamedNames :: Record -> ScopeInfo -> [(DefSite, T.Text)] -> TCM (M.Map DefSite NameInfo)
renamedNames record scope unresolved = do
  let names = nsNames (everythingInScope scope)
  found <- forM (M.toList (M.fromList unresolved)) \(site, written) ->
    case [as | (c, as) <- M.toList names, T.pack (prettyShow c) == written] of
      [as] | [a] <- F.toList as ->
        ( do
            d <- getConstInfo (anameName a)
            ty <- record =<< prettyTCM (defType d)
            pure (Just (site, NameInfo (T.pack (prettyShow (A.qnameName (anameName a)))) (T.pack (prettyShow (anameName a))) (kindOf (theDef d)) ty Nothing))
        )
          `catchError` \_ -> pure Nothing
      _ -> pure Nothing
  pure (M.fromList (catMaybes found))

-- | The names each module path in scope exports, for completion after
--   @Path.@: the modules in scope and, through them, their exported
--   submodules (as in @A.B.@).
qualifiedEntries :: ScopeInfo -> M.Map T.Text [Entry]
qualifiedEntries scope = M.fromListWith (\_ old -> old) (go Set.empty [(T.pack (prettyShow c), m) | (c, ms) <- M.toList (nsModules (everythingInScope scope)), m <- take 1 (F.toList ms)])
  where
    modules = scope ^. scopeModules
    go _ [] = []
    go seen ((path, m) : rest)
      | Set.member (amodName m) seen = go seen rest
      | Just sc <- M.lookup (amodName m) modules =
          let subs = [(path <> "." <> T.pack (prettyShow c), sub) | (c, ms) <- M.toList (exportedNamesInScope sc :: ModulesInScope), sub <- take 1 (F.toList ms)]
           in (path, entries sc) : go (Set.insert (amodName m) seen) (rest <> subs)
      | otherwise = go seen rest
    entries sc =
      [ Entry (T.pack (prettyShow cn)) (nameKindText (anameKind a)) (T.pack (prettyShow (anameName a)))
      | (cn, as) <- M.toList (exportedNamesInScope sc :: NamesInScope)
      , a <- take 1 (F.toList as)
      ]

failedSnapshot :: FilePath -> Int32 -> T.Text -> TCErr -> HighlightingInfo -> Maybe Snapshot -> TCM Snapshot
failedSnapshot file version text err shown previous = do
  modules <- moduleFiles
  fp <- liftIO (absolute file)
  lexical <- generateTokenInfoFromSource (P.mkRangeFile fp Nothing) (T.unpack (agdaText text)) `catchError` \_ -> pure mempty
  let tokens = highlighting modules (shown <> lexical)
  msg <- (T.pack . render <$> prettyError err) `catchError` \_ -> pure "Agda reported an error that could not be printed"
  warnings <- getAllWarningsOfTCErr err `catchError` \_ -> pure Set.empty
  diags <- mapM (warningDiag file (indexText text)) (filter (shownIn file) (Set.toList warnings))
  loaded <- case err of
    TypeError _ atError _ ->
      localTCState (putTC atError >> moduleFiles >>= \mods -> transitiveImports mods (Set.toList (atError ^. stImportedModules)))
        `catchError` \_ -> pure Set.empty
    _ -> pure Set.empty
  let failing = maybe Set.empty Set.singleton (mfilter (/= file) (fileOf (P.getRange err)))
  includeDirs <- includeDirectories `catchError` \_ -> pure []
  fixes <- case err of
    TypeError _ _ cl | NotInScope x <- clValue cl -> openImports (indexText text) x `catchError` \_ -> pure []
    _ -> pure []
  let errDiag = case err of
        TypeError _ _ cl | not (isNonFatal (clValue cl)) -> (located file (P.getRange err) SevError (Just (T.pack (typeErrorString (clValue cl)))) (afterHeader msg)) {diagFixes = fixes}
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
      , snapDiagnostics = errDiag : diags
      , snapScope = maybe [] snapScope previous
      , snapQualified = maybe M.empty snapQualified previous
      , snapSymbols = maybe [] snapSymbols previous
      , snapModuleFiles = modules
      , snapImports = loaded <> failing <> maybe Set.empty snapImports previous
      , snapClauses = []
      , snapBound = maybe M.empty snapBound previous
      , snapLastGood = False
      , snapRendered = maybe M.empty snapRendered previous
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
openImports :: TextIndex -> CN.QName -> TCM [Fix]
openImports ti = \case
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
    pure case importOffset (indexedText ti) of
      Just at -> [Fix ("Add open import " <> m) [(at, at, "open import " <> m <> "\n")] | m <- take 8 found]
      Nothing -> []
  CN.Qual {} -> pure []

-- | Where a new import goes: after the last top-level import and the
--   indented lines that continue it, or else after the module header.
importOffset :: T.Text -> Maybe Int
importOffset text = case (lastImport, header) of
  (Just i, _) -> Just (after (continued i))
  (Nothing, Just h) -> Just (after h)
  _ -> Nothing
  where
    ls = zip [0 :: Int ..] (T.splitOn "\n" text)
    starts = M.fromList (zip [0 ..] (scanl (\o (_, l) -> o + T.length l + 1) 1 ls))
    lastImport = case [i | (i, l) <- ls, any (`T.isPrefixOf` l) ["import ", "open import "]] of
      [] -> Nothing
      is -> Just (last is)
    header = case [i | (i, l) <- ls, "module " `T.isPrefixOf` l] of
      i : _ -> Just i
      [] -> Nothing
    continued i = case [j | (j, l) <- drop (i + 1) ls, not (indentedContinuation l)] of
      j : _ -> j - 1
      [] -> i
    indentedContinuation l = not (T.null l) && T.head l `elem` (" \t" :: String)
    after i = M.findWithDefault (T.length text + 1) (i + 1) starts

located :: FilePath -> P.Range -> Severity -> Maybe T.Text -> T.Text -> Diag
located file r sev code body =
  let place = offsetsIn file r
   in Diag place sev (if isJust place then body else withPlace file r body) code []

-- | The text of a warning or type error after its first line, the header
--   Agda puts above it (range, severity and name; 'Agda.TypeChecking.Warnings.warning'_'
--   and the 'PrettyTCM' instance of 'TCErr').
afterHeader :: T.Text -> T.Text
afterHeader = T.strip . T.drop 1 . snd . T.breakOn "\n"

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
  fmap M.fromList . forM (M.elems (M.fromList [(site, (site, q, d)) | (site, q, d) <- found <> fromOwn])) $ \((m, pos), q, d) -> do
    ty <- (record =<< prettyTCM (defType d)) `catchError` \_ -> pure ""
    pure (DefSite m (M.lookup m modules) pos, NameInfo (T.pack (prettyShow (A.qnameName q))) (T.pack (prettyShow q)) (kindOf (theDef d)) ty (fileOf (A.nameBindingSite (A.qnameName q))))

kindOf :: Defn -> T.Text
kindOf = \case
  Axiom {} -> "postulate"
  DataOrRecSig {} -> "data or record signature"
  GeneralizableVar {} -> "generalizable variable"
  AbstractDefn {} -> "abstract definition"
  Function {funProjection = Right p} | isJust (projProper p) -> "field"
  Function {} -> "function"
  Datatype {} -> "data"
  Record {} -> "record"
  Constructor {} -> "constructor"
  Primitive {} -> "primitive"
  PrimitiveSort {} -> "primitive sort"

scopeEntries :: ScopeInfo -> [Entry]
scopeEntries scope =
  [ Entry (T.pack (prettyShow c)) (nameKindText (anameKind a)) (T.pack (prettyShow (anameName a)))
  | (c, as) <- M.toList (nsNames (everythingInScope scope))
  , a <- take 1 (foldr (:) [] as)
  ]
    <> [ Entry (T.pack (prettyShow c)) "module" (T.pack (prettyShow (amodName m)))
       | (c, ms) <- M.toList (nsModules (everythingInScope scope))
       , m <- take 1 (foldr (:) [] ms)
       ]

nameKindText :: KindOfName -> T.Text
nameKindText = \case
  ConName -> "constructor"
  CoConName -> "constructor"
  FldName -> "field"
  PatternSynName -> "pattern synonym"
  GeneralizeName -> "generalizable variable"
  DisallowedGeneralizeName -> "generalizable variable"
  MacroName -> "macro"
  QuotableName -> "name"
  DataName -> "data"
  RecName -> "record"
  FunName -> "function"
  AxiomName -> "postulate"
  PrimName -> "primitive"
  OtherDefName -> "definition"

documentSymbols :: FilePath -> TextIndex -> A.ModuleName -> [(A.QName, Definition)] -> TCM [Symbol]
documentSymbols file ti top defs = do
  own <- fmap catMaybes . forM defs $ \(q, d) -> case offsetsIn file (A.nameBindingSite (A.qnameName q)) of
    Just (from, to)
      | sliceOffsets ti from to == T.pack (prettyShow (A.nameConcrete (A.qnameName q))) -> do
          ty <- (T.pack . render <$> prettyTCM (defType d)) `catchError` \_ -> pure ""
          pure (Just (q, d, Symbol (T.pack (prettyShow (A.qnameName q))) (kindOf (theDef d)) ty from to []))
    _ -> pure Nothing
  let byName = M.fromList [(q, s) | (q, _, s) <- own]
      parentOf d = case theDef d of
        Constructor {conData = p} -> Just p
        Function {funProjection = Right pr} | isJust (projProper pr) -> Just (unArg (projFromType pr))
        _ -> Nothing
      children = M.fromListWith (flip (<>)) [(p, [s]) | (_, d, s) <- own, Just p <- [parentOf d], M.member p byName]
      nested q s = s {symChildren = sortOn' (M.findWithDefault [] q children)}
      topParts = A.mnameToList top
      pathOf q = map (T.pack . prettyShow) (drop (length topParts) (A.mnameToList (A.qnameModule q)))
      placed = [(pathOf q, nested q s) | (q, d, s) <- own, maybe True (not . (`M.member` byName)) (parentOf d)]
  pure (level [] placed)
  where
    sortOn' = M.elems . M.fromList . map (\s -> ((symFrom s, symName s), s))
    level prefix items =
      let here = sortOn' [s | (path, s) <- items, path == prefix]
          deeper = M.fromListWith (flip (<>)) [(c, [(path, s)]) | (path, s) <- items, Just (c : _) <- [stripPrefix' prefix path]]
          (anonymous, named) = M.partitionWithKey (\c _ -> c == "_") deeper
          inside c = level (prefix <> [c]) (M.findWithDefault [] c deeper)
          withMembers = [s {symChildren = sortOn' (symChildren s <> (if symKind s `elem` ["record", "data"] && M.member (symName s) named then inside (symName s) else []))} | s <- here]
          modules =
            [ Symbol c "module" "" (minimum (map symFrom kids)) (maximum (map symTo kids)) kids
            | c <- M.keys named
            , c `notElem` [symName s | s <- here, symKind s `elem` ["record", "data"]]
            , let kids = inside c
            , not (null kids)
            ]
          wheres = if M.null anonymous then [] else inside "_"
       in sortOn' (attach wheres (withMembers <> modules))
    attach [] owners = owners
    attach (w : ws) owners =
      case [o | o <- owners, symFrom o < symFrom w] of
        [] -> attach ws (owners <> [w])
        before ->
          let owner = last (sortOn' before)
           in attach ws [if symFrom o == symFrom owner && symName o == symName owner then o {symChildren = sortOn' (symChildren o <> [w])} else o | o <- owners]
    stripPrefix' pre xs = if take (length pre) xs == pre then Just (drop (length pre) xs) else Nothing
