-- | Runtime errors raised by the Infera engine.
module Infera.Error
  ( SolveError (..),
    PredKey,
    showPredKey,
    showSolveError,
    removedName,
    unknownPredicateMessage,
    depthLimitMessage,
    runDepthLimitMessage,
    outOfMemoryMessage,
  )
where

import Infera.Syntax

-- | A predicate is identified by name and arity.
type PredKey = (String, Int)

showPredKey :: PredKey -> String
showPredKey (n, a) = n ++ "/" ++ show a

-- | Names that 3.0 removed, with what to write instead. They are free for a
-- program to define; a call that finds no definition names the replacement.
removedName :: PredKey -> Maybe String
removedName key = case key of
  ("false", 0) -> Just "fail"
  ("all_distinct", 1) -> Just "all_different Vs"
  ("labeling", 1) -> Just "label Vs"
  ("labeling", 2) -> Just "minimize Cost (label Vs)"
  ("memberchk", 2) -> Just "once (member X L)"
  ("dif", 2) -> Just "A != B"
  ("write", 1) -> Just "say (wr T) in an io predicate, or note T to debug"
  ("print", 1) -> Just "say (wr T) in an io predicate, or note T to debug"
  ("writeln", 1) -> Just "say (wr T), say nl in an io predicate, or note T to debug"
  ("nl", 0) -> Just "say nl in an io predicate"
  ("emit", 1) -> Just "say G in an io predicate, or text G S"
  ("read_file", 2) -> Just "open and phrase_from in an io predicate"
  ("phrase_from_file", 2) -> Just "phrase_from_file G Path in an io predicate"
  _ -> Nothing

-- | The message for a call that reaches no definition.
unknownPredicateMessage :: PredKey -> String
unknownPredicateMessage key = case removedName key of
  Just use -> showPredKey key ++ " was removed in Infera 3.0. Use " ++ use ++ " instead."
  Nothing -> "I can't find a definition of `" ++ showPredKey key ++ "`."

data SolveError
  = InstantiationError Term
  | ExpectedInteger Term
  | ExpectedNumber Term
  | DivisionByZero
  | NegativeIntegerExponent Integer
  | -- | A float operation had no number as its result (inf - inf, 0 * inf,
    -- a negative base to a fractional power). Infinities are numbers.
    NotANumber Term
  | UnknownPredicate PredKey
  | -- | Declared input argument (1-based) was not ground at call time.
    ModeError PredKey Int Term
  | -- | Declared output argument (1-based) was not ground after the call.
    OutputModeError PredKey Int Term
  | -- | Argument (1-based) does not have the declared sort.
    SortError PredKey Int Sort Term
  | -- | Declared determinism was violated: expected category, solutions found.
    DetError PredKey Det Int
  | -- | A CLP(Z) variable was bound to a non-integer.
    CLPTypeError Term
  | -- | Labeling requested on a variable with an unbounded domain.
    UnboundedDomain Term
  | TypeError String Term
  | UserError String
  deriving (Show, Eq)

showSolveError :: SolveError -> String
showSolveError err = case err of
  InstantiationError t ->
    "arithmetic expression is not sufficiently instantiated: " ++ show t
  ExpectedInteger t -> "expected an integer expression, but got: " ++ show t
  ExpectedNumber t -> "expected a numeric expression, but got: " ++ show t
  DivisionByZero -> "division by zero"
  NegativeIntegerExponent n ->
    "negative exponent in integer exponentiation: " ++ show n
  NotANumber t -> "arithmetic result is not a number: " ++ show t
  UnknownPredicate k -> unknownPredicateMessage k
  ModeError k i t ->
    "mode error: argument "
      ++ show i
      ++ " of "
      ++ showPredKey k
      ++ " is declared input (<=) but is not ground: "
      ++ show t
  OutputModeError k i t ->
    "mode error: argument "
      ++ show i
      ++ " of "
      ++ showPredKey k
      ++ " is declared output (=>) but is not ground after the call: "
      ++ show t
  SortError k i s t ->
    "sort error: argument "
      ++ show i
      ++ " of "
      ++ showPredKey k
      ++ " must be "
      ++ showSort s
      ++ ", but got: "
      ++ show t
  DetError k d n ->
    "determinism error: "
      ++ showPredKey k
      ++ " is declared "
      ++ showDet d
      ++ " but "
      ++ describe n
    where
      describe 0 = "failed"
      describe m = "produced " ++ show m ++ " solutions"
  CLPTypeError t -> "sort error: CLP(Z) expects an integer, but got: " ++ show t
  UnboundedDomain t -> "cannot label a variable with an unbounded domain: " ++ show t
  TypeError what t -> "type error: expected " ++ what ++ ", but got: " ++ show t
  UserError msg -> msg

-- Intent: one wording for each limit on every surface (check, query, run and
-- the REPL), so the same stop never reads three ways. Each keeps the words
-- "search depth limit" or "out of memory", which scripts look for.

-- | The search stopped at the depth limit. With answers already found, more
-- may exist; with none, the query is not known to be false.
depthLimitMessage :: Bool -> String
depthLimitMessage True = "I reached the search depth limit, so more answers may exist."
depthLimitMessage False = "I reached the search depth limit, so I can't say this query is false."

runDepthLimitMessage :: String
runDepthLimitMessage = "I reached the search depth limit, so this run stopped early."

-- | The heap limit was exhausted by a query or a program.
outOfMemoryMessage :: String -> String
outOfMemoryMessage what =
  "I ran out of memory: this " ++ what ++ " exhausted the heap limit (three quarters of physical memory, or `--memory`)."
