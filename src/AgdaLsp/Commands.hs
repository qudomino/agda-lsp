module AgdaLsp.Commands
  ( Request (..)
  , CommandSpec (..)
  , commands
  , lookupCommand
  , interactionFor
  , modeOf
  , Edit (..)
  , editsOf
  , holeContents
  ) where

import Agda.Interaction.Base hiding (commands)
import Agda.Interaction.Response (GiveResult (..), MakeCaseVariant (..), Response_boot (..), Response)
import Agda.Syntax.Common (InteractionId (..))
import Agda.Syntax.Common.Pretty (prettyShow)
import Agda.Syntax.Position (Range)
import AgdaLsp.Agda.Compat (constraintsCommand, constraintsTakeRewrite)
import AgdaLsp.Text
import Data.Char (isSpace)
import Data.List (find)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T

data Request = Request
  { reqCommand :: T.Text
  , reqRewrite :: Rewrite
  , reqComputeMode :: ComputeMode
  , reqExpr :: Maybe T.Text
  , reqBackend :: Maybe T.Text
  , reqFlag :: Bool
  }

data CommandSpec = CommandSpec
  { csName :: T.Text
  , csTitle :: T.Text
  , csGoal :: Bool
  , csNeedsInput :: Bool
  }

commands :: [CommandSpec]
commands =
  [ CommandSpec "load" "Load" False False
  , CommandSpec "metas" "Show goals" False False
  , CommandSpec "constraints" "Show constraints" False False
  , CommandSpec "solveAll" "Solve constraints" False False
  , CommandSpec "autoAll" "Auto (all goals)" False False
  , CommandSpec "inferToplevel" "Infer type" False True
  , CommandSpec "computeToplevel" "Compute normal form" False True
  , CommandSpec "moduleContentsToplevel" "Module contents" False True
  , CommandSpec "searchAbout" "Search about" False True
  , CommandSpec "whyInScopeToplevel" "Why in scope" False True
  , CommandSpec "compile" "Compile" False False
  , CommandSpec "toggleImplicit" "Toggle display of implicit arguments" False False
  , CommandSpec "toggleIrrelevant" "Toggle display of irrelevant arguments" False False
  , CommandSpec "showImplicit" "Show implicit arguments" False False
  , CommandSpec "showIrrelevant" "Show irrelevant arguments" False False
  , CommandSpec "version" "Show Agda's version" False False
  , CommandSpec "give" "Give" True False
  , CommandSpec "refine" "Refine" True False
  , CommandSpec "refineOrIntro" "Refine or introduce" True False
  , CommandSpec "intro" "Introduce" True False
  , CommandSpec "elaborateGive" "Elaborate and give" True False
  , CommandSpec "makeCase" "Case split" True False
  , CommandSpec "autoOne" "Auto" True False
  , CommandSpec "solveOne" "Solve constraints (goal)" True False
  , CommandSpec "helperFunction" "Helper function type" True False
  , CommandSpec "goalType" "Goal type" True False
  , CommandSpec "context" "Context" True False
  , CommandSpec "infer" "Infer type (goal)" True False
  , CommandSpec "goalTypeContext" "Goal type and context" True False
  , CommandSpec "goalTypeContextInfer" "Goal type, context and inferred type" True False
  , CommandSpec "goalTypeContextCheck" "Goal type, context and checked type" True False
  , CommandSpec "moduleContents" "Module contents (goal)" True False
  , CommandSpec "compute" "Compute normal form (goal)" True False
  , CommandSpec "whyInScope" "Why in scope (goal)" True False
  ]

lookupCommand :: T.Text -> Maybe CommandSpec
lookupCommand n = find ((== n) . csName) commands

-- | The normalisation or compute mode that 'interactionFor' gives Agda for
--   the request, as the setting names it.
modeOf :: Request -> [(T.Text, T.Text)]
modeOf r
  | c `elem` ["computeToplevel", "compute"] = [("computeMode", T.pack (show (reqComputeMode r)))]
  | c `elem` rewriting || (c == "constraints" && constraintsTakeRewrite) = [("rewrite", T.pack (show (reqRewrite r)))]
  | otherwise = []
  where
    c = reqCommand r
    rewriting =
      [ "metas", "solveAll", "autoAll", "inferToplevel", "moduleContentsToplevel", "searchAbout", "elaborateGive", "autoOne", "solveOne"
      , "helperFunction", "goalType", "context", "infer", "goalTypeContext", "goalTypeContextInfer", "goalTypeContextCheck", "moduleContents"
      ]

