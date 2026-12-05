-- | Agda's keywords, for completion. Agda's 'Keyword' type has no 'Enum'
--   instance and Agda exports no list of their spellings, so the candidates
--   are listed here and kept only when the linked Agda's lexer reads them as
--   keywords; the tests check that no keyword of that Agda is missing.
module AgdaLsp.Keywords (keywordCandidates, lexedKeywords, keywords) where

import Agda.Syntax.Parser (parse, runPMIO, tokensParser)
import AgdaLsp.Agda.Compat (parseModule)
import Agda.Syntax.Position (mkRangeFile)
import Agda.Utils.FileName (mkAbsolute)
import Agda.Syntax.Parser.Tokens (Keyword, Token (..))
import Control.Monad (forM)
import Data.Text qualified as T

keywordCandidates :: [T.Text]
keywordCandidates =
  [ "abstract", "codata", "coinductive", "constructor", "data", "do", "eta-equality", "field", "forall", "hiding", "import", "in"
  , "inductive", "infix", "infixl", "infixr", "instance", "interleaved", "let", "macro", "module", "mutual", "no-eta-equality"
  , "opaque", "open", "overlap", "pattern", "postulate", "primitive", "private", "public", "quote", "quoteTerm", "record"
  , "renaming", "rewrite", "syntax", "tactic", "to", "unfolding", "unquote", "unquoteDecl", "unquoteDef", "using", "variable"
  , "where", "with"
  ]

-- | The words that the lexer reads as a keyword, with that keyword, and
--   the words that are keywords only where the parser expects them: in an
--   import directive (@to@), which the module parser then accepts.
lexedKeywords :: [T.Text] -> IO [(T.Text, Maybe Keyword)]
lexedKeywords words' = fmap concat . forM words' $ \w -> do
  (lexed, _) <- runPMIO (parse tokensParser (T.unpack w))
  case lexed of
    Right (TokKeyword k _ : _, _) -> pure [(w, Just k)]
    Right (_, _) -> do
      let file = mkRangeFile (mkAbsolute "/A.agda") Nothing
      (parsed, _) <- runPMIO (parseModule False file ("module A where\nopen import B renaming (x " <> T.unpack w <> " y)\n"))
      pure [(w, Nothing) | Right _ <- [parsed]]
    Left _ -> pure []

keywords :: IO [T.Text]
keywords = map fst <$> lexedKeywords keywordCandidates
