-- | The table of variables that have a name outside the store, with the cell
-- where each lives.
--
-- The constraint store and exported answers know a variable by its number, so
-- the machine looks cells up by number. A backtrack discards all cells above
-- an address, and with them their names, so the table is also ordered by
-- address: discarding costs what is discarded, however many names remain.
module Infera.Core.Named
  ( Named,
    empty,
    fromCells,
    toCells,
    cellOf,
    cells,
    name,
    below,
    before,
  )
where

import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IM
import Data.IntSet (IntSet)
import qualified Data.IntSet as IS
import Data.List (foldl')

-- | Two views of one relation. A name has one cell. A cell normally has one
-- name; a set keeps the views equal where it has more.
data Named = Named !(IntMap Int) !(IntMap IntSet)

empty :: Named
empty = Named IM.empty IM.empty

fromCells :: IntMap Int -> Named
fromCells byName = Named byName (IM.fromListWith IS.union [(cell, IS.singleton v) | (v, cell) <- IM.toList byName])

toCells :: Named -> IntMap Int
toCells (Named byName _) = byName

-- | The cell of a named variable.
cellOf :: Int -> Named -> Maybe Int
cellOf v (Named byName _) = IM.lookup v byName

-- | Every cell that has a name.
cells :: Named -> [Int]
cells (Named byName _) = IM.elems byName

-- | Name a cell. A name given again moves to the new cell.
name :: Int -> Int -> Named -> Named
name v cell (Named byName byCell) = Named (IM.insert v cell byName) (IM.insertWith IS.union cell (IS.singleton v) moved)
  where
    moved = case IM.lookup v byName of
      Just old | old /= cell -> IM.update without old byCell
      _ -> byCell
    without vs = let left = IS.delete v vs in if IS.null left then Nothing else Just left

-- | Only the names of cells below an address.
below :: Int -> Named -> Named
below top (Named byName byCell) = Named (foldl' (\m vs -> IS.foldl' (flip IM.delete) m vs) byName dropped) kept
  where
    (kept, at, above) = IM.splitLookup top byCell
    dropped = maybe id (:) at (IM.elems above)

-- | Only the names below a number, and the cells that had others, each with
-- its newest name that is left.
before :: Int -> Named -> (Named, [(Int, Maybe Int)])
before first named@(Named byName byCell)
  | null gone = (named, [])
  | otherwise = (Named older (foldl' (\cells' (cell, _) -> IM.update without cell cells') byCell changed), changed)
  where
    (older, at, above) = IM.splitLookup first byName
    gone = maybe id (:) at (IM.elems above)
    changed = [(cell, fst <$> (IM.lookup cell byCell >>= IS.maxView . newest)) | cell <- IS.toList (IS.fromList gone)]
    newest = fst . IS.split first
    without vs = let left = newest vs in if IS.null left then Nothing else Just left