interactionFor :: Request -> FilePath -> Maybe (Int, Range) -> T.Text -> Either T.Text Interaction
interactionFor r file goal input = case (reqCommand r, goal) of
  ("load", _) -> Right (Cmd_load file [])
  ("metas", _) -> Right (Cmd_metas rw)
  ("constraints", _) -> Right (constraintsCommand rw)
  ("solveAll", _) -> Right (Cmd_solveAll rw)
  ("autoAll", _) -> Right (Cmd_autoAll rw)
  ("inferToplevel", _) -> Right (Cmd_infer_toplevel rw s)
  ("computeToplevel", _) -> Right (Cmd_compute_toplevel cm s)
  ("moduleContentsToplevel", _) -> Right (Cmd_show_module_contents_toplevel rw s)
  ("searchAbout", _) -> Right (Cmd_search_about_toplevel rw s)
  ("whyInScopeToplevel", _) -> Right (Cmd_why_in_scope_toplevel s)
  ("compile", _) -> Right (Cmd_compile (backend (fromMaybe "GHC" (reqBackend r))) file [])
  ("toggleImplicit", _) -> Right ToggleImplicitArgs
  ("toggleIrrelevant", _) -> Right ToggleIrrelevantArgs
  ("showImplicit", _) -> Right (ShowImplicitArgs (reqFlag r))
  ("showIrrelevant", _) -> Right (ShowIrrelevantArgs (reqFlag r))
  ("version", _) -> Right Cmd_show_version
  (c, Just (n, rng)) -> case goalCommand c of
    Just mk -> Right (mk (InteractionId n) rng s)
    Nothing -> Left ("unknown command " <> c)
  (c, Nothing)
    | Just _ <- goalCommand c -> Left "there is no goal here: put the cursor in a hole ({! !} or ?)"
    | otherwise -> Left ("unknown command " <> c)
  where
    rw = reqRewrite r
    cm = reqComputeMode r
    s = T.unpack input
    backend = \case
      "LaTeX" -> LaTeX
      "QuickLaTeX" -> QuickLaTeX
      b -> OtherBackend b
    goalCommand = \case
      "give" -> Just (Cmd_give (if reqFlag r then WithForce else WithoutForce))
      "refine" -> Just Cmd_refine
      "refineOrIntro" -> Just (Cmd_refine_or_intro (reqFlag r))
      "intro" -> Just (Cmd_intro (reqFlag r))
      "elaborateGive" -> Just (Cmd_elaborate_give rw)
      "makeCase" -> Just Cmd_make_case
      "autoOne" -> Just (Cmd_autoOne rw)
      "solveOne" -> Just (Cmd_solveOne rw)
      "helperFunction" -> Just (Cmd_helper_function rw)
      "goalType" -> Just (Cmd_goal_type rw)
      "context" -> Just (Cmd_context rw)
      "infer" -> Just (Cmd_infer rw)
      "goalTypeContext" -> Just (Cmd_goal_type_context rw)
      "goalTypeContextInfer" -> Just (Cmd_goal_type_context_infer rw)
      "goalTypeContextCheck" -> Just (Cmd_goal_type_context_check rw)
      "moduleContents" -> Just (Cmd_show_module_contents rw)
      "compute" -> Just (Cmd_compute cm)
      "whyInScope" -> Just Cmd_why_in_scope
      _ -> Nothing

data Edit = Edit {editFrom :: Int, editTo :: Int, editText :: T.Text}
  deriving stock (Show)

holeContents :: T.Text -> T.Text
holeContents t =
  case T.stripPrefix "{!" t >>= T.stripSuffix "!}" of
    Just inner -> T.strip inner
    Nothing -> ""

editsOf :: TextIndex -> (Int -> Maybe (Int, Int)) -> (Int -> Maybe (Int, Int)) -> (Int -> Maybe T.Text) -> [Response] -> [Edit]
editsOf ti goalOffsets clauseOffsets sent responses = concatMap edit responses
  where
    given = [n | Resp_GiveAction (InteractionId n) _ <- responses]
    edit = \case
      Resp_GiveAction (InteractionId n) result
        | Just (from, to) <- goalOffsets n ->
            let inside = case sent n of
                  Just e | not (T.null e) -> e
                  _ -> holeContents (sliceOffsets ti from to)
             in [ Edit from to case result of
                    Give_String str -> indented from (T.pack str)
                    Give_Paren -> "(" <> inside <> ")"
                    Give_NoParen -> inside
                ]
      Resp_SolveAll sols ->
        [Edit from to (indented from (parenthesise (T.pack (prettyShow e)))) | (InteractionId n, e) <- sols, n `notElem` given, Just (from, to) <- [goalOffsets n]]
      Resp_Mimer (InteractionId n) (Just str)
        | n `notElem` given
        , Just (from, to) <- goalOffsets n ->
            [Edit from to (indented from (parenthesise (T.pack str)))]
      Resp_MakeCase (InteractionId n) variant clauses
        | Just (from, to) <- clauseOffsets n -> [replaceClause variant from to (map T.pack clauses)]
      _ -> []

    text = indexedText ti
    lineStartOf off = off - T.length (T.takeWhileEnd (/= '\n') (sliceOffsets ti 1 off))

    parenthesise e = if T.any isSpace e then "(" <> e <> ")" else e

    indented from = T.replace "\n" ("\n" <> T.replicate (from - lineStartOf from + 2) " ")

    replaceClause variant from to clauses =
      let lineStart = lineStartOf from
          before = sliceOffsets ti lineStart from
          ownLine = T.all isSpace before
          indent = if ownLine then before else T.replicate (T.length before) " "
          separator = case variant of
            Function -> "\n" <> indent
            ExtendedLambda | ownLine -> "\n" <> indent
            ExtendedLambda -> " ; "
       in Edit from to (T.intercalate separator clauses)
