-- | Neutral solver state, search stream, and answer projection types shared
-- between the core engine, runtime, and reference interpreter.
module Infera.Engine.Types
  ( -- * State and results
    TableEntry (..),
    SolverState (..),
    SearchItem (..),
    Search,
    initialState,
    maxResolutionDepth,
    maxTableIterations,
    undefinedKey,

    -- * Term and attribute helpers
    renameApart,
    takeVarAttrs,
    hasVarAttrs,

    -- * Answers and program loading
    Answer (..),
    QuerySummary (..),
    projectAnswer,
    summarizeSearch,
    showAnswer,
    loadProgramText,
  )
where

import Data.Functor.Identity (runIdentity)
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IM
import Data.List (foldl', intercalate, mapAccumL, nub)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Infera.CLP (Store, constraintTerm, constraintVars, domainOf, emptyStore, showDomain, stConstraints, stSubst)
import Infera.Error (SolveError, showSolveErrorWith)
import Infera.Infer (inferProgram)
import Infera.Program (PredKey, Program (..), buildProgram)
import Infera.Purity (describeViolation, programViolations)
import Infera.Standard (linkProgram, noFileImports)
import Infera.Syntax (Query (..), Term (..), VarId, locatedItem, parseLocatedFile, parseProgram, showTermWith, showVarDefault, termVarIds)
import Infera.Trace (TraceEvent, sourceMap)
import Infera.Unify (deepWalk, termVars, walk)
import System.Environment (lookupEnv)
import System.IO.Unsafe (unsafePerformIO)
import Text.Read (readMaybe)

data TableEntry = TableEntry
  { teComplete :: !Bool,
    -- | The fixpoint hit the iteration bound: answers are frozen but may be
    -- missing some.
    teTruncated :: !Bool,
    -- | (canonical answer, number of variables)
    teAnswers :: [(Term, Int)],
    teSet :: Set Term
  }
  deriving (Show)

data SolverState = SolverState
  { ssStore :: !Store,
    ssFresh :: !Int,
    ssAttributes :: Map (VarId, String) Term,
    ssResidualGoals :: [Term],
    ssTables :: Map Term TableEntry,
    -- | This derivation rests on a goal that is undefined in the
    -- well-founded model, so its answer is undefined rather than true.
    ssUndefined :: !Bool,
    -- | Facts of dynamic predicates (assert/retract), canonical with their
    -- variable counts, per predicate in assertion order.
    ssDynamic :: Map PredKey [(Term, Int)]
  }

data SearchItem
  = Found SolverState
  | BranchExhausted
  | BranchError SolveError
  | -- | A cut reached the barrier with this id.
    CutMarker !Int
  | -- | An answer stream consumed an incomplete table (tabling bookkeeping).
    ConsumedIncomplete Term
  | -- | The evaluation read an unfinished table through a negation, or a
    -- finished table with undefined answers: its result holds for one
    -- truth mode only.
    ThreeValued
  | -- | A goal read in the possible mode has no estimate yet, so it may be
    -- true. The enclosing negation fails.
    MaybeTrue
  | -- | A tabled call the subgoal table does not hold yet.
    NewSubgoal Term
  | -- | A subgoal was read from the estimates of earlier rounds.
    EstimateRead Term
  | -- | Something a traced query did. Only 'traceQuery' produces these, and
    -- removing them leaves the ordinary stream.
    Traced TraceEvent

type Search = [SearchItem]

-- | The key under which the undefined answers of a finished table are
-- stored, beside the entry holding its true answers.
undefinedKey :: Term -> Term
undefinedKey key = Compound "$undefined" [key]

-- | No resolution depth limit by default: a search is bounded by memory,
-- and exhausting the heap is reported as an out-of-memory fault (see
-- cbits/infera_memory.c). @INFERA_MAX_DEPTH@ sets an explicit limit for
-- tools and tests that want one. Half of 'maxBound' leaves the depth
-- arithmetic room without overflow.
{-# NOINLINE maxResolutionDepth #-}
maxResolutionDepth :: Int
maxResolutionDepth = unsafePerformIO $ do
  m <- lookupEnv "INFERA_MAX_DEPTH"
  pure $ case m >>= readMaybe of
    Just n | n > 0 -> n
    _ -> maxBound `div` 2

-- | No bound on fixpoint iterations for one tabled call: a tabled predicate
-- with infinitely many answers runs until memory is exhausted, which is a
-- fault. Declare generators @notable@.
maxTableIterations :: Int
maxTableIterations = maxBound

initialState :: Int -> SolverState
initialState fresh =
  SolverState
    { ssStore = emptyStore,
      ssFresh = fresh,
      ssAttributes = Map.empty,
      ssResidualGoals = [],
      ssTables = Map.empty,
      ssUndefined = False,
      ssDynamic = Map.empty
    }

-- | Rename the variables in each term to fresh ids starting at @start@,
-- with a separate namespace per term; returns the next free id.
renameApart :: VarId -> [Term] -> ([Term], VarId)
renameApart start terms = let (final, renamed) = mapAccumL one start terms in (renamed, final)
  where
    one next t =
      let inside = nub (termVarIds t)
          table = IM.fromList (zip inside [next ..])
          rename term = case term of
            Var v -> Var (IM.findWithDefault v v table)
            Compound f as -> Compound f (map rename as)
            _ -> term
       in (next + length inside, rename t)

-- | Extract all (module, value) attributes for one variable in ascending
-- module order, returning the remaining attribute map without that variable.
takeVarAttrs :: VarId -> Map (VarId, String) Term -> ([(String, Term)], Map (VarId, String) Term)
takeVarAttrs v attrs =
  let (lt, eqEmpty, ge) = Map.splitLookup (v, "") attrs
      (mid, eqNext, gt) = Map.splitLookup (v + 1, "") ge
      withEmpty = maybe id (Map.insert (v, "")) eqEmpty mid
      rest = Map.union lt (maybe id (Map.insert (v + 1, "")) eqNext gt)
   in ([(m, val) | ((_, m), val) <- Map.toAscList withEmpty], rest)

hasVarAttrs :: VarId -> Map (VarId, String) Term -> Bool
hasVarAttrs v attrs = case Map.lookupGE (v, "") attrs of
  Just ((v', _), _) -> v' == v
  Nothing -> False

data Answer = Answer
  { -- | Undefined in the well-founded model: neither true nor false.
    answerUndefined :: Bool,
    answerBindings :: [(String, Term)],
    -- | Residual domains and constraints, rendered.
    answerResiduals :: [String],
    -- | Display names for variable ids occurring in the bindings.
    answerNames :: IntMap String
  }
  deriving (Show, Eq)

-- | Project a solution onto the query's named variables, naming internal
-- variables @_0, _1, ...@ and keeping only constraints that reach a visible
-- variable.
projectAnswer :: Query -> SolverState -> Answer
projectAnswer q st =
  let store = ssStore st
      s = stSubst store
      names = queryNames q
      bindingsRaw = [(n, deepWalk s (Var v)) | (n, v) <- names]
      -- A query variable bound to an otherwise unnamed free variable lends it
      -- its name instead of showing as a binding.
      (aliases, bindings) = foldl' alias (IM.empty, []) bindingsRaw
      alias (al, bs) (n, t) = case t of
        Var w
          | w == lookupVar n -> (al, bs)
          | not (IM.member w al) && w `notElem` map snd names -> (IM.insert w n al, bs)
        _ -> (al, bs ++ [(n, t)])
      lookupVar n = maybe (-1) id (lookup n names)
      seedVars = nub (map snd names ++ concatMap (termVars . snd) bindingsRaw)
      constraints = stConstraints store
      relevant = closeOver seedVars constraints
      relevantVars = nub (seedVars ++ concatMap constraintVars relevant)
      domains = [(v, d) | v <- relevantVars, Just d <- [domainOf store v], isFree v]
      isFree v = case walk s (Var v) of Var w -> w == v; _ -> False
      -- naming
      allTerms = ssResidualGoals st ++ map snd bindings ++ map constraintTerm relevant ++ [Var v | (v, _) <- domains]
      internal = nub [v | t <- allTerms, v <- termVars t, v `notElem` map snd names, not (IM.member v aliases)]
      internalNames = IM.fromList (zip internal [0 :: Int ..])
      nameOf v = case lookup v [(vid, n) | (n, vid) <- names] of
        Just n -> n
        Nothing -> case IM.lookup v aliases of
          Just n -> n
          Nothing -> case IM.lookup v internalNames of
            Just i -> "_" ++ show i
            Nothing -> showVarDefault v
      render = showTermWith nameOf
      residualDomains = [nameOf v ++ " in " ++ showDomain d | (v, d) <- domains]
      residualConstraints = [render (deepWalk s (constraintTerm c)) | c <- relevant]
      displayNames = IM.fromList [(v, nameOf v) | t <- map snd bindings, v <- termVars t]
   in Answer
        { answerUndefined = ssUndefined st,
          answerBindings = bindings,
          answerResiduals = residualDomains ++ residualConstraints ++ map (render . deepWalk s) (ssResidualGoals st),
          answerNames = displayNames
        }
  where
    closeOver seed cs = go (Set.fromList seed) [] cs
      where
        go known selected remaining =
          let (hit, miss) = partitionBy (\c -> any (`Set.member` known) (constraintVars c)) remaining
              known' = foldl' (flip Set.insert) known (concatMap constraintVars hit)
           in if null hit then reverse selected else go known' (reverse hit ++ selected) miss
        partitionBy f xs = ([x | x <- xs, f x], [x | x <- xs, not (f x)])

showAnswer :: Answer -> String
showAnswer answer
  | null pieces = if answerUndefined answer then "undefined." else "true."
  | otherwise = intercalate ", " pieces ++ (if answerUndefined answer then " (undefined)" else "")
  where
    nameOf v = IM.findWithDefault (showVarDefault v) v (answerNames answer)
    pieces =
      [v ++ " = " ++ showTermWith nameOf t | (v, t) <- answerBindings answer]
        ++ answerResiduals answer

data QuerySummary = QuerySummary
  { summaryAnswers :: [Answer],
    -- | The faults, in order. One that reads the same as an earlier one is
    -- left out.
    summaryErrors :: [SolveError],
    summaryExhausted :: Bool
  }
  deriving (Show, Eq)

summarizeSearch :: Query -> Search -> QuerySummary
summarizeSearch q items =
  QuerySummary
    { summaryAnswers = [projectAnswer q st | Found st <- items],
      summaryErrors = distinct Nothing Set.empty [err | BranchError err <- items],
      summaryExhausted = any isExhausted items
    }
  where
    isExhausted BranchExhausted = True
    isExhausted _ = False
    -- Faults are compared as the reader sees them. A variable that a clause
    -- made has a number, which is an implementation detail of the engine and
    -- not in the text.
    distinct _ _ [] = []
    distinct latest seen (err : later)
      | latest == Just err = distinct latest seen later
      | text `Set.member` seen = distinct (Just err) seen later
      | otherwise = err : distinct (Just err) (Set.insert text seen) later
      where
        text = showSolveErrorWith (\v -> lookup v [(w, n) | (n, w) <- queryNames q]) err

-- | Build an inferred program from source text (clauses and declarations).
loadProgramText :: String -> Either String Program
loadProgramText src = do
  _ <- parseProgram src
  raw <- either (Left . snd) Right (parseLocatedFile "<program>" src)
  located <- either (Left . snd) Right (runIdentity (linkProgram noFileImports "<program>" raw))
  let items = map locatedItem located
  let prog = inferProgram ((buildProgram items) {progSources = sourceMap located})
  case programViolations prog of
    [] -> pure prog
    ((key, g) : _) -> Left (describeViolation prog key g)
