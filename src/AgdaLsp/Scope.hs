-- | What is in scope at a position of a checked module, from the scopes that
--   Agda's scope checker records in its declarations and expressions.
module AgdaLsp.Scope
  ( Scopes
  , scopesOf
  , scopeAt
  , LineStarts
  , lineStarts
  , Entry (..)
  , unqualifiedNames
  , namesUnder
  , localVariables
  ) where

import AgdaLsp.Agda.Compat (AbstractModule (..), AbstractName (..), KindOfName (..), membersOfType, whereDeclarations)
import AgdaLsp.Text (Move, moveEndWithin, moveStart)
import Agda.Interaction.Imports (Source (..))
import Agda.Syntax.Abstract qualified as A
import Agda.Syntax.Abstract.Views (ExprLike, foldExpr)
import Agda.Syntax.Common.Pretty (prettyShow)
import Agda.Syntax.Concrete qualified as C
import Agda.Syntax.Concrete.Generic (foldDecl)
import Agda.Syntax.Concrete.Name (NameInScope (..), isInScope, isNoName)
import Agda.Syntax.Parser (exprParser, parse, runPMIO)
import Agda.Syntax.Parser.Tokens (Token (TokComment, TokEOF))
import Agda.Syntax.Position (HasRange, Range, getRange, posCol, posLine, posPos, rEnd, rStart)
import Agda.Syntax.Scope.Base
import Agda.Syntax.Translation.ConcreteToAbstract (TopLevel (..), TopLevelInfo (..), concreteToAbstract_)
import Agda.TypeChecking.Monad
import Agda.Utils.Lens (set, (^.))
import Control.Applicative ((<|>))
import Control.DeepSeq (NFData (..))
import Control.Monad (guard)
import Data.Foldable qualified as F
import Data.List (maximumBy, minimumBy)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing, listToMaybe, mapMaybe, maybeToList)
import Data.Ord (comparing)
import Data.Text qualified as T

data Span a = Span {spanFrom :: Int, spanTo :: Int, spanned :: a}

data Declared = Declared
  { startColumn :: Int
  , blockColumn :: Int
  , opensBlock :: Bool
  , scopeAfter :: ScopeInfo
  }

-- | The scopes of the expressions of a checked text, and those after its
--   declarations, at the offsets of that text.
data Scopes = Scopes [Span ScopeInfo] [Span Declared]

instance Semigroup Scopes where
  Scopes es ds <> Scopes es' ds' = Scopes (es <> es') (ds <> ds')

instance Monoid Scopes where
  mempty = Scopes [] []

instance NFData Scopes where
  rnf (Scopes es ds) = foldr seq (foldr seq () ds) es

-- | Runs Agda's scope checker on a module again, in the state that its check
--   ended in, since Agda does not keep the scopes in between.
scopesOf :: Source -> TCM Scopes
scopesOf src = do
  setInteractionOutputCallback (const (pure ()))
  setScope emptyScopeInfo
  top <- localTC (set eCurrentPath (Just (srcFileId (srcOrigin src)))) $
    concreteToAbstract_ (TopLevel (srcOrigin src) (srcModuleName src) parsed)
  let (unwritten, own) = span (isNothing . rStart . getRange) (topLevelDecls top)
      start = lastScope emptyScopeInfo unwritten
  pure (Scopes [] [Span 0 0 (Declared 0 0 False start)] <> declarationScopes columnAt start (topLevelScope top) own)
  where
    parsed = C.modDecls (srcModule src)
    blocks = foldDecl (maybeToList . block . body) parsed
    block ds = do
      column <- fromIntegral . posCol <$> (rStart . getRange =<< listToMaybe ds)
      (\(from, to) -> Span from to column) <$> extent ds
    columnAt offset = case [b | b <- blocks, spanFrom b <= offset, offset < spanTo b] of
      [] -> 0
      enclosing -> spanned (maximumBy (comparing spanFrom) enclosing)
    body d = case d of
      C.Module _ _ _ _ ds -> ds
      C.Record _ _ _ _ _ _ ds -> ds
      C.RecordDef _ _ _ _ ds -> ds
      C.Data _ _ _ _ _ ds -> ds
      C.DataDef _ _ _ ds -> ds
      _ -> whereDeclarations d

