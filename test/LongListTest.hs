{-# LANGUAGE OverloadedStrings #-}
-- | Lists that take more cells than compiled code finds above the top of the
-- heap when it is called. It asks for more and is called again, and does not
-- leave the rest of the list to the interpreter, which is ten times slower.
module LongListTest (longListGroup) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import CoreTest (Observed (..), observe)
import Data.IORef (readIORef)
import Hedgehog
import Infera hiding (solveQuery)
import qualified Infera.Core as Core
import Infera.Core.Jit (leftForRoom)
import qualified Infera.Core.Share as Share
import SplitTest (sharing)

longListGroup :: Group
longListGroup = Group "long lists in compiled code" [("compiled code makes long lists to their end", prop_long_lists)]

-- `range` and `squares` have loops made for their shape, `pairs` and `evens`
-- are compiled clause by clause, and each kind asks for cells in its own way.
-- A loop finds 393,216 cells at first and a compiled clause 524,288, and
-- an element takes two cells or more.
program :: String
program =
  unlines
    [ "<- notable.",
      "range A B [] <- A > B.",
      "range A B [A | T] <- A <= B, A1 is A + 1, range A1 B T.",
      "squares [] [].",
      "squares [X | Xs] [Y | Ys] <- Y is X * X, squares Xs Ys.",
      "pairs A B [] <- A > B.",
      "pairs A B [p A A1 | T] <- A <= B, A1 is A + 2 - 1, pairs A1 B T.",
      "evens [] [].",
      "evens [X | Xs] [X | Ys] <- 0 is X % 2, evens Xs Ys.",
      "evens [X | Xs] Ys <- 1 is X % 2, evens Xs Ys.",
      "last_of [X] X.",
      "last_of [_ | T] X <- last_of T X.",
      "pick X [X | _].",
      "pick X [_ | T] <- pick X T.",
      "ranged N K X <- range 1 N L, length L K, last_of L X.",
      "squared N K X <- range 1 N L, squares L M, length M K, last_of M X.",
      "paired N K X <- pairs 1 N L, length L K, last_of L X.",
      "halved N K X <- range 1 N L, evens L M, length M K, last_of M X.",
      "twice N K X <- range 1 N L, last_of L X, range 1 N L, length L K.",
      "again 0 _.",
      "again I N <- I > 0, paired N _ _, ranged N _ _, J is I - 1, again J N."
    ]

prop_long_lists :: Property
prop_long_lists = withTests 1 . property $ do
  loaded <- either (\e -> annotate e >> failure) pure (loadProgramText program)
  before <- evalIO (readIORef leftForRoom)
  -- A search that is divided stops its compiled code and lets it go on, and
  -- its shares begin with stores of their own: the same must hold there.
  forM_ modes $ \(mode, cores) -> forM_ cases $ \(text, answers) -> do
    annotate (show mode ++ ": " ++ text)
    query <- either (\e -> annotate e >> failure) pure (parseQuery text)
    seen <- evalIO (sharing mode cores (let found = observe query (Core.solveQuery loaded query) in found <$ evaluate (length (show found))))
    seen === Observed answers [] False
  after <- evalIO (readIORef leftForRoom)
  after === before
  where
    modes = [(Share.Alone, 1), (Share.WhenWorthwhile, 4), (Share.AtEveryCall 50000 False, 4), (Share.AtEveryCall 50000 True, 4)]
    cases =
      [ ("ranged 300000 K X?", ["K = 300000, X = 300000"]),
        ("squared 300000 K X?", ["K = 300000, X = 90000000000"]),
        ("paired 300000 K X?", ["K = 300000, X = p 300000 300001"]),
        ("halved 300000 K X?", ["K = 150000, X = 300000"]),
        -- The room that one call has needed is there for the next ones.
        ("again 4 300000?", ["true."]),
        -- With alternatives that are older and newer than the list.
        ("pick N [200000, 300000, 10], paired N K X?", ["N = 200000, K = 200000, X = p 200000 200001", "N = 300000, K = 300000, X = p 300000 300001", "N = 10, K = 10, X = p 10 11"]),
        ("findall (K - X) (pick N [300000, 5, 250000], squared N K X) L?", ["L = [300000 - 90000000000, 5 - 25, 250000 - 62500000000]"]),
        ("aggregate_all count (pick N [300000, 300000], paired N _ _) C?", ["C = 2"]),
        -- A list whose end is given, and one that does not fit what is given.
        ("twice 300000 K X?", ["K = 300000, X = 300000"]),
        ("length L 250000, range 1 300000 L?", []),
        ("pairs 1 250000 L, pairs 1 250001 L?", []),
        -- `last_of` leaves a choice at the end of the list, and here the
        -- interpreter calls it, with a list that compiled code has made. It
        -- went down the whole list for each tail: minutes instead of 0.1 s.
        ("findall X (pairs 1 300000 L, last_of L X) Xs?", ["Xs = [p 300000 300001]"])
      ]
