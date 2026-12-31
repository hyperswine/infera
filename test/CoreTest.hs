{-# LANGUAGE OverloadedStrings #-}
-- | Ordered parity of the core engine with the reference engine on
-- the checked-in parity programs: every inline query must produce the same
-- rendered answers, output, distinct errors and exhaustion flag, up to
-- renaming of the variables inside each answer.
module CoreTest (coreGroup) where

import Control.Concurrent (forkIO, forkOn, getNumCapabilities, setNumCapabilities)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (SomeException, evaluate, finally, throwIO, try)
import Control.Monad (forM, forM_, unless)
import Data.List (isInfixOf, isPrefixOf, transpose)
import qualified Data.Map.Strict as Map
import Data.String (fromString)
import Hedgehog
import Infera hiding (solveQuery, traceQuery)
import qualified Infera.Core as Core
import qualified Infera.Core.Compile as Compile
import qualified Infera.Core.Share as Share
import Infera.Engine.Alpha (alphaText)
import qualified Infera.Engine.Reference as Reference
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>), takeExtension)
import System.Timeout (timeout)

parityFiles :: [FilePath]
parityFiles = ["test/core/parity-called-goals.infera", "test/core/parity-toolkit.infera", "examples/meta_vanilla.infera", "examples/meta_cost.infera","test/core/parity-basic.infera", "test/core/parity-edge.infera", "test/core/parity-tabling.infera", "test/core/parity-dynamic.infera", "test/core/parity-minimize.infera", "test/core/parity-clp.infera", "test/core/parity-contracts.infera", "test/core/parity-structures.infera",
  "test/core/parity-decisions.infera", "test/core/parity-delta.infera", "test/core/parity-liveness.infera", "test/core/parity-native-clp.infera", "test/core/parity-mutable-clp.infera", "test/core/parity-slots.infera", "test/core/parity-arith.infera", "test/core/parity-reclaim.infera", "test/core/parity-jit.infera", "test/core/parity-shallow.infera", "test/core/parity-write.infera", "test/core/parity-scan.infera", "test/core/parity-filter.infera", "test/core/parity-exclusive.infera", "test/core/parity-clause.infera", "test/core/parity-continuations.infera",
  "test/core/parity-variable-order.infera", "test/core/parity-local-cut.infera",
  "test/core/parity-split-control.infera", "test/core/parity-split-terms.infera", "test/core/parity-split-facts.infera", "test/core/parity-split-native.infera",
  "examples/sudoku4.infera", "examples/river_crossing.infera", "examples/job_shop.infera",
  "examples/route_planning.infera", "examples/supply_packing.infera"]

data Observed = Observed [String] [String] Bool deriving (Eq, Show)

observe :: Query -> Search -> Observed
observe query items =
  let summary = summarizeSearch query items
   in Observed
        [alphaText (showAnswer a) | a <- summaryAnswers summary]
        (map (alphaText . showSolveError) (summaryErrors summary))
        (summaryExhausted summary)

prop_parity :: FilePath -> Property
prop_parity file = withTests 1 . property $ do
  loaded <- evalIO (loadFile file)
  case loaded of
    Left err -> annotate err >> failure
    Right (program, queries) -> do
      unless (not (null queries)) $ annotate "no queries" >> failure
      forM_ queries $ \query -> do
        let shown = unwords (map show (queryGoals query))
        annotate shown
        let expected = observe query (Reference.solveQuery program query)
        observe query (Core.solveQuery program query) === expected
        -- Collect at nearly every call: relocation must be invisible.
        observe query (Core.solveQueryWith 1 program query) === expected

