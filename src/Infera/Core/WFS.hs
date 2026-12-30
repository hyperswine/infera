{-# OPTIONS_GHC -Wno-name-shadowing #-}

-- | Core well-founded semantics (Van Gelder alternating fixpoint) and
-- source-located trace evaluation.
--
-- Owned by Core and completely independent of 'Infera.Engine.Reference'.
module Infera.Core.WFS
  ( solveQueryWFS,
    solveGoalsWFS,
    traceQueryCore,
  )
where

import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl', nub, sortBy, groupBy)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import qualified Infera.TermToolkit as Toolkit
import Infera.Stratification (needsWellFounded)
import Infera.Arith
import Infera.CLP
import Infera.Error
import Infera.Engine.Builtins
import qualified Infera.Engine.Contracts as Contracts
import Infera.Core.Run (computeResidualGoalsCore)
import Infera.Engine.TermOps
import Infera.Engine.Types
import Infera.Infer (builtinDet)
import Infera.Trace
import Infera.Program
import Infera.Syntax
import Infera.Unify
import System.IO (hPutStrLn, stderr)
import System.IO.Unsafe (unsafePerformIO)

-- ─── STATE ───────────────────────────────────────────────────────────────────



type TableAnswer = (Term, Int)

-- | How a goal is being evaluated under the well-founded semantics.
--
-- 'Top' is ordinary evaluation: finished tables are three-valued, and a
-- derivation that uses an undefined answer is marked ('ssUndefined').
-- Inside a tabled fixpoint every evaluation is two-valued: 'Certain'
-- derives what is true, 'Possible' what is true or undefined. Negation
-- switches between the two.
data Truth = Top | Certain | Possible deriving (Eq, Show)

data Wfs = Wfs
  { wMode :: !Truth,
    -- | Number of enclosing negations.
    wDepth :: !Int,
    -- | Negation depth at which each unfinished tabled call was entered.
    wStack :: Map Term Int,
    -- | Estimates of the subgoals from earlier rounds: an underestimate
    -- of the true answers, and an overestimate of the answers that are
    -- true or undefined (absent: nothing is known).
    wCertain :: Map Term [TableAnswer],
    wPossible :: Map Term [TableAnswer],
    -- | Set while a subgoal table is being evaluated: tabled calls read
    -- it instead of starting their own fixpoint.
    wTable :: Maybe Subgoals
  }

data Subgoals = Subgoals
  { sgMode :: Truth,
    -- | The answers of this round so far.
    sgWorking :: Map Term [TableAnswer],
    sgKnown :: Set Term,
    -- | Calls whose answers carry constraints: evaluated in place.
    sgPlain :: Set Term
  }

data Env = Env
  { envProg :: Program,
    -- | True for WFS queries. Stratified traces start with ordinary tabling.
    envUnstratified :: Bool,
    envWfs :: Wfs,
    envTrace :: Maybe TraceContext
  }

-- | Where a traced goal runs: the enclosing calls, nearest first, and the
-- clause whose body it is in, with that clause's goals renamed as its body
-- was, so a running goal can be found among them.
data TraceContext = TraceContext [TraceFrame] (Maybe ClauseSource)

mkEnv :: Program -> Env
mkEnv prog = Env prog (needsWellFounded prog) (Wfs Top 0 Map.empty Map.empty Map.empty Nothing) Nothing



subst :: SolverState -> Subst
subst = stSubst . ssStore

-- ─── SEARCH COMBINATORS ──────────────────────────────────────────────────────

-- Depth-first work stack. A frame owns its remaining goals and sibling
-- answers. A cut drops the whole pending stack up to the caller's barrier.
data Frame = Frame Search [Term]

solveGoals :: Env -> Int -> SolverState -> [Term] -> Search
solveGoals env fuel initial goals = resume [Frame (wakeAttributes env fuel initial) goals]
  where
    resume [] = []
    resume (Frame [] _ : stack) = resume stack
    resume (Frame (item : more) pending : stack) =
      let siblings = Frame more pending : stack
       in case item of
            CutMarker _ -> [item]
            Found state -> case pending of
              [] -> item : resume siblings
              goal : rest -> resume (Frame (solveGoal env fuel state goal) rest : siblings)
            _ -> item : resume siblings

-- Preserve events and dependencies at their original position between
-- answers. The first cut discards all remaining alternatives.
alts :: [Search] -> Search
alts = emit . concat
  where
    emit [] = []
    emit (cut@(CutMarker _) : _) = [cut]
    emit (item : rest) = item : emit rest

bindSearch :: Search -> (SolverState -> Search) -> Search
bindSearch items next = alts (map expand items)
  where
    expand (Found answer) = next answer
    expand item = [item]

isExhausted :: SearchItem -> Bool
isExhausted BranchExhausted = True
isExhausted _ = False

isTraced :: SearchItem -> Bool
isTraced (Traced _) = True
isTraced _ = False

passThrough :: Search -> Search
passThrough items = [item | item <- opaque items, not (success item)]

success :: SearchItem -> Bool
success (Found _) = True
success _ = False

commitFirst :: Search -> Search
commitFirst stream = case break success (opaque stream) of
  (prefix, answers) -> prefix ++ take 1 answers

solveGoal :: Env -> Int -> SolverState -> Term -> Search
solveGoal env fuel state goal =
  let run ready = bindSearch (solveGoalRaw env fuel ready goal) (wakeAttributes env fuel)
      items = bindSearch (wakeAttributes env fuel state) run
   in case envTrace env of
        Nothing -> items
        Just context -> traceGoalPorts env state goal context items

-- Trace at the point where a suspended search is resumed. In particular,
-- looking for Redo must never force the next branch before yielding Found.
traceGoalPorts :: Env -> SolverState -> Term -> TraceContext -> Search -> Search
traceGoalPorts env start goal (TraceContext frames source) stream =
  case goal of
    Compound op [_, _] | op `elem` [",", ";", "->"] -> stream
    Compound "$cut" [_] -> cut
    Atom "!" -> cut
    _ -> port Call start Nothing : step [] stream
  where
    cut = port Cut start Nothing : stream
    site = (\clause -> goalSourceSpan clause goal) <$> source
    port kind state = Traced . TraceEvent kind (deepWalk (subst state) goal) site frames
    -- An untabled user predicate emits Exit from the matching clause.
    reportExit = case functorOf (walk (subst start) goal) of
      Just key@(name, arity) | Nothing <- builtinDet name arity ->
        maybe True (predIsTabled program) (lookupPredOrDefault key program)
      _ -> True
    program = envProg env
    step _ [] = [port Fail start Nothing]
    step seen (item : rest) = case item of
      CutMarker _ -> item : rest
      Found answer ->
        [port Exit answer Nothing | reportExit] ++ item : resume seen rest
      BranchError err ->
        [port Exception start (Just err) | err `notElem` seen] ++ item :
          (if null rest then [] else step (err : seen) rest)
      Traced event | Just err <- traceError event -> item : step (err : seen) rest
      _ -> item : step seen rest
    resume _ [] = []
    resume _ rest@(CutMarker _ : _) = rest
    resume seen rest = port Redo start Nothing : step seen rest

-- Clause events need the source of the selected alternative, including
-- the renamed variables used by goals inside it.
enterClause :: Env -> Pred -> Int -> Int -> Env
enterClause env pred ordinal base = env {envTrace = push <$> envTrace env}
  where
    key = predKey pred
    source = lookupClauseSource (progSources (envProg env)) key ordinal
    frame = TraceFrame key (Just ordinal) (sourceClauseSpan <$> source) [(base + v, n) | (n, v) <- maybe [] sourceNames source]
    push (TraceContext frames _) = TraceContext (frame : frames) (rename <$> source)
    rename site = site {sourceGoalSpans = [(renameBody base g, loc) | (g, loc) <- sourceGoalSpans site]}

traceClause :: Env -> Pred -> [Term] -> Term -> Search -> Search
traceClause env pred inputs goal =
  case envTrace env of
    Nothing -> id
    Just (TraceContext frames source) ->
      let event kind location term err = Traced (TraceEvent kind term (location <$> source) frames err)
          exit state =
            let result = deepWalk (subst state) goal
                outputs = case result of Compound _ xs -> xs; _ -> []
             in case signature >>= (\sig -> Contracts.checkOutputs key sig outputs) of
                  Nothing -> event Exit sourceClauseSpan result Nothing
                  problem -> event Exception sourceClauseSpan result problem
          emit _ [] = []
          emit seen (item : rest) = case item of
            Found state -> exit state : item : emit seen rest
            Traced inner | Just err <- traceError inner -> item : emit (err : seen) rest
            BranchError err | err `notElem` seen ->
              event Exception sourceHeadSpan goal (Just err) : item : emit (err : seen) rest
            _ -> item : emit seen rest
       in emit []
  where
    key = predKey pred
    signature = either (const Nothing) id (Contracts.selectSignature key pred inputs)

-- Run pending hooks at goal boundaries, after the entire head has unified.
wakeAttributes :: Env -> Int -> SolverState -> Search
wakeAttributes env fuel st = case pendingHooks (envProg env) st of
  (ready, []) -> [Found ready]
  (ready, hooks) -> solveGoals env fuel ready hooks


-- | The body that @call@ runs. What its variables stand for now is part of
-- it, so a condition or a cut held in a variable keeps its meaning. A bare
-- cut belongs to the given barrier.
calledBody :: Subst -> Int -> Term -> Term
calledBody s barrier = go
  where
    go goal = case walk s goal of
      Compound name [a, b] | name `elem` [",", ";", "->"] -> Compound name [go a, go b]
      Compound "$cut" [b] | IntLit n <- walk s b -> Compound "$cut" [IntLit n]
      other -> replaceCuts barrier other

solveGoalRaw :: Env -> Int -> SolverState -> Term -> Search
solveGoalRaw env fuel st g0 =
  let store = ssStore st
      s = stSubst store
   in case walk s g0 of
        -- A goal written as a variable is a call of what the variable holds.
        goal | Var _ <- g0, not (isVar goal) ->
          if isCallable goal
            then opaque (solveGoal env fuel st (calledBody s (negate (ssFresh st) - 1) goal))
            else [BranchError (TypeError CallableGoal goal)]
        Compound "neq" [a,b] | Just _ <- lookupPred ("coroutine.std_coroutine_dif",2) (envProg env) -> solveGoal env fuel st (Compound "coroutine.std_coroutine_dif" [a,b])
        goal | Just results <- termOp (envProg env) st goal -> results
        unbound@(Var _) -> [BranchError (InstantiationError unbound)]
        Atom "true" -> [Found st]
        Atom "fail" -> []
        Atom "!" -> [Found st]
        Compound "$cut" [IntLit b] -> [Found st, CutMarker (fromIntegral b)]
        Compound "," [a, b] -> solveGoals env fuel st [a, b]
        Compound ";" [Compound "->" [c, t], e] -> ifThenElse env fuel st c t e
        Compound ";" [a, b] -> alts [solveGoal env fuel st a, solveGoal env fuel st b]
        Compound "->" [c, t] -> ifThenElse env fuel st c t (Atom "fail")
        Compound "label" [l] -> labeling env fuel st l
        Compound "$label_min" [cost, l] -> labelMinimum env fuel st cost l
        -- control
        Compound "call" (p : args) ->
          let goal = case walk s p of
                Atom f | not (null args) -> Compound f args
                Compound f as -> Compound f (as ++ args)
                other -> other
           in if isCallable goal
                then opaque (solveGoal env fuel st (calledBody s (negate (ssFresh st) - 1) goal))
                else [BranchError (TypeError CallableGoal (deepWalk s goal))]
        Compound "phrase" [nt, l] ->
          let input = case walk s l of
                StrLit str -> mkList (map CharLit str) Nothing
                _ -> l
           in solveGoal env fuel st (phraseGoal (walk s nt) input nil)
        -- pure DCG / string / char builtins
        goal | Just result <- evalPureBuiltin st goal -> result
        Compound "not" [g] -> negation env fuel st g
        Compound "once" [g] -> commitFirst (solveGoal env fuel st g)
        Compound "forall" [c, a] ->
          negation env fuel st (Compound "," [c, Compound "not" [a]])
        Compound "findall" [tmpl, g, l] -> findAll env fuel st tmpl g l
        Compound "std_native_bagof" [tmpl, g, l] -> bagOf False env fuel st tmpl g l
        Compound "std_native_setof" [tmpl, g, l] -> bagOf True env fuel st tmpl g l
        -- Labeling under minimize is branch and bound: each node is cut off
        -- once its cost cannot beat the best so far.
        Compound "minimize" [cost, g] | Compound "label" [l] <- walk s g -> labelMinimum env fuel st cost l
        Compound "minimize" [cost, g] -> minimizeGoal env fuel st cost g
        -- debugging output, outside the answer: written when the goal runs
        Compound "note" [x] -> unsafePerformIO (hPutStrLn stderr ("note: " ++ showValue (deepWalk s x))) `seq` [Found st]
        goal -> callPred env fuel st goal
  where
    isVar (Var _) = True
    isVar _ = False

-- | Run a sub-search whose cuts are local: drop markers, keep everything else.
opaque :: Search -> Search
opaque = filter visible
  where
    visible (CutMarker _) = False
    visible _ = True

ifThenElse :: Env -> Int -> SolverState -> Term -> Term -> Term -> Search
ifThenElse env fuel st condition yes no = choose False False tested
  where
    w = envWfs env
    -- A condition commits to the first definite proof. Reading both bounds
    -- keeps an earlier possible proof from making a later binding certain.
    guardEnv = case wTable w of
      Just _ -> env {envWfs = w {wMode = Top}}
      Nothing -> env
    tested = opaque (solveGoal guardEnv fuel st {ssUndefined = False} condition)
    arm uncertain ready goal
      | uncertain && wMode w == Certain = []
      | otherwise = solveGoal env fuel ready {ssUndefined = ssUndefined st || uncertain} goal
    choose uncertain blocked items = case items of
      Found ready : rest
        | ssUndefined ready -> arm True ready yes ++ choose True blocked rest
        | otherwise -> arm uncertain ready yes
      MaybeTrue : rest -> MaybeTrue : choose True blocked rest
      item : rest -> item : choose uncertain (blocked || stops item) rest
      [] | blocked -> []
         | otherwise -> arm uncertain st no
    stops (BranchError _) = True
    stops item = isExhausted item

-- Negation stops at the first proof. An undefined answer still allows a
-- later proof to refute the goal. Preserve trace and table dependencies
-- even when no binding escapes the nested call.
negation :: Env -> Int -> SolverState -> Term -> Search
negation env fuel st goal
  | not (null proof) = dependencies
  | any blocksAnswer notes = filter (not . provisional) notes
  | any provisional notes = dependencies ++ [Found st {ssUndefined = True} | wMode w == Top]
  | otherwise = notes ++ [Found st {ssUndefined = ssUndefined st || any success prefix}]
  where
    w = envWfs env
    dual = case wMode w of
      Top -> Top
      Certain -> Possible
      Possible -> Certain
    inside = env {envWfs = w {wDepth = wDepth w + 1, wMode = dual}}
    definite (Found result) = wMode w /= Top || not (ssUndefined result)
    definite _ = False
    (prefix, proof) = break definite (solveGoal inside fuel st {ssUndefined = False} goal)
    notes = passThrough prefix
    dependencies = filter (\item -> not (blocksAnswer item || provisional item)) notes
    provisional MaybeTrue = True
    provisional _ = False

blocksAnswer :: SearchItem -> Bool
blocksAnswer (BranchError _) = True
blocksAnswer item = isExhausted item

-- Copy each solution once, including keys and template in the same
-- namespace for bagof. Retain no bindings from the inner solver.
collect :: Env -> Int -> SolverState -> Term -> Term -> (SolverState, [Term], Search)
collect env fuel initial goal template =
  let stream = solveGoal env fuel initial goal
      states = [s | Found s <- stream]
      (copies, fresh) = renameApart (ssFresh initial) [deepWalk (subst s) template | s <- states]
      outer = initial {ssFresh = fresh, ssUndefined = ssUndefined initial || any ssUndefined states}
   in (outer, copies, passThrough stream)

findAll :: Env -> Int -> SolverState -> Term -> Term -> Term -> Search
findAll env fuel st template goal target =
  let (outer, copies, notes) = collect env fuel st goal template
      keep (ConsumedIncomplete _) = True
      keep item = isTraced item
   in case [err | err@(BranchError _) <- notes] of
        err : _ -> filter keep notes ++ [err]
        [] -> notes ++ checked outer (storeUnify (ssStore outer) target (mkList copies Nothing))

bagOf :: Bool -> Env -> Int -> SolverState -> Term -> Term -> Term -> Search
bagOf unique env fuel st template quantified target
  | any blocksAnswer notes = notes
  | otherwise = notes ++ concatMap answer groups
  where
    variables = termVarIds . deepWalk (subst st)
    strip hidden term = case walk (subst st) term of
      Compound "^" [v, body] -> strip (variables v ++ hidden) body
      body -> (hidden, body)
    (excluded, goal) = strip (variables template) quantified
    free = mkList (map Var (nub [v | v <- variables goal, v `notElem` excluded])) Nothing
    (outer, copies, notes) = collect env fuel st goal (Compound "$bag" [free, template])
    entries = [(fst (canonicalize emptySubst key), key, value) | Compound "$bag" [key, value] <- copies]
    order (a, _, _) (b, _, _) = Toolkit.compareTerms a b
    groups = groupBy (\(a, _, _) (b, _, _) -> a == b) (sortBy order entries)
    unify state x y = checked state (storeUnify (ssStore state) x y)
    answer [] = []
    answer rows@((_, key, _) : _) =
      let align states (_, other, _) = bindSearch states (\s -> unify s key other)
       in bindSearch (foldl' align [Found outer] rows) $ \s ->
            let values = [deepWalk (subst s) v | (_, _, v) <- rows]
                same a b = Toolkit.compareTerms a b == EQ
                result | unique = [x | x : _ <- groupBy same (sortBy Toolkit.compareTerms values)]
                       | otherwise = values
             in bindSearch (unify s free key) (\bound -> unify bound target (mkList result Nothing))

-- | Keep only the least-cost answer, retaining the first on ties. The goal's
-- bindings survive only for that answer. An error or incomplete
-- search cannot establish a minimum and therefore produces no winning answer.
minimizeGoal :: Env -> Int -> SolverState -> Term -> Term -> Search
minimizeGoal env fuel st cost g = case wTable (envWfs env) of
  -- Inside a subgoal table every read leaves bookkeeping items; only
  -- errors and exhaustion withhold the minimum.
  Just _ ->
    let (best, issues) = foldl' step (Nothing, []) (opaque (solveGoal env fuel st g))
        hard = [i | i <- issues, case i of BranchError _ -> True; BranchExhausted -> True; _ -> False]
     in if null hard then reverse issues ++ maybe [] (\(_, winner) -> [Found winner]) best else reverse issues
  Nothing -> finishMinimum (foldl' step (Nothing, []) (opaque (solveGoal env fuel st g)))
  where
    step (best, issues) (Found candidate) = case evalIntExpr (subst candidate) cost of
      Left err -> (best, BranchError err : issues)
      Right Nothing -> (best, BranchError (InstantiationError (deepWalk (subst candidate) cost)) : issues)
      Right (Just value) -> let best' = betterMinimum best (value, candidate) in best' `seq` (best', issues)
    step (best, issues) item = (best, item : issues)

betterMinimum :: Maybe (Integer, SolverState) -> (Integer, SolverState) -> Maybe (Integer, SolverState)
betterMinimum Nothing candidate@(value, _) = value `seq` Just candidate
betterMinimum old@(Just (value, _)) candidate@(value', _)
  | value' < value = Just candidate
  | otherwise = old

finishMinimum :: (Maybe (Integer, SolverState), Search) -> Search
finishMinimum (best, issues)
  | not (all isTraced issues) = reverse issues
  | otherwise = reverse issues ++ maybe [] (\(_, winner) -> [Found winner]) best

-- ─── CLP(Z) GOALS ────────────────────────────────────────────────────────────

-- Pick the smallest finite domain in input order. Both ordinary labeling
-- and branch-and-bound must diagnose an unbounded variable before branching.
selectVariable :: Store -> [VarId] -> Either SolveError (Maybe VarId)
selectVariable store vars = fmap (fmap fst) (foldl' consider (Right Nothing) vars)
  where
    consider result v = do
      current <- result
      case domainOf store v >>= domainSize of
        Nothing -> Left (UnboundedDomain (Var v))
        Just size -> case current of
          Just (_, best) | best <= size -> pure current
          _ -> pure (Just (v, size))

labeling :: Env -> Int -> SolverState -> Term -> Search
labeling env fuel initial term = search initial (nub (concatMap termVars xs))
  where
    (xs, _) = unfoldCons (deepWalk (subst initial) term)
    search state vars =
      let store = ssStore state
          pending = [v | v <- vars, walk (subst state) (Var v) == Var v]
          branch v n = bindSearch (checked state (storeBind store v n)) $ \bound ->
            bindSearch (wakeAttributes env fuel bound) (\ready -> search ready pending)
       in case selectVariable store pending of
            Left err -> [BranchError err]
            Right Nothing -> [Found state]
            Right (Just v) -> alts (map (branch v) (maybe [] id (domainOf store v >>= domainValues)))

-- | Branch-and-bound labeling. Every new branch receives a strict upper
-- bound from the incumbent; propagation can reject it before enumeration.
-- Only finite integer variables may be labeled, and the cost must be ground
-- at a leaf. This returns one optimum, retaining the first encountered on ties.
labelMinimum :: Env -> Int -> SolverState -> Term -> Term -> Search
labelMinimum env fuel st0 cost l =
  let list = deepWalk (subst st0) l
      (xs, tailTerm) = unfoldCons list
   in case tailTerm of
        Just _ -> [BranchError (TypeError ProperIntegerVariables list)]
        Nothing
          | any invalid xs -> [BranchError (TypeError IntegerVariables list)]
          | otherwise -> finishMinimum (go st0 (nub (concatMap termVars xs)) (Nothing, []))
  where
    invalid (Var _) = False
    invalid (IntLit _) = False
    invalid _ = True
    bound store best = case best of
      Nothing -> Right (Just store)
      Just (value, _) -> addRelation RelLe cost (IntLit (value - 1)) store
    -- Attribute hooks of new bindings and narrowed domains run before the
    -- node continues; each state they leave is explored in turn.
    woken st k acc0 = foldl' step acc0 (wakeAttributes env fuel st)
      where
        step acc@(best, issues) item = case item of
          Found ready -> k ready acc
          BranchError err -> (best, BranchError err : issues)
          _ -> acc
    go st vars acc@(best, issues) =
      let bounded = bound (ssStore st) best
       in case bounded of
            Left err -> (best, BranchError err : issues)
            Right Nothing -> acc
            Right (Just store) -> woken st {ssStore = store} (\candidate -> node candidate vars) acc
    node candidate vars acc@(best, issues) =
      let store = ssStore candidate
          pending = nub [w | v <- vars, Var w <- [walk (subst candidate) (Var v)]]
          problem err = (best, BranchError err : issues)
       in case selectVariable store pending of
            Left err -> problem err
            Right Nothing -> case evalIntExpr (subst candidate) cost of
              Left err -> problem err
              Right Nothing -> problem (InstantiationError (deepWalk (subst candidate) cost))
              Right (Just value) -> (betterMinimum best (value, candidate), issues)
            Right (Just v) -> case domainOf store v of
              Just (Domain (Fin lo) _ _) -> explore candidate pending v lo acc
              _ -> problem (UnboundedDomain (Var v))
    -- Recompute the remaining domain after each improved incumbent instead of
    -- walking a stale list of values that propagation has already eliminated.
    explore st vars v lower acc@(best, issues) =
      case addDomain (Var v) (Fin lower) PosInf (ssStore st) >>= maybe (Right Nothing) (\store -> bound store best) of
        Left err -> (best, BranchError err : issues)
        Right Nothing -> acc
        Right (Just store) ->
          let values = case walk (stSubst store) (Var v) of
                IntLit value -> [value]
                _ -> maybe [] id (domainOf store v >>= domainValues)
           in case values of
                [] -> acc
                value : _ -> case storeBind store v value of
                  Left err -> (best, BranchError err : issues)
                  Right Nothing -> explore st vars v (value + 1) acc
                  Right (Just store') ->
                    let acc' = go st {ssStore = store'} vars acc
                     in acc' `seq` explore st vars v (value + 1) acc'

-- ─── PREDICATE CALLS ─────────────────────────────────────────────────────────

callPred :: Env -> Int -> SolverState -> Term -> Search
callPred env fuel st goal = case functorOf goal of
  Nothing -> [BranchError (TypeError CallableGoal goal)]
  Just key -> case lookupPredOrDefault key program of
    Nothing | nameHasFlag program (fst key) FlagDynamic -> callDynamic st key goal
            | otherwise -> [BranchError (UnknownPredicate key)]
    Just pred -> invoke key pred (normArithArgs (predEvalArgs pred) (subst st) goal)
  where
    program = envProg env
    invoke key pred call =
      let args = case call of Compound _ xs -> xs; _ -> []
          inputs = map (deepWalk (subst st)) args
          search | predIsTabled program pred = evalTabled env fuel st pred call
                 | otherwise = evalClauses env fuel st pred call args inputs
          validate (Just sig) (Found answer)
            | Just err <- Contracts.checkOutputs key sig (map (deepWalk (subst answer)) args) = BranchError err
          validate _ item = item
       in case Contracts.selectSignature key pred inputs of
            Left err -> [BranchError err]
            Right sig ->
              let checkedAnswers = map (validate sig) search
                  answers | Contracts.commitsAfterSuccess pred sig inputs = commitFirst checkedAnswers
                          | otherwise = checkedAnswers
               in case Contracts.requiredSuccess sig of
                    Nothing -> answers
                    Just det -> requireAnswer key det answers
    -- Keep the prefix lazy even for multi predicates with a long first branch.
    requireAnswer key det [] = [BranchError (DetError key det 0)]
    requireAnswer key det (item : rest)
      | success item = item : rest
      | otherwise = item : requireAnswer key det rest

evalClauses :: Env -> Int -> SolverState -> Pred -> Term -> [Term] -> [Term] -> Search
evalClauses env fuel st pred goal args inputs
  | fuel <= 0 = [BranchExhausted]
  | otherwise = consumeMarkers base (alts (map attempt candidates))
  where
    base = ssFresh st
    keys | predIsIndexed (envProg env) pred = map (indexKey . walk (subst st)) args
         | otherwise = []
    candidates = candidateClauses pred keys
    attempt index =
      let clause = predClauses pred IM.! index
          inside = enterClause env pred index base
          headTerm = renameTerm base (clauseHead clause)
          body = map (renameBody base) (clauseBody clause)
          fresh = st {ssFresh = base + max 1 (clauseNVars clause)}
          matches = checked fresh (storeUnify (ssStore st) goal headTerm)
       in traceClause inside pred inputs goal $
            bindSearch matches (\ready -> solveGoals inside (fuel - 1) ready body)

consumeMarkers :: Int -> Search -> Search
consumeMarkers owner = filter (\item -> case item of CutMarker n -> n /= owner; _ -> True)

-- ─── TABLING ─────────────────────────────────────────────────────────────────

-- | The outcome of one fixpoint of a tabled call.
data Round = Round
  { rdAnswers :: [TableAnswer],
    rdSet :: Set Term,
    -- | Unfinished callers this evaluation read.
    rdDeps :: [Term],
    rdOthers :: [SearchItem],
    -- | The tables finished meanwhile, without this call's own entry.
    rdTables :: Map Term TableEntry,
    -- | An answer carried constraints: the call cannot be tabled.
    rdUnsafe :: Bool,
    rdGaveUp :: Bool,
    rdThree :: Bool
  }

-- | One evaluation of a subgoal's clauses against the subgoal table.
data Eval = Eval
  { evAnswers :: [TableAnswer],
    -- | Subgoals whose answers of this round it read.
    evReads :: Set Term,
    -- | Subgoals it read from the estimates of earlier rounds.
    evEstimates :: Set Term,
    evNew :: [Term],
    evThree :: Bool,
    evOthers :: [SearchItem],
    evUnsafe :: Bool
  }

-- | The well-founded model of a tabled call and of every tabled call it
-- reaches: the finished table entries (true answers under each call,
-- undefined answers under its 'undefinedKey'), errors met on the way, and
-- the calls that could not be tabled.
--
-- Every call is a subgoal of one table and is evaluated at most once per
-- change of what it reads, so the cost is polynomial in the table.  The
-- model is Van Gelder's alternating fixpoint.  A possible round
-- overestimates the answers: a negated subgoal is read from the certain
-- estimates.  A certain round underestimates them: a negated subgoal is
-- read from the possible estimates.  Certain estimates only grow and
-- possible ones only shrink, so the pair converges, to the true answers
-- and to the answers that are true or undefined.  A program that never
-- reads a subgoal through a negation is finished by the first round.
subgoalModel :: Env -> Int -> SolverState -> Term -> ([SearchItem], Map Term TableEntry, Set Term)
subgoalModel env fuel st0 leader = attempt Set.empty
  where
    done = Map.filter teComplete (ssTables st0)

    attempt untabled = case model untabled of
      Left key -> attempt (Set.insert key untabled)
      Right (others, entries) -> (others, entries, untabled)

    model untabled = do
      (first, order, info) <- runRound Possible Map.empty Map.empty [leader] Map.empty Map.empty [leader]
      if not (any evThree (Map.elems info))
        then Right (issues [info], entries order first Map.empty)
        else alternate order Map.empty first Nothing (Just (Map.empty, Map.empty, first, info))
      where
        -- A round only evaluates the subgoals whose estimates changed
        -- since the last round of its mode, and what reads them. Certain
        -- answers only grow, so a certain round continues from the last
        -- one. Possible answers only shrink, so a possible round forgets
        -- the answers of every subgoal that depends on a change and keeps
        -- the rest.
        alternate order certain possible lastCertain lastPossible = do
          let (seedC, infoSeedC, dirtyC) = resume False lastCertain order certain possible
          (lower, order1, infoC) <- runRound Certain certain possible order seedC infoSeedC dirtyC
          let certain' = Map.unionWith unionAnswers certain lower
              (seedP, infoSeedP, dirtyP) = resume True lastPossible order1 certain' possible
          (upper, order2, infoP) <- runRound Possible certain' possible order1 seedP infoSeedP dirtyP
          let possible' = Map.foldlWithKey' (\acc key answers -> Map.insertWith (\new old -> commonAnswers old new) key answers acc) possible upper
          if same certain certain' && same possible possible' && order2 == order
            then Right (issues [infoC, infoP], entries order2 certain' possible')
            else
              alternate order2 certain' possible'
                (Just (fmap answerSetOf certain, fmap answerSetOf possible, lower, infoC))
                (Just (fmap answerSetOf certain', fmap answerSetOf possible, upper, infoP))

        resume _ Nothing order _ _ = (Map.empty, Map.empty, order)
        resume forget (Just (certainThen, possibleThen, working, info)) order certain possible =
          let changed = Set.union (differing certainThen (fmap answerSetOf certain)) (differing possibleThen (fmap answerSetOf possible))
              direct = Set.fromList [k | k <- order, maybe True (\ev -> not (Set.disjoint (evEstimates ev) changed)) (Map.lookup k info)]
              close affected =
                let more = Set.fromList [k | (k, ev) <- Map.toList info, Set.notMember k affected, not (Set.disjoint (evReads ev) affected)]
                 in if Set.null more then affected else close (Set.union affected more)
              affected = if forget then close direct else direct
              keep m = if forget then Map.withoutKeys m affected else m
           in (keep working, keep info, [k | k <- order, Set.member k affected])
        differing a b = Set.fromList [k | k <- Set.toList (Set.union (Map.keysSet a) (Map.keysSet b)), Map.lookup k a /= Map.lookup k b]

        issues infos = concat [evOthers ev | info <- infos, ev <- Map.elems info]

        entries order trues possible =
          Map.fromList $ concat
            [ (key, TableEntry True False true trueSet)
                : [(undefinedKey key, TableEntry True False undefined (answerSetOf undefined)) | not (null undefined)]
            | key <- order,
              not (Set.member key untabled),
              let true = Map.findWithDefault [] key trues
                  trueSet = answerSetOf true
                  undefined = [a | a@(t, _) <- Map.findWithDefault [] key possible, not (Set.member t trueSet)]
            ]

        -- The least fixpoint of the subgoals for fixed estimates, from
        -- the given answers: a subgoal is evaluated again when answers it
        -- read have changed.
        runRound mode certain possible order0 working0 info0 dirty0 =
          go dirty0 (Set.fromList dirty0) working0 info0 (reverse order0) (Set.fromList order0)
          where
            go [] _ working info order _ = Right (working, reverse order, info)
            go (key : dirty) queued working info order known
              | Set.member key untabled = go dirty (Set.delete key queued) working info order known
              | evUnsafe ev = Left key
              | otherwise =
                  go (dirty ++ fresh ++ readers) (foldr Set.insert queued' (fresh ++ readers)) working' info'
                    (reverse fresh ++ order) (foldr Set.insert known fresh)
              where
                ev = evaluate mode certain possible (Subgoals mode working known untabled) key
                queued' = Set.delete key queued
                changed = answerSetOf (evAnswers ev) /= answerSetOf (Map.findWithDefault [] key working)
                working' = Map.insert key (evAnswers ev) working
                info' = Map.insert key ev info
                fresh = nub [k | k <- evNew ev, not (Set.member k known)]
                readers =
                  [ k
                  | changed,
                    (k, other) <- Map.toList info',
                    Set.member key (evReads other),
                    not (Set.member k queued')
                  ]

    evaluate mode certain possible table key =
      let stK = (initialState (length (nub (termVarIds key)))) {ssTables = done, ssDynamic = ssDynamic st0}
          envK = env {envWfs = Wfs mode 0 Map.empty certain possible (Just table)}
          items = case functorOf key >>= \k -> lookupPredOrDefault k (envProg env) of
            Just p -> let ks = case key of Compound _ as -> as; _ -> [] in evalClauses envK fuel stK p key ks ks
            Nothing -> []
          extracted =
            [ ((answer, length vs), bad)
            | Found found <- items,
              let (answer, vs) = canonicalize (subst found) key
                  bad = any (isConstrained (ssStore found)) vs || not (Map.null (ssAttributes found))
            ]
          dedup _ [] = []
          dedup seen (a@(t, _) : rest)
            | Set.member t seen = dedup seen rest
            | otherwise = a : dedup (Set.insert t seen) rest
       in Eval
            { evAnswers = dedup Set.empty (map fst extracted),
              evReads = Set.fromList [k | ConsumedIncomplete k <- items],
              evEstimates = Set.fromList [k | EstimateRead k <- items],
              evNew = [k | NewSubgoal k <- items],
              evThree = not (null [() | ThreeValued <- items]),
              evOthers = [i | i <- items, isTraced i || isError i] ++ [BranchExhausted | any isExhausted items],
              evUnsafe = any snd extracted
            }

    isError (BranchError _) = True
    isError _ = False
    unionAnswers old new = let seen = answerSetOf old in old ++ [a | a@(t, _) <- new, not (Set.member t seen)]
    commonAnswers old new = let keep = answerSetOf new in [a | a@(t, _) <- old, Set.member t keep]
    same a b = fmap answerSetOf a == fmap answerSetOf b
    answerSetOf answers = Set.fromList [t | (t, _) <- answers]

-- | The ordinary positive fixpoint is needed only for stratified traces.
-- Every clause must contribute ports, including those with no new answers.
evalTabled :: Env -> Int -> SolverState -> Pred -> Term -> Search
evalTabled env fuel st0 p goal
  | any (isConstrained store0) callVars || any (`IS.member` stAttrVars store0) callVars = plain st0
  | otherwise = case Map.lookup callKey (ssTables st0) of
      Just te | teComplete te -> [BranchExhausted | teTruncated te] ++ consumeComplete st0
      found -> case (wTable wfs, found) of
        (Just table, _) -> readSubgoal table
        (Nothing, Just te) -> ConsumedIncomplete callKey : consumeIncomplete te
        (Nothing, Nothing) -> start
  where
    wfs = envWfs env
    depth = wDepth wfs
    store0 = ssStore st0
    s0 = stSubst store0
    (callKey, callVars) = canonicalize s0 goal
    argsW = case deepWalk s0 goal of Compound _ as -> as; _ -> []
    plain st = evalClauses env fuel st p goal argsW argsW

    -- A finished table, read in the current truth mode.
    consumeComplete st =
      let trues = maybe [] teAnswers (Map.lookup callKey (ssTables st))
          undefined = maybe [] teAnswers (Map.lookup (undefinedKey callKey) (ssTables st))
          three = [ThreeValued | not (null undefined)]
       in case wMode wfs of
            Top -> alts [consumeAnswers st trues, consumeAnswers st {ssUndefined = True} undefined]
            Certain -> three ++ consumeAnswers st trues
            Possible -> three ++ consumeAnswers st (trues ++ undefined)

    -- An unfinished table. At the negation depth where the call was
    -- entered this is ordinary recursion over the answers so far. From
    -- inside a negation it is a loop through negation, which this
    -- fixpoint cannot decide: the cycle's leader starts over with the
    -- subgoal table.
    consumeIncomplete te = case Map.lookup callKey (wStack wfs) of
      Just entered | entered /= depth -> ThreeValued : consumeAnswers st0 (teAnswers te)
      _ -> consumeAnswers st0 (teAnswers te)

    -- A call read from the subgoal table. Outside any negation it reads
    -- the answers of this round so far; inside one it reads the estimate
    -- of the current truth mode, fixed for the round.
    -- During a conditional, a proof in the lower bound commits the call;
    -- a proof only in the upper bound leaves the next arm possible.
    guardAnswers table =
      let working = sgWorking table
          (lower, upper) = case sgMode table of
            Certain -> (working, wPossible wfs)
            _ -> (wCertain wfs, working)
          definite = Map.findWithDefault [] callKey lower
          known = Set.fromList definite
          possible = filter (`Set.notMember` known) (Map.findWithDefault [] callKey upper)
          open = sgMode table == Certain && Map.notMember callKey upper
       in consumeAnswers st0 definite
          ++ consumeAnswers st0 {ssUndefined = True} possible
          ++ [MaybeTrue | open]

    readSubgoal table
      | Set.member callKey (sgPlain table) = plain st0
      | wMode wfs == Top = new ++ [ThreeValued, EstimateRead callKey, ConsumedIncomplete callKey] ++ guardAnswers table
      | depth == 0 = new ++ ConsumedIncomplete callKey : consumeAnswers st0 (Map.findWithDefault [] callKey (sgWorking table))
      | otherwise = new ++ ThreeValued : EstimateRead callKey : case wMode wfs of
          Certain -> consumeAnswers st0 (Map.findWithDefault [] callKey (wCertain wfs))
          _ -> maybe [MaybeTrue] (consumeAnswers st0) (Map.lookup callKey (wPossible wfs))
      where
        new = [NewSubgoal callKey | not (Set.member callKey (sgKnown table))]

    -- A stratified trace may still discover a negative cycle at runtime.
    start
      | envUnstratified env = wellFounded
      | rdUnsafe first = plain st0
      | not (null (rdDeps first)) =
          map ConsumedIncomplete (rdDeps first) ++ rdOthers first
            ++ [ThreeValued | rdThree first]
            ++ consumeAnswers st0 {ssTables = rdTables first} (rdAnswers first)
      | rdThree first = wellFounded
      | otherwise =
          let entry = TableEntry True (rdGaveUp first) (rdAnswers first) (rdSet first)
           in rdOthers first ++ consumeComplete st0 {ssTables = Map.insert callKey entry (rdTables first)}
      where
        mode = case wMode wfs of Top -> Possible; m -> m
        active = wfs {wMode = mode, wStack = Map.insert callKey depth (wStack wfs)}
        first = runRound env {envWfs = active} (ssTables st0)

    wellFounded =
      let (others, entries, untabled) = subgoalModel env fuel st0 callKey
       in if Set.member callKey untabled
            then plain st0
            else others ++ consumeComplete st0 {ssTables = Map.union entries (ssTables st0)}

    -- One least fixpoint of the call's clauses in a fixed environment.
    runRound envR base = fixpoint (0 :: Int) base [] Set.empty
      where
        fixpoint iteration tables answers answerSet =
          let st1 = st0 {ssTables = Map.insert callKey (TableEntry False False answers answerSet) tables}
              items = evalClauses envR fuel st1 p goal argsW argsW
              founds = [stf | Found stf <- items]
              extracted = map extract founds
              unsafe = any (\(_, _, bad) -> bad) extracted
              fresh = dedup answerSet [(a, n) | (a, n, _) <- extracted]
              answers' = answers ++ fresh
              answerSet' = foldl' (\acc (a, _) -> Set.insert a acc) answerSet fresh
              deps = nub [k | ConsumedIncomplete k <- items, k /= callKey]
              others = [i | i <- items, case i of BranchError _ -> True; _ -> isTraced i] ++ [BranchExhausted | any isExhausted items]
              completed = Map.unions (Map.filter teComplete tables : [Map.filter teComplete (ssTables stf) | stf <- founds])
              tables' = Map.union completed (Map.delete callKey tables)
              converged = null fresh
              gaveUp = iteration >= maxTableIterations
           in if unsafe
                then Round [] Set.empty [] [] base True False False
                else
                  if converged || gaveUp
                    then
                      Round
                        { rdAnswers = answers',
                          rdSet = answerSet',
                          rdDeps = deps,
                          rdOthers = others ++ [BranchExhausted | gaveUp],
                          rdTables = tables',
                          rdUnsafe = False,
                          rdGaveUp = not converged,
                          rdThree = not (null [() | ThreeValued <- items])
                        }
                    else fixpoint (iteration + 1) tables' answers' answerSet'

    extract stf =
      let sf = subst stf
          (ans, vs) = canonicalize sf goal
          bad = any (isConstrained (ssStore stf)) vs || not (Map.null (ssAttributes stf))
       in (ans, length vs, bad)

    dedup _ [] = []
    dedup seen ((a, n) : rest)
      | Set.member a seen = dedup seen rest
      | otherwise = (a, n) : dedup (Set.insert a seen) rest

    consumeAnswers st answers =
      alts
        [ let ans' = instantiate (ssFresh st) ans
              st' = st {ssFresh = ssFresh st + n}
           in checked st' (storeUnify (ssStore st') goal ans')
        | (ans, n) <- answers
        ]

-- ─── QUERIES AND ANSWERS ─────────────────────────────────────────────────────

solveQueryWFS :: Program -> Query -> Search
solveQueryWFS prog = solveQueryIn (mkEnv prog) prog

solveGoalsWFS :: Program -> SolverState -> [Term] -> Search
solveGoalsWFS prog = solveGoals (mkEnv prog) maxResolutionDepth

traceQueryCore :: Program -> Query -> Search
traceQueryCore prog = solveQueryIn (mkEnv prog) {envTrace = Just (TraceContext [] Nothing)} prog

solveQueryIn :: Env -> Program -> Query -> Search
solveQueryIn env prog q =
  let barrier = -1
      goals = map (replaceCuts barrier) (queryGoals q)
   in map residual (consumeMarkers barrier (solveGoals env maxResolutionDepth (initialState (queryNVars q)) goals))
  where
    residual (Found st) = Found st {ssResidualGoals = computeResidualGoalsCore prog (map snd (queryNames q)) st}
    residual item = item
