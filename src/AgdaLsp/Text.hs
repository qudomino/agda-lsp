-- | Positions in a document's text, in Agda's terms (1-based code point
--   offsets, lines and columns) and in LSP's (0-based lines, UTF-16 columns).
module AgdaLsp.Text
  ( TextIndex
  , agdaText
  , readSourceText
  , indexText
  , indexedText
  , offsetToPosition
  , positionToOffset
  , rangeOfOffsets
  , sliceOffsets
  , lineText
  , lineCount
  , utf16Length
  , Move
  , moveStart
  , moveStartBack
  , moveEnd
  , moveEndWithin
  , moveRange
  , remapping
  , replacement
  , andThen
  , applyChanges
  ) where

import Control.DeepSeq (NFData)
import Control.Monad ((>=>))
import GHC.Generics (Generic)
import Data.ByteString qualified as BS
import Data.Char (ord)
import Data.IntMap.Strict qualified as IM
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Language.LSP.Protocol.Types (Position (..), Range (..))

-- | A document's text as Agda reads it ('agdaText'), with its lines as the
--   editor has them. Offsets are into Agda's text; positions are the
--   editor's (lines end at @\\n@, @\\r\\n@ or @\\r@).
data TextIndex = TextIndex
  { tiText :: T.Text
  , tiLines :: V.Vector T.Text
  , tiStarts :: V.Vector Int
  , tiByStart :: M.Map Int Int
  , tiAgdaCRLF :: IM.IntMap Int
  , tiEditorCRLF :: IM.IntMap Int
  }
  deriving stock (Generic)
  deriving anyclass (NFData)

-- | 'Agda.Utils.IO.UTF8.convertLineEndings' (not exported), which Agda
--   applies to every file it reads, so that offsets and source hashes agree
--   with Agda's.
agdaText :: T.Text -> T.Text
agdaText = T.map convert . T.replace "\r\n" "\n"
  where
    convert = \case
      '\r' -> '\n'
      '\f' -> '\n'
      '\x0085' -> '\n'
      '\x2028' -> '\n'
      '\x2029' -> '\n'
      c -> c