-- A timing-independent check that the caller selects the cached copy. The
-- wrapper constrains a head argument and reorders the rest over two calls.
prop_forwarded_fold :: Property
prop_forwarded_fold = withTests 1 . property $ do
  let source = unlines
        [ "<- notable.", "add X A B <- B is A + X.", "pick X _ X.", "pick _ A A.",
          "offset K X A B <- B is K + X + A.", "dup : table.", "dup X _ X.",
          "via tag L F R <- inner F R L.", "inner F R L <- foldl F L 0 R." ]
      load src = either (\e -> annotate e >> failure) pure (loadProgramText src)
      selected program text = do
        query <- either (\e -> annotate e >> failure) pure (parseQuery text)
        observe query (Core.solveQuery program query) === observe query (Reference.solveQuery program query)
        scope <- evalIO (Compile.programScope program)
        result <- evalIO (Compile.compileProgram scope query)
        case result of
          Right code | [Compile.GCall ref _ _] <- Compile.cpQuery code ->
            pure (ref, Compile.cpPreds code Map.! ("via", 4))
          _ -> annotate "expected an ordinary wrapper call" >> failure
  program <- load source
  (add, generic) <- selected program "via tag [1,2] add R?"
  assert (add /= generic)
  (again, _) <- selected program "via wrong [7] add R?"
  assert (again == add)
  (pick, _) <- selected program "via tag [1,2] pick R?"
  assert (pick /= generic && pick /= add)
  forM_ ["via tag [] F R?", "via tag [1] (offset 7) R?", "via tag [a] dup R?"] $ \query -> do
    (ref, _) <- selected program query
    assert (ref == generic)
  shadow <- load (source ++ "foldl _ _ _ shadow.\n")
  (ref, ordinary) <- selected shadow "via tag [1,2] add R?"
  assert (ref == ordinary)

-- | Dynamic predicates, constraints, delayed disequality, and attributed
-- variables (including dynamic calls) all run natively on the core engine.
prop_fallback :: Property
prop_fallback = withTests 1 . property $ do
  let source = unlines ["<- notable.", "p : dynamic.", "q X <- X = 1."]
  program <- either (\e -> annotate e >> failure) pure (loadProgramText source)
  query <- either (\e -> annotate e >> failure) pure (parseQuery "q Y, Z in 1 .. 3, p X?")
  Core.coreSupports program query === Nothing
  observe query (Core.solveQuery program query) === observe query (Reference.solveQuery program query)
  let constrained = unlines ["<- notable.", "r X Y <- X != Y, X = 1, Y = 2."]
  program' <- either (\e -> annotate e >> failure) pure (loadProgramText constrained)
  query' <- either (\e -> annotate e >> failure) pure (parseQuery "r A B?")
  Core.coreSupports program' query' === Nothing
  observe query' (Core.solveQuery program' query') === observe query' (Reference.solveQuery program' query')
  outcome <- evalIO (Core.coreOutcome program' query')
  outcome === Right 1
  attributed <- either (\e -> annotate e >> failure) pure (loadProgramText (unlines
    ["<- notable.", "q 1.", "q X <- str_atom \"put_attr\" Put, call Put A m 7, str_atom \"get_attr\" Get, call Get A m X."]))
  query'' <- either (\e -> annotate e >> failure) pure (parseQuery "q X?")
  Core.coreSupports attributed query'' === Nothing
  coreRes <- evalIO (Core.coreOutcome attributed query'')
  coreRes === Right 2
  observe query'' (Core.solveQuery attributed query'') === observe query'' (Reference.solveQuery attributed query'')

-- The expected sum is independent of both evaluators, and collection is exercised.
prop_large_declared_tail :: Property
prop_large_declared_tail = withTests 1 . property $ do
  loaded <- evalIO (loadFile "test/core/parity-contracts.infera")
  (program, _) <- either (\e -> annotate e >> failure) pure loaded
  query <- either (\e -> annotate e >> failure) pure (parseQuery "count 50000 0 R?")
  let expected = Observed ["R = 1250025000"] [] False
  observe query (Core.solveQuery program query) === expected
  observe query (Core.solveQueryWith 256 program query) === expected
  outcome <- evalIO (Core.coreOutcome program query)
  outcome === Right 1

