-- | Definitions by binding site, so that finding the names a document's
--   tokens refer to does not scan every imported definition on each check.
module AgdaLsp.SiteIndex (SiteIndex, Site, newSiteIndex, siteOf, definitionsAt) where

import Agda.Syntax.Abstract.Name qualified as A
import Agda.Syntax.Common.Pretty (prettyShow)
import Agda.Syntax.Position qualified as P
import Agda.Syntax.TopLevelModuleName (TopLevelModuleName)
import Agda.TypeChecking.Monad
import Agda.Utils.Hash (Hash)
import Agda.Utils.Lens ((^.))
import Control.Monad.IO.Class (liftIO)
import Data.HashMap.Strict qualified as HMap
import Data.IORef
import Data.Map.Strict qualified as M
import Data.Set qualified as S
import Data.Text qualified as T

-- | A binding site: the module, and the offset in its file.
type Site = (T.Text, Int)

-- | The sites of the definitions of every loaded module, kept until a
--   module is loaded, dropped or changes.
newtype SiteIndex = SiteIndex (IORef (Maybe ([(TopLevelModuleName, Hash)], M.Map Site A.QName)))

newSiteIndex :: IO SiteIndex
newSiteIndex = SiteIndex <$> newIORef Nothing

siteOf :: A.QName -> Maybe Site
siteOf q = do
  let r = A.nameBindingSite (A.qnameName q)
  st <- P.rStart r
  m <- P.rangeModule r
  Just (T.pack (prettyShow m), fromIntegral (P.posPos st))

loadedSites :: SiteIndex -> TCM (M.Map Site A.QName)
loadedSites (SiteIndex ref) = do
  visited <- getVisitedModules
  let key = [(m, iFullHash (miInterface mi)) | (m, mi) <- M.toList visited]
  cached <- liftIO (readIORef ref)
  case cached of
    Just (k, sites) | k == key -> pure sites
    _ -> do
      let sites =
            M.fromList
              [ (site, q)
              | mi <- M.elems visited
              , (q, d) <- HMap.toList (iSignature (miInterface mi) ^. sigDefinitions)
              , not (defCopy d)
              , Just site <- [siteOf q]
              ]
      liftIO (writeIORef ref (Just (key, sites)))
      pure sites

-- | The definitions at the given sites: of the module being checked, and
--   of the modules it imports.
definitionsAt :: SiteIndex -> S.Set Site -> TCM [(Site, A.QName, Definition)]
definitionsAt index wanted = do
  loaded <- loadedSites index
  current <- useTC (stSignature . sigDefinitions)
  imported <- useTC (stImports . sigDefinitions)
  let own = [(s, q, d) | (q, d) <- HMap.toList current, not (defCopy d), Just s <- [siteOf q], S.member s wanted]
      others = [(s, q, d) | s <- S.toList wanted, Just q <- [M.lookup s loaded], Just d <- [HMap.lookup q imported <|> HMap.lookup q current]]
  pure (M.elems (M.fromList [(s, (s, q, d)) | (s, q, d) <- others <> own]))
  where
    a <|> b = maybe b Just a
