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
import Agda.Syntax.Parser.Literate (literateProcessors)
import Agda.Interaction.Base (CommandState, ComputeMode, Interaction, Rewrite)
import Agda.Interaction.Base qualified as IB
import Agda.Interaction.BasicOps qualified as B
import Agda.Interaction.Command (CommandM, localStateCommandM)
import Agda.Interaction.EmacsTop qualified as EmacsTop
import Agda.Interaction.Highlighting.Precise (HighlightingInfo)
import Agda.Interaction.Options (CommandLineOptions)
import Agda.Interaction.Response (Info_Error, Response, Response_boot (..))
import Agda.Syntax.Abstract qualified as A
import Agda.Syntax.Common.Pretty (Doc, text)
import Agda.Syntax.Concrete qualified as C
import Agda.Syntax.Concrete.Attribute (Attributes)
import Agda.Syntax.Parser (PM, moduleParser, parseFile, tokensParser)
import Agda.Syntax.Parser.Tokens (Token)
import Agda.Syntax.Common (FileType)
import Agda.Syntax.Position (RangeFile)
import Agda.Syntax.Scope.Base (AbstractModule (..), AbstractName (..), KindOfName (..))
import Agda.TypeChecking.Monad (Backend, ModuleToSourceId, TCM, allowNonTerminatingReductions, ignoreAbstractMode, inConcreteMode, setTCLens, stBackends, stModuleToSourceId, useTC)
import Agda.TypeChecking.Pretty qualified as TCP
import Agda.Utils.FileName (AbsolutePath)
import Control.Monad.State (evalStateT, lift)
import Data.Foldable (fold)
import Data.Text qualified as T
import Agda.Syntax.Common.Aspect qualified as Asp
import Agda.Interaction.Options.Warnings (WarningName, warningName2String)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Agda.TypeChecking.Monad (Call, Closure, TCEnv, TCState, envCall)
import Agda.Interaction.Response (Goals)

setCurrentFilePath :: AbsolutePath -> CommandM ()
setCurrentFilePath _ = pure ()

prettyNormalForm :: CommandState -> ComputeMode -> A.Expr -> TCM Doc
prettyNormalForm state cmode expr =
  evalStateT
    ( localStateCommandM . lift . B.atTopLevel . allowNonTerminatingReductions $
        (if B.computeIgnoreAbstract cmode then ignoreAbstractMode else inConcreteMode) (B.showComputed cmode expr)
    )
    state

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
prettyInfoError err = text <$> EmacsTop.showInfoError err

moduleToSource :: TCM ModuleToSourceId
moduleToSource = useTC stModuleToSourceId

runningInfoText :: Response -> Maybe T.Text
runningInfoText = \case
  Resp_RunningInfo _ msg -> Just (T.pack msg)
  _ -> Nothing

mdOnlyAgdaBlocks :: CommandLineOptions -> Bool
mdOnlyAgdaBlocks _ = False

parseModule :: Bool -> RangeFile -> String -> PM ((C.Module, Attributes), FileType)
parseModule _ = parseFile moduleParser

parseTokens :: Bool -> RangeFile -> String -> PM (([Token], Attributes), FileType)
parseTokens _ = parseFile tokensParser

callOf :: TCEnv -> Maybe (Closure Call)
callOf = envCall

clauseLHS :: C.Declaration -> Maybe C.LHS
clauseLHS = \case
  C.FunClause lhs _ _ _ -> Just lhs
  _ -> Nothing

whereDeclarations :: C.Declaration -> [C.Declaration]
whereDeclarations = \case
  C.FunClause _ _ wh _ -> fold wh
  _ -> []

-- | The constructors of a data definition, and the declarations of a record.
membersOfType :: A.Declaration -> [A.Declaration]
membersOfType = \case
  A.DataDef _ _ _ _ cs -> cs
  A.RecDef _ _ _ _ _ _ ds -> ds
  _ -> []

constraintsTakeRewrite :: Bool
constraintsTakeRewrite = False

constraintsCommand :: Rewrite -> Interaction
constraintsCommand _ = IB.Cmd_constraints

type TCStateRef = IORef TCState

-- | A reference to a copy of a state that shares nothing mutable with it.
copyTCState :: TCState -> IO TCStateRef
copyTCState = newTCStateRef

newTCStateRef :: TCState -> IO TCStateRef
newTCStateRef = newIORef

readTCStateRef :: TCStateRef -> IO TCState
readTCStateRef = readIORef

writeTCStateRef :: TCStateRef -> TCState -> IO ()
writeTCStateRef = writeIORef

prettyGoals :: Goals -> TCM Doc
prettyGoals goals = text <$> EmacsTop.showGoals goals

warningNameString :: WarningName -> String
warningNameString = warningName2String

refreshInverseScope :: TCM ()
refreshInverseScope = pure ()

-- | The label of an aspect that only some versions of Agda have.
aspectLabel :: Asp.Aspect -> Maybe T.Text
aspectLabel _ = Nothing

-- | The extensions of the files Agda reads as modules.
sourceExtensions :: [String]
sourceExtensions = ".agda" : map fst literateProcessors

unknownLibraryField :: LibWarning' -> Maybe String
unknownLibraryField = \case
  UnknownField field -> Just field