-- Thousands of native kernel calls each bind a variable older than the
-- choice point, so the trail fills past its initial 4096 entries between
-- collections. A binding left in place without a trail entry would survive
-- the backtrack and show up as a bound variable. Answers are fixed, so only
-- the core engine runs (the reference engine is quadratic on this program).
prop_trail_fills_under_kernels :: Property
prop_trail_fills_under_kernels = withTests 1 . property $ do
  loaded <- evalIO (loadFile "test/core/parity-jit.infera")
  (program, _) <- either (\e -> annotate e >> failure) pure loaded
  forM_ [("bound_then_undone 6000 F?", "F = 6000"), ("bound_sum 6000 S?", "S = 36000")] $ \(text, answer) -> do
    query <- either (\e -> annotate e >> failure) pure (parseQuery text)
    let expected = Observed [answer] [] False
    forM_ [Core.solveQuery program query, Core.solveQueryWith 1 program query] $ \items ->
      observe query items === expected

-- Searches on several threads run one loaded program, and so the same
-- compiled predicates. Each must get the answers it gets alone: what a
-- compiled predicate works in (its argument words, and the stack that
-- keeps its choice points between two answers) belongs to the search.
-- When it belonged to the predicate, these searches read each other's
-- arguments and gave wrong answers or crashed. `total` leaves `gen` with
-- choice points on that stack for the length of a findall; `walk` and
-- `fib` are long calls of compiled code from the interpreter.
prop_threads_share_compiled_code :: Property
prop_threads_share_compiled_code = withTests 1 . property $ do
  let source = unlines
        [ "<- notable.",
          "gen I N I <- I <= N.", "gen I N X <- I < N, J is I + 1, gen J N X.",
          "sq X K Y <- Y is X * X + K.",
          "add [] A A.", "add [X | Xs] A S <- B is A + X, add Xs B S.",
          "total N K S <- findall Y (gen 1 N X, sq X K Y) Ys, add Ys 0 S.",
          "walk N K C <- gen 1 N X, sq X K Y, Y > N * N, C = Y.",
          "fib 0 0.", "fib 1 1.",
          "fib N F <- N > 1, A is N - 1, B is N - 2, fib A FA, fib B FB, F is FA + FB.",
          "fibk N K F <- fib N G, F is G + K." ]
      texts = concat [[ "total 30000 " ++ k ++ " S?", "walk 30000 " ++ k ++ " C?", "fibk 21 " ++ k ++ " F?"] | k <- map show [1 .. 6 :: Int]]
  program <- either (\e -> annotate e >> failure) pure (loadProgramText source)
  queries <- mapM (either (\e -> annotate e >> failure) pure . parseQuery) texts
  let run query = do
        let seen = observe query (Core.solveQuery program query)
        seen <$ evaluate (length (show seen))
  alone <- evalIO (mapM run queries)
  annotateShow (take 3 alone)
  assert (all (\(Observed answers problems _) -> length answers == 1 && null problems) alone)
  together <- evalIO $ do
    before <- getNumCapabilities
    (setNumCapabilities 4 >> threads (map run (concat (replicate 3 queries)))) `finally` setNumCapabilities before
  together === concat (replicate 3 alone)
  where
    threads actions = do
      results <- mapM (\action -> do
        result <- newEmptyMVar
        result <$ forkIO (try action >>= putMVar result)) actions
      mapM (\result -> takeMVar result >>= either (\problem -> throwIO (problem :: SomeException)) pure) results

-- | Do something while findalls are divided in this way, on this many cores.
sharing :: Share.Sharing -> Int -> IO a -> IO a
sharing mode cores action = do
  before <- Share.sharing
  capabilities <- getNumCapabilities
  (Share.setSharing mode >> setNumCapabilities cores >> action)
    `finally` (Share.setSharing before >> setNumCapabilities capabilities)

