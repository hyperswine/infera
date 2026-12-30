-- | Runtime errors raised by the Infera engine.
module Infera.Error
  ( SolveError (..),
    Expected (..),
    expectedPhrase,
    PredKey,
    showPredKey,
    showSolveError,
    showSolveErrorWith,
    renameErrorVars,
    errorTerms,
    solveErrorCode,
    notDynamicError,
    searchAbandoned,
    clpzReadOnlyError,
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

-- | Names that 3.0 removed, with what to write instead, as the words that
-- follow "Use": code in backticks. They are free for a
-- program to define; a call that finds no definition names the replacement.
removedName :: PredKey -> Maybe String
removedName key = case key of
  ("false", 0) -> Just "`fail`"
  ("all_distinct", 1) -> Just "`all_different Vs`"
  ("labeling", 1) -> Just "`label Vs`"
  ("labeling", 2) -> Just "`minimize Cost (label Vs)`"
  ("memberchk", 2) -> Just "`once (member X L)`"
  ("dif", 2) -> Just "`A != B`"
  ("write", 1) -> Just "`say (wr T)` in an io predicate, or `note T` to debug"
  ("print", 1) -> Just "`say (wr T)` in an io predicate, or `note T` to debug"
  ("writeln", 1) -> Just "`say (wr T), say nl` in an io predicate, or `note T` to debug"
  ("nl", 0) -> Just "`say nl` in an io predicate"
  ("emit", 1) -> Just "`say G` in an io predicate, or `text G S`"
  ("read_file", 2) -> Just "`open` and `phrase_from` in an io predicate"
  ("phrase_from_file", 2) -> Just "`phrase_from_file G Path` in an io predicate"
  _ -> Nothing

-- | The message for a call that reaches no definition.
unknownPredicateMessage :: PredKey -> String
unknownPredicateMessage key = case removedName key of
  Just use -> "`" ++ showPredKey key ++ "` was removed in Infera 3.0. Use " ++ use ++ " instead."
  Nothing -> "I can't find a definition of `" ++ showPredKey key ++ "`."

-- Intent: what a built-in expected where it found something else. Each kind
-- has one phrase, in 'expectedPhrase', so two call sites cannot word the
-- same expectation differently and no call site writes prose of its own.
data Expected
  = CallableGoal
  | CallableFact
  | AString
  | AnAtom
  | FormatString
  | ArgumentList
  | IntegerWidth
  | IntegerBound
  | ProperList
  | IntegerVariables
  | ProperIntegerVariables
  | DomainRange
  | IntegerRelation
  | CumulativeTask
  | AttributeTarget
  | ToolkitCompound
  | SortField
  | SortOrder
  | SortFieldInCompound
  | SmallNatural
  | LiveHandle
  | OpenMode
  | PortNumber
  | HandleAddress
  | TextOrByteStream
  | ByteList
  | ByteValue
  | CharacterGrammar
  | ListeningHandle
  | SocketHandle
  | HandleList
  | DatagramHandle
  | UdpAddress
  | StreamRemainder
  | TerminalList
  | -- | The argument of a @fmt@ directive.
    FmtInteger
  | FmtAtom
  | FmtString
  deriving (Show, Eq, Ord, Enum, Bounded)

-- | The noun phrase, with its article, that follows "I expected".
expectedPhrase :: Expected -> String
expectedPhrase kind = case kind of
  CallableGoal -> "a callable goal"
  CallableFact -> "a callable fact"
  AString -> "a string"
  AnAtom -> "an atom"
  FormatString -> "a format string"
  ArgumentList -> "a list of arguments"
  IntegerWidth -> "an integer width"
  IntegerBound -> "an integer bound"
  ProperList -> "a proper list"
  IntegerVariables -> "a list of integer variables"
  ProperIntegerVariables -> "a proper list of integer variables"
  DomainRange -> "a range `Lo..Hi`"
  IntegerRelation -> "an integer relation (`#=`, `#!=`, `#<`, `#<=`, `#>` or `#>=`)"
  CumulativeTask -> "a task `task Start Duration Use`"
  AttributeTarget -> "an unbound variable and an attribute module atom"
  ToolkitCompound -> "a compound term with arguments that is not a list"
  SortField -> "a nonnegative integer as the sort field"
  SortOrder -> "a sort order (`lt`, `lte`, `gt` or `gte`)"
  SortFieldInCompound -> "a compound term that has the sort field"
  SmallNatural -> "a nonnegative integer"
  LiveHandle -> "a live handle"
  OpenMode -> "a mode (`read`, `write`, `append` or `update`)"
  PortNumber -> "a port from 0 to 65535"
  HandleAddress -> "a handle address"
  TextOrByteStream -> "a text or byte stream"
  ByteList -> "a list of bytes"
  ByteValue -> "a byte from 0 to 255"
  CharacterGrammar -> "a grammar that produces a list of characters"
  ListeningHandle -> "a listening handle"
  SocketHandle -> "a socket handle"
  HandleList -> "a list of handles"
  DatagramHandle -> "a datagram handle"
  UdpAddress -> "a UDP host and port"
  StreamRemainder -> "the rest of the stream as the grammar left it"
  TerminalList -> "a list of terminals"
  FmtInteger -> "an integer for the `fmt` directive `~d`"
  FmtAtom -> "an atom for the `fmt` directive `~a`"
  FmtString -> "a string for the `fmt` directive `~s`"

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
  | -- | A built-in found a term of the wrong kind.
    TypeError Expected Term
  | -- | Any other fault: its stable code, then its sentence. The sentence
    -- may be reworded; the code is what scripts match.
    CodedError String String
  deriving (Show, Eq)

-- Intent: a fault is one full sentence in the checker's voice, with what was
-- expected before what was found and the program's own spellings in
-- backticks. It states the fact and gives no advice the engine has not
-- checked. An unbound variable is called that, since its internal number
-- means nothing to the reader. Scripts match on 'solveErrorCode', not on
-- these sentences.
showSolveError :: SolveError -> String
showSolveError = showSolveErrorWith (const Nothing)

-- | The same sentence with the program's own names for the variables it
-- mentions. A variable the caller cannot name (one that a clause made, far
-- from the reader's text) is "an unbound variable", or @_@ inside a term.
showSolveErrorWith :: (VarId -> Maybe String) -> SolveError -> String
showSolveErrorWith name err = case err of
  InstantiationError t
    | Var v <- t, Just n <- name v -> "I can't evaluate `" ++ n ++ "` because it is still unbound."
    | Var _ <- t -> "I can't evaluate this arithmetic expression because it is still unbound."
    -- The expression is printed only when every variable in it has a name.
    | Just names <- mapM name (termVars t), not (null names) ->
        "I can't evaluate the arithmetic expression " ++ quoted t ++ " because " ++ listed names ++ " still unbound."
    | otherwise -> "I can't evaluate this arithmetic expression because part of it is still unbound."
  ExpectedInteger t -> "I expected an integer expression, but I found " ++ found t ++ "."
  ExpectedNumber t -> "I expected a number in this arithmetic expression, but I found " ++ found t ++ "."
  DivisionByZero -> "I can't divide by zero."
  NegativeIntegerExponent n -> "I can't raise an integer to the negative exponent `" ++ show n ++ "`."
  NotANumber t -> "This arithmetic result is not a number: " ++ quoted t ++ "."
  UnknownPredicate k -> unknownPredicateMessage k
  ModeError k i t ->
    "Argument " ++ show i ++ " of " ++ key k ++ " is declared input (`<=`), so I need a ground value, but I found " ++ found t ++ "."
  OutputModeError k i t ->
    "Argument " ++ show i ++ " of " ++ key k ++ " is declared output (`=>`), so I expected a ground value after the call, but I found " ++ found t ++ "."
  SortError k i s t ->
    "I expected a value of sort `" ++ showSort s ++ "` for argument " ++ show i ++ " of " ++ key k ++ ", but I found " ++ found t ++ "."
  DetError k d n ->
    key k ++ " is declared `" ++ showDet d ++ "`, but this call " ++ describe n ++ "."
    where
      describe 0 = "failed"
      describe m = "produced " ++ show m ++ " answers"
  CLPTypeError t -> "CLP(Z) needs an integer here, but I found " ++ found t ++ "."
  UnboundedDomain t
    | Var v <- t, Nothing <- name v -> "I can't label this variable because its integer domain is unbounded."
    | otherwise -> "I can't label " ++ quoted t ++ " because its integer domain is unbounded."
  TypeError what t -> "I expected " ++ expectedPhrase what ++ ", but I found " ++ found t ++ "."
  CodedError _ msg -> msg
  where
    key k = "`" ++ showPredKey k ++ "`"
    quoted t = "`" ++ showTermWith (maybe "_" id . name) t ++ "`"
    found t = case t of
      Var v -> maybe "an unbound variable" (\n -> "the unbound variable `" ++ n ++ "`") (name v)
      _ -> quoted t
    listed names = case names of
      [n] -> "`" ++ n ++ "` is"
      _ -> commas (map (\n -> "`" ++ n ++ "`") names) ++ " are"
    commas items = case items of
      [x, y] -> x ++ " and " ++ y
      x : rest@(_ : _) -> x ++ ", " ++ commas rest
      _ -> concat items
    termVars t = dedupe (go t)
      where
        go u = case u of
          Var v -> [v]
          Compound _ args -> concatMap go args
          _ -> []
        dedupe = foldr (\v seen -> if v `elem` seen then seen else v : seen) []

-- | A stable name for each kind of fault, for `query --json` and for scripts.
-- The sentence may be reworded; the code may not change within 3.x.
solveErrorCode :: SolveError -> String
solveErrorCode err = case err of
  InstantiationError _ -> "unbound-arithmetic"
  ExpectedInteger _ -> "integer-expected"
  ExpectedNumber _ -> "number-expected"
  DivisionByZero -> "division-by-zero"
  NegativeIntegerExponent _ -> "negative-exponent"
  NotANumber _ -> "not-a-number"
  UnknownPredicate _ -> "undefined-predicate"
  ModeError {} -> "input-not-ground"
  OutputModeError {} -> "output-not-ground"
  SortError {} -> "sort-mismatch"
  DetError {} -> "determinism"
  CLPTypeError _ -> "clp-not-integer"
  UnboundedDomain _ -> "unbounded-domain"
  TypeError _ _ -> "type-mismatch"
  CodedError code _ -> code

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

-- Faults that both engines raise, written once so they cannot drift apart.

-- | A fact was asserted or retracted for a predicate not declared dynamic.
notDynamicError :: PredKey -> SolveError
notDynamicError key =
  CodedError "not-dynamic"
    ("`" ++ showPredKey key ++ "` is not declared `dynamic`, so I can't change its facts. Add `" ++ fst key ++ " : dynamic.` to allow it.")

-- | An attribute of the built-in @clpz@ module was put (True) or deleted.
clpzReadOnlyError :: Bool -> SolveError
clpzReadOnlyError put =
  CodedError "read-only-attribute"
    ("`clpz` is a built-in read-only attribute module, so I can't `" ++ (if put then "put_attr" else "del_attr") ++ "` on it."
      ++ (if put then " Use `in` and `#=` constraints instead." else ""))

-- | The same fault with its variables renumbered. A search that numbers the
-- variables of its goals afresh uses it to report a fault in its caller's
-- numbers, so the caller can name them.
renameErrorVars :: (VarId -> VarId) -> SolveError -> SolveError
renameErrorVars f err = case err of
  InstantiationError t -> InstantiationError (go t)
  ExpectedInteger t -> ExpectedInteger (go t)
  ExpectedNumber t -> ExpectedNumber (go t)
  NotANumber t -> NotANumber (go t)
  ModeError k i t -> ModeError k i (go t)
  OutputModeError k i t -> OutputModeError k i (go t)
  SortError k i s t -> SortError k i s (go t)
  CLPTypeError t -> CLPTypeError (go t)
  UnboundedDomain t -> UnboundedDomain (go t)
  TypeError what t -> TypeError what (go t)
  DivisionByZero -> err
  NegativeIntegerExponent _ -> err
  UnknownPredicate _ -> err
  DetError {} -> err
  CodedError _ _ -> err
  where
    go t = case t of
      Var v -> Var (f v)
      Compound name args -> Compound name (map go args)
      _ -> t

-- | The native engine met something it does not run and stopped the search.
searchAbandoned :: String -> SolveError
searchAbandoned reason = CodedError "search-abandoned" ("The native engine gave up on this search: " ++ reason ++ ".")

-- | The terms a fault mentions.
errorTerms :: SolveError -> [Term]
errorTerms err = case err of
  InstantiationError t -> [t]
  ExpectedInteger t -> [t]
  ExpectedNumber t -> [t]
  NotANumber t -> [t]
  ModeError _ _ t -> [t]
  OutputModeError _ _ t -> [t]
  SortError _ _ _ t -> [t]
  CLPTypeError t -> [t]
  UnboundedDomain t -> [t]
  TypeError _ t -> [t]
  DivisionByZero -> []
  NegativeIntegerExponent _ -> []
  UnknownPredicate _ -> []
  DetError {} -> []
  CodedError _ _ -> []
