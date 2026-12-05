module AgdaLsp.Aspect (tokenType, agdaModifiers, isBuiltin) where

import Agda.Syntax.Common.Aspect qualified as Asp
import Data.Text qualified as T
import Language.LSP.Protocol.Types (SemanticTokenTypes (..))

tokenType :: Maybe Asp.Aspect -> Maybe SemanticTokenTypes
tokenType = \case
  Just Asp.Comment -> Just SemanticTokenTypes_Comment
  Just Asp.Keyword -> Just SemanticTokenTypes_Keyword
  Just Asp.String -> Just SemanticTokenTypes_String
  Just Asp.Number -> Just SemanticTokenTypes_Number
  Just Asp.Symbol -> Just SemanticTokenTypes_Operator
  Just Asp.PrimitiveType -> Just SemanticTokenTypes_Type
  Just Asp.Pragma -> Just SemanticTokenTypes_Decorator
  Just Asp.Hole -> Just SemanticTokenTypes_Macro
  Just (Asp.Name (Just k) _) -> Just case k of
    Asp.Bound -> SemanticTokenTypes_Variable
    Asp.Generalizable -> SemanticTokenTypes_Variable
    Asp.Constructor _ -> SemanticTokenTypes_EnumMember
    Asp.Datatype -> SemanticTokenTypes_Type
    Asp.Field -> SemanticTokenTypes_Property
    Asp.Function -> SemanticTokenTypes_Function
    Asp.Module -> SemanticTokenTypes_Namespace
    Asp.Postulate -> SemanticTokenTypes_Function
    Asp.Primitive -> SemanticTokenTypes_Function
    Asp.Record -> SemanticTokenTypes_Struct
    Asp.Argument -> SemanticTokenTypes_Parameter
    Asp.Macro -> SemanticTokenTypes_Macro
  _ -> Nothing

agdaModifiers :: Maybe Asp.Aspect -> [T.Text]
agdaModifiers = \case
  Just (Asp.Name (Just Asp.Postulate) _) -> ["postulate"]
  Just (Asp.Name (Just Asp.Primitive) _) -> ["primitive"]
  Just Asp.PrimitiveType -> ["primitive"]
  Just (Asp.Name (Just (Asp.Constructor Asp.CoInductive)) _) -> ["coinductive"]
  Just (Asp.Name (Just Asp.Generalizable) _) -> ["generalizable"]
  _ -> []

isBuiltin :: Maybe Asp.Aspect -> Bool
isBuiltin = \case
  Just Asp.PrimitiveType -> True
  Just (Asp.Name (Just Asp.Primitive) _) -> True
  _ -> False