-- A findall that is divided among cores must have the same solutions in the
-- same order, and end with the same error, as one that goes step by step. Here
-- choice points are given away at every Nth call, worth it or not, so that
-- also small programs come to the unusual cases: first by a search that does
-- its shares itself when it needs them, once with a collection at nearly
-- every call, and then on other threads. A share that goes on in the middle of
-- compiled code is done by the interpreter instead half of the time here.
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
  given <- forM (("the depth limit", endless, toTheLimit) : ("giving up", givingUp, partWay) : loaded) $ \(file, program, queries) ->
    fmap (map sum . transpose) . forM queries $ \query -> do
      annotate (file ++ ": " ++ unwords (map show (queryGoals query)))
      let run mode solve = evalIO . sharing mode 4 $ do
            before <- Share.sharesGiven
            let seen = observe query (solve program query)
            _ <- evaluate (length (show seen))
            after <- Share.sharesGiven
            pure (seen, after - before)
      (expected, none) <- run Share.Alone Core.solveQuery
      none === 0
      forM modes $ \(every, elsewhere, solve) -> do
        (seen, shares) <- run (Share.AtEveryCall every elsewhere) solve
        annotateShow (every, elsewhere)
        seen === expected
        pure shares
  -- Each of the ways has really been tried, and the programs are still such
  -- that there is much to give away.
  annotateShow given
  assert (all (> 500) (map sum (transpose given)))
  where
    modes =
      [ (1, False, Core.solveQuery), (2, False, Core.solveQuery), (3, False, Core.solveQueryWith 1),
        (1, True, Core.solveQuery), (5, True, Core.solveQuery) ]
    files = ["test/core/parity-split-control.infera", "test/core/parity-split-terms.infera", "test/core/parity-split-facts.infera",
      "test/core/parity-split-native.infera",
      "test/core/parity-variable-order.infera",
      "test/core/parity-called-goals.infera", "test/core/parity-toolkit.infera", "test/core/parity-tabling.infera", "test/core/parity-contracts.infera"]

-- A findall that lasts gives work away by itself when there is more than one
-- core. A time limit ends the work on all its shares, and whoever looks at
-- the same search again afterwards gets the answer.
prop_long_findalls_use_other_cores :: Property
prop_long_findalls_use_other_cores = withTests 1 . property $ do
  let source = unlines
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
          -- compiled calls that last
          "calls K N L <- range 1 K Xs, findall F (pick _ Xs, fib N F) L." ]
  program <- either (\e -> annotate e >> failure) pure (loadProgramText source)
  let run query search = let seen = observe query search in seen <$ evaluate (length (show seen))
      parsed = either (\e -> annotate e >> failure) pure . parseQuery
  forM_ ["ranged 1000 S?", "listed 1001 S?", "joined L?", "strings 21 N?"] $ \text -> do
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

-- Compiled code gives a search up when it meets the heap limit of its call,
-- also after it has delivered solutions, and the interpreter then runs that
-- call again. The caller must see each solution once: a findall keeps what
-- earlier branches found, and a plain call passes over what it had delivered.
-- 'warm' makes 'p' hot, so that it runs as compiled code; the 700000 needs
-- more heap than compiled code is given.
prop_native_search_given_up_part_way :: Property
prop_native_search_given_up_part_way = withTests 1 . property $ do
  let source = unlines
        [ "<- notable.",
          "mk 0 [].", "mk N [N | T] <- N > 0, N1 is N - 1, mk N1 T.",
          "pick K [K | _].", "pick K [_ | T] <- pick K T.",
          "len [] N N.", "len [_ | T] A N <- B is A + 1, len T B N.",
          "p Ks N <- pick K Ks, mk K L, len L 0 N.",
          "warm 0.", "warm N <- N > 0, findall X (p [1, 2] X) _, N1 is N - 1, warm N1." ]
      branches = "warm 100, member K [[1, 2], [3, 700000, 5], [6]], p K X"
      answersOf program text = do
        query <- either (\e -> annotate e >> failure) pure (parseQuery text)
        let Observed answers problems _ = observe query (Core.solveQuery program query)
        problems === []
        pure (length answers)
  program <- either (\e -> annotate e >> failure) pure (loadProgramText source)
  answersOf program (branches ++ "?") >>= (=== 6)
  answersOf program ("warm 100, findall X (member K [[1, 2], [3, 700000, 5], [6]], p K X) L, L = [1, 2, 3, 700000, 5, 6]?") >>= (=== 1)

-- A wide structure grows the unboxed mark stack beyond its initial size.
-- Repeated temporary structures then grow and reuse the collection scratch
-- arrays; stale forwarding entries must not resurrect an earlier graph.
prop_collection_workspace :: Property
prop_collection_workspace = withTests 1 . property $ do
  program <- either (\e -> annotate e >> failure) pure (loadProgramText "<- notable. touch X.")
  let wide n = Compound "wide" (replicate n (IntLit 7))
      query = Query [Compound "touch" [wide n] | n <- 6000 : replicate 16 25000] [] 0
      expected = observe query (Reference.solveQuery program query)
  observe query (Core.solveQueryWith 1 program query) === expected
  outcome <- evalIO (Core.coreOutcome program query)
  outcome === Right 1

