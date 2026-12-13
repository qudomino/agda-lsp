-- | A workaround for a bug in Agda's case split in a clause with rewrite
--   equations (https://github.com/agda/agda/issues/513): Agda splits the
--   with-function that rewriting is checked as, and gives its clauses with
--   the with-patterns of the rewriting, which are not valid clauses. Here
--   those patterns are removed and the clause's own rewrite equations are
--   written instead.
module AgdaLsp.CaseSplit (rewriteEquations, rewriteClauses) where

import Agda.Interaction.MakeCase (makeCase)
import Agda.Syntax.Abstract qualified as A
import Agda.Syntax.Common (InteractionId)
import Agda.Syntax.Common.Pretty (Mode (..), Style (..), pretty, renderStyle, style, (<+>))
import Agda.Syntax.Concrete qualified as C
import Agda.Syntax.Concrete.Generic (foldDecl)
import Agda.Syntax.Concrete.Pattern (hasEllipsis', hasWithPatterns)
import Agda.Syntax.Parser (runPMIO)
import Agda.Syntax.Position qualified as P
import Agda.Syntax.Translation.AbstractToConcrete (abstractToConcreteUnqualify)
import Agda.TypeChecking.Monad
import Agda.Utils.AffineHole (AffineHole (..))
import Agda.Utils.FileName (absolute)
import AgdaLsp.Agda.Compat (clauseLHS, mdOnlyAgdaBlocks, parseModule)
import Control.Monad (forM)
import Control.Monad.IO.Class (liftIO)
import Data.List (sortOn)
import Data.Text qualified as T

rewriteEquations :: FilePath -> T.Text -> Int -> TCM [C.RewriteEqn]
rewriteEquations file text offset = do
  fp <- liftIO (absolute file)
  mdOnly <- mdOnlyAgdaBlocks <$> commandLineOptions
  (parsed, _) <- liftIO (runPMIO (parseModule mdOnly (P.mkRangeFile fp Nothing) (T.unpack text)))
  pure case parsed of
    Right ((m, _), _) ->
      let enclosing =
            [ (to - from, lhs)
            | d <- foldDecl pure (C.modDecls m)
            , Just lhs <- [clauseLHS d]
            , Just start <- [P.rStart (P.getRange d)]
            , Just end <- [P.rEnd (P.getRange d)]
            , let from = fromIntegral (P.posPos start)
                  to = fromIntegral (P.posPos end)
            , from <= offset && offset <= to
            ]
       in case sortOn fst enclosing of
            (_, lhs) : _
              | null (C.lhsWithExpr lhs)
              , not (hasWithPatterns (C.lhsOriginalPattern lhs))
              , ZeroHoles _ <- hasEllipsis' (C.lhsOriginalPattern lhs) ->
                  C.lhsRewriteEqn lhs
            _ -> []
    Left _ -> []

rewriteClauses :: [C.RewriteEqn] -> InteractionId -> P.Range -> String -> TCM (Maybe [String])
rewriteClauses equations ii range input = do
  (f, context, clauses) <- makeCase ii range input
  case context of
    Just _ -> pure Nothing
    Nothing -> withInteractionId ii do
      tel <- lookupSection (A.qnameModule f)
      inTopContext . addContext tel $ Just <$> forM clauses \cl -> do
        lhs <- abstractToConcreteUnqualify (withoutWithPatterns (A.clauseLHS cl))
        written <- case A.clauseRHS cl of
          A.RHS e _ -> (\rhs -> pretty lhs {C.lhsRewriteEqn = equations} <+> "=" <+> pretty rhs) <$> abstractToConcreteUnqualify e
          _ -> pure (pretty lhs)
        pure (renderStyle (style {mode = OneLineMode}) written)

withoutWithPatterns :: A.LHS -> A.LHS
withoutWithPatterns lhs = lhs {A.lhsCore = strip (A.lhsCore lhs)}
  where
    strip = \case
      A.LHSWith h _ ps -> let h' = strip h in h' {A.lhsPats = A.lhsPats h' <> ps}
      core -> core
