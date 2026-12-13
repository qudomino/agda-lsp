-- | Agda library files (@.agda-lib@): their fields as written, the
--   diagnostics of Agda's parser and of the libraries they name, navigation
--   and completion within them, and the code actions that write them.
module AgdaLsp.Library
  ( isLibraryFile
  , libraryDiagnostics
  , libraryHover
  , libraryDefinition
  , libraryLinks
  , libraryCompletions
  , fillLibraryAction
  , createLibraryAction
  ) where

import Agda.Interaction.Library (AgdaLibFile (..), findLib', getInstalledLibraries, parseLibName)
import Agda.Interaction.Library.Base (LibName (..), LibParseError (..), LibWarning', runLibM)
import Agda.Interaction.Library.Parse (parseLibFile, runP)
import Agda.Syntax.Common.Pretty (prettyShow)
import Agda.Syntax.Concrete qualified as C
import Agda.Syntax.Parser (runPMIO)
import Agda.Syntax.Position qualified as P
import Agda.Utils.FileName (absolute)
import Agda.Utils.Null (empty)
import AgdaLsp.Agda.Compat qualified as Compat
import AgdaLsp.Text
import Control.Exception (IOException, evaluate, finally, try)
import Control.Lens ((&), (?~), (^.))
import Control.Monad (filterM)
import Data.Char (isSpace, ord)
import Data.Foldable (toList)
import Data.List (isPrefixOf, nub)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Map.Strict qualified as M
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Language.LSP.Protocol.Lens qualified as L
import Language.LSP.Protocol.Types
import System.Directory (doesDirectoryExist, doesFileExist, getTemporaryDirectory, listDirectory, removeFile)
import System.FilePath (isAbsolute, joinPath, makeRelative, normalise, splitDirectories, takeBaseName, takeDirectory, takeExtension, takeFileName, (</>))
import System.IO (hClose, hSetEncoding, openTempFile, utf8)

isLibraryFile :: FilePath -> Bool
isLibraryFile = (== ".agda-lib") . takeExtension

-- | A word of a library file: its text, after escapes are read, and where it
--   is written, as a line and a span of code points.
data Item = Item {itemText :: T.Text, itemLine :: Int, itemFrom :: Int, itemTo :: Int}

data Field = Field {fieldName :: Item, fieldItems :: [Item]}

data Line = Header Item [Item] | Content Int Int T.Text

knownFields :: [T.Text]
knownFields = ["name", "include", "depend", "flags"]

fieldDescription :: T.Text -> Maybe T.Text
fieldDescription = \case
  "name" -> Just "The name of the library, by which other libraries depend on it. A version can follow it after a dash, as in `mylib-1.2`."
  "include" -> Just "The directories, relative to this file, that hold the modules of the library."
  "depend" -> Just "The libraries whose modules this library imports, by name. A name without a version stands for the installed library of that name with the highest version."
  "flags" -> Just "Options of Agda that apply to every module of the library."
  _ -> Nothing

-- | Agda's line comments in library files: from @--@ followed by white
--   space to the end of the line, with the white space before them.
stripComment :: T.Text -> T.Text
stripComment = T.stripEnd . go
  where
    go t = case T.breakOn "--" t of
      (before, rest)
        | T.null rest -> before
        | Just (c, _) <- T.uncons (T.drop 2 rest), isSpace c -> before
        | otherwise -> before <> "-" <> go (T.drop 1 rest)

scanLine :: Int -> T.Text -> Maybe Line
scanLine l raw = case T.uncons s of
  Nothing -> Nothing
  Just (c, _)
    | isSpace c -> let content = T.stripStart s in Just (Content l (T.length s - T.length content) content)
    | otherwise -> case T.breakOn ":" s of
        (h, rest) | Just (':', after) <- T.uncons rest, [name] <- T.words h ->
          let content = T.stripStart after
              start = T.length s - T.length content
           in Just (Header (Item name l 0 (T.length name)) [Item content l start (T.length s) | not (T.null content)])
        _ -> Nothing
  where
    s = stripComment raw

fields :: TextIndex -> [Field]
fields ti = group (mapMaybe (\l -> scanLine l (lineText ti l)) [0 .. lineCount ti - 1])
  where
    group = \case
      Header name first : rest ->
        let (contents, rest') = span isContent rest
            pieces = first <> [Item t l c (c + T.length t) | Content l c t <- contents]
         in Field name (concatMap (split (itemText name)) pieces) : group rest'
      _ : rest -> group rest
      [] -> []
    isContent = \case
      Content {} -> True
      Header {} -> False

split :: T.Text -> Item -> [Item]
split field (Item t l c _) = case field of
  "depend" -> wordsAt (\ch -> ch == ',' || isSpace ch)
  "include" -> pathsAt c (T.unpack t)
  _ -> wordsAt isSpace
  where
    wordsAt sep = go c (T.unpack t)
      where
        go _ [] = []
        go col s@(ch : rest)
          | sep ch = go (col + 1) rest
          | otherwise = let (w, rest') = break sep s in Item (T.pack w) l col (col + length w) : go (col + length w) rest'
    pathsAt _ [] = []
    pathsAt col (' ' : rest) = pathsAt (col + 1) rest
    pathsAt col s = let (w, n, rest) = path s in Item (T.pack w) l col (col + n) : pathsAt (col + n) rest
    path = \case
      '\\' : ' ' : r -> let (w, n, rest) = path r in (' ' : w, n + 2, rest)
      '\\' : '\\' : r -> let (w, n, rest) = path r in ('\\' : w, n + 2, rest)
      ' ' : r -> ("", 0, ' ' : r)
      ch : r -> let (w, n, rest) = path r in (ch : w, n + 1, rest)
      [] -> ("", 0, [])

column :: TextIndex -> Int -> Int -> Position
column ti l c = Position (fromIntegral l) (fromIntegral (utf16Length (T.take c (lineText ti l))))

itemRange :: TextIndex -> Item -> Range
itemRange ti i = Range (column ti (itemLine i) (itemFrom i)) (column ti (itemLine i) (itemTo i))

lineRange :: TextIndex -> Int -> Range
lineRange ti l =
  let s = stripComment (lineText ti l)
      start = T.length s - T.length (T.stripStart s)
   in Range (column ti l start) (column ti l (T.length s))

codePoints :: T.Text -> Int -> Int
codePoints t units = go 0 0 (T.unpack t)
  where
    go acc _ [] = acc
    go acc used (ch : rest)
      | used >= units = acc
      | otherwise = go (acc + 1) (used + if ord ch > 0xFFFF then 2 else 1) rest

data At = OnName Item | OnItem T.Text Item

itemAt :: TextIndex -> Position -> Maybe At
itemAt ti (Position pl pc) =
  listToMaybe ([OnName (fieldName f) | f <- fs, within (fieldName f)] <> [OnItem (itemText (fieldName f)) i | f <- fs, i <- fieldItems f, within i])
  where
    fs = fields ti
    within i = itemLine i == l && itemFrom i <= c && c <= itemTo i
    l = fromIntegral pl
    c = codePoints (lineText ti l) (fromIntegral pc)

-- | The @libraries@ file given by @--library-file@ among Agda's arguments.
libraryFileOption :: [String] -> Maybe FilePath
libraryFileOption = \case
  "--library-file" : file : _ -> Just file
  arg : rest
    | Just file <- T.stripPrefix "--library-file=" (T.pack arg) -> Just (T.unpack file)
    | otherwise -> libraryFileOption rest
  [] -> Nothing

installedLibraries :: [String] -> IO [AgdaLibFile]
installedLibraries args = do
  ((found, _), _) <- runLibM (getInstalledLibraries (libraryFileOption args)) empty
  pure (either (const []) id found)

resolve :: [AgdaLibFile] -> T.Text -> [AgdaLibFile]
resolve libs name = findLib' _libName (parseLibName (T.unpack name)) libs

libraryLabel :: AgdaLibFile -> T.Text
libraryLabel = T.pack . prettyShow . _libName

diagnosticAt :: Range -> DiagnosticSeverity -> T.Text -> Diagnostic
diagnosticAt r severity message = Diagnostic r (Just severity) Nothing Nothing (Just "agda") message Nothing Nothing Nothing

-- | Agda's errors and warnings for a library file's text, which Agda's parser
--   reads from a file of its own, and the libraries it depends on that Agda
--   does not know, and its include directories that do not exist.
libraryDiagnostics :: [String] -> FilePath -> TextIndex -> IO [Diagnostic]
libraryDiagnostics args file ti = do
  (parsed, warnings) <- parseText (indexedText ti)
  let fs = fields ti
      headers name = [fieldName f | f <- fs, itemText (fieldName f) == T.pack name]
      start = Range (Position 0 0) (Position 0 0)
      warned =
        concat
          [ case Compat.unknownLibraryField w of
              Just name -> [diagnosticAt (itemRange ti h) DiagnosticSeverity_Warning (T.pack (prettyShow w)) | h <- headers name]
              Nothing -> [diagnosticAt start DiagnosticSeverity_Warning (T.pack (prettyShow w))]
          | w <- warnings
          ]
  case parsed of
    Left err -> pure (parseError fs headers start err <> warned)
    Right () -> do
      libs <- installedLibraries args
      let dir = takeDirectory file
          depends = [i | f <- fs, itemText (fieldName f) == "depend", i <- fieldItems f, itemText i /= "."]
          includes = [i | f <- fs, itemText (fieldName f) == "include", i <- fieldItems f]
          dependency i = case resolve libs (itemText i) of
            [] -> [diagnosticAt (itemRange ti i) DiagnosticSeverity_Error ("Library '" <> itemText i <> "' not found. Add the path to its .agda-lib file to Agda's libraries file to install it.")]
            [_] -> []
            several -> [diagnosticAt (itemRange ti i) DiagnosticSeverity_Error ("Ambiguous library '" <> itemText i <> "'. It could refer to any one of " <> T.intercalate ", " (map (T.pack . _libFile) several) <> ".")]
      missing <- filterM (fmap not . doesDirectoryExist . (dir </>) . T.unpack . itemText) includes
      pure $
        warned
          <> concatMap dependency depends
          <> [diagnosticAt (itemRange ti i) DiagnosticSeverity_Warning ("The directory '" <> itemText i <> "' does not exist.") | i <- missing]
  where
    parseError fs headers start err = case err of
      DuplicateFields names ->
        [ diagnosticAt (itemRange ti h) DiagnosticSeverity_Error ("Duplicate field: '" <> T.pack name <> "'")
        | name <- nub (toList names)
        , h <- drop 1 (headers name)
        ]
      BadLibraryName _ ->
        [ diagnosticAt (maybe (itemRange ti (fieldName f)) (spanning (fieldItems f)) (listToMaybe (fieldItems f))) DiagnosticSeverity_Error (T.pack (prettyShow err))
        | f <- take 1 [f | f <- fs, itemText (fieldName f) == "name"]
        ]
      MissingFieldName l -> atLine l
      BadFieldName l _ -> atLine l
      MissingColonForField l _ -> atLine l
      ContentWithoutField l -> atLine l
      _ -> [diagnosticAt start DiagnosticSeverity_Error (T.pack (prettyShow err))]
      where
        atLine l = [diagnosticAt (lineRange ti (l - 1)) DiagnosticSeverity_Error (T.pack (prettyShow err))]
        spanning items first = case (itemRange ti first, itemRange ti (last items)) of
          (Range a _, Range _ b) -> Range a b

parseText :: T.Text -> IO (Either LibParseError (), [LibWarning'])
parseText text = do
  tmp <- getTemporaryDirectory
  (path, h) <- openTempFile tmp "agda-lsp.agda-lib"
  ( do
      hSetEncoding h utf8
      TIO.hPutStr h text
      hClose h
      (result, warnings) <- runP <$> parseLibFile path
      let checked = () <$ result
      _ <- evaluate (length (either prettyShow (const "") checked) + length (concatMap prettyShow warnings))
      pure (checked, warnings)
    )
    `finally` (hClose h >> removeFile path)

libraryHover :: [String] -> FilePath -> TextIndex -> Position -> IO (Maybe Hover)
libraryHover args file ti pos = case itemAt ti pos of
  Just (OnName name) -> pure (hover name <$> fieldDescription (itemText name))
  Just (OnItem "depend" i) -> do
    libs <- installedLibraries args
    pure . Just . hover i $ case resolve libs (itemText i) of
      [] -> "No installed library is named `" <> itemText i <> "`."
      found -> T.intercalate "\n\n" [describe lib | lib <- found]
  Just (OnItem "include" i) -> do
    let dir = normalise (takeDirectory file </> T.unpack (itemText i))
    exists <- doesDirectoryExist dir
    pure . Just . hover i $ "`" <> T.pack dir <> "`" <> if exists then "" else "\n\nThis directory does not exist."
  _ -> pure Nothing
  where
    hover i text = Hover (InL (MarkupContent MarkupKind_Markdown text)) (Just (itemRange ti i))
    describe lib =
      "**" <> libraryLabel lib <> "**, `" <> T.pack (_libFile lib) <> "`"
        <> case _libIncludes lib of
          [] -> ""
          dirs -> "\n\nIncludes " <> T.intercalate ", " ["`" <> T.pack (makeRelative (takeDirectory (_libFile lib)) d) <> "`" | d <- dirs] <> "."

libraryDefinition :: [String] -> TextIndex -> Position -> IO [Location]
libraryDefinition args ti pos = case itemAt ti pos of
  Just (OnItem "depend" i) -> do
    libs <- installedLibraries args
    pure [Location (filePathToUri (_libFile lib)) (Range (Position 0 0) (Position 0 0)) | lib <- resolve libs (itemText i)]
  _ -> pure []

-- | Links from the libraries a library file depends on to their library
--   files.
libraryLinks :: [String] -> TextIndex -> IO [DocumentLink]
libraryLinks args ti = do
  libs <- installedLibraries args
  pure
    [ DocumentLink (itemRange ti i) (Just (filePathToUri (_libFile lib))) (Just (T.pack (_libFile lib))) Nothing
    | f <- fields ti
    , itemText (fieldName f) == "depend"
    , i <- fieldItems f
    , [lib] <- [resolve libs (itemText i)]
    ]

blankItem :: T.Text -> CompletionItem
blankItem label = CompletionItem label Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing

-- | Field names at the start of a line, the installed libraries after
--   @depend:@, the directories after @include:@, and the file's own name
--   after @name:@.
libraryCompletions :: [String] -> FilePath -> TextIndex -> Position -> IO [CompletionItem]
libraryCompletions args file ti pos@(Position pl _) = do
  let l = fromIntegral pl
      line = lineText ti l
      c = codePoints line (fromIntegral (pos ^. L.character))
      before = T.take c line
      fs = fields ti
      replacing from text = TextEdit (Range (column ti l from) pos) text
      token sep = T.length (T.dropWhileEnd (not . sep) before)
      current = listToMaybe (reverse [f | f <- fs, itemLine (fieldName f) <= l])
      atFieldName = case T.uncons line of
        Nothing -> True
        Just (ch, _) -> not (isSpace ch) && not (":" `T.isInfixOf` before)
  if atFieldName
    then do
      let present = [itemText (fieldName f) | f <- fs, itemLine (fieldName f) /= l]
      pure
        [ blankItem name & L.kind ?~ CompletionItemKind_Property & L.textEdit ?~ InL (replacing 0 (name <> ": ")) & L.documentation ?~ InR (MarkupContent MarkupKind_Markdown doc)
        | name <- knownFields
        , name `notElem` present
        , Just doc <- [fieldDescription name]
        ]
    else case itemText . fieldName <$> current of
      Just "depend" -> do
        libs <- installedLibraries args
        let from = token (\ch -> ch == ',' || isSpace ch)
            listed = [itemText i | Just f <- [current], i <- fieldItems f, itemLine i /= l || itemTo i < from || itemFrom i > c]
            names = nub (concat [[libraryLabel lib, libNameBase (_libName lib)] | lib <- libs])
        pure
          [ blankItem name & L.kind ?~ CompletionItemKind_Module & L.textEdit ?~ InL (replacing from name) & L.detail ?~ T.intercalate ", " (map (T.pack . _libFile) (resolve libs name))
          | name <- names
          , not (T.null name)
          , name `notElem` listed
          ]
      Just "include" -> do
        let from = token (== ' ')
            typed = T.unpack (T.drop from before)
            (parent, _) = T.breakOnEnd "/" (T.pack typed)
            here = takeDirectory file </> T.unpack parent
        entries <- either (const []) id <$> (try (listDirectory here) :: IO (Either IOException [FilePath]))
        dirs <- filterM (doesDirectoryExist . (here </>)) [e | e <- entries, not ("." `isPrefixOf` e), e /= "_build"]
        pure
          [ blankItem name & L.kind ?~ CompletionItemKind_Folder & L.textEdit ?~ InL (replacing from (parent <> escape name))
          | d <- dirs
          , let name = T.pack d
          ]
      Just "name" -> pure [blankItem name & L.kind ?~ CompletionItemKind_Value & L.textEdit ?~ InL (replacing (token isSpace) name) | let name = libraryName (takeBaseName file)]
      _ -> pure []
  where
    escape = T.replace " " "\\ " . T.replace "\\" "\\\\"

libraryName :: String -> T.Text
libraryName base = case T.words (T.pack base) of
  [] -> "library"
  ws -> T.intercalate "-" ws

minimalLibrary :: T.Text -> T.Text
minimalLibrary name = "name: " <> name <> "\ninclude: .\n"

-- | Fills a library file that holds nothing but white space and comments.
fillLibraryAction :: Uri -> FilePath -> TextIndex -> [CodeAction]
fillLibraryAction uri file ti
  | all (T.null . stripComment) [lineText ti l | l <- [0 .. lineCount ti - 1]] =
      let lastLine = lineCount ti - 1
          end = column ti lastLine (T.length (lineText ti lastLine))
          edit = WorkspaceEdit (Just (M.singleton uri [TextEdit (Range (Position 0 0) end) (minimalLibrary (libraryName (takeBaseName file)))])) Nothing Nothing
       in [CodeAction "Fill in a minimal library file" (Just CodeActionKind_QuickFix) Nothing (Just True) Nothing (Just edit) Nothing Nothing]
  | otherwise = []

-- | Creates a library file for a module that no library file covers, in the
--   root directory of its project, offered on the line of its @module@
--   declaration.
createLibraryAction :: FilePath -> TextIndex -> Range -> IO [CodeAction]
createLibraryAction file ti (Range (Position from _) (Position to _)) = do
  covered <- anyM hasLibraryFile (ancestors (takeDirectory file))
  fp <- absolute file
  (parsed, _) <- runPMIO (Compat.parseModule False (P.mkRangeFile fp Nothing) (T.unpack (indexedText ti)))
  let declared = [n | Right ((m, _), _) <- [parsed], C.Module _ _ n _ _ <- C.modDecls m]
      (header, qualifiers) = case declared of
        n : _ -> (maybe 0 (\p -> fromIntegral (offsetToPosition ti (fromIntegral (P.posPos p)) ^. L.line)) (P.rStart (P.getRange n)), map prettyShow (init (toList (C.qnameParts n))))
        [] -> (0 :: Int, [])
      root
        | not (null qualifiers), reverse qualifiers `isPrefixOf` reverse components = joinPath (take (length components - length qualifiers) components)
        | otherwise = takeDirectory file
      name = libraryName (takeFileName root)
  pure
    [ CodeAction ("Create " <> T.pack (takeFileName target) <> " for this project") (Just CodeActionKind_RefactorRewrite) Nothing Nothing Nothing (Just edit) Nothing Nothing
    | not covered
    , fromIntegral from <= header && header <= fromIntegral to
    , let target = root </> T.unpack name <> ".agda-lib"
          uri = filePathToUri target
          edit =
            WorkspaceEdit
              Nothing
              ( Just
                  [ InR (InL (CreateFile Nothing AString uri (Just (CreateFileOptions (Just False) (Just True))))),
                    InL (TextDocumentEdit (OptionalVersionedTextDocumentIdentifier uri (InR Null)) [InL (TextEdit (Range (Position 0 0) (Position 0 0)) (minimalLibrary name))])
                  ]
              )
              Nothing
    ]
  where
    components = splitDirectories (takeDirectory file)
    ancestors dir = let parent = takeDirectory dir in if parent == dir || not (isAbsolute parent) then [dir] else dir : ancestors parent
    hasLibraryFile dir = do
      entries <- either (const []) id <$> (try (listDirectory dir) :: IO (Either IOException [FilePath]))
      or <$> mapM (\e -> if isLibraryFile e then doesFileExist (dir </> e) else pure False) entries
    anyM p = \case
      [] -> pure False
      x : xs -> p x >>= \b -> if b then pure True else anyM p xs