-- | Stage 4 & Stage 5: Core attributed variables (including under forced GC),
-- copy_term vs copy_term_nat, residual goals, and unified CLP(Z) read-only
-- clpz attribute + coalesced domain_hook.
prop_attributes_core_gc_and_stage5 :: Property
prop_attributes_core_gc_and_stage5 = withTests 1 . property $ do
  let source = unlines
        [ "<- notable.",
          "m.attr_unify_hook Expected Val <- var Val, put_attr Val m Expected.",
          "m.attr_unify_hook Expected Val <- nonvar Val, Expected = Val.",
          "m.attribute_goals V [tagged V X | T] T <- get_attr V m X.",
          "m.domain_hook (tag _) V <- get_attr V clpz (range Lo Hi), Lo >= 3, put_attr V m (seen Lo Hi).",
          "t_hook R <- put_attr X m 42, (X = 41 ; X = 42), R = X.",
          "t_merge R <- put_attr X m 7, Y = X, R = Y, get_attr R m 7.",
          "t_copy A B <- put_attr X m 9, copy_term X Y, copy_term_nat X Z, (get_attr Y m A ; A = none), (get_attr Z m B ; B = none).",
          "t_resid X <- put_attr X m 5.",
          "t_clpz_get D <- X in 1 .. 5, get_attr X clpz D.",
          "t_clpz_goals G <- X in 2 .. 7, clpz.attribute_goals X G [].",
          "t_domain_hook A <- X in 1 .. 10, put_attr X m (tag init), X #>= 4, get_attr X m A.",
          "t_put_clpz <- put_attr X clpz foo.",
          "t_del_clpz <- del_attr X clpz."
        ]
  program <- either (\e -> annotate e >> failure) pure (loadProgramText source)
  forM_
    [ "t_hook R?",
      "t_merge R?",
      "t_copy A B?",
      "t_resid X?",
      "t_clpz_get D?",
      "t_clpz_goals G?",
      "t_domain_hook A?",
      "t_put_clpz?",
      "t_del_clpz?"
    ] $ \qtext -> do
      query <- either (\e -> annotate e >> failure) pure (parseQuery qtext)
      let expected = observe query (Reference.solveQuery program query)
      observe query (Core.solveQuery program query) === expected
      observe query (Core.solveQueryWith 1 program query) === expected

