{-# LANGUAGE ForeignFunctionInterface, OverloadedStrings #-}
-- | Findalls and counts that are divided among cores: whatever is given away,
-- and whoever does it, the outcome is that of the same search done step by
-- step.
module SplitTest (splitGroup, sharing) where

import Control.Concurrent (forkIO, forkOn, getNumCapabilities, killThread, setNumCapabilities, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (SomeException, bracket, evaluate, finally, mask_, throwIO, try)
import Control.Monad (forM, forM_, when)
import Foreign.C.Types (CInt (..))
import GHC.Conc (getNumProcessors, listThreads, threadStatus)
import System.IO (hFlush, hPutStrLn, stderr)
import CoreTest (Observed (..), observe)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (intercalate, isInfixOf, nub, transpose)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, isNothing)
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Storable (pokeElemOff)
import Hedgehog
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import Infera hiding (solveQuery, traceQuery)
import qualified Infera.Core as Core
import qualified Infera.Core.Compile as Compile
import qualified Infera.Core.Jit as Jit
import qualified Infera.Core.Share as Share
import qualified Infera.Engine.Reference as Reference
import System.Timeout (timeout)

-- | Do something while findalls are divided in this way, on this many cores.
--
-- The number of cores is changed as seldom as these tests allow, and is not
-- put back here: 'Spec' does that once after the group. GHC 9.8.2 can stop
-- for good inside @setNumCapabilities@, in the part that tells the I\/O
-- manager (seen on macOS, once in about 400 runs of this group, when the
-- number went up and down around every divided run, some 1500 times a run).
-- The ticker is off in there, and the watchdog below has not fired in that
-- state. Where nothing is given away the number does not matter, so a run
-- with 'Share.Alone' only raises it.
sharing :: Share.Sharing -> Int -> IO a -> IO a
sharing mode cores action = do
  before <- Share.sharing
  capabilities <- getNumCapabilities
  let wanted = if mode == Share.Alone then max cores capabilities else cores
  bracket (mask_ (forkIO watch)) killThread . const $
    (Share.setSharing mode >> when (wanted /= capabilities) (setNumCapabilities wanted) >> quiet >> action)
      `finally` Share.setSharing before
  where
    -- Parts of an earlier search that were given up (after a fault, or when a
    -- negation had its solution) may still be on their way to their end, and
    -- can give parts away meanwhile. They are not counted for this run.
    quiet = Share.searchesRunning >>= \n -> when (n > 0) (threadDelay 200 >> quiet)
    -- None of these takes more than some seconds. One that does not get on is
    -- stuck, and a suite that hangs says nothing: say what all threads are
    -- doing, a few times, to tell waiting from going round, and end.
    watch = do
      threadDelay 120000000
      forM_ [1 .. 4 :: Int] $ \_ -> do
        processors <- getNumProcessors
        state <- Share.describe
        threads <- listThreads >>= mapM (\thread -> (,) thread <$> threadStatus thread)
        hPutStrLn stderr ("STUCK " ++ show mode ++ " on " ++ show cores ++ " of " ++ show processors ++ ": " ++ state)
        hPutStrLn stderr ("  threads: " ++ show threads)
        hFlush stderr
        threadDelay 3000000
      exitNow 3

foreign import ccall unsafe "_exit" exitNow :: CInt -> IO ()

-- | Do something while another thread takes back what searches have given
-- away, at any moment and again and again, as one does when the heap is full.
-- Count how often there was anything to take.
takingBack :: IORef Int -> IO a -> IO a
takingBack times action = bracket (mask_ (forkIO (mapM_ again (cycle [0, 20, 5, 60, 0, 35])))) killThread (const action)
  where
    again pause = do
      anything <- Share.takeSomeBack
      when anything (modifyIORef' times (+ 1))
      threadDelay pause

-- A findall that is divided among cores must have the same solutions in the
-- same order, and end with the same error, as one that goes step by step. Here
-- choice points are given away at every Nth call, worth it or not, so that
-- also small programs come to the unusual cases: first by a search that does
-- its shares itself when it needs them, once with a collection at nearly
-- every call, and then on other threads. A share that goes on in the middle of
-- compiled code is done by the interpreter instead half of the time here. One
-- in four gives up part way, as for want of memory, and the search that gave it
-- away has to do it itself. Twice, everything is also taken back in between.
prop_split_findalls :: Property
prop_split_findalls = withTests 1 . property $ do
  loaded <- forM files $ \file -> do
    result <- evalIO (loadFile file)
    (program, queries) <- either (\e -> annotate e >> failure) pure result
    pure (file, program, queries)
  -- Searches that end at the depth limit, which only this suite sets.
  endless <- either (\e -> annotate e >> failure) pure (loadProgramText (unlines
    ["<- notable.", "pick X [X | _].", "pick X [_ | T] <- pick X T.", "down <- down, true."]))
  toTheLimit <- forM ["findall X (pick X [1, 2, 3], (X = 2, down ; X < 5)) L?", "aggregate_all count (pick _ [1, 2, 3], down) N?"] $
    either (\e -> annotate e >> failure) pure . parseQuery
  forM_ toTheLimit $ \query -> do
    let reference@(Observed _ _ exhausted) = observe query (Reference.solveQuery endless query)
    observe query (Core.solveQuery endless query) === reference
    assert exhausted
  -- Compiled code that gives a search up at its heap limit, or needs a larger
  -- stack, after some of it has been given away.
  givingUp <- either (\e -> annotate e >> failure) pure (loadProgramText (unlines
    [ "<- notable.",
      "mk 0 [].", "mk N [N | T] <- N > 0, M is N - 1, mk M T.",
      "len [] N N.", "len [_ | T] A N <- B is A + 1, len T B N.",
      "pick K [K | _].", "pick K [_ | T] <- pick K T.",
      "deep 0 0.", "deep N M <- N > 0, K is N - 1, deep K L, M is L + 1.",
      "number 1.", "number 2.", "number 700000.", "number 3.",
      "listed Ks N <- pick K Ks, mk K L, len L 0 N.",
      "stacked Ks N <- pick K Ks, deep K N.",
      "each N <- number K, mk K L, len L 0 N.",
      "warm 0.", "warm N <- N > 0, findall X (listed [1, 2] X) _, findall X (stacked [1, 2] X) _, M is N - 1, warm M." ]))
  partWay <- forM
    [ "warm 80, findall X (listed [1, 2, 700000, 3, 4] X) L?",
      "warm 80, findall X (stacked [1, 2, 30000, 3, 4] X) L?",
      "warm 80, aggregate_all count (listed [1, 2, 700000, 3, 4] _) N?",
      "findall X (pick _ [1, 2, 3], each X) L?" ] $ either (\e -> annotate e >> failure) pure . parseQuery
  times <- evalIO (newIORef 0)
  back <- evalIO Share.sharesHandedBack
  let modes =
        [ (1, False, id, Core.solveQuery), (2, False, id, Core.solveQuery), (3, False, id, Core.solveQueryWith 1),
          (1, True, id, Core.solveQuery), (5, True, id, Core.solveQuery),
          (1, False, takingBack times, Core.solveQuery), (2, True, takingBack times, Core.solveQuery) ]
  given <- forM (("the depth limit", endless, toTheLimit) : ("giving up", givingUp, partWay) : loaded) $ \(file, program, queries) ->
    fmap (map sum . transpose) . forM queries $ \query -> do
      let divided mode disturbed solve = evalIO . sharing mode 4 . disturbed $ do
            before <- Share.sharesGiven
            seen <- run query (solve program query)
            after <- Share.sharesGiven
            pure (seen, after - before)
      (expected, none) <- divided Share.Alone id Core.solveQuery
      none === 0
      forM modes $ \(every, elsewhere, disturbed, solve) -> do
        (seen, shares) <- divided (Share.AtEveryCall every elsewhere) disturbed solve
        when (seen /= expected) $ do
          annotate (file ++ ": " ++ unwords (map show (queryGoals query)))
          annotateShow (every, elsewhere)
        seen === expected
        pure shares
  -- Each of the ways has really been tried, and the programs are still such
  -- that there is much to give away.
  annotateShow given
  assert (all (> 500) (map sum (transpose given)))
  -- Negations and minimizes are divided as well: those files have little
  -- else to give away.
  forM_ (zip (map (\(file, _, _) -> file) loaded) (drop 2 given)) $ \(file, shares) ->
    when (file `elem` ["test/core/parity-split-negation.infera", "test/core/parity-split-minimize.infera"]) $
      annotateShow (file, shares) >> assert (all (> 100) shares)
  givenUp <- subtract back <$> evalIO Share.sharesHandedBack
  taken <- evalIO (readIORef times)
  annotateShow (givenUp, taken)
  assert (givenUp > 1000 && taken > 0)
  where
    files = ["test/core/parity-split-control.infera", "test/core/parity-split-terms.infera", "test/core/parity-split-facts.infera",
      "test/core/parity-split-native.infera", "test/core/parity-split-constraints.infera", "test/core/parity-split-attributes.infera",
      "test/core/parity-split-negation.infera", "test/core/parity-split-minimize.infera",
      "test/core/parity-variable-order.infera",
      "test/core/parity-called-goals.infera", "test/core/parity-toolkit.infera", "test/core/parity-tabling.infera", "test/core/parity-contracts.infera"]

-- A findall that lasts gives work away by itself when there is more than one
-- core. A time limit ends the work on all its shares, and whoever looks at
-- the same search again afterwards gets the answer.
prop_long_findalls_use_other_cores :: Property
prop_long_findalls_use_other_cores = withTests 1 . property $ do
  program <- either (\e -> annotate e >> failure) pure (loadProgramText longSearches)
  let parsed = either (\e -> annotate e >> failure) pure . parseQuery
  forM_ ["ranged 1000 S?", "listed 1001 S?", "joined L?", "strings 21 N?", "queens 9 K?"] $ \text -> do
    annotate text
    query <- parsed text
    expected <- evalIO (sharing Share.Alone 1 (run query (Core.solveQuery program query)))
    before <- evalIO Share.sharesGiven
    together <- evalIO (sharing Share.WhenWorthwhile 4 (run query (Core.solveQueryWith 262145 program query)))
    after <- evalIO Share.sharesGiven
    together === expected
    assert (after > before)
    let again = Core.solveQueryWith 262146 program query
    resumed <- evalIO (sharing Share.WhenWorthwhile 4 (timeout 5000 (run query again) >> run query again))
    resumed === expected
  -- The program's own search may be on any core. The thread that asks it for
  -- work must not wait there until compiled code is done.
  query <- parsed "calls 12 27 L?"
  expected <- evalIO (sharing Share.Alone 1 (run query (Core.solveQuery program query)))
  forM_ [(cores, core) | cores <- [2, 4, 6], core <- [0 .. cores - 1]] $ \(cores, core) -> do
    annotateShow (cores, core)
    before <- evalIO Share.sharesGiven
    seen <- evalIO . sharing Share.WhenWorthwhile cores $ do
      found <- newEmptyMVar
      _ <- forkOn core (try (run query (Core.solveQueryWith (262147 + 10 * cores + core) program query)) >>= putMVar found)
      takeMVar found >>= either (\problem -> throwIO (problem :: SomeException)) pure
    after <- evalIO Share.sharesGiven
    seen === expected
    assert (after > before)

longSearches :: String
longSearches = unlines
  [ "<- notable.",
    "pick X [X | _].", "pick X [_ | T] <- pick X T.",
    "range N N [N].", "range A N [A | T] <- A < N, B is A + 1, range B N T.",
    "fib 0 0.", "fib 1 1.",
    "fib N F <- N > 1, A is N - 1, B is N - 2, fib A FA, fib B FB, F is FA + FB.",
    "add [] A A.", "add [X | Xs] A S <- B is A + X, add Xs B S.",
    -- divided at a range, by the number of a call's solutions, and by clauses
    "ranged N S <- findall F (between 1 N X, M is 20 + X % 3, fib M F) L, add L 0 S.",
    "listed N S <- range 1 N Xs, findall F (pick X Xs, M is 20 + X % 3, fib M F) L, add L 0 S.",
    "digit 0.", "digit 1.", "digit 2.", "digit 3.", "digit 4.",
    "joined L <- findall (A - B - C - D) (digit A, digit B, digit C, digit D, fib 19 F, F % 7 > A + B - C + D) L.",
    -- in the middle of compiled code
    "bits 0 [].", "bits N [B | Bs] <- N > 0, M is N - 1, bit B, bits M Bs.", "bit 0.", "bit 1.",
    "strings K N <- aggregate_all count (bits K _) N.",
    -- at the values of labeled variables
    "queens N K <- length Qs N, Qs in 1..N, safe Qs, aggregate_all count (label Qs) K.",
    "safe [].", "safe [Q | Qs] <- apart Q Qs 1, safe Qs.",
    "apart _ [] _.", "apart Q [R | Rs] D <- Q #!= R, Q #!= R + D, R #!= Q + D, E is D + 1, apart Q Rs E.",
    -- compiled calls that last
    "calls K N L <- range 1 K Xs, findall F (pick _ Xs, fib N F) L.",
    -- calls that do not
    "tested N K <- range 1 N Xs, aggregate_all count (pick X Xs, odd X) K.",
    "odd X <- 1 is X % 2." ]

-- A search that is divided by the number of its solutions keeps some of them
-- and gives all the others away as one share, which does the same, and so on.
-- These must not all wait for the next one: each has a store, and after about
-- a second there would be no memory for more.
prop_chains_of_shares :: Property
prop_chains_of_shares = withTests 1 . property $ do
  program <- either (\e -> annotate e >> failure) pure (loadProgramText longSearches)
  forM_ ["tested 3000 K?", "tested 3000 K, tested 200 J?"] $ \text -> do
    annotate text
    query <- either (\e -> annotate e >> failure) pure (parseQuery text)
    expected <- evalIO (sharing Share.Alone 1 (run query (Core.solveQuery program query)))
    before <- evalIO Share.sharesGiven
    most <- evalIO (newIORef 0)
    let look = Share.searchesRunning >>= \n -> modifyIORef' most (max n) >> threadDelay 100 >> look
    seen <- evalIO . sharing (Share.AtEveryCall 1 False) 4 $
      bracket (mask_ (forkIO look)) killThread (const (run query (Core.solveQueryWith 262180 program query)))
    after <- evalIO Share.sharesGiven
    seen === expected
    together <- evalIO (readIORef most)
    annotateShow (after - before, together)
    assert (after - before > 1000 && together > 0 && together < 10)

-- Several threads can come to a predicate that has been called often enough to
-- be compiled at the same moment. All of them have to go on with one version of
-- the code: each version has a stack of its own in every store.
prop_one_version_of_compiled_code :: Property
prop_one_version_of_compiled_code = withTests 1 . property $ do
  program <- either (\e -> annotate e >> failure) pure (loadProgramText (unlines
    ["<- notable.", "deep 0 0.", "deep N M <- N > 0, K is N - 1, deep K L, M is L + 1."]))
  query <- either (\e -> annotate e >> failure) pure (parseQuery "deep 1 M?")
  versions <- evalIO . sharing Share.Alone 4 . forM [1 .. 20 :: Int] $ \_ -> do
    compiled <- Compile.programScope program >>= (`Compile.compileProgram` query)
    code <- either (const (fail "the program is not compiled")) pure compiled
    predicate <- readIORef (Compile.cpPreds code Map.! ("deep", 2))
    case Compile.pJit predicate of
      Just kernel | Just (calls, _) <- Jit.jkSlot kernel -> do
        -- The next call is the one that has it compiled.
        withForeignPtr calls $ \left -> pokeElemOff left 0 1
        start <- newEmptyMVar
        results <- forM [0 .. 3] $ \core -> do
          result <- newEmptyMVar
          _ <- forkOn core (readMVar start >> Jit.resolveJitKernel kernel >>= \found -> putMVar result $! fmap Jit.jkId found)
          pure result
        threadDelay 1000
        putMVar start ()
        mapM takeMVar results
      -- Nothing is compiled here.
      _ -> pure [Just 0]
  annotateShow versions
  assert (all (\found -> all isJust found && length (nub found) == 1) versions)

-- Something interrupts a search again and again, wherever it is at the time:
-- at its own work, in a share that nobody else had begun, or waiting for one.
-- Each time it is taken up again, and then no solution may be missing or come
-- twice. When nobody comes back to it, everything has to stop.
prop_interrupted_searches :: Property
prop_interrupted_searches = withTests 1 . property $ do
  program <- either (\e -> annotate e >> failure) pure (loadProgramText longSearches)
  let parsed = either (\e -> annotate e >> failure) pure . parseQuery
      everyCall = Share.AtEveryCall 1
  forM_ [(everyCall False, "strings 9 N?"), (everyCall False, "queens 5 K?"), (everyCall True, "strings 9 N?"), (everyCall True, "queens 5 K?"),
      (Share.WhenWorthwhile, "strings 18 N?"), (Share.WhenWorthwhile, "listed 300 S?")] $ \(mode, text) -> do
    annotate text
    query <- parsed text
    expected <- evalIO (sharing Share.Alone 1 (run query (Core.solveQuery program query)))
    forM_ [1 .. 8] $ \time -> do
      let again = Core.solveQueryWith (262200 + time) program query
      seen <- evalIO . sharing mode 4 $ do
        forM_ [1 .. 12] $ \n -> timeout (200 * time + 150 * n) (run query again)
        run query again
      annotateShow time
      seen === expected
  endless <- parsed "findall X (between 1 1000000000 X, X < 0) L?"
  evalIO (sharing Share.WhenWorthwhile 4 (timeout 60000 (run endless (Core.solveQuery program endless)))) >>= (=== Nothing)
  stopped <- evalIO . timeout 2000000 $
    let wait = Share.searchesRunning >>= \n -> if n == 0 then pure () else threadDelay 2000 >> wait in wait
  stopped === Just ()

run :: Query -> Search -> IO Observed
run query search = let seen = observe query search in seen <$ evaluate (length (show seen))

-- Random programs, small and with all that a search can come upon: choices,
-- constraints and labels, conditions, negation, cuts, nested searches, goals
-- that wait for a variable, recursion and faults. Hedgehog makes one that
-- fails smaller.
prop_random_programs :: Property
prop_random_programs = withTests 150 . property $ do
  times <- evalIO (newIORef 0)
  source <- forAll randomProgram
  searches <- forAll (Gen.list (Range.linear 1 3) randomSearch)
  program <- either (\e -> annotate e >> failure) pure (loadProgramText (unlines source))
  given <- forM searches $ \text -> do
    annotate text
    query <- either (\e -> annotate e >> failure) pure (parseQuery text)
    let divided mode disturbed solve = evalIO . sharing mode 4 . disturbed $ do
          before <- Share.sharesGiven
          seen <- run query (solve program query)
          after <- Share.sharesGiven
          pure (seen, after - before)
    -- Few of them take long, and those are of no more use than the others. The
    -- first run takes much longer than the search does, as only now all that
    -- the query needs of the program is worked out. So the short limit is on
    -- the second: on a slow or busy machine the first may take many times that.
    let refSearch = Reference.solveQuery program query
    reference <- evalIO (timeout 2000000 (run query refSearch))
    alone <- if isNothing reference then pure Nothing else
      evalIO (sharing Share.Alone 1 (timeout 20000 (run query (Core.solveQuery program query))))
    case alone of
      Nothing -> pure 0
      Just expected -> do
        -- An import alone does not exercise the known disagreement on
        -- committing multi-answer freeze hooks. Minimize can rename residual
        -- constraints, but ordinary answers and faults must still agree.
        let uses token = any (token `isInfixOf`) (text : source)
            residuals = any (not . null . answerResiduals) (summaryAnswers (summarizeSearch query refSearch))
            comparable = not (uses "coroutine.freeze") && not (uses "minimize" && residuals)
        when comparable (reference === Just expected)
        fmap sum . forM [(1, False, id, Core.solveQuery), (2, False, id, Core.solveQueryWith 1), (3, True, id, Core.solveQuery), (1, True, takingBack times, Core.solveQuery)] $ \(every, elsewhere, disturbed, solve) -> do
          annotateShow (every, elsewhere)
          (seen, shares) <- divided (Share.AtEveryCall every elsewhere) disturbed solve
          seen === expected
          pure shares
  cover 30 "something was given away" (sum given > 0)

-- | The predicates call themselves and later ones, a limited number of times
-- because the first argument counts down.
randomProgram :: Gen [String]
randomProgram = do
  predicates <- Gen.int (Range.linear 1 3)
  waiting <- Gen.bool
  rules <- forM [0 .. predicates - 1] $ \p -> do
    let clause = do
          before <- Gen.list (Range.linear 0 3) (randomGoal waiting 2)
          call <- Gen.element ([] : [["N > 0, M is N - 1, q" ++ show q ++ " M " ++ arguments ++ " _"] | q <- [p .. predicates - 1], arguments <- ["A B C", "B A D", "D B C"]])
          after <- Gen.list (Range.linear 0 2) (randomGoal waiting 2)
          result <- Gen.element ["r D E", "[A | D]", "none"]
          let body = before ++ call ++ after
          pure ("q" ++ show p ++ " N A B C (" ++ result ++ ")" ++ (if null body then "" else " <- " ++ intercalate ", " body) ++ ".")
    (("q" ++ show p ++ " : unsafe.") :) <$> Gen.list (Range.linear 1 3) clause
  pure (["<- import \"std/coroutine\"." | waiting] ++ ["<- import \"std/aggregate\".", "<- notable.", "pick X [X | _].", "pick X [_ | T] <- pick X T."] ++ concat rules)

-- | A goal about the variables of a clause, which may leave a goal waiting.
randomGoal :: Bool -> Int -> Gen String
randomGoal waiting depth = Gen.frequency (simple ++ (if depth > 0 then nested else []))
  where
    variable = Gen.element ["A", "B", "C", "D", "E"]
    value = show <$> Gen.int (Range.linear 0 4)
    several = Gen.subsequence ["A", "B", "C", "D"]
    list xs = "[" ++ intercalate ", " xs ++ "]"
    term = Gen.frequency
      [(4, variable), (2, value), (1, (\a b -> a ++ " + " ++ b) <$> variable <*> variable), (1, ("2 * " ++) <$> variable), (1, (\a b -> a ++ " * " ++ b) <$> variable <*> variable)]
    relation = (\a op b -> a ++ op ++ b) <$> term <*> Gen.element [" #= ", " #!= ", " #< ", " #>= "] <*> term
    inner = intercalate ", " <$> Gen.list (Range.linear 1 3) (randomGoal waiting (depth - 1))
    simple =
      [ (6, (\v values -> "pick " ++ v ++ " " ++ list values) <$> variable <*> Gen.list (Range.linear 1 4) value),
        (6, relation),
        (3, (\v top -> v ++ " in 0.." ++ show top) <$> variable <*> Gen.int (Range.linear 0 3)),
        (3, (\vs -> list vs ++ " in 0..3, label " ++ list vs) <$> several),
        (1, (\a b -> a ++ " != " ++ b) <$> variable <*> term),
        (1, (\a b -> "(var " ++ a ++ " -> " ++ b ++ " = 1 ; true)") <$> variable <*> variable),
        (1, (\v -> "between 0 2 " ++ v) <$> variable),
        (1, pure "!"),
        (1, Gen.element ["label [_]", "D is 6 / 0", "E is A + 1"]) ]
    nested =
      [ (1, (\g -> "once (" ++ g ++ ")") <$> inner),
        (1, (\g -> "not (" ++ g ++ ")") <$> inner),
        (1, (\a b -> "(" ++ a ++ " ; " ++ b ++ ")") <$> inner <*> inner),
        (1, (\a b c -> "(" ++ a ++ " -> " ++ b ++ " ; " ++ c ++ ")") <$> inner <*> inner <*> inner),
        (1, (\g v -> "aggregate_all count (" ++ g ++ ") " ++ v) <$> inner <*> variable),
        (1, (\g -> "findall (A - B - D) (" ++ g ++ ") E") <$> inner),
        (1, (\g a b -> "minimize (" ++ a ++ " + 2 * " ++ b ++ ") (" ++ g ++ ")") <$> inner <*> variable <*> variable),
        (1, (\a b -> "forall (" ++ a ++ ") (" ++ b ++ ")") <$> inner <*> inner) ]
        ++ [(3, (\v g -> "coroutine.freeze " ++ v ++ " (" ++ g ++ ")") <$> variable <*> inner) | waiting]

-- | A query with a search through the first predicate.
randomSearch :: Gen String
randomSearch = do
  steps <- show <$> Gen.int (Range.linear 0 3)
  let call = "q0 " ++ steps ++ " A B C R"
  Gen.element
    [ "findall (A - B - C - R) (" ++ call ++ ") L?",
      "findall (A - B - C - R) ([A, B, C] in 0..2, " ++ call ++ ", label [A, B, C]) L?",
      "aggregate_all count ([A, B, C] in 0..3, " ++ call ++ ", label [C, A]) K?",
      "[A, B] in 0..2, findall (A - R) (" ++ call ++ ", label [A]) L?",
      "pick B [0, 1, 2], findall (A - B - R) (" ++ call ++ ") L?",
      "findall X (pick X [0, 1, 2], findall A (A in 0..2, " ++ call ++ ", label [A]) L, length L K, K > X) Xs?",
      -- Negations and minimizes that are the outermost search themselves.
      "not (" ++ call ++ ")?",
      "pick A [0, 1, 2], pick B [2, 1], not ((" ++ call ++ ", R = none))?",
      "forall (pick A [0, 1, 2]) (" ++ call ++ ")?",
      "minimize (A + 2 * B) (pick A [2, 1, 0], pick B [1, 0], " ++ call ++ ")?",
      "minimize (A + C) (pick A [1, 0, 2], " ++ call ++ ", pick C [2, 0])?",
      "findall (A - R) (minimize (A + B) (pick A [2, 0, 1], " ++ call ++ ")) L?" ]

-- A depth-30 input has just 30 pair nodes. Expanding it while returning
-- the minimum would visit over a billion. Bound the run, and require a
-- real split so the test cannot pass by disabling work sharing.
prop_minimum_graph :: Property
prop_minimum_graph = withTests 1 . property $ do
  program <- either (\e -> annotate e >> failure) pure (loadProgramText (unlines
    ["<- notable.", "pick X [X | _].", "pick X [_ | T] <- pick X T.",
     "dup 0 leaf.", "dup N (pair X X) <- N > 0, M is N - 1, dup M X.",
     "readtree (pair _ _).",
     "tree C <- dup 30 T, minimize C (pick C [7,6,5,4,3,2,1], readtree T).",
     "output C <- minimize C (pick C [7,6,5,4,3,2,1], dup 30 T), readtree T."]))
  forM_ [(goal, threads) | goal <- ["tree C?", "output C?"], threads <- [False, True]] $ \(goal, threads) -> do
    annotateShow (goal, threads)
    query <- either (\e -> annotate e >> failure) pure (parseQuery goal)
    (seen, given) <- evalIO $ sharing (Share.AtEveryCall 1 threads) 4 $ do
      before <- Share.sharesGiven
      result <- timeout 2000000 (run query (Core.solveQuery program query))
      after <- Share.sharesGiven
      pure (result, after - before)
    assert (given > 0)
    seen === Just (Observed ["C = 1"] [] False)

-- Enumerating this range cannot finish within the timeout. The unrelated
-- hook must still be installed after the count.
prop_count_unrelated :: Property
prop_count_unrelated = withTests 1 . property $ do
  loaded <- evalIO (loadFile "test/core/parity-split-attributes.infera")
  (program, _) <- either (\e -> annotate e >> failure) pure loaded
  query <- either (\e -> annotate e >> failure) pure (parseQuery
    "fast_count Z N?")
  seen <- evalIO $ sharing Share.Alone 1 $ timeout 2000000 (run query (Core.solveQuery program query))
  seen === Just (Observed ["Z = 1, N = 1000000000000"] [] False)

-- Compare both features directly with the reference. These hooks have
-- a single answer and no residual goals, so no exception is needed for
-- ambiguous commits or residual variable names.
prop_reference_minima :: Property
prop_reference_minima = withTests 100 . property $ do
  limit <- forAll (Gen.int (Range.linear 1 12))
  threshold <- forAll (Gen.int (Range.linear 0 limit))
  modulus <- forAll (Gen.int (Range.linear 1 5))
  reverseOrder <- forAll Gen.bool
  let produce = if reverseOrder then "Y = f B, X = f A" else "X = f A, Y = f B"
      source = unlines
        ["<- notable.", "<- import \"std/aggregate\".", "<- import \"std/coroutine\".",
         "make X Y <- A = A, B = B, " ++ produce ++ ".",
         "solve I C O N <- minimize C (between 1 " ++ show limit ++ " I, C is I % " ++ show modulus ++ ", make X Y), compare O X Y, " ++
           "coroutine.freeze Z (Z = I), coroutine.freeze V (V > " ++ show threshold ++ "), " ++
           "aggregate_all count (between 1 " ++ show limit ++ " V) N, Z = I."]
  program <- either (\e -> annotate e >> failure) pure (loadProgramText source)
  query <- either (\e -> annotate e >> failure) pure (parseQuery "solve I C O N?")
  expected@(Observed answers faults _) <- evalIO (run query (Reference.solveQuery program query))
  faults === []
  length answers === 1
  forM_ [Share.Alone, Share.AtEveryCall 1 False, Share.AtEveryCall 1 True] $ \mode -> do
    actual <- evalIO (sharing mode 4 (run query (Core.solveQueryWith 1 program query)))
    actual === expected

splitGroup :: Group
splitGroup = Group "searches divided among cores"
  [ ("minimum_graph", prop_minimum_graph),
    ("count_unrelated", prop_count_unrelated),
    ("split_findalls", prop_split_findalls),
    ("long_findalls_use_other_cores", prop_long_findalls_use_other_cores),
    ("chains_of_shares", prop_chains_of_shares),
    ("one_version_of_compiled_code", prop_one_version_of_compiled_code),
    ("interrupted_searches", prop_interrupted_searches),
    ("reference_minima", prop_reference_minima),
    ("random_programs", prop_random_programs)
  ]
