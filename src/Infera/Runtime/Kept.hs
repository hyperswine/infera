{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE MagicHash #-}

-- | Pure searches that leave their large values in the engine's store.
--
-- A search works on a copy of the values that its goals reach, and its answer
-- is copied out again. For a loop that hands a growing table from turn to
-- turn, that would make every turn take as long as the table is large. So the
-- store is kept from search to search, and the large values stay in it: goals
-- are given the address of a value that is there, and of an answer only the
-- parts that the search has built are copied.
--
-- Nothing depends on what is in the store. It can be emptied between any two
-- searches, and then it fills again with what the next ones use.
module Infera.Runtime.Kept
  ( Kept,
    newKept,
    settle,
    patience,
    seek,
  )
where

import Control.Monad (forM, forM_, unless, when, zipWithM, zipWithM_)
import Data.Array.Base (getNumElements, unsafeRead, unsafeWrite)
import Data.Array.IO (IOArray, newArray)
import Data.Bits ((.|.))
import Data.IORef
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl', nub)
import qualified Data.Map.Lazy as Map
import Data.Maybe (catMaybes, fromMaybe, isNothing)
import GHC.Exts (isTrue#, reallyUnsafePtrEquality#)
import Infera.CLP (emptyStore, stSubst)
import Infera.Core.Compile (ProgramScope, arithOp, closedSort, programScope, scopeSymbols)
import Infera.Core.Run
import Infera.Core.Store
import qualified Infera.Engine.Types as R
import Infera.Error (SolveError (..), renameErrorVars)
import Infera.Program (PredKey, Program)
import Infera.Runtime.State
import Infera.Stratification (needsWellFounded)
import Infera.Syntax
import Infera.Unify (Subst, walk)
import System.IO.Unsafe (unsafeInterleaveIO, unsafePerformIO)

-- | A value of so many parts is written into the goals. A larger one is
-- passed by its address.
small :: Int
small = 16

-- | The store starts with this many cells for the variables of the goals.
reserved :: Int
reserved = 256

-- | The store that the searches of a program share.
data Kept = Kept
  { program :: !Program,
    naming :: !Naming,
    -- | Its negations need more than one search, which 'ask' takes care of.
    founded :: !Bool,
    -- | Nothing while a search uses it, and after one has moved its values.
    current :: !(IORef (Maybe Shelf)),
    -- | How large the state of the program was when that was last known.
    live :: !(IORef Int),
    facts :: !(IORef Facts),
    searches :: !(IORef Int)
  }

data Shelf = Shelf
  { scope :: !ProgramScope,
    store :: !Store,
    -- | What the last answer adds to the store. It has to wait for the next
    -- search: until then the last one can go on, in the cells it would take.
    late :: !Store,
    -- | How much is in the store: cells, boxed values, and characters of
    -- text.
    cells, boxes, characters :: !(IORef Int),
    -- | The most that one search has brought in since the store was empty.
    largest :: !(IORef Int),
    -- | The term of each structure in the store, by its address.
    terms :: !(IORef (IOArray Int Term)),
    -- | Where the values of the program's variables are.
    places :: !(IORef (IM.IntMap Place)),
    -- | The values that the last searches were given or have built, the
    -- latest one first.
    recent :: !(IORef [Word'])
  }

-- | The closed term of a value, and its word. The term tells whether a
-- variable still has that value: after backtracking it can have another.
data Place = Place !Term !Word'

-- | The facts of dynamic predicates in a state, and as the engine has them.
data Facts = Facts !(Map.Map PredKey [(Term, Int)]) !DynamicDb

newKept :: Program -> Naming -> IO Kept
newKept p n = Kept p n (needsWellFounded p) <$> newIORef Nothing <*> newIORef 0 <*> newIORef (Facts Map.empty Map.empty) <*> newIORef 0

-- | How many steps of a unification to take before it is left to a search:
-- the engine knows which values are closed, and does not look through those.
-- Not all programs get searches that are given addresses.
patience :: Kept -> Int
patience kept = if founded kept then maxBound else 100

-- | The program has dropped bindings: its state is this now, and so large.
settle :: Kept -> State -> Int -> IO ()
settle kept st size = do
  writeIORef (live kept) size
  readIORef (current kept) >>= mapM_ (\s -> modifyIORef' (places s) (`IM.intersection` substitution st))

newShelf :: Program -> IO Shelf
newShelf p = do
  known <- programScope p
  main <- newSmallStore (scopeSymbols known)
  _ <- reserveCells main reserved
  Shelf known main
    <$> newSmallStore (scopeSymbols known)
    <*> newIORef reserved
    <*> newIORef 0
    <*> newIORef 0
    <*> newIORef 0
    <*> (noTerms >>= newIORef)
    <*> newIORef IM.empty
    <*> newIORef []

noTerms :: IO (IOArray Int Term)
noTerms = newArray (0, 4095) (Atom "")

-- | The store for the next search, with what the last answer added to it. If
-- it would hold much more than the program can still use, it is emptied.
ready :: Kept -> IO Shelf
ready kept = do
  found <- readIORef (current kept)
  writeIORef (current kept) Nothing
  case found of
    Nothing -> newShelf (program kept)
    Just s -> do
      used <- readIORef (cells s)
      new <- heapTop (late s)
      text <- readIORef (characters s)
      most <- (\n k -> max 16384 (3 * max n k)) <$> readIORef (live kept) <*> readIORef (largest s)
      tooLarge <- outgrown (store s) most
      if used + new + text <= most
        then s <$ (readIORef (boxes s) >>= resetStore (store s) used >> add s new)
        else if tooLarge then newShelf (program kept) else s <$ clear s
  where
    add s new = do
      forM_ [0 .. new - 1] $ \i -> readCell (late s) i >>= pushCell (store s)
      (_, more) <- localBoxStats (late s)
      forM_ [1 .. more] $ \i -> boxed (late s) (boxWord (negate i)) >>= box (store s)
      resetStore (late s) 0 0
    clear s = do
      resetStore (store s) reserved 0
      resetStore (late s) 0 0
      mapM_ (`writeIORef` 0) [characters s, largest s]
      noTerms >>= writeIORef (terms s)
      writeIORef (places s) IM.empty
      writeIORef (recent s) []

-- | Both are the same object in memory.
same :: a -> a -> Bool
same !a !b = isTrue# (reallyUnsafePtrEquality# a b)

termAt :: Shelf -> Word' -> IO Term
termAt s w = readIORef (terms s) >>= \table -> unsafeRead table (valOf w)

setTerm :: Shelf -> Word' -> Term -> IO ()
setTerm s w !t = do
  table <- readIORef (terms s)
  size <- getNumElements table
  room <-
    if valOf w < size
      then pure table
      else do
        larger <- newArray (0, 2 * max size (valOf w) - 1) (Atom "")
        forM_ [0 .. size - 1] $ \i -> unsafeRead table i >>= unsafeWrite larger i
        larger <$ writeIORef (terms s) larger
  unsafeWrite room (valOf w) t

-- | Remember a value as one of the last ones used.
use :: Shelf -> [Word'] -> IO ()
use s ws = unless (null ws) $ do
  old <- readIORef (recent s)
  let first = nub ws
      !new = take 32 (first ++ filter (`notElem` first) old)
  length new `seq` writeIORef (recent s) new

-- | The address of a variable's value, if it is known to be in the store.
find :: Shelf -> VarId -> Term -> IO (Maybe Word')
find s v t = do
  place <- IM.lookup v <$> readIORef (places s)
  case place of
    Just (Place t' w) | same t t' -> pure (Just w)
    _ | large small [t] -> do
          found <- readIORef (recent s) >>= part (200 :: Int)
          forM_ found $ \w -> modifyIORef' (places s) (IM.insert v (Place t w))
          pure found
      | otherwise -> pure Nothing
  where
    large n ts = n < 0 || case ts of
      [] -> False
      Compound _ xs : rest -> large (n - 1 :: Int) (xs ++ rest)
      _ : rest -> large (n - 1) rest
    -- A program that takes a value apart takes it from the top.
    part n ws = case ws of
      w : rest
        | n == 0 -> pure Nothing
        | tagOf w /= tagStr -> part n rest
        | otherwise -> do
            t' <- termAt s w
            if same t t'
              then pure (Just w)
              else do
                functor <- readCell (store s) (valOf w)
                inner <- forM [1 .. funArity functor] $ \i -> readCell (store s) (valOf w + i)
                part (n - 1) (rest ++ inner)
      [] -> pure Nothing

-- ─── GOALS ───────────────────────────────────────────────────────────────────

-- | A search as the engine is given it.
data Request = Request
  { asked :: [Term],
    -- | The variables of the program that the search has as 0, 1, ….
    names :: !(IM.IntMap VarId),
    -- | The values of the variables that follow.
    given :: [Word'],
    -- | The bindings of the state. Values that are in the store now are
    -- closed here.
    bindings :: !Subst
  }

-- | A variable that goals reach, at the end of its chain.
data Met
  = Unbound !VarId
  | Bound !VarId !Term !Extent

-- | How many parts a term has, counted as far as it matters, and whether it
-- can be in the store: it has no unbound variable and no arithmetic. What the
-- engine makes of @1 + 2@ in a goal depends on where it stands, which it can
-- only see if it is written there. A constant has no parts.
data Extent = Extent !Int !Bool

-- | Nothing if the goals have more variables than there are cells for them.
request :: Shelf -> Naming -> State -> [Term] -> IO (Maybe Request)
request s order st goals0 = do
  met <- newIORef IM.empty
  unbound <- newIORef []
  let survey v = do
        known <- IM.lookup v <$> readIORef met
        case known of
          Just m -> pure m
          Nothing -> do
            m <- case IM.lookup v binds of
              Nothing -> Unbound v <$ modifyIORef' unbound (v :)
              Just t -> case end binds t of
                Var w -> survey w
                t' -> Bound v t' <$> extent v t'
            modifyIORef' met (IM.insert v m)
            pure m
      extent v t = case t of
        Compound _ _ -> find s v t >>= maybe (measure 0 True [t]) (const (pure (Extent (small + 1) True)))
        _ -> pure (Extent 0 True)
      measure !n !closed ts = case ts of
        [] -> pure (Extent n closed)
        Compound f xs : rest -> measure (n + 1) (closed && isNothing (arithOp f (length xs))) (xs ++ rest)
        Var v : rest -> do
          m <- survey v
          case m of
            Unbound _ -> measure (n + 1) False rest
            Bound _ _ (Extent k whole) -> measure (min (small + 1) (n + k)) (closed && whole) rest
        _ : rest -> measure (n + 1) closed rest
  _ <- measure 0 True goals

  inOrder <- reverse <$> readIORef unbound
  let name = IM.fromDistinctAscList (zip [0 ..] (case order of ByMention -> inOrder; ByAge -> IS.toAscList (IS.fromList inOrder)))
      number = IM.fromList [(v, i) | (i, v) <- IM.toList name]
      n = length inOrder
  written <- newIORef IM.empty
  passed <- newIORef (n, [])
  closed <- newIORef binds
  let -- What stands for a variable in the goals.
      mention v = do
        m <- survey v
        case m of
          Unbound w -> pure (Var (number IM.! w))
          Bound w t (Extent size whole) -> do
            known <- IM.lookup w <$> readIORef written
            case known of
              Just t' -> pure t'
              Nothing -> do
                t' <- if whole && size > small then place w t >>= pass else write t
                modifyIORef' written (IM.insert w t')
                pure t'
      write t = case t of
        Var v -> mention v
        Compound f ts -> Compound f <$> mapM write ts
        _ -> pure t
      pass w = do
        (!i, others) <- readIORef passed
        Var i <$ writeIORef passed (i + 1, w : others)

      -- Put a closed value into the store, unless it is there.
      place v t = find s v t >>= \found -> case found of
        Just w -> pure w
        Nothing -> do
          Built changed t' w <- build t
          when changed (modifyIORef' closed (IM.insert v t'))
          modifyIORef' (places s) (IM.insert v (Place t' w))
          pure w
      build t = case t of
        Var v -> do
          m <- survey v
          case m of
            Bound w t' (Extent size _)
              | size > small -> place w t' >>= \word -> (\t'' -> Built True t'' word) <$> termAt s word
              | otherwise -> (\(Built _ t'' word) -> Built True t'' word) <$> build t'
            Unbound _ -> error "Infera.Runtime.Kept: a closed term with an unbound variable"
        Compound f ts -> do
          parts <- mapM build ts
          functor <- (\i -> funWord i (length ts)) <$> internFunctor (symbols (store s)) f (length ts)
          word <- structureWord (store s) functor [w | Built _ _ w <- parts]
          let changed = or [c | Built c _ _ <- parts]
              !t' = if changed then Compound f [x | Built _ x _ <- parts] else t
          setTerm s word t'
          pure (Built changed t' word)
        _ -> do
          case t of
            StrLit text -> modifyIORef' (characters s) (+ length text)
            _ -> pure ()
          Built False t <$> (newIORef IM.empty >>= \none -> importTermWords (store s) none t)
  asked' <- if n > reserved then pure [] else mapM write goals
  (total, given') <- fmap reverse <$> readIORef passed
  heapTop (store s) >>= writeIORef (cells s)
  localBoxStats (store s) >>= writeIORef (boxes s) . snd
  use s given'
  if total > reserved then pure Nothing else Just . Request asked' name given' <$> readIORef closed
  where
    binds = substitution st
    goals = map (exposed binds) goals0

-- | A term in the store, with its word, and whether it is another term than
-- the one it was built from: the same with the values of its variables.
data Built = Built !Bool !Term !Word'

-- | A goal with the goals that its variables stand for in their places. The
-- engine compiles those; a variable it can only call.
exposed :: Subst -> Term -> Term
exposed s t = case t of
  Var _ -> case walk s t of
    Var _ -> t
    t' -> exposed s t'
  Compound f [x, y]
    | f `elem` [",", ";", "->", "forall"] -> Compound f [exposed s x, exposed s y]
    | f == "minimize" -> Compound f [x, exposed s y]
  Compound f [x] | f == "not" || f == "once" -> Compound f [exposed s x]
  Compound "findall" [x, y, z] -> Compound "findall" [x, exposed s y, z]
  _ -> t

-- ─── ANSWERS ─────────────────────────────────────────────────────────────────

-- | A part of an answer. A closed one can be in the store, and has so many
-- parts, counted as far as it matters.
data Piece
  = Open !Term
  | Closed !Int !Term

-- | The state that continues from an answer, and the size of what it added.
-- Structures that were in the store before the search are the terms that they
-- were made from, so only new ones are copied. A large value stays: it waits
-- in the other store for the next search. One that is a part of an open term
-- gets a variable of its own there, by which it can be found.
reply :: Kept -> Shelf -> State -> Request -> Maybe VarId -> Int -> Machine -> IO (State, Int)
reply kept s st q consumed constants m = do
  top <- readIORef (cells s)
  known <- readIORef (boxes s)
  size <- newIORef 0
  parts <- newIORef []
  let grow k = modifyIORef' size (+ k)
      n = IM.size (names q)
      outer i = IM.findWithDefault (R.ssFresh st + i - n) i (names q)
      out w0 = do
        w <- deref (store s) w0
        let at = valOf w
        case tagOf w of
          t | t == tagRef -> Open . Var . outer <$> (if at < n then pure at else nameCell (store s) at)
            | t == tagStr && at < top -> Closed (small + 1) <$> termAt s w
            | t == tagStr -> do
                functor <- readCell (store s) at
                (name, arity) <- functorName (symbols (store s)) (funId functor)
                grow (arity + 1)
                pieces <- forM [1 .. arity] $ \i -> readCell (store s) (at + i) >>= out
                if null [() | Open _ <- pieces] && isNothing (arithOp name arity)
                  then pure $! Closed (foldl' (\k piece -> min (small + 1) (k + extent piece)) 1 pieces) (structure name (map whole pieces))
                  else Open . Compound name <$> zipWithM (part at) [1 ..] pieces
            | t == tagBox -> do
                value <- boxed (store s) w
                -- Text is computed here, unless it was there before the
                -- search: it would hold on to what it is computed from.
                when (at < negate constants) $ case value of
                  BStr text -> grow (foldl' (\k c -> c `seq` k + 1) 0 text)
                  _ -> pure ()
                pure $! Closed 0 (case value of BInt i -> IntLit i; BFlt x -> FloatLit x; BStr text -> StrLit text)
            | otherwise -> Closed 0 <$> immediateTerm (symbols (store s)) w

      extent piece = case piece of
        Closed k _ -> k
        Open _ -> 0
      whole piece = case piece of
        Closed _ t -> t
        Open t -> t
      -- Strict, so that the term does not hold on to the pieces.
      structure name ts = foldr seq (Compound name ts) ts
      part at i piece = case piece of
        Closed k t | k > small -> do
          number <- freshId (store s)
          setFreshId (store s) (number + 1)
          let !v = outer number
          readCell (store s) (at + i) >>= keep v t
          Var v <$ modifyIORef' parts ((v, t) :)
        _ -> pure $! whole piece

      -- Leave a closed value in the store, as the value of a variable.
      keep v t w0 = do
        w <- stay w0 t
        modifyIORef' (places s) (IM.insert v (Place t w))
        use s [w]

      -- The word that a closed term will have in the store.
      stay w0 t = do
        w <- deref (store s) w0
        let at = valOf w
        case t of
          Compound _ ts | at >= top -> do
            functor <- readCell (store s) at
            addr <- reserveCells (late s) (funArity functor + 1)
            writeCell (late s) addr (funKey functor .|. groundBit)
            forM_ (zip [1 ..] ts) $ \(i, x) -> readCell (store s) (at + i) >>= (`stay` x) >>= writeCell (late s) (addr + i)
            let word = strWord (top + addr)
            word <$ setTerm s word t
          _ | tagOf w == tagBox && at < negate known -> do
                value <- boxed (store s) w
                case value of
                  BStr text -> modifyIORef' (characters s) (+ length text)
                  _ -> pure ()
                (\w' -> boxWord (valOf w' - known)) <$> box (late s) value
            | otherwise -> pure w

      export (i, v) = do
        piece <- out (refWord i)
        case piece of
          Closed k t | k > small && consumed /= Just v -> keep v t (refWord i)
          _ -> pure ()
        pure $ case whole piece of
          Var v' | v' == v -> Nothing
          t -> Just (v, t)
  new <- (++) . catMaybes <$> mapM export (IM.toAscList (names q)) <*> readIORef parts
  fresh <- freshId (store s)
  Facts shown before <- readIORef (facts kept)
  after <- currentFacts m
  let shown' = if same before after then shown else Map.mapWithKey (\key -> unsafePerformIO . factTerms (symbols (store s)) key) after
  writeIORef (facts kept) (Facts shown' after)
  total <- readIORef size
  let st' =
        st
          { R.ssStore = emptyStore {stSubst = extend (bindings q) new},
            R.ssFresh = R.ssFresh st + fresh - n,
            R.ssAttributes = Map.empty,
            R.ssResidualGoals = [],
            R.ssTables = Map.empty,
            R.ssDynamic = shown'
          }
  pure (st', total + length new)

-- | Search for goals from a state, as 'ask' does. The value of this variable
-- is only for the caller: no goal will ask for it. The search has to be done
-- with before another one starts. Goals that reach a variable with a
-- constraint or an attribute get a store of their own, with all constraints.
seek :: Kept -> Maybe VarId -> State -> [Term] -> IO [Outcome]
seek kept consumed whole goals
  | waking whole || founded kept = pure plain
  | otherwise = do
      s <- ready kept
      let held = (+) <$> heapTop (store s) <*> readIORef (characters s)
      before <- held
      request s order st goals >>= \found -> case found of
        Just q | not (any (concerns whole) (IM.elems (names q))) -> do
          after <- held
          modifyIORef' (largest s) (max (after - before))
          top <- readIORef (cells s)
          let n = IM.size (names q)
              -- A variable the search made itself gets a number no clause owns.
              callers i = IM.findWithDefault (R.ssFresh st + i) i (names q)
          forM_ [0 .. n - 1] $ \i -> writeCell (store s) i (refWord i)
          zipWithM_ (writeCell (store s)) [n ..] (given q)
          writeReg (store s) rGCLIM (max initialCollectLimit (4 * top))
          Facts shown known <- readIORef (facts kept)
          let db = if same shown (R.ssDynamic st) then known else dynamicDb (R.ssDynamic st)
          writeIORef (facts kept) (Facts (R.ssDynamic st) db)
          constants <- newIORef 0
          size <- newIORef Nothing
          let answered m = do
                free <- unconstrained m
                moved <- hasMoved s
                earlier <- readIORef size
                (st', k) <- case earlier of
                  Nothing | free && not moved -> readIORef constants >>= \c -> reply kept s st q consumed c m
                  _ -> outward st {R.ssStore = (R.ssStore st) {stSubst = bindings q}} (names q) <$> exportState m
                (if simple then st' else beside whole st') <$ writeIORef size (Just k)
          sorts <- mapM (fmap closedSort . termAt s) (given q)
          begin <- runCoreIn (store s) (scope s) db n sorts (asked q) answered
          localBoxStats (store s) >>= writeIORef constants . snd
          turn <- (+ 1) <$> readIORef (searches kept)
          writeIORef (searches kept) turn
          let steps next = do
                now <- readIORef (searches kept)
                when (now /= turn) (error "Infera.Runtime.Kept: a search went on after the next one had started")
                writeIORef (current kept) Nothing
                step <- next
                moved <- hasMoved s
                unless moved (writeIORef (current kept) (Just s))
                case step of
                  Stop -> pure []
                  Abandon reason -> pure [Failed (TypeError ("core: " ++ reason) (Atom "core"))]
                  Yield item more -> do
                    k <- readIORef size
                    rest <- unsafeInterleaveIO (steps more)
                    pure $ case item of
                      R.Found st' -> Answer False st' (fromMaybe 0 k) : rest
                      -- The search numbered the goals' variables afresh;
                      -- a fault speaks of them in the caller's numbers.
                      R.BranchError problem -> Failed (renameErrorVars callers problem) : rest
                      R.BranchExhausted -> DepthLimit : rest
                      _ -> rest
          steps begin
        _ -> plain <$ writeIORef (current kept) (Just s)
  where
    plain = ask (program kept) (naming kept) whole goals
    -- Constraints on variables that the goals do not reach are left out of the
    -- search, and are still there after it.
    simple = unwatched whole
    st = if simple then whole else alone whole
    order = if simple then naming kept else ByAge

-- | Whether the engine has collected garbage in the store. Then values are no
-- longer where they were.
hasMoved :: Shelf -> IO Bool
hasMoved s = (\(collections, _, _) -> collections > 0) <$> collectionStats (store s)