-- | Strict Core-vs-Reference differential coverage required by
-- docs/2026-12-17-REFERENCE-INTERPRETER-INTENT.md: ordered duplicate answers,
-- residuals & wakeup order, undefined negation (WFS), fault after at least one
-- answer, and Core-owned tracing parity.
prop_reference_isolation_differential :: Property
prop_reference_isolation_differential = withTests 1 . property $ do
  let checkParity src qtext = do
        annotate qtext
        program <- either (\e -> annotate e >> failure) pure (loadProgramText src)
        query <- either (\e -> annotate e >> failure) pure (parseQuery qtext)
        Core.coreSupports program query === Nothing
        outcome <- evalIO (Core.coreOutcome program query)
        case outcome of
          Left reason -> annotate ("Core abandoned: " ++ reason) >> failure
          Right _ -> pure ()
        let expected = observe query (Reference.solveQuery program query)
        observe query (Core.solveQuery program query) === expected
        pure (program, query)

  -- 1. Ordered duplicate answers
  _ <- checkParity (unlines ["<- notable.", "dup a.", "dup b.", "dup a."]) "dup X?"

  -- 2. Residuals and attribute wakeup order
  let attrSrc = unlines
        [ "<- notable.",
          "a.attr_unify_hook : unsafe.",
          "b.attr_unify_hook : unsafe.",
          "a.attr_unify_hook V X <- assert (log (pair a V X)).",
          "b.attr_unify_hook V X <- assert (log (pair b V X)).",
          "log : dynamic.",
          "wake L <- put_attr X b 2, put_attr X a 1, X = ok, findall T (log T) L.",
          "resid X <- put_attr X m 9."
        ]
  _ <- checkParity attrSrc "wake L?"
  _ <- checkParity attrSrc "resid X?"

  -- 3. Undefined negation (well-founded semantics)
  let wfsSrc = unlines
        [ "move a b.",
          "move b a.",
          "move b c.",
          "move c d.",
          "win X <- move X Y, not (win Y).",
          "p <- not q.",
          "q <- not p."
        ]
  _ <- checkParity wfsSrc "win X?"
  _ <- checkParity wfsSrc "p?"
  _ <- checkParity wfsSrc "findall X (win X) L?"

  -- 4. Fault after at least one answer
  let faultSrc = unlines
        [ "<- notable.",
          "step 1.",
          "step X <- X is 1 / 0."
        ]
  (faultProg, faultQuery) <- checkParity faultSrc "step X?"
  let faultSummary = summarizeSearch faultQuery (Core.solveQuery faultProg faultQuery)
  map showAnswer (summaryAnswers faultSummary) === ["X = 1"]
  assert (not (null (summaryErrors faultSummary)))

  -- 5. Core-owned tracing parity with Reference.traceQuery
  let traceSrc = unlines
        [ "<- notable.",
          "p : unsafe.",
          "q : unsafe.",
          "p 1 <- !.",
          "p 2.",
          "q X <- p X."
        ]
  traceProg <- either (\e -> annotate e >> failure) pure (loadProgramText traceSrc)
  traceQ <- either (\e -> annotate e >> failure) pure (parseQuery "q X?")
  let eventsOf items = [ev | Traced ev <- items]
  eventsOf (Core.traceQuery traceProg traceQ) === eventsOf (Reference.traceQuery traceProg traceQ)
  observe traceQ (Core.traceQuery traceProg traceQ) === observe traceQ (Reference.traceQuery traceProg traceQ)

-- | Automated import-isolation guard: no module under src/ outside
-- src/Infera/Engine/Reference.hs may import Infera.Engine.Reference, and
-- Infera.Engine.Reference may not import any Infera.Core module.
prop_reference_import_boundary :: Property
prop_reference_import_boundary = withTests 1 . property $ do
  files <- evalIO (collectHs "src")
  assert (not (null files))
  forM_ files $ \path -> do
    content <- evalIO (readFile path)
    let importLines = [line | line <- lines content, "import " `isPrefixOf` dropWhile (== ' ') line]
    if path == "src/Infera/Engine/Reference.hs"
      then forM_ importLines $ \line -> do
        annotate (path ++ ": " ++ line)
        assert (not ("Infera.Core" `isInfixOf` line))
      else forM_ importLines $ \line -> do
        annotate (path ++ ": " ++ line)
        assert (not ("Infera.Engine.Reference" `isInfixOf` line))
  where
    collectHs dir = do
      entries <- listDirectory dir
      fmap concat $ mapM (\entry -> do
        let full = dir </> entry
        isDir <- doesDirectoryExist full
        if isDir
          then collectHs full
          else pure [full | takeExtension full == ".hs"]) entries

coreGroup :: Group
coreGroup = Group "core engine"
  ([(fromString ("parity_" ++ file), prop_parity file) | file <- parityFiles]
    ++ [("forwarded_fold", prop_forwarded_fold), ("fallback", prop_fallback), ("large_declared_tail", prop_large_declared_tail),
        ("trail_fills_under_kernels", prop_trail_fills_under_kernels),
        ("threads_share_compiled_code", prop_threads_share_compiled_code),
        ("split_findalls", prop_split_findalls),
        ("long_findalls_use_other_cores", prop_long_findalls_use_other_cores),
        ("native_search_given_up_part_way", prop_native_search_given_up_part_way),
        ("collection_workspace", prop_collection_workspace),
        ("attributes_core_gc_and_stage5", prop_attributes_core_gc_and_stage5),
        ("reference_isolation_differential", prop_reference_isolation_differential),
        ("reference_import_boundary", prop_reference_import_boundary)])
