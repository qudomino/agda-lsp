-- | Positions in a document's text, in Agda's terms (1-based code point
--   offsets, lines and columns) and in LSP's (0-based lines, UTF-16 columns).
module AgdaLsp.Text
  ( TextIndex
  , indexText
  , indexedText
  , offsetToPosition
  , lineColToPosition
  , positionToOffset
  , rangeOfOffsets
  , sliceOffsets
  , lineText
  , lineCount
  , utf16Length
  , remapping
  ) where

import Data.Char (ord)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Vector qualified as V
import Language.LSP.Protocol.Types (Position (..), Range (..))

data TextIndex = TextIndex
  { tiText :: T.Text
  , tiLines :: V.Vector T.Text
  , tiStarts :: V.Vector Int
  , tiByStart :: M.Map Int Int
  }

indexText :: T.Text -> TextIndex
indexText t = TextIndex t (V.fromList ls) (V.fromList starts) (M.fromList (zip starts [0 ..]))
  where
    ls = T.splitOn "\n" t
    starts = scanl (\s l -> s + T.length l + 1) 1 ls

indexedText :: TextIndex -> T.Text
indexedText = tiText

lineCount :: TextIndex -> Int
lineCount = V.length . tiLines

lineText :: TextIndex -> Int -> T.Text
lineText ti l = fromMaybe "" (tiLines ti V.!? l)

utf16Length :: T.Text -> Int
utf16Length = T.foldl' (\n c -> n + if ord c > 0xFFFF then 2 else 1) 0

offsetToPosition :: TextIndex -> Int -> Position
offsetToPosition ti off = case M.lookupLE off (tiByStart ti) of
  Nothing -> Position 0 0
  Just (start, l) -> Position (fromIntegral l) (fromIntegral (utf16Length (T.take (off - start) (lineText ti l))))

lineColToPosition :: TextIndex -> Int -> Int -> Position
lineColToPosition ti line col =
  Position (fromIntegral (line - 1)) (fromIntegral (utf16Length (T.take (col - 1) (lineText ti (line - 1)))))

positionToOffset :: TextIndex -> Position -> Int
positionToOffset ti (Position l c) =
  let line = fromIntegral l
      start = fromMaybe (T.length (tiText ti) + 1) (tiStarts ti V.!? line)
   in start + codePoints (fromIntegral c :: Int) (lineText ti line)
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

remapping :: T.Text -> T.Text -> (Int -> Maybe Int, (Int, Int))
remapping old new =
  let common a b = length (takeWhile id (zipWith (==) (T.unpack a) (T.unpack b)))
      p = common old new
      q = minimum [T.length old - p, T.length new - p, common (T.reverse old) (T.reverse new)]
      oldEnd = T.length old - q
      delta = T.length new - T.length old
      move off
        | off <= p + 1 = Just off
        | off > oldEnd = Just (off + delta)
        | otherwise = Nothing
   in (move, (p + 1, oldEnd + 1))