extent :: HasRange a => a -> Maybe (Int, Int)
extent a = (,) <$> (offset <$> rStart (getRange a)) <*> (offset <$> rEnd (getRange a))
  where
    offset = fromIntegral . posPos

lastScope :: ScopeInfo -> [A.Declaration] -> ScopeInfo
lastScope = foldl \before -> \case
  A.ScopedDecl s _ -> s
  _ -> before

-- | The scopes in some declarations, given those before and after them.
declarationScopes :: (Int -> Int) -> ScopeInfo -> ScopeInfo -> [A.Declaration] -> Scopes
declarationScopes columnAt = declarations
  where
    declarations before after ds = mconcat (zipWith (`declaration` after) (scanl (\s d -> lastScope s [d]) before ds) ds)
    declaration before after d = case d of
      A.ScopedDecl s ds -> foldMap (declaration before s) ds
      A.Mutual _ ds -> declarations before after (F.toList ds)
      A.Section _ _ _ tel ds -> opening before tel ds <> expressionScopes tel <> declarations before after ds <> declared True after d (getRange d, ds)
      A.FunDef _ _ cs -> foldMap (clause after) cs
      A.DataSig _ _ _ tel t -> declared True after d t <> expressionScopes tel <> expressionScopes t
      A.RecSig _ _ _ tel t -> declared True after d t <> expressionScopes tel <> expressionScopes t
      A.DataDef {} -> declared True after d d <> constructors after (membersOfType d)
      A.RecDef {} -> declared True after d d <> declarations after after (membersOfType d)
      _ -> declared False after d d <> expressionScopes d
    opening before tel ds = Scopes [] (maybeToList do
      (from, to) <- extent (A.generalizeTel tel)
      (body, _) <- extent ds
      inside <- listToMaybe [s | A.ScopedDecl s _ <- ds]
      Just (Span from to (Declared 0 (columnAt body) True (set scopeLocals (inside ^. scopeLocals) before))))
    constructors after cs = mconcat (zipWith (declaration after) (map (scopeIn after) (drop 1 cs) <> [after]) cs)
    scopeIn after c = case expressionScopes c of
      Scopes (e : _) _ -> spanned e
      _ -> after
    clause after c =
      declared False after c c
        <> expressionScopes (A.clauseLHS c)
        <> rightHandSide after (A.clauseRHS c)
        <> local after (A.clauseWhereDecls c)
    rightHandSide after = \case
      A.RHS e _ -> expressionScopes e
      A.AbsurdRHS -> mempty
      A.WithRHS _ es cs -> expressionScopes es <> foldMap (clause after) cs
      A.RewriteRHS equations _ rhs wh -> expressionScopes equations <> rightHandSide after rhs <> local after wh
    local after = foldMap (declaration after after) . A.whereDecls
    declared :: (HasRange a, HasRange b) => Bool -> ScopeInfo -> a -> b -> Scopes
    declared opens after from to = Scopes [] (maybeToList do
      start <- rStart (getRange from)
      (first, end) <- extent from
      Just (Span first (maybe end snd (extent to)) (Declared (fromIntegral (posCol start)) (columnAt first) opens after)))

expressionScopes :: ExprLike a => a -> Scopes
expressionScopes a = Scopes (foldExpr recorded a) []
  where
    recorded = \case
      A.ScopedExpr s e -> [Span from to s | Just (from, to) <- [extent e]]
      _ -> []

-- | The first tokens of the lines of a text, by offset and column, which
--   decide where its layout blocks end.
type LineStarts = [(Int, Int)]

lineStarts :: [Token] -> LineStarts
lineStarts tokens = mapMaybe fst (scanl next (Nothing, 0) (filter (not . blank) tokens))
  where
    next (_, lastLine) t = case (rStart (getRange t), rEnd (getRange t)) of
      (Just start, Just end) ->
        ( if posLine start > lastLine then Just (fromIntegral (posPos start), fromIntegral (posCol start)) else Nothing
        , posLine end
        )
      _ -> (Nothing, lastLine)
    blank = \case
      TokComment _ -> True
      TokEOF _ -> True
      _ -> False

