module AgdaLsp.Agda.Compat
  ( AbstractModule (..)
  , AbstractName (..)
  , KindOfName (..)
  , constraintsCommand
  , constraintsTakeRewrite
  , currentHighlighting
  , refreshInverseScope
  , aspectLabel
  , warningNameString
  , TCStateRef
  , copyTCState
  , newTCStateRef
  , readTCStateRef
  , writeTCStateRef
  , prettyGoals
  , getBackends
  , mdOnlyAgdaBlocks
  , moduleToSource
  , parseModule
  , parseTokens
  , callOf
  , clauseLHS
  , whereDeclarations
  , membersOfType
  , prettyInferredType
  , prettyInfoError
  , prettyNormalForm
  , runningInfoText
  , setBackends
  , setCurrentFilePath
  , sourceExtensions
  , unknownLibraryField
  ) where

import Agda.Interaction.Library.Base (LibWarning' (..))
import Agda.Syntax.Parser.Literate (literateExts)
import Agda.Syntax.Scope.Base (AbstractModule (..), AbstractName (..), KindOfName (..))
import Agda.Interaction.Base (CommandState, ComputeMode)
import Agda.Interaction.BasicOps qualified as B
import Agda.Interaction.Command (CommandM, localStateCommandM)
import Agda.Syntax.Abstract qualified as A
import Agda.Syntax.Common.Pretty (Doc)
import Agda.Interaction.EmacsTop qualified as EmacsTop
import Agda.Interaction.Highlighting.Precise (HighlightingInfo)
import Agda.Interaction.Response (Info_Error, Response, Response_boot (..))
import Agda.TypeChecking.Monad (Backend, ModuleToSourceId, TCM, setTCLens, stBackends, stModuleToSourceId, useTC)
import Agda.TypeChecking.Pretty qualified as TCP
import Agda.Utils.FileName (AbsolutePath)
import Agda.Utils.DocTree (treeToTextNoAnn)
import Data.Foldable (fold)
import Data.Text qualified as T
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.TypeChecking.Monad qualified as TCM
import Agda.Interaction.Options.Warnings (WarningName, warningNameToString)
import Agda.Utils.IORef.Strict qualified as Strict
import Agda.TypeChecking.Monad (Call, Closure, TCEnv, TCState)
import Agda.Interaction.Response (Goals)
import Agda.Interaction.Base (Interaction, Rewrite)
import Agda.Interaction.Base qualified as IB
import Agda.Interaction.Options (CommandLineOptions, optMdOnlyAgdaBlocks)
import Agda.Syntax.Concrete qualified as C
import Agda.Syntax.Concrete.Attribute (Attributes)
import Agda.Syntax.Parser (PM, moduleParser, parseFile, tokensParser)
import Agda.Syntax.Parser.Tokens (Token)
import Agda.Syntax.Common (FileType)
import Agda.Syntax.Position (RangeFile)
import Control.Monad.State (evalStateT, lift)

setCurrentFilePath :: AbsolutePath -> CommandM ()
setCurrentFilePath _ = pure ()

prettyNormalForm :: CommandState -> ComputeMode -> A.Expr -> TCM Doc
prettyNormalForm state cmode expr =
  evalStateT (localStateCommandM (lift (B.atTopLevel (B.withComputeIgnoreAbstract cmode (B.showComputed cmode expr))))) state

prettyInferredType :: CommandState -> A.Expr -> TCM Doc
prettyInferredType state expr = evalStateT (localStateCommandM (lift (B.atTopLevel (TCP.prettyA expr)))) state

getBackends :: TCM [Backend]
getBackends = useTC stBackends

setBackends :: [Backend] -> TCM ()
setBackends = setTCLens stBackends

currentHighlighting :: Response -> Maybe HighlightingInfo
currentHighlighting = \case
  Resp_HighlightingInfo info _ _ _ -> Just info
  _ -> Nothing

prettyInfoError :: Info_Error -> TCM Doc
prettyInfoError err = snd <$> EmacsTop.prettyInfoError err

moduleToSource :: TCM ModuleToSourceId
moduleToSource = useTC stModuleToSourceId

runningInfoText :: Response -> Maybe T.Text
runningInfoText = \case
  Resp_RunningInfo _ msg -> Just (treeToTextNoAnn msg)
  _ -> Nothing

mdOnlyAgdaBlocks :: CommandLineOptions -> Bool
mdOnlyAgdaBlocks = optMdOnlyAgdaBlocks

parseModule :: Bool -> RangeFile -> String -> PM ((C.Module, Attributes), FileType)
parseModule mdOnly = parseFile mdOnly moduleParser

parseTokens :: Bool -> RangeFile -> String -> PM (([Token], Attributes), FileType)
parseTokens mdOnly = parseFile mdOnly tokensParser

callOf :: TCEnv -> Maybe (Closure Call)
callOf = TCM.envCall

clauseLHS :: C.Declaration -> Maybe C.LHS
clauseLHS = \case
  C.FunClause _ lhs _ _ _ -> Just lhs
  _ -> Nothing

whereDeclarations :: C.Declaration -> [C.Declaration]
whereDeclarations = \case
  C.FunClause _ _ _ wh _ -> fold wh
  _ -> []

-- | The constructors of a data definition, and the declarations of a record.
membersOfType :: A.Declaration -> [A.Declaration]
membersOfType = \case
  A.DataDef _ _ _ _ cs -> cs
  A.RecDef _ _ _ _ _ _ ds -> ds
  _ -> []

constraintsTakeRewrite :: Bool
constraintsTakeRewrite = True

constraintsCommand :: Rewrite -> Interaction
constraintsCommand = IB.Cmd_constraints

type TCStateRef = Strict.IORef TCState

-- | A reference to a copy of a state that shares nothing mutable with it.
copyTCState :: TCState -> IO TCStateRef
copyTCState = newTCStateRef

newTCStateRef :: TCState -> IO TCStateRef
newTCStateRef = Strict.newIORef

readTCStateRef :: TCStateRef -> IO TCState
readTCStateRef = Strict.readIORef

writeTCStateRef :: TCStateRef -> TCState -> IO ()
writeTCStateRef = Strict.writeIORef

prettyGoals :: Goals -> TCM Doc
prettyGoals = EmacsTop.prettyGoals

warningNameString :: WarningName -> String
warningNameString = warningNameToString

refreshInverseScope :: TCM ()
refreshInverseScope = TCM.recomputeInverseScope

-- | The label of an aspect that only some versions of Agda have.
aspectLabel :: Asp.Aspect -> Maybe T.Text
aspectLabel = \case
  Asp.URL _ -> Just "link"
  _ -> Nothing

-- | The extensions of the files Agda reads as modules.
sourceExtensions :: [String]
sourceExtensions = ".agda" : literateExts

unknownLibraryField :: LibWarning' -> Maybe String
unknownLibraryField = \case
  UnknownField field -> Just field
