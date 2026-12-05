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
  , setBackends
  , setCurrentFilePath
  ) where

import Agda.Syntax.Abstract.Name (AbstractModule (..), AbstractName (..), KindOfName (..))
import Agda.Interaction.Base (CommandState (..))
import Agda.Interaction.Command (CommandM)
import Agda.Interaction.EmacsTop (prettyInferredType, prettyInfoError, prettyNormalForm)
import Agda.Interaction.Highlighting.Precise (HighlightingInfo)
import Agda.Interaction.Response (Response, Response_boot (..))
import Agda.TypeChecking.Monad (Backend, ModuleToSourceId, TCM, lensBackends, lensModuleToSourceId, setSession, useSession)
import Agda.Utils.FileName (AbsolutePath)
import Control.Monad.State (modify)

setCurrentFilePath :: AbsolutePath -> CommandM ()
setCurrentFilePath fp = modify \st -> st {theCurrentFilePath = Just fp}

getBackends :: TCM [Backend]
getBackends = useSession lensBackends

setBackends :: [Backend] -> TCM ()
setBackends = setSession lensBackends

currentHighlighting :: Response -> Maybe HighlightingInfo
currentHighlighting = \case
  Resp_HighlightingInfo info _ _ _ Nothing -> Just info
  _ -> Nothing

moduleToSource :: TCM ModuleToSourceId
moduleToSource = useSession lensModuleToSourceId