-- | The scope at an offset of the text that a move leads to. Within an
--   expression, or where one can be continued, it is the scope of the part
--   that ends last before the offset, such as the body of a lambda. Between
--   declarations it is the scope after the last one, in the innermost layout
--   block that is still open.
scopeAt :: Scopes -> Move -> LineStarts -> Int -> Maybe ScopeInfo
scopeAt (Scopes es ds) move starts offset = spanned <$> (within <|> continued) <|> scopeAfter . spanned <$> latest (filter blockIsOpen before)
  where
    expressions = moved es
    declarations = moved ds
    before = filter ((<= offset) . spanTo) declarations
    around s = spanFrom s <= offset && offset <= spanTo s
    latest = \case
      [] -> Nothing
      spans -> Just (maximumBy (comparing (\s -> (spanTo s, spanFrom s))) spans)
    smallest = \case
      [] -> Nothing
      spans -> Just (minimumBy (comparing (\s -> spanTo s - spanFrom s)) spans)
    preceding = filter ((<= offset) . spanTo) expressions
    within = do
      e <- smallest (filter around expressions)
      latest (filter ((>= spanFrom e) . spanFrom) preceding) <|> Just e
    continued = do
      e <- latest preceding
      d <- smallest [d | d <- declarations, spanFrom d <= spanFrom e, spanTo e <= spanTo d]
      guard (not (opensBlock (spanned d)) && all (> startColumn (spanned d)) (columnsSince (spanTo e)))
      Just e
    blockIsOpen d = all (>= blockColumn (spanned d)) (columnsSince (spanTo d))
    columnsSince from = [column | (at, column) <- starts, from <= at, at <= offset]
    moved :: [Span a] -> [Span a]
    moved spans = [s {spanFrom = from, spanTo = max from (moveEndWithin move (spanTo s))} | s <- spans, Just from <- [moveStart move (spanFrom s)]]

data Entry = Entry {entryName :: T.Text, entryKind :: T.Text, entryQualified :: T.Text}

-- | The names that can be written without a qualifier.
unqualifiedNames :: ScopeInfo -> [Entry]
unqualifiedNames scope = entriesOf (nsNames everything) (nsModules everything)
  where
    everything = everythingInScope scope

-- | The names that can be written after a qualifier and a dot, if the
--   qualifier is a module in scope.
namesUnder :: T.Text -> ScopeInfo -> IO (Maybe [Entry])
namesUnder qualifier scope = do
  (parsed, _) <- runPMIO (parse exprParser (T.unpack qualifier))
  pure case parsed of
    Right (C.Ident q, _)
      | found@(_ : _) <- mapMaybe ((`M.lookup` (scope ^. scopeModules)) . amodName) (scopeLookup q scope) ->
          Just (concat [entriesOf (exportedNamesInScope m) (exportedNamesInScope m) | m <- found])
    _ -> Nothing

entriesOf :: NamesInScope -> ModulesInScope -> [Entry]
entriesOf names modules =
  [ Entry (T.pack (prettyShow c)) (kindText (anameKind a)) (T.pack (prettyShow (anameName a)))
  | (c, a) <- written names
  ]
    <> [Entry (T.pack (prettyShow c)) "module" (T.pack (prettyShow (amodName m))) | (c, m) <- written modules]
  where
    written things = [(c, a) | (c, as) <- M.toList things, isInScope c == InScope, not (isNoName c), a <- take 1 (F.toList as)]

-- | The variables in scope, the innermost first, with where they are bound.
localVariables :: ScopeInfo -> [(T.Text, Range)]
localVariables scope =
  [ (T.pack (prettyShow c), A.nameBindingSite (localVar v))
  | (c, v) <- scope ^. scopeLocals
  , isInScope c == InScope
  , not (isNoName c)
  , null (localShadowedBy v)
  ]

kindText :: KindOfName -> T.Text
kindText = \case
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
