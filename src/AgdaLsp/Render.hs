module AgdaLsp.Render (Block (..), ModuleLinks, Segment, blockDocs, displayDoc, fileModules, goalDocs, metaDocs, moveSegment, plainSegment, segmentsOf, nameSegments, siteKinds, tableSegment, nameAt) where

import Prelude hiding (null)

import Agda.Interaction.Base (ComputeMode (..), OutputConstraint_boot (..), OutputForm_boot (..))
import Agda.Syntax.Internal.Blockers (alwaysUnblock)
import Agda.Syntax.Position (Range, noRange)
import Agda.Interaction.BasicOps qualified as B
import Agda.Interaction.EmacsTop (explainWhyInScope, prettyTypeOfMeta)
import AgdaLsp.Agda.Compat (prettyGoals, prettyInferredType, prettyInfoError, prettyNormalForm)
import Agda.Interaction.Response (DisplayInfo, DisplayInfo_boot (..), GoalDisplayInfo_boot (..), GoalTypeAux (..), ResponseContextEntry (..))
import Agda.Syntax.Common (Arg (..), InteractionId (..), ModalPolarity (..), getCohesion, getModalPolarity, getQuantity, getRelevance, inverseComposeRelevance, isInstance, isRelevant, modPolarityAnn, moreQuantity)
import Agda.Syntax.Concrete.Name qualified as C (LensInScope (..), NameInScope (..))
import Agda.TypeChecking.Errors (verbalize)
import Agda.Utils.Function (applyWhen)
import Agda.Syntax.Abstract.Pretty (prettyATop)
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.Syntax.Common.Pretty
import Agda.TypeChecking.Monad hiding ((.=))
import Agda.TypeChecking.Pretty qualified as TCP
import Agda.TypeChecking.Pretty.Warning (prettyTCWarnings')
import Text.PrettyPrint.Annotated.HughesPJ qualified as P
import Control.Monad.State (execState, modify)
import Agda.Utils.Null (empty, null)
import Agda.Utils.Time (CPUTime)
import Agda.VersionCommit (versionWithCommitInfo)
import AgdaLsp.Aspect
import AgdaLsp.SiteIndex (SiteIndex, definitionsAt)
import Control.Monad (forM)
import Data.Aeson ((.=))
import Data.Aeson qualified as J
import Data.List qualified as List
import Data.Map.Strict qualified as M
import Control.Applicative ((<|>))
import Data.Maybe (catMaybes, isJust, listToMaybe, maybeToList)
import Data.Set qualified as S
import Agda.Syntax.Internal (ConHead (..))
import Data.Text qualified as T
import Control.DeepSeq (NFData)
import GHC.Generics (Generic)

-- | Rows of a name, the separator after it (@:@ or @=@), and its type or value.
data Block = Flow Doc | Table [(Doc, Doc, Doc)]

blockDocs :: [Block] -> [Doc]
blockDocs = concatMap \case
  Flow d -> [d]
  Table rows -> concat [[n, d] | (n, _, d) <- rows]

-- | The type of each visible goal of the goal list, printed in the goal's
--   context as 'Agda.Interaction.BasicOps.prettyGoals' prints the goal; a goal
--   that is not of a type is printed whole.
goalDocs :: DisplayInfo -> TCM [(Int, Doc)]
goalDocs = \case
  Info_AllGoalsWarnings (visible, _) _ -> forM visible \o -> do
    let ii = B.outputFormId (OutputForm noRange [] alwaysUnblock o)
    d <- withInteractionId ii case o of
      OfType _ t -> prettyATop t
      _ -> prettyATop o
    pure (interactionId ii, d)
  _ -> pure []

metaDocs :: DisplayInfo -> TCM [(T.Text, Range, Bool, Doc)]
metaDocs = \case
  Info_AllGoalsWarnings (_, hidden) _ -> fmap catMaybes . forM hidden $ \o -> forM (named o) \m -> do
    r <- getMetaRange (nmid m)
    d <- withMetaId (nmid m) case o of
      OfType _ t -> prettyATop t
      _ -> prettyATop o
    name <- TCP.prettyTCM m
    pure (T.pack (render name), r, typed o, d)
  _ -> pure []
  where
    named = \case
      OfType m _ -> Just m
      JustType m -> Just m
      JustSort m -> Just m
      Assign m _ -> Just m
      _ -> Nothing
    typed = \case
      OfType {} -> True
      _ -> False

-- | 'Agda.Interaction.EmacsTop.lispifyDisplayInfo', which that module does
--   not export, returning the title and the document instead of Emacs Lisp.
--   Rows that Agda aligns with spaces are returned as tables instead.
displayDoc :: DisplayInfo -> TCM (T.Text, [Block])
displayDoc = \case
  Info_CompilationOk backend ws -> do
    warnings <- prettyTCWarnings' (tcWarnings ws)
    errors <- prettyTCWarnings' (nonFatalErrors ws)
    let msg = hcat ["The module was successfully compiled with backend ", pretty backend, "."]
    flow ("Compilation result", snd (warningsAndErrors msg warnings errors))
  Info_Constraints s -> flow . ("Constraints",) =<< TCP.vcat (map TCP.prettyTCM s)
  Info_AllGoalsWarnings ms ws -> do
    goals <- prettyGoals ms
    warnings <- prettyTCWarnings' (tcWarnings ws)
    errors <- prettyTCWarnings' (nonFatalErrors ws)
    let (title, body) = warningsAndErrors goals warnings errors
    flow ("All" <> title, body)
  Info_Auto s -> flow ("Auto", text s)
  Info_Error err -> flow . ("Error",) =<< prettyInfoError err
  Info_Time time -> flow ("Time", timed time)
  Info_NormalForm state cmode time expr -> do
    doc <- prettyNormalForm state cmode expr
    flow (if cmode == HeadCompute then "Head normal form" else "Normal form", maybe empty timed time $$ doc)
  Info_InferredType state time expr -> do
    doc <- prettyInferredType state expr
    flow ("Inferred type", maybe empty timed time $$ doc)
  Info_ModuleContents modules tel types -> do
    rows <- localTCState $ addContext tel $ forM types \(x, t) -> do
      d <- TCP.prettyTCM t
      pure (pretty x, ":", d)
    pure ("Module contents", [Flow (vcat ["Modules", nest 2 (vcat (map pretty modules)), "Names"]), Table rows])
  Info_SearchAbout hits names -> do
    rows <- forM hits \(x, t) -> do
      d <- TCP.prettyTCM t
      pure (pretty x, ":", d)
    pure ("Search about", [Flow ("Definitions about" <+> text (List.intercalate ", " (words names))), Table rows])
  Info_WhyInScope why -> flow . ("Scope info",) =<< explainWhyInScope why
  Info_Context ii ctx -> ("Context",) . pure . Table <$> localTCState (contextRows ii False ctx)
  Info_Intro_NotFound -> flow ("Intro", "No introduction forms found.")
  Info_Intro_ConstructorUnknown ss ->
    flow ("Intro", sep ["Don't know which constructor to introduce of", nest 2 (fsep (punctuate comma (orList ss)))])
  Info_Version -> flow ("Agda version", "Agda version" <+> text versionWithCommitInfo)
  Info_GoalSpecific ii kind -> localTCState $ withInteractionId ii case kind of
    Goal_HelperFunction helperType -> flow . ("Helper function",) =<< inTopContext (prettyATop helperType)
    Goal_NormalForm cmode expr -> flow . ("Normal form",) =<< B.showComputed cmode expr
    Goal_GoalType norm aux ctx bndry constraints -> do
      rows <- contextRows ii True ctx
      goalDoc <- prettyTypeOfMeta norm ii
      let boundaryDoc hd b = [heading hd | not (null b)] <> [vcat (map pretty b) | not (null b)]
      auxDoc <- case aux of
        GoalOnly -> pure empty
        GoalAndHave expr b -> do
          d <- prettyATop expr
          pure ((label "Have:" <+> d) $$ vcat (boundaryDoc "Boundary (actual)" b))
        GoalAndElaboration expr -> (label "Elaborates to:" <+>) <$> prettyATop expr
      constraintsDoc <-
        if null constraints
          then pure []
          else (\d -> [heading "Constraints", d]) <$> TCP.vcat (map TCP.prettyTCM constraints)
      pure
        ( "Goal type etc."
        , [Flow (vcat ([label "Goal:" <+> goalDoc, vcat (boundaryDoc "Boundary (wanted)" bndry), auxDoc] <> [heading "Context" | not (null rows)]))]
            <> [Table rows | not (null rows)]
            <> [Flow (vcat constraintsDoc) | not (null constraintsDoc)]
        )
    Goal_CurrentGoal norm -> flow . ("Current goal",) =<< prettyTypeOfMeta norm ii
    Goal_InferredType expr -> flow . ("Inferred type",) =<< prettyATop expr
  where
    flow (title, doc) = pure (title, [Flow doc])
    orList = \case
      [] -> []
      [x, y] -> [text x <+> "or" <+> text y]
      x : xs -> text x : orList xs

-- | The rows of 'Agda.Interaction.EmacsTop.prettyResponseContext', before
--   it aligns them with spaces.
contextRows :: InteractionId -> Bool -> [ResponseContextEntry] -> TCM [(Doc, Doc, Doc)]
contextRows ii rev ctx = withInteractionId ii do
  modality <- currentModality
  concat . applyWhen rev reverse <$> forM ctx \(ResponseContextEntry n x (Arg ai expr) letv nis) -> do
    let ctxName
          | n == x = prettyShow x
          | C.isInScope n == C.InScope = prettyShow n ++ " = " ++ prettyShow x
          | otherwise = prettyShow x
        cohesion = prettyShow (getCohesion ai)
        attribute = cohesion ++ if null cohesion then "" else " "
        polarity = modPolarityAnn (getModalPolarity ai)
        extras =
          concat
            [ ["not in scope" | C.isInScope nis == C.NotInScope]
            , ["erased" | not (getQuantity ai `moreQuantity` getQuantity modality)]
            , [text (verbalize r) | let r = getRelevance modality `inverseComposeRelevance` getRelevance ai, not (isRelevant r)]
            , [text (verbalize polarity) | polarity /= MixedPolarity]
            , ["instance" | isInstance ai]
            ]
    ty <- prettyATop expr
    value <- traverse prettyATop letv
    pure $
      (text (attribute ++ ctxName), ":", ty <+> (if null extras then empty else " " <+> parens (fsep (punctuate comma extras))))
        : [(text (prettyShow x), "=", v) | v <- maybeToList value]

heading :: String -> Doc
heading = annotate (markup "heading") . text

label :: String -> Doc
label = annotate (markup "label") . text

markup :: String -> Asp.Aspects
markup role = Asp.Aspects {Asp.aspect = Just Asp.Markup, Asp.otherAspects = S.empty, Asp.note = role, Asp.definitionSite = Nothing, Asp.tokenBased = Asp.NotOnlyTokenBased}

meaningful :: Asp.Aspects -> Bool
meaningful a = isJust (Asp.aspect a) || not (S.null (Asp.otherAspects a)) || not (List.null (Asp.note a)) || isJust (Asp.definitionSite a)

timed :: CPUTime -> Doc
timed time = "Time:" <+> pretty time

warningsAndErrors :: Doc -> [Doc] -> [Doc] -> (T.Text, Doc)
warningsAndErrors g ws es = (T.pack title, body)
  where
    isG = not (null g)
    isW = not (null ws)
    isE = not (null es)
    title = List.intercalate "," (concat [[" Goals" | isG], [" Errors" | isE], [" Warnings" | isW], [" Done" | not (isG || isW || isE)]])
    body =
      vcat $
        concat [[g], [heading "Errors" | isE && (isG || isW)], es, [heading "Warnings" | isW && (isG || isE)], ws]

siteKinds :: SiteIndex -> [Doc] -> TCM (M.Map (T.Text, Int) Asp.NameKind)
siteKinds index docs = do
  found <- definitionsAt index wanted
  pure (M.fromList [(site, nameKindOf (theDef d)) | (site, _, d) <- found])
  where
    wanted = S.fromList [s | doc <- docs, (_, Just a) <- annotatedText doc, Just s <- [defSiteKey a]]

nameAt :: SiteIndex -> T.Text -> Int -> TCM (Maybe J.Value)
nameAt index m off = do
  found <- definitionsAt index (S.singleton (m, off))
  case found of
    (_, q, d) : _ -> do
      ty <- render <$> inTopContext (TCP.prettyTCM (defType d))
      pure (Just (J.object ["name" .= prettyShow q, "type" .= ty, "kind" .= kindName (nameKindOf (theDef d))]))
    [] -> pure Nothing
  where
    kindName = \case
      Asp.Datatype -> "data" :: T.Text
      Asp.Record -> "record"
      Asp.Constructor _ -> "constructor"
      Asp.Postulate -> "postulate"
      Asp.Primitive -> "primitive"
      Asp.Field -> "field"
      _ -> "function"

defSiteKey :: Asp.Aspects -> Maybe (T.Text, Int)
defSiteKey a = (\d -> (T.pack (prettyShow (Asp.defSiteModule d)), Asp.defSitePos d)) <$> Asp.definitionSite a

nameKindOf :: Defn -> Asp.NameKind
nameKindOf = \case
  Datatype {} -> Asp.Datatype
  Record {} -> Asp.Record
  Constructor {conSrcCon = c} -> Asp.Constructor (conInductive c)
  Axiom {} -> Asp.Postulate
  Primitive {} -> Asp.Primitive
  PrimitiveSort {} -> Asp.Primitive
  Function {funProjection = Right p} | isJust (projProper p) -> Asp.Field
  _ -> Asp.Function

-- | A document's text, laid out as Agda's 'render' does, in pieces with
--   the innermost annotation each lies in.
annotatedText :: Doc -> [(T.Text, Maybe Asp.Aspects)]
annotatedText doc = reverse (snd (execState (P.renderDecoratedM open close piece (pure ()) doc) ([], [])))
  where
    open a = modify \(stack, out) -> (if meaningful a then Just a : stack else Nothing : stack, out)
    close _ = modify \(stack, out) -> (drop 1 stack, out)
    piece "" = pure ()
    piece t = modify \(stack, out) -> (stack, (T.pack t, listToMaybe (catMaybes stack)) : out)

data Segment = Segment
  { segText :: T.Text
  , segType :: Maybe J.Value
  , segModifiers :: [T.Text]
  , segRole :: Maybe T.Text
  , segTable :: [[[Segment]]]
  , segDefinition :: Maybe (FilePath, Int, T.Text)
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

instance J.ToJSON Segment where
  toJSON g =
    J.object $
      ["text" .= segText g]
        <> ["type" .= ty | Just ty <- [segType g]]
        <> ["modifiers" .= segModifiers g | not (null (segModifiers g))]
        <> ["role" .= r | Just r <- [segRole g]]
        <> ["table" .= segTable g | not (null (segTable g))]
        <> ["definition" .= J.object ["file" .= file, "offset" .= offset, "module" .= m] | Just (file, offset, m) <- [segDefinition g]]

plainSegment :: T.Text -> Segment
plainSegment t = Segment t Nothing [] Nothing [] Nothing

tableSegment :: [[[Segment]]] -> Segment
tableSegment rows = (plainSegment "") {segTable = rows}

moveSegment :: FilePath -> (Int -> Maybe Int) -> Segment -> Segment
moveSegment file move g =
  g
    { segTable = map (map (map (moveSegment file move))) (segTable g)
    , segDefinition = case segDefinition g of
        Just (f, offset, m) | f == file, Just moved <- move offset -> Just (f, moved, m)
        other -> other
    }

segmentsOf :: M.Map T.Text FilePath -> M.Map (T.Text, Int) Asp.NameKind -> Doc -> [Segment]
segmentsOf modules kinds doc = concatMap segment (merge (annotatedText doc))
  where
    merge = \case
      (t1, a1) : (t2, a2) : rest | a1 == a2 -> merge ((t1 <> t2, a1) : rest)
      x : rest -> x : merge rest
      [] -> []
    segment (t, Nothing) = [plainSegment t]
    segment (t, Just a0)
      | Asp.aspect a0 == Just Asp.Markup = [(plainSegment t) {segRole = Just (T.pack (Asp.note a0))}]
    segment (t, Just a0) =
      let a = case (Asp.aspect a0, defSiteKey a0 >>= (`M.lookup` kinds)) of
            (Just (Asp.Name _ op), Just k) -> a0 {Asp.aspect = Just (Asp.Name (Just k) op)}
            _ -> a0
       in case Asp.aspect a of
            Just Asp.Name {} | (qualifiers, name) <- qualified (fileModules modules) t -> qualifiers <> [named a name]
            _ -> [named a t]
    named a t =
      (styled (Asp.aspect a) t)
        { segDefinition =
            listToMaybe
              [ (file, Asp.defSitePos d, T.pack (prettyShow (Asp.defSiteModule d)))
              | d <- maybeToList (Asp.definitionSite a)
              , Just file <- [M.lookup (T.pack (prettyShow (Asp.defSiteModule d))) modules]
              ]
        }

type ModuleLinks = T.Text -> Maybe (FilePath, Int, T.Text)

fileModules :: M.Map T.Text FilePath -> ModuleLinks
fileModules modules m = (\file -> (file, 1, m)) <$> M.lookup m modules

nameSegments :: ModuleLinks -> Maybe Asp.Aspect -> Maybe (FilePath, Int, T.Text) -> T.Text -> [Segment]
nameSegments links aspect definition t =
  let (qualifiers, name) = qualified links t
   in qualifiers <> [(styled aspect name) {segDefinition = definition}]

qualified :: ModuleLinks -> T.Text -> ([Segment], T.Text)
qualified links t = case T.splitOn "." t of
  parts@(_ : _ : _) | not (any T.null parts) ->
    let qualifiers = init parts
        resolved = [links (T.intercalate "." (take j parts)) | j <- [1 .. length qualifiers]]
        target i = listToMaybe (catMaybes (drop i resolved)) <|> listToMaybe (reverse (catMaybes (take i resolved)))
     in ( concat [[(styled moduleAspect m) {segDefinition = target i}, plainSegment "."] | (i, m) <- zip [0 ..] qualifiers]
        , last parts
        )
  _ -> ([], t)
  where
    moduleAspect = Just (Asp.Name (Just Asp.Module) False)

styled :: Maybe Asp.Aspect -> T.Text -> Segment
styled aspect t = (plainSegment t) {segType = J.toJSON <$> tokenType aspect, segModifiers = agdaModifiers aspect}
