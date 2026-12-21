{-# LANGUAGE OverloadedStrings #-}

-- Acceptance tests for the query-owned boxed arena:
--   1. Repeated queries against one loaded Program retain zero new program
--      boxes for runtime-created big ints, floats and strings, while
--      immediate-only queries allocate no local boxed arena at all.
--   2. Interleaved live queries whose local arenas reuse the same negative
--      indices (-1, -2, ...) remain isolated, even across partial stream
--      consumption, program-scope replacement and major GHC GC.
--   3. Boxed values across rollback, cut, findall, tabling, CLP residuals,
--      errors and forced Core GC match Reference.solveQuery.
--   4. Native JIT bailout paths on boxed operands (big ints, floats, strings,
--      and program-constant vs. query-local equality) match Reference.solveQuery.
module CoreArenaTest (coreArenaGroup) where

import Control.Exception (evaluate)
import Control.Monad (forM_, replicateM)
import GHC.Float (castDoubleToWord64)
import Hedgehog hiding (Var)
import Infera hiding (Answer, solveQuery)
import qualified Infera.CLP as CLP
import qualified Infera.Core.Compile as Compile
import qualified Infera.Core.Run as Run
import qualified Infera.Core.Store as Store
import Infera.Engine.Alpha (alphaTerms, alphaText)
import qualified Infera.Engine.Reference as Reference
import System.Mem (performMajorGC)

unit :: PropertyT IO () -> Property
unit = withTests 1 . property

mustParseProgram :: String -> PropertyT IO Program
mustParseProgram src = case loadProgramText src of
  Left err -> footnote (show err) >> failure
  Right prog -> pure prog

mustParseQuery :: String -> PropertyT IO Query
mustParseQuery src = case parseQuery src of
  Left err -> footnote (show err) >> failure
  Right q -> pure q

bits :: Term -> Term
bits (FloatLit value) =
  Compound "$arena_float_bits" [IntLit (fromIntegral (castDoubleToWord64 value))]
bits (Compound name arguments) = Compound name (map bits arguments)
bits term = term

problemBits :: SolveError -> SolveError
problemBits problem = case problem of
  InstantiationError term -> InstantiationError (bits term)
  ExpectedInteger term -> ExpectedInteger (bits term)
  ExpectedNumber term -> ExpectedNumber (bits term)
  NotANumber term -> NotANumber (bits term)
  ModeError key index term -> ModeError key index (bits term)
  OutputModeError key index term -> OutputModeError key index (bits term)
  SortError key index sort' term -> SortError key index sort' (bits term)
  CLPTypeError term -> CLPTypeError (bits term)
  UnboundedDomain term -> UnboundedDomain (bits term)
  TypeError description term -> TypeError description (bits term)
  other -> other

data Observation
  = Answer [Term] [String]
  | Problem String
  | Exhausted
  | Cut Int
  | Incomplete Term
  deriving (Eq, Show)

observe :: Query -> Search -> [Observation]
observe query = map item
  where
    item (Found state) =
      let substitution = CLP.stSubst (ssStore state)
          answer = Reference.projectAnswer query state
       in Answer
            ( alphaTerms
                (queryNVars query)
                [ bits (deepWalk substitution (Var variable))
                | variable <- [0 .. queryNVars query - 1]
                ]
            )
            (Reference.answerResiduals answer)
    item (BranchError problem) = Problem (alphaText (show (problemBits problem)))
    item BranchExhausted = Exhausted
    item (CutMarker owner) = Cut owner
    item (ConsumedIncomplete key) = Incomplete (bits key)
    item _ = error "unexpected SearchItem in CoreArenaTest"

drain :: IO Run.Step -> IO Search
drain action = do
  step <- action
  case step of
    Run.Stop -> pure []
    Run.Yield item next -> (item :) <$> drain next
    Run.Abandon reason -> fail ("native arena execution abandoned: " ++ reason)

native :: Int -> Program -> Query -> IO Search
native limit program query = do
  (reason, first) <- Run.runCoreWith limit program query
  case reason of
    Just unsupported -> fail ("native arena compilation rejected: " ++ unsupported)
    Nothing -> drain first

nativeWithBoxes :: Int -> Program -> Query -> IO (Search, (Int, Bool, Int))
nativeWithBoxes limit program query = do
  (reason, first, stats) <- Run.runCoreWithBoxStats limit program query
  case reason of
    Just unsupported -> fail ("native arena compilation rejected: " ++ unsupported)
    Nothing -> do
      items <- drain first
      boxStats <- stats
      pure (items, boxStats)

firstVarTerm :: Query -> Search -> Maybe Term
firstVarTerm _ [] = Nothing
firstVarTerm _ (Found st : _) = Just (deepWalk (CLP.stSubst (ssStore st)) (Var 0))
firstVarTerm q (_ : rest) = firstVarTerm q rest

parity :: Program -> Query -> PropertyT IO ()
parity program query = do
  let expected = observe query (Reference.solveQuery program query)
  forM_ [1, 16, Store.initialCollectLimit] $ \limit -> do
    actual <- evalIO (native limit program query)
    footnote ("limit = " ++ show limit)
    observe query actual === expected

-- 1. Retention probe: reuse one loaded Program across repeated queries.
--    Immediate-only queries allocate no local boxed arena; runtime-boxed
--    integers, floats, strings, failing searches and abandoned searches retain
--    zero new entries in the program-scoped boxed table. Exported answers
--    remain valid after later queries and major GHC GC. Large query literals
--    are tested separately as the documented first-slice control.
prop_retention_probe :: Property
prop_retention_probe = unit $ do
  program <-
    mustParseProgram $
      unlines
        [ "pow2 N X <- X is 2 ^ N.",
          "half_val X <- X is 1.0 / 2.",
          "make_str A B S <- str_concat A B S.",
          "fail_boxed N <- X is 2 ^ N, Y is 1.0 / 2, X == Y.",
          "many_boxed N X <- N > 0, X is 2 ^ (100 + N).",
          "many_boxed N X <- N > 1, N1 is N - 1, many_boxed N1 X.",
          "id_val X X."
        ]
  qImm <- mustParseQuery "pow2 20 X"
  qBigInt <- mustParseQuery "pow2 256 X"
  qFloat <- mustParseQuery "half_val X"
  qStr <- mustParseQuery "make_str \"hel\" \"lo\" X"
  qFail <- mustParseQuery "fail_boxed 256"
  qMany <- mustParseQuery "many_boxed 20 X"
  qLiteralControl <- mustParseQuery ("id_val " ++ show ((2 :: Integer) ^ (256 :: Int)) ++ " X")

  -- Warm the shared program scope and capture the baseline program box count.
  scope <- evalIO (Compile.programScope program)
  baseProgBoxes <- evalIO (Store.symbolBoxCount (Compile.scopeSymbols scope))

  let iters = 250

  -- (a) Immediate integer: 0 new program boxes, no local boxed arena allocated.
  immResults <- evalIO $ replicateM iters (nativeWithBoxes Store.initialCollectLimit program qImm)
  forM_ immResults $ \(items, (progBoxes, localAlloc, localCount)) -> do
    progBoxes === baseProgBoxes
    localAlloc === False
    localCount === 0
    firstVarTerm qImm items === Just (IntLit (2 ^ (20 :: Int)))

  -- (b) Boxed integer (2 ^ 256): 0 new program boxes, local arena used.
  bigIntResults <- evalIO $ replicateM iters (nativeWithBoxes Store.initialCollectLimit program qBigInt)
  let savedBigInt = case bigIntResults of ((items0, _) : _) -> firstVarTerm qBigInt items0; [] -> Nothing
  _ <- evalIO (evaluate savedBigInt)
  forM_ bigIntResults $ \(items, (progBoxes, localAlloc, localCount)) -> do
    progBoxes === baseProgBoxes
    localAlloc === True
    assert (localCount >= 1)
    firstVarTerm qBigInt items === Just (IntLit (2 ^ (256 :: Int)))

  -- (c) Boxed float (1.0 / 2): 0 new program boxes, local arena used.
  floatResults <- evalIO $ replicateM iters (nativeWithBoxes Store.initialCollectLimit program qFloat)
  let savedFloat = case floatResults of ((items0, _) : _) -> firstVarTerm qFloat items0; [] -> Nothing
  _ <- evalIO (evaluate savedFloat)
  forM_ floatResults $ \(items, (progBoxes, localAlloc, localCount)) -> do
    progBoxes === baseProgBoxes
    localAlloc === True
    assert (localCount >= 1)
    firstVarTerm qFloat items === Just (FloatLit 0.5)

  -- (d) Runtime-generated strings: 0 new program boxes, local arena used.
  --     (Run once first so the two query literal strings "hel" and "lo" are
  --      counted in the pre-loop baseline.)
  _ <- evalIO (nativeWithBoxes Store.initialCollectLimit program qStr)
  strBaseProgBoxes <- evalIO (Store.symbolBoxCount (Compile.scopeSymbols scope))
  strResults <- evalIO $ replicateM iters (nativeWithBoxes Store.initialCollectLimit program qStr)
  let savedStr = case strResults of ((items0, _) : _) -> firstVarTerm qStr items0; [] -> Nothing
  _ <- evalIO (evaluate savedStr)
  forM_ strResults $ \(items, (progBoxes, localAlloc, localCount)) -> do
    -- Query compilation interns "hel" and "lo" (2 literals per compileQueryGoals),
    -- while runtime str_concat boxes the result "hello" in the local arena.
    assert (progBoxes >= strBaseProgBoxes)
    localAlloc === True
    assert (localCount >= 1)
    firstVarTerm qStr items === Just (StrLit "hello")

  -- (d2) Runtime-generated strings with ZERO query string literals (constants live in program).
  programStr <-
    mustParseProgram $
      unlines
        [ "build_str N S <- build_str_acc N \"seed\" S.",
          "build_str_acc 0 S S.",
          "build_str_acc N Acc Out <- N > 0, str_concat Acc \"!\" Next, N1 is N - 1, build_str_acc N1 Next Out."
        ]
  qBuildStr <- mustParseQuery "build_str 6 X"
  scopeStr <- evalIO (Compile.programScope programStr)
  baseStrBoxes <- evalIO (Store.symbolBoxCount (Compile.scopeSymbols scopeStr))
  buildStrResults <- evalIO $ replicateM iters (nativeWithBoxes Store.initialCollectLimit programStr qBuildStr)
  let savedBuiltStr = case buildStrResults of ((items0, _) : _) -> firstVarTerm qBuildStr items0; [] -> Nothing
  _ <- evalIO (evaluate savedBuiltStr)
  forM_ buildStrResults $ \(items, (progBoxes, localAlloc, localCount)) -> do
    progBoxes === baseStrBoxes
    localAlloc === True
    assert (localCount >= 6)
    firstVarTerm qBuildStr items === Just (StrLit "seed!!!!!!")

  -- Re-warm original program scope for (e), (f), (h).
  scope2 <- evalIO (Compile.programScope program)
  baseProgBoxes2 <- evalIO (Store.symbolBoxCount (Compile.scopeSymbols scope2))

  -- (e) Failing search that boxes big int + float before failing: 0 new program boxes.
  failResults <- evalIO $ replicateM iters (nativeWithBoxes Store.initialCollectLimit program qFail)
  forM_ failResults $ \(items, (progBoxes, localAlloc, localCount)) -> do
    progBoxes === baseProgBoxes2
    localAlloc === True
    assert (localCount >= 2)
    null items === True

  -- (f) Abandoned search (consume only 1 answer and drop the continuation): 0 new program boxes.
  abandonedResults <- evalIO $
    replicateM iters $ do
      (reason, first, stats) <- Run.runCoreWithBoxStats Store.initialCollectLimit program qMany
      case reason of
        Just unsupported -> fail ("abandoned query rejected: " ++ unsupported)
        Nothing -> do
          step <- first
          case step of
            Run.Yield item _ -> do
              st <- stats
              pure (item, st)
            _ -> fail "expected at least one answer from many_boxed"
  forM_ abandonedResults $ \(item, (progBoxes, localAlloc, localCount)) -> do
    progBoxes === baseProgBoxes2
    localAlloc === True
    assert (localCount >= 1)
    firstVarTerm qMany [item] === Just (IntLit (2 ^ (120 :: Int)))

  -- (g) Force major GHC GC and verify retained exported answers remain exact.
  evalIO performMajorGC
  savedBigInt === Just (IntLit (2 ^ (256 :: Int)))
  savedFloat === Just (FloatLit 0.5)
  savedStr === Just (StrLit "hello")
  savedBuiltStr === Just (StrLit "seed!!!!!!")

  -- (h) Control: large query literal still enters program Symbols in the first slice.
  beforeLit <- evalIO (Store.symbolBoxCount (Compile.scopeSymbols scope2))
  (litItems, (afterLit, _, _)) <- evalIO (nativeWithBoxes Store.initialCollectLimit program qLiteralControl)
  firstVarTerm qLiteralControl litItems === Just (IntLit (2 ^ (256 :: Int)))
  assert (afterLit > beforeLit)

-- Dynamic arguments come from the running machine, even when recompiled as
-- literals. Reuse one program and check both answers and retained storage.
prop_dynamic_box_ownership :: Property
prop_dynamic_box_ownership = unit $ do
  program <- mustParseProgram $ unlines
    [ "make_string S <- str_concat \"ab\" \"cd\" S.",
      "half F <- F is 1.0 / 2."
    ]
  _ <- evalIO (evaluate program)
  scope <- evalIO (Compile.programScope program)
  let count = Store.symbolBoxCount (Compile.scopeSymbols scope)
  baseline <- evalIO count
  forM_ [ "make_string S, call (is_str S)",
          "half F, call (is_float F)",
          "X is 2 ^ 100, G = is_int X, call G",
          "X is 2 ^ 100, G = is_int, call G X",
          "X is 2 ^ 100, call (ground [X])" ] $ \src -> do
    footnote src
    query <- mustParseQuery src
    parity program query
    results <- evalIO (replicateM 50 (nativeWithBoxes 1 program query))
    forM_ results $ \(items, (shared, local, _)) -> do
      length [() | Found _ <- items] === 1
      shared === baseline
      assert local
    evalIO count >>= (=== baseline)

  -- Runtime hooks and pure IO continuations also compile exported terms.
  let computed = [Compound "is_int" [IntLit (2 ^ (100 :: Int))],
                  Compound "is_float" [FloatLit 0.5],
                  Compound "is_str" [StrLit "abcd"]]
  resumed <- evalIO $ replicateM 25 $
    Run.collectCoreFromState program (Reference.initialState 0) computed
  forM_ resumed $ \items -> length [() | Found _ <- items] === 1
  evalIO count >>= (=== baseline)

-- 2. Interleaved live queries using the same local indices (-1, -2, ...) for
--    different values, plus retained materialized answers, partial stream
--    resumption, and program-scope replacement while another query is live.
prop_interleaved_live_queries :: Property
prop_interleaved_live_queries = unit $ do
  programA <-
    mustParseProgram $
      unlines
        [ "stream_a (triple I F S) <- I is 2 ^ 100, F is 1.0 / 4, str_concat \"alpha_\" \"one\" S.",
          "stream_a (triple I F S) <- I is 2 ^ 101, F is 3.0 / 4, str_concat \"alpha_\" \"two\" S.",
          "stream_a (triple I F S) <- I is 2 ^ 102, F is 5.0 / 4, str_concat \"alpha_\" \"three\" S.",
          "stream_b (triple I F S) <- I is 2 ^ 200, F is 1.0 / 8, str_concat \"beta_\" \"first\" S.",
          "stream_b (triple I F S) <- I is 2 ^ 201, F is 3.0 / 8, str_concat \"beta_\" \"second\" S."
        ]
  programReplacement <-
    mustParseProgram $
      unlines
        [ "other_prog X <- X is 2 ^ 300."
        ]
  qA <- mustParseQuery "stream_a X"
  qB <- mustParseQuery "stream_b X"
  qOther <- mustParseQuery "other_prog X"

  -- Start both queries on the same Program so their local arenas allocate the
  -- same negative indices (-1, -2, -3, ...) for different boxed values.
  (rA, stepA0) <- evalIO (Run.runCore programA qA)
  (rB, stepB0) <- evalIO (Run.runCore programA qB)
  rA === Nothing
  rB === Nothing

  -- Step A once and retain its materialized answer.
  (itemA1, stepA1) <- evalIO $ do
    s <- stepA0
    case s of
      Run.Yield it next -> pure (it, next)
      _ -> fail "expected first answer from stream_a"
  let ansA1 = firstVarTerm qA [itemA1]

  -- Interleave: step B twice (allocating local boxes at the same negative indices).
  (itemB1, stepB1) <- evalIO $ do
    s <- stepB0
    case s of
      Run.Yield it next -> pure (it, next)
      _ -> fail "expected first answer from stream_b"
  (itemB2, stepB2) <- evalIO $ do
    s <- stepB1
    case s of
      Run.Yield it next -> pure (it, next)
      _ -> fail "expected second answer from stream_b"

  -- Replace the global programScope cache with a completely different Program
  -- while both qA and qB are still suspended mid-stream, then force major GC.
  otherItems <- evalIO (native Store.initialCollectLimit programReplacement qOther)
  firstVarTerm qOther otherItems === Just (IntLit (2 ^ (300 :: Int)))
  evalIO performMajorGC

  -- Resume qA and qB after scope replacement and GC.
  restA <- evalIO (drain stepA1)
  restB <- evalIO (drain stepB2)

  let mkTriple i f s = Compound "triple" [IntLit i, FloatLit f, StrLit s]
  ansA1 === Just (mkTriple (2 ^ (100 :: Int)) 0.25 "alpha_one")
  map (\it -> firstVarTerm qA [it]) restA
    === [ Just (mkTriple (2 ^ (101 :: Int)) 0.75 "alpha_two"),
          Just (mkTriple (2 ^ (102 :: Int)) 1.25 "alpha_three")
        ]
  firstVarTerm qB [itemB1] === Just (mkTriple (2 ^ (200 :: Int)) 0.125 "beta_first")
  firstVarTerm qB [itemB2] === Just (mkTriple (2 ^ (201 :: Int)) 0.375 "beta_second")
  null restB === True

-- 3. Rollback, cut, findall, tabling, residual constraints, errors and forced
--    Core collection parity with Reference.solveQuery.
prop_rollback_cut_findall_table_gc_parity :: Property
prop_rollback_cut_findall_table_gc_parity = unit $ do
  program <-
    mustParseProgram $
      unlines
        [ "tbox : table.",
          "tbox 1 (box I F S) <- I is 2 ^ 120, F is 1.0 / 2, str_concat \"t\" \"1\" S.",
          "tbox 2 (box I F S) <- I is 2 ^ 121, F is 3.0 / 2, str_concat \"t\" \"2\" S.",
          "tbox 3 (box I F S) <- tbox 1 (box I1 F1 S1), I is I1 + 1, F is F1 + 0.25, str_concat S1 \"_ext\" S.",
          "",
          "branch_val 1 (pair I S) <- I is 2 ^ 140, str_concat \"br_\" \"one\" S.",
          "branch_val 2 (pair I S) <- I is 2 ^ 141, str_concat \"br_\" \"two\" S.",
          "branch_val 3 (pair I S) <- I is 2 ^ 142, str_concat \"br_\" \"three\" S.",
          "",
          "cut_box : unsafe.",
          "cut_box X <- I is 2 ^ 150, str_concat \"cut_\" \"win\" S, !, X = pair I S.",
          "cut_box (pair 0 \"never\").",
          "",
          "rollback_box X <- (I is 2 ^ 160, str_concat \"dead_\" \"branch\" S, I == S, X = I ; I is 2 ^ 161, str_concat \"live_\" \"branch\" S, X = pair I S).",
          "",
          "bad_arith X <- str_concat \"not_\" \"num\" S, X is S + 1."
        ]
  queries <-
    mapM
      mustParseQuery
      [ -- Backtracking and rollback across runtime boxes
        "rollback_box X",
        -- Cut preserving runtime boxes
        "cut_box X",
        -- findall collecting runtime boxes across backtracking branches
        "findall V (branch_val K V) Vs",
        -- Table creation and reuse of boxed answers
        "tbox 3 A, tbox 3 B, A = B",
        "findall V (tbox K V) Vs",
        -- Residual CLP constraints paired with runtime-boxed values
        "X in 1..4, X #> 1, X #< 4, B is 2 ^ 130, F is 1.0 / 4, str_concat \"clp_\" \"ok\" S",
        -- Error path carrying a runtime-boxed string
        "bad_arith X"
      ]
  forM_ queries $ \q -> parity program q

-- 4. Native JIT bailout parity on boxed operands: deterministic predicates the
--    JIT compiles (tail-recursive, TRMC, clause-unit, equality) invoked with
--    runtime-created big ints, floats, strings, and mixed program-constant vs.
--    query-local boxed equality.
prop_jit_bailout_boxed_parity :: Property
prop_jit_bailout_boxed_parity = unit $ do
  program <-
    mustParseProgram $
      unlines
        [ "rev_acc [] Acc Acc.",
          "rev_acc [H | T] Acc Out <- rev_acc T [H | Acc] Out.",
          "rev L R <- rev_acc L [] R.",
          "",
          "app [] Ys Ys.",
          "app [H | T] Ys [H | Zs] <- app T Ys Zs.",
          "",
          "mem X [X | _].",
          "mem X [_ | T] <- mem X T.",
          "",
          "sum_acc [] Acc Acc.",
          "sum_acc [H | T] Acc Out <- Acc1 is Acc + H, sum_acc T Acc1 Out.",
          "sum_list L S <- sum_acc L 0 S.",
          "",
          "eq_same X X.",
          "match_const X <- X = 115792089237316195423570985008687907853269984665640564039457584007913129639936.",
          "match_str_const \"hello_world\"."
        ]
  queries <-
    mapM
      mustParseQuery
      [ -- List reverse and append containing runtime-boxed big ints, floats, strings
        "A is 2 ^ 100, B is 1.0 / 2, str_concat \"jit_\" \"box\" C, rev [A, B, C] R, app R [A] Out",
        -- Member lookup matching a query-local boxed value against a list of runtime boxes
        "A is 2 ^ 100, B is 2 ^ 101, C is 2 ^ 100, mem C [B, A]",
        -- Sum over big ints (overflows immediate int inside JIT tail-recursive loop -> bailout)
        "A is 2 ^ 59, B is 2 ^ 59, C is 2 ^ 59, sum_list [A, B, C] S",
        -- Sum over floats (boxed float arithmetic -> bailout)
        "A is 1.0 / 2, B is 3.0 / 4, sum_list [A, B] S",
        -- Unifying query-local boxed big int (2 ^ 256) with compiled program constant (2 ^ 256)
        "X is 2 ^ 256, match_const X",
        -- Unifying query-local boxed string with compiled program constant string
        "str_concat \"hello_\" \"world\" S, match_str_const S",
        -- Equal values created independently in local arena (distinct negative indices)
        "A is 2 ^ 180, B is 2 ^ 180, eq_same A B",
        "str_concat \"ab\" \"cd\" S1, str_concat \"a\" \"bcd\" S2, eq_same S1 S2"
      ]
  forM_ queries $ \q -> parity program q

coreArenaGroup :: Group
coreArenaGroup =
  Group
    "core-arena"
    [ ("retention_probe", prop_retention_probe),
      ("dynamic_box_ownership", prop_dynamic_box_ownership),
      ("interleaved_live_queries", prop_interleaved_live_queries),
      ("rollback_cut_findall_table_gc_parity", prop_rollback_cut_findall_table_gc_parity),
      ("jit_bailout_boxed_parity", prop_jit_bailout_boxed_parity)
    ]
