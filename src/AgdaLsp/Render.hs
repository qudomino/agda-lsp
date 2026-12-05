module AgdaLsp.Render (displayDoc, segmentsJSON, nameSegments, siteKinds, nameAt) where

import Prelude hiding (null)

import Agda.Interaction.Base (ComputeMode (..))
import Agda.Interaction.BasicOps qualified as B
import Agda.Interaction.EmacsTop (explainWhyInScope, prettyGoals, prettyResponseContext, prettyTypeOfMeta)
import AgdaLsp.Agda.Compat (prettyInferredType, prettyInfoError, prettyNormalForm)
import Agda.Interaction.Response (DisplayInfo, DisplayInfo_boot (..), GoalDisplayInfo_boot (..), GoalTypeAux (..))
import Agda.Syntax.Abstract.Pretty (prettyATop)
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.Syntax.Common.Pretty
import Agda.TypeChecking.Monad hiding ((.=))
import Agda.TypeChecking.Pretty qualified as TCP
import Agda.TypeChecking.Pretty.Warning (prettyTCWarnings')
import Agda.Utils.DocTree (renderToTree, renderTree')
import Agda.Utils.Null (empty, null)
import Agda.Utils.Time (CPUTime)
import Agda.VersionCommit (versionWithCommitInfo)
import AgdaLsp.Aspect
import Control.Applicative ((<|>))
import Control.Monad (forM)
import Data.Aeson ((.=))
import Data.Aeson qualified as J
import Data.List qualified as List
import Data.Map.Strict qualified as M
import Data.HashMap.Strict qualified as HMap
import Data.Maybe (isJust, maybeToList)
import Data.Set qualified as S
import Agda.Syntax.Abstract.Name (nameBindingSite, qnameName)
import Agda.Syntax.Internal (ConHead (..))
import Agda.Syntax.Position (posPos, rStart, rangeModule)
import Data.Text qualified as T

-- | 'Agda.Interaction.EmacsTop.lispifyDisplayInfo', which that module does
--   not export, returning the title and the document instead of Emacs Lisp.
displayDoc :: DisplayInfo -> TCM (T.Text, Doc)
displayDoc = \case
  Info_CompilationOk backend ws -> do
    warnings <- prettyTCWarnings' (tcWarnings ws)
    errors <- prettyTCWarnings' (nonFatalErrors ws)
    let msg = hcat ["The module was successfully compiled with backend ", pretty backend, "."]
    pure ("Compilation result", snd (warningsAndErrors msg warnings errors))
  Info_Constraints s -> ("Constraints",) <$> TCP.vcat (map TCP.prettyTCM s)
  Info_AllGoalsWarnings ms ws -> do
    goals <- prettyGoals ms
    warnings <- prettyTCWarnings' (tcWarnings ws)
    errors <- prettyTCWarnings' (nonFatalErrors ws)
    let (title, body) = warningsAndErrors goals warnings errors
    pure ("All" <> title, body)
  Info_Auto s -> pure ("Auto", text s)
  Info_Error err -> ("Error",) <$> prettyInfoError err
  Info_Time time -> pure ("Time", timed time)
  Info_NormalForm state cmode time expr -> do
    doc <- prettyNormalForm state cmode expr
    pure (if cmode == HeadCompute then "Head normal form" else "Normal form", maybe empty timed time $$ doc)
  Info_InferredType state time expr -> do
    doc <- prettyInferredType state expr
    pure ("Inferred type", maybe empty timed time $$ doc)
  Info_ModuleContents modules tel types -> do
    doc <- localTCState do
      typeDocs <- addContext tel $ forM types \(x, t) -> do
        d <- TCP.prettyTCM t
        pure (prettyShow x, ":" <+> d)
      pure (vcat ["Modules", nest 2 (vcat (map pretty modules)), "Names", nest 2 (align 10 typeDocs)])
    pure ("Module contents", doc)
  Info_SearchAbout hits names -> do
    hitDocs <- forM hits \(x, t) -> do
      d <- TCP.prettyTCM t
      pure (prettyShow x, ":" <+> d)
    pure ("Search about", "Definitions about" <+> text (List.intercalate ", " (words names)) $$ nest 2 (align 10 hitDocs))
  Info_WhyInScope why -> ("Scope info",) <$> explainWhyInScope why
  Info_Context ii ctx -> ("Context",) <$> localTCState (prettyResponseContext ii False ctx)
  Info_Intro_NotFound -> pure ("Intro", "No introduction forms found.")
  Info_Intro_ConstructorUnknown ss ->
    pure ("Intro", sep ["Don't know which constructor to introduce of", nest 2 (fsep (punctuate comma (orList ss)))])
  Info_Version -> pure ("Agda version", "Agda version" <+> text versionWithCommitInfo)
  Info_GoalSpecific ii kind -> localTCState $ withInteractionId ii case kind of
    Goal_HelperFunction helperType -> ("Helper function",) <$> inTopContext (prettyATop helperType)
    Goal_NormalForm cmode expr -> ("Normal form",) <$> B.showComputed cmode expr
    Goal_GoalType norm aux ctx bndry constraints -> do
      ctxDoc <- prettyResponseContext ii True ctx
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
        , vcat $
            [label "Goal:" <+> goalDoc, vcat (boundaryDoc "Boundary (wanted)" bndry), auxDoc]
              <> [heading "Context" | not (null ctxDoc)]
              <> [ctxDoc]
              <> constraintsDoc
        )
    Goal_CurrentGoal norm -> ("Current goal",) <$> prettyTypeOfMeta norm ii
    Goal_InferredType expr -> ("Inferred type",) <$> prettyATop expr
  where
    orList = \case
      [] -> []
      [x, y] -> [text x <+> "or" <+> text y]
      x : xs -> text x : orList xs

heading :: String -> Doc
heading = annotate (empty {Asp.aspect = Just Asp.Markup, Asp.note = "heading"}) . text

label :: String -> Doc
label = annotate (empty {Asp.aspect = Just Asp.Markup, Asp.note = "label"}) . text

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

siteKinds :: [Doc] -> TCM (M.Map (T.Text, Int) Asp.NameKind)
siteKinds docs = do
  current <- useTC (stSignature . sigDefinitions)
  imported <- useTC (stImports . sigDefinitions)
  pure . M.fromList $
    [ (site, nameKindOf (theDef d))
    | (q, d) <- HMap.toList current <> HMap.toList imported
    , Just site <- [siteOf q]
    , S.member site wanted
    ]
  where
    wanted = S.fromList [s | doc <- docs, (_, Just a) <- renderTree' (\t -> [(t, Nothing)]) (\a -> map \(t, i) -> (t, i <|> Just a)) (renderToTree doc), Just s <- [defSiteKey a]]
    siteOf q = do
      let r = nameBindingSite (qnameName q)
      st <- rStart r
      m <- rangeModule r
      Just (T.pack (prettyShow m), fromIntegral (posPos st))

nameAt :: T.Text -> Int -> TCM (Maybe J.Value)
nameAt m off = do
  current <- useTC (stSignature . sigDefinitions)
  imported <- useTC (stImports . sigDefinitions)
  case [(q, d) | (q, d) <- HMap.toList current <> HMap.toList imported, siteOf q == Just (m, off)] of
    (q, d) : _ -> do
      ty <- render <$> inTopContext (TCP.prettyTCM (defType d))
      pure (Just (J.object ["name" .= prettyShow q, "type" .= ty, "kind" .= kindName (nameKindOf (theDef d))]))
    [] -> pure Nothing
  where
    siteOf q = do
      let r = nameBindingSite (qnameName q)
      st <- rStart r
      md <- rangeModule r
      Just (T.pack (prettyShow md), fromIntegral (posPos st))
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

segmentsJSON :: M.Map T.Text FilePath -> M.Map (T.Text, Int) Asp.NameKind -> Doc -> [J.Value]
segmentsJSON modules kinds doc = concatMap segment (merge (renderTree' (\t -> [(t, Nothing)]) annotate (renderToTree doc)))
  where
    annotate a = map \(t, inner) -> (t, inner <|> Just a)
    merge = \case
      (t1, Nothing) : (t2, Nothing) : rest -> merge ((t1 <> t2, Nothing) : rest)
      x : rest -> x : merge rest
      [] -> []
    segment (t, Nothing) = [J.object ["text" .= t]]
    segment (t, Just a0)
      | Asp.aspect a0 == Just Asp.Markup = [J.object ["text" .= t, "role" .= T.pack (Asp.note a0)]]
    segment (t, Just a0) =
      let a = case (Asp.aspect a0, defSiteKey a0 >>= (`M.lookup` kinds)) of
            (Just (Asp.Name _ op), Just k) -> a0 {Asp.aspect = Just (Asp.Name (Just k) op)}
            _ -> a0
       in case Asp.aspect a of
            Just Asp.Name {} | (qualifiers, name) <- qualified t -> qualifiers <> [named a name]
            _ -> [named a t]
    named a t =
      J.object $
        styled (Asp.aspect a) t
          <> [ "definition" .= J.object ["file" .= file, "offset" .= Asp.defSitePos d, "module" .= T.pack (prettyShow (Asp.defSiteModule d))]
             | d <- maybeToList (Asp.definitionSite a)
             , Just file <- [M.lookup (T.pack (prettyShow (Asp.defSiteModule d))) modules]
             ]

nameSegments :: Maybe Asp.Aspect -> T.Text -> [J.Value]
nameSegments aspect t = let (qualifiers, name) = qualified t in qualifiers <> [J.object (styled aspect name)]

qualified :: T.Text -> ([J.Value], T.Text)
qualified t = case T.splitOn "." t of
  parts@(_ : _ : _) | not (any T.null parts) -> (concat [[J.object (styled moduleAspect m), J.object ["text" .= ("." :: T.Text)]] | m <- init parts], last parts)
  _ -> ([], t)
  where
    moduleAspect = Just (Asp.Name (Just Asp.Module) False)

styled :: Maybe Asp.Aspect -> T.Text -> [(J.Key, J.Value)]
styled aspect t =
  ["text" .= t]
    <> ["type" .= ty | Just ty <- [tokenType aspect]]
    <> ["modifiers" .= ms | let ms = agdaModifiers aspect, not (null ms)]
