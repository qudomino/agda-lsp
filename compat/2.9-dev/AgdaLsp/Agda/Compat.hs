module AgdaLsp.Agda.Compat
  ( AbstractModule (..)
  , AbstractName (..)
  , KindOfName (..)
  , currentHighlighting
  , getBackends
  , moduleToSource
  , prettyInferredType
  , prettyInfoError
  , prettyNormalForm
  , runningInfoText
  , setBackends
  , setCurrentFilePath
  ) where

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
import Data.Text qualified as T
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