readSourceText :: FilePath -> IO (Maybe T.Text)
readSourceText file = do
  bytes <- BS.readFile file
  pure (either (const Nothing) Just (TE.decodeUtf8' (fromMaybe bytes (BS.stripPrefix "\xEF\xBB\xBF" bytes))))

indexText :: T.Text -> TextIndex
indexText t = TextIndex (agdaText t) (V.fromList (map fst ls)) (V.fromList starts) (M.fromList (zip starts [0 ..])) agdaCRLF editorCRLF
  where
    ls = editorLines t
    starts = scanl (\s (l, end) -> s + T.length l + end) 1 ls
    crlfs = [s + T.length l + 1 | (s, (l, 2)) <- zip starts ls]
    editorCRLF = IM.fromList (zip crlfs [1 ..])
    agdaCRLF = IM.fromList [(q - i, i) | (q, i) <- zip crlfs [1 ..]]

editorLines :: T.Text -> [(T.Text, Int)]
editorLines t = case T.break (\c -> c == '\n' || c == '\r') t of
  (l, rest) -> case T.uncons rest of
    Nothing -> [(l, 0)]
    Just ('\r', rest') | Just ('\n', rest'') <- T.uncons rest' -> (l, 2) : editorLines rest''
    Just (_, rest') -> (l, 1) : editorLines rest'

toEditor :: TextIndex -> Int -> Int
toEditor ti off = off + maybe 0 snd (IM.lookupLT off (tiAgdaCRLF ti))

fromEditor :: TextIndex -> Int -> Int
fromEditor ti off = off - maybe 0 snd (IM.lookupLE off (tiEditorCRLF ti))

indexedText :: TextIndex -> T.Text
indexedText = tiText

lineCount :: TextIndex -> Int
lineCount = V.length . tiLines

lineText :: TextIndex -> Int -> T.Text
lineText ti l = fromMaybe "" (tiLines ti V.!? l)

utf16Length :: T.Text -> Int
utf16Length = T.foldl' (\n c -> n + if ord c > 0xFFFF then 2 else 1) 0

offsetToPosition :: TextIndex -> Int -> Position
offsetToPosition ti agdaOff = case M.lookupLE off (tiByStart ti) of
  Nothing -> Position 0 0
  Just (start, l) -> Position (fromIntegral l) (fromIntegral (utf16Length (T.take (off - start) (lineText ti l))))
  where
    off = toEditor ti agdaOff

positionToOffset :: TextIndex -> Position -> Int
positionToOffset ti (Position l c) =
  let line = fromIntegral l
      start = fromMaybe (maybe 1 (\(s, _) -> s + T.length (lineText ti (V.length (tiLines ti) - 1))) (M.lookupMax (tiByStart ti))) (tiStarts ti V.!? line)
   in fromEditor ti (start + codePoints (fromIntegral c :: Int) (lineText ti line))
  where
    codePoints n t = go 0 0 (T.unpack t)
      where
        go acc _ [] = acc
        go acc used (ch : rest)
          | used >= n = acc
          | otherwise = go (acc + 1) (used + if ord ch > 0xFFFF then 2 else 1) rest

rangeOfOffsets :: TextIndex -> Int -> Int -> Range
rangeOfOffsets ti from to = Range (offsetToPosition ti from) (offsetToPosition ti to)

sliceOffsets :: TextIndex -> Int -> Int -> T.Text
sliceOffsets ti from to = T.take (to - from) (T.drop (from - 1) (tiText ti))

-- | Moves offsets of an old text to a newer one: the replacements that led
--   from one to the other, in order, each of the text from an offset up to
--   another (exclusive) by a number of characters. Offsets inside a replaced
--   region have no counterpart. Text inserted at an offset comes before what
--   starts there and after what ends there, so starts and (exclusive) ends
--   are moved differently. A move holds only numbers, so that keeping one
--   keeps no text alive.
newtype Move = Move [Replacement]
  deriving stock (Show, Generic)
  deriving anyclass (NFData)

data Replacement = Replacement !Int !Int !Int
  deriving stock (Show, Generic)
  deriving anyclass (NFData)

instance Semigroup Move where
  Move a <> Move b = Move (a <> b)

instance Monoid Move where
  mempty = Move []

moveStart :: Move -> Int -> Maybe Int
moveStart (Move rs) = foldl (>=>) Just [start r | r <- rs]
  where
    start (Replacement from to len) off
      | off < from = Just off
      | off >= to = Just (off + len - (to - from))
      | otherwise = Nothing

-- | The offset that 'moveStart' moves to the given one.
moveStartBack :: Move -> Int -> Maybe Int
moveStartBack (Move rs) = foldl (>=>) Just [back r | r <- reverse rs]
  where
    back (Replacement from to len) off
      | off < from = Just off
      | off >= from + len = Just (off - len + (to - from))
      | otherwise = Nothing

moveEnd :: Move -> Int -> Maybe Int
moveEnd (Move rs) = foldl (>=>) Just [end r | r <- rs]
  where
    end (Replacement from to len) off
      | off <= from = Just off
      | off > to = Just (off + len - (to - from))
      | otherwise = Nothing

-- | Like 'moveEnd', but an end inside a replaced region, or at its end, moves
--   to the end of what replaced it.
moveEndWithin :: Move -> Int -> Int
moveEndWithin (Move rs) off = foldl end off rs
  where
    end o (Replacement from to len)
      | o <= from = o
      | otherwise = max (from + len) (o + len - (to - from))

moveRange :: Move -> (Int, Int) -> Maybe (Int, Int)
moveRange m (from, to) = do
  a <- moveStart m from
  b <- moveEnd m to
  Just (a, max a b)

remapping :: T.Text -> T.Text -> (Move, (Int, Int))
remapping old new =
  let common a b = length (takeWhile id (zipWith (==) (T.unpack a) (T.unpack b)))
      !p = common old new
      !q = minimum [T.length old - p, T.length new - p, common (T.reverse old) (T.reverse new)]
      !oldEnd = T.length old - q
   in (replacement (p + 1) (oldEnd + 1) (T.length new - T.length old + oldEnd - p), (p + 1, oldEnd + 1))

-- | The move of replacing the text from offset @from@ up to @to@ (exclusive)
--   by @len@ characters.
replacement :: Int -> Int -> Int -> Move
replacement from to len = Move [Replacement from to len]

-- | The first move, then the second.
andThen :: Move -> Move -> Move
andThen = (<>)

-- | Applies an editor's content changes (ranges in the text as each previous
--   change left it) to a text, with the move from the old text to the new.
applyChanges :: T.Text -> [Either (Position, Position, T.Text) T.Text] -> (T.Text, Move)
applyChanges = go mempty
  where
    go move text [] = (text, move)
    go move text (Right whole : rest) = go (move `andThen` fst (remapping (agdaText text) (agdaText whole))) whole rest
    go move text (Left (from, to, new) : rest) =
      let ti = indexText text
          editorOffset p = toEditor ti (positionToOffset ti p)
          a = editorOffset from
          b = max a (editorOffset to)
          text' = T.take (a - 1) text <> new <> T.drop (b - 1) text
          (agdaMove, _) = remapping (agdaText text) (agdaText text')
          simple = not (T.any (`elem` ['\r', '\n']) (T.take 1 (T.drop (a - 2) text) <> new <> T.take 1 (T.drop (b - 1) text)))
       in go (move `andThen` (if simple then replacement (fromEditor ti a) (fromEditor ti b) (T.length new) else agdaMove)) text' rest
