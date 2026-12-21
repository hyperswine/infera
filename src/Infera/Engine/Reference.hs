{-# OPTIONS_GHC -Wno-name-shadowing #-}

-- | The lazy-list resolver: the plain statement of what a program means.
-- Ordinary queries run on "Infera.Core", which is tested against this one.
-- This engine itself runs programs with attributed variables or negation
-- through tabled recursion, and every traced query.
--
-- The search is a lazy list of 'SearchItem's.  Predicate calls are solved in
-- isolation and their solutions are bound to the continuation with
-- 'bindSearch'; cut is implemented with markers that travel up the list until
-- they reach the activation that owns the barrier.  Predicates with a
-- (declared or soundly inferred) at-most-one determinism are committed after
-- their first solution; everything else falls back to full backtracking.
module Infera.Engine.Reference
  ( -- * State and results
    SolverState (..),
    TableEntry (..),
    SearchItem (..),
    Search,
    Env (..),
    mkEnv,
    initialState,
    maxResolutionDepth,
    maxTableIterations,

    -- * Solving
    solveGoals,
    solveGoal,
    renameApart,
    solveQuery,
    traceQuery,
    computeResidualGoals,

    -- * Answers
    Answer (..),
    QuerySummary (..),
    projectAnswer,
    summarizeSearch,
    solveAll,
    showAnswer,
    runInfera,
    loadProgramText,
  )
where

import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl', mapAccumL, nub, sortOn, sortBy, groupBy)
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
  { -- | The answers of this round so far.
    sgWorking :: Map Term [TableAnswer],
    sgKnown :: Set Term,
    -- | Calls whose answers carry constraints: evaluated in place.
    sgPlain :: Set Term
  }

data Env = Env
  { envProg :: Program,
    -- | The program negates through tabled recursion: every tabled call
    -- is evaluated by the subgoal table ('subgoalModel').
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

-- | Append two searches, stopping at (and keeping) a cut marker in the first.
thenSearch :: Search -> Search -> Search
thenSearch [] ys = ys
thenSearch (m@(CutMarker _) : _) _ = [m]
thenSearch (x : xs) ys = x : thenSearch xs ys

alts :: [Search] -> Search
alts = foldr thenSearch []

-- | Run a continuation on every solution.  A cut marker stops the
-- enumeration of further solutions and is propagated upwards.
bindSearch :: Search -> (SolverState -> Search) -> Search
bindSearch [] _ = []
bindSearch (Found st : rest) k = k st `thenSearch` bindSearch rest k
bindSearch (m@(CutMarker _) : _) _ = [m]
bindSearch (item : rest) k = item : bindSearch rest k

isMarker :: SearchItem -> Bool
isMarker (CutMarker _) = True
isMarker _ = False

isExhausted :: SearchItem -> Bool
isExhausted BranchExhausted = True
isExhausted _ = False

-- | Items that must survive an opaque sub-search: errors, exhaustion and
-- tabling dependencies (never solutions or markers).
passThrough :: Search -> [SearchItem]
passThrough items = [i | i <- items, keep i]
  where
    keep (BranchError _) = True
    keep BranchExhausted = True
    keep (ConsumedIncomplete _) = True
    keep ThreeValued = True
    keep MaybeTrue = True
    keep (NewSubgoal _) = True
    keep (EstimateRead _) = True
    keep (Traced _) = True
    keep _ = False

isTraced :: SearchItem -> Bool
isTraced (Traced _) = True
isTraced _ = False

-- | Split a sub-search at its first solution: the items before it and the
-- solution (if any).  Markers are dropped.
firstFound :: Search -> ([SearchItem], Maybe SolverState)
firstFound = go []
  where
    go acc [] = (reverse acc, Nothing)
    go acc (Found st : _) = (reverse acc, Just st)
    go acc (CutMarker _ : rest) = go acc rest
    go acc (item : rest) = go (item : acc) rest

-- | Keep everything up to and including the first solution.
commitFirst :: Search -> Search
commitFirst items = case firstFound items of
  (pre, Just st) -> pre ++ [Found st]
  (pre, Nothing) -> pre

checked :: SolverState -> Either SolveError (Maybe Store) -> Search
checked _ (Left err) = [BranchError err]
checked _ (Right Nothing) = []
checked st (Right (Just store)) = [Found st {ssStore = store}]

-- ─── GOALS ───────────────────────────────────────────────────────────────────

solveGoals :: Env -> Int -> SolverState -> [Term] -> Search
solveGoals env fuel st goals = bindSearch (wakeAttributes env fuel st) (\ready -> go ready goals)
  where
    go s [] = [Found s]
    go s (g:gs) = bindSearch (solveGoal env fuel s g) (\next -> solveGoals env fuel next gs)

solveGoal :: Env -> Int -> SolverState -> Term -> Search
solveGoal env fuel st goal = maybe id (traceGoalPorts env st goal) (envTrace env) $
  bindSearch (wakeAttributes env fuel st) (\ready ->
    bindSearch (solveGoalRaw env fuel ready goal) (wakeAttributes env fuel))

-- ─── TRACING ─────────────────────────────────────────────────────────────────

-- | Put a goal's ports around its results. Conjunction, disjunction and
-- if-then-else only arrange other goals, so they have no ports of their own.
--
-- Redo appears when asking for another result made something happen: an empty
-- rest means that the goal had no alternative left.
traceGoalPorts :: Env -> SolverState -> Term -> TraceContext -> Search -> Search
traceGoalPorts env st goal (TraceContext frames source) items = case goal of
  Compound name [_, _] | name `elem` [",", ";", "->"] -> items
  Atom "!" -> port Cut st Nothing : items
  Compound "$cut" [_] -> port Cut st Nothing : items
  _ -> port Call st Nothing : results [] items
  where
    port kind state problem =
      Traced (TraceEvent kind (deepWalk (subst state) goal) (flip goalSourceSpan goal <$> source) frames problem)
    results reported stream = case stream of
      [] -> [port Fail st Nothing]
      CutMarker _ : _ -> stream
      Found state : rest -> [port Exit state Nothing | not clauseReportsExit] ++ Found state : case rest of
        [] -> []
        CutMarker _ : _ -> rest
        _ -> port Redo st Nothing : results reported rest
      -- An error is reported once, by the innermost goal that met it.
      BranchError err : rest ->
        [port Exception st (Just err) | err `notElem` reported] ++ BranchError err : case rest of
          [] -> []
          _ -> results (err : reported) rest
      Traced event : rest -> Traced event : results (maybe reported (: reported) (traceError event)) rest
      item : rest -> item : results reported rest
    -- 'traceClause' does it instead, because it knows the clause.
    clauseReportsExit = case functorOf (walk (subst st) goal) of
      Just key@(name, arity) | builtinDet name arity == Nothing, Just p <- lookupPredOrDefault key (envProg env) ->
        not (predIsTabled (envProg env) p)
      _ -> False

-- | The environment of a clause's body.
enterClause :: Env -> Pred -> Int -> Int -> Env
enterClause env p ordinal base = case envTrace env of
  Nothing -> env
  Just (TraceContext frames _) ->
    let source = lookupClauseSource (progSources (envProg env)) (predKey p) ordinal
        renamed site = site {sourceGoalSpans = [(renameBody base goal, place) | (goal, place) <- sourceGoalSpans site]}
     in env {envTrace = Just (TraceContext (TraceFrame (predKey p) (Just ordinal) (sourceClauseSpan <$> source) : frames) (renamed <$> source))}

-- | Report how one clause ended: an exit, an answer that breaks the
-- predicate's declaration, or an error met while unifying the head.
traceClause :: Env -> Pred -> [Term] -> Term -> Search -> Search
traceClause env p argsW goal items = case envTrace env of
  Nothing -> items
  Just (TraceContext frames source) -> go [] items
    where
      signature = either (const Nothing) id (Contracts.selectSignature (predKey p) p argsW)
      event kind place state problem = Traced (TraceEvent kind (deepWalk (subst state) goal) (place <$> source) frames problem)
      start = initialState 0
      go reported stream = case stream of
        [] -> []
        Found state : rest ->
          let outputs = case goal of Compound _ as -> map (deepWalk (subst state)) as; _ -> []
           in case signature >>= \sig -> Contracts.checkOutputs (predKey p) sig outputs of
                Just err -> event Exception sourceClauseSpan state (Just err) : Found state : go reported rest
                Nothing -> event Exit sourceClauseSpan state Nothing : Found state : go reported rest
        BranchError err : rest ->
          [event Exception sourceHeadSpan start (Just err) | err `notElem` reported] ++ BranchError err : go (err : reported) rest
        Traced inner : rest -> Traced inner : go (maybe reported (: reported) (traceError inner)) rest
        item : rest -> item : go reported rest



-- Hooks run at goal boundaries, so all of a head has unified before a hook
-- observes it. Only variables recorded as newly bound or domain-narrowed in
-- the store are inspected, in ascending (var, module) order.
wakeAttributes :: Env -> Int -> SolverState -> Search
wakeAttributes env fuel st =
  let (rawPending, store0) = drainPendingAttrs (ssStore st)
      (narrowedVars, store1) = drainNarrowedAttrs store0
   in if null rawPending && IS.null narrowedVars
        then [Found st]
        else
          let go (attrs, store, hooksAcc) v =
                let val = walk (stSubst store) (Var v)
                 in if val == Var v
                      then (attrs, store, hooksAcc)
                      else
                        let (entries, attrs') = takeVarAttrs v attrs
                            store' = unwatchAttrVar v store
                            hooks = [Compound (m ++ ".attr_unify_hook") [attrVal, val] | (m, attrVal) <- entries]
                         in (attrs', store', hooksAcc ++ hooks)
              (attrsFinal, storeFinal, unifyHooks) =
                foldl' go (ssAttributes st, store1, []) (IS.toAscList (IS.fromList rawPending))
              domainHooks =
                [ Compound (m ++ ".domain_hook") [attrVal, Var v]
                | v <- IS.toAscList narrowedVars,
                  walk (stSubst storeFinal) (Var v) == Var v,
                  (m, attrVal) <- fst (takeVarAttrs v attrsFinal),
                  Just _ <- [lookupPred (m ++ ".domain_hook", 2) (envProg env)]
                ]
              allHooks = unifyHooks ++ domainHooks
           in if null allHooks
                then [Found st {ssStore = storeFinal, ssAttributes = attrsFinal}]
                else solveGoals env fuel st {ssStore = storeFinal, ssAttributes = attrsFinal} allHooks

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
            else [BranchError (TypeError "callable" goal)]
        Compound "put_attr" [variable,moduleName,value] -> case (walk s variable,walk s moduleName) of
          (_, Atom "clpz") -> [BranchError (UserError "clpz is a built-in read-only attribute module; use `in` and `#=` constraints instead of put_attr")]
          (Var v,Atom m) -> [Found st{ssStore=watchAttrVar v store, ssAttributes=Map.insert (v,m) value (ssAttributes st)}]
          (_,other) -> [BranchError(TypeError "unbound variable and attribute module atom" (deepWalk s other))]
        Compound "get_attr" [variable,moduleName,value] -> case (walk s variable,walk s moduleName) of
          (Var v,Atom "clpz") -> maybe [] (\d -> checked st (storeUnify store value (domainToTerm d))) (attributeDomain store v)
          (Var v,Atom m) -> maybe [] (\x->checked st(storeUnify store value x)) (Map.lookup(v,m)(ssAttributes st))
          _ -> []
        Compound "del_attr" [variable,moduleName] -> case (walk s variable,walk s moduleName) of
          (_, Atom "clpz") -> [BranchError (UserError "clpz is a built-in read-only attribute module; del_attr is not supported on clpz")]
          (Var v,Atom m) ->
            let attrs' = Map.delete (v,m) (ssAttributes st)
                store' = if hasVarAttrs v attrs' then store else unwatchAttrVar v store
             in [Found st{ssStore=store', ssAttributes=attrs'}]
          (_,other) -> [BranchError(TypeError "unbound variable and attribute module atom" (deepWalk s other))]
        Compound "clpz.attribute_goals" [variable,goals,tailGoals] -> case walk s variable of
          Var v | Just d <- domainOf store v ->
            checked st (storeUnify store goals (Compound "cons" [Compound "in" [Var v, domainToTerm d], tailGoals]))
          _ -> checked st (storeUnify store goals tailGoals)
        Compound "copy_term" [source,target] -> copyAttributed st source target
        Compound "copy_term_nat" [source,target] -> solveGoalRaw env fuel st (Compound "$copy_plain" [source,target])
        Compound "$copy_plain" [source,target] ->
          case Toolkit.toolkit (envProg env) (ssDynamic st) store (ssFresh st) (Compound "copy_term" [source,target]) of
            Just result -> map (\item->case item of Left err->BranchError err; Right (store',next)->Found st{ssStore=store',ssFresh=next}) result
            Nothing -> []
        goal | Just result <- Toolkit.toolkit (envProg env) (ssDynamic st) store (ssFresh st) goal ->
          map (\item -> case item of
            Left err -> BranchError err
            Right (store',next) -> Found st {ssStore = store', ssFresh = next}) result
        unbound@(Var _) -> [BranchError (InstantiationError unbound)]
        Atom "true" -> [Found st]
        Atom "fail" -> []
        Atom "!" -> [Found st]
        Compound "$cut" [IntLit b] -> [Found st, CutMarker (fromIntegral b)]
        Compound "," [a, b] -> solveGoals env fuel st [a, b]
        Compound ";" [Compound "->" [c, t], e] -> ifThenElse env fuel st c t e
        Compound ";" [a, b] -> alts [solveGoal env fuel st a, solveGoal env fuel st b]
        Compound "->" [c, t] -> ifThenElse env fuel st c t (Atom "fail")
        -- unification and comparison
        Compound "unify" [a, b] -> checked st (storeUnify store a b)
        Compound "equiv" [a, b] ->
          if deepWalk s a == deepWalk s b then [Found st] else []
        Compound "neq" [a,b] | Just _ <- lookupPred ("coroutine.std_coroutine_dif",2) (envProg env) -> solveGoal env fuel st (Compound "coroutine.std_coroutine_dif" [a,b])
        Compound "neq" [a, b] -> checked st (addDiseq a b store)
        Compound "is" [lhs, rhs] -> case evalArithSafe s rhs of
          Left err -> [BranchError err]
          Right Nothing -> [BranchError (InstantiationError (deepWalk s rhs))]
          Right (Just v) -> checked st (storeUnify store lhs v)
        Compound "gt" [a, b] -> comparison (== GT) st a b
        Compound "lt" [a, b] -> comparison (== LT) st a b
        Compound "gte" [a, b] -> comparison (/= LT) st a b
        Compound "lte" [a, b] -> comparison (/= GT) st a b
        -- CLP(Z)
        Compound "int_eq" [a, b] -> checked st (addRelation RelEq a b store)
        Compound "fd_ne" [a, b] -> checked st (addRelation RelNe a b store)
        Compound "fd_le" [a, b] -> checked st (addRelation RelLe a b store)
        Compound "fd_lt" [a, b] -> checked st (addRelation RelLe (Compound "plus" [a, IntLit 1]) b store)
        Compound "fd_ge" [a, b] -> checked st (addRelation RelLe b a store)
        Compound "fd_gt" [a, b] -> checked st (addRelation RelLe (Compound "plus" [b, IntLit 1]) a store)
        Compound "reify" [relation, truth] -> reifyRelation st relation truth
        Compound "in" [x, r] -> inDomain st x r
        Compound "label" [l] -> labeling env fuel st l
        Compound "$label_min" [cost, l] -> labelMinimum env fuel st cost l
        Compound name args | globalConstraintArity name == Just (length args) ->
          checked st (addGlobal name args store)
        -- control
        Compound "call" (p : args) ->
          let goal = case walk s p of
                Atom f | not (null args) -> Compound f args
                Compound f as -> Compound f (as ++ args)
                other -> other
           in if isCallable goal
                then opaque (solveGoal env fuel st (calledBody s (negate (ssFresh st) - 1) goal))
                else [BranchError (TypeError "callable" (deepWalk s goal))]
        Compound "phrase" [nt, l] ->
          let input = case walk s l of
                StrLit str -> mkList (map CharLit str) Nothing
                _ -> l
           in solveGoal env fuel st (phraseGoal (walk s nt) input nil)
        -- dynamic facts
        Compound "assert" [t] -> assertFact env st t
        Compound "retract" [t] -> retractFact st t
        Compound "retractall" [t] -> retractAll st t
        -- pure DCG / string / char builtins
        goal | Just result <- evalPureBuiltin st goal -> result
        Compound "not" [g] -> negation env fuel st g
        Compound "once" [g] ->
          let sub = solveGoal env fuel st g
           in case firstFound sub of
                (pre, Just st') -> pre ++ [Found st']
                (pre, Nothing) -> pre
        Compound "forall" [c, a] ->
          negation env fuel st (Compound "," [c, Compound "not" [a]])
        Compound "findall" [tmpl, g, l] -> findAll env fuel st tmpl g l
        Compound "std_native_bagof" [tmpl, g, l] -> bagOf False env fuel st tmpl g l
        Compound "std_native_setof" [tmpl, g, l] -> bagOf True env fuel st tmpl g l
        -- Labeling under minimize is branch and bound: each node is cut off
        -- once its cost cannot beat the best so far, as on the Core.
        Compound "minimize" [cost, g] | Compound "label" [l] <- walk s g -> labelMinimum env fuel st cost l
        Compound "minimize" [cost, g] -> minimizeGoal env fuel st cost g
        -- debugging output, outside the answer: written when the goal runs
        Compound "note" [x] -> unsafePerformIO (hPutStrLn stderr ("note: " ++ showValue (deepWalk s x))) `seq` [Found st]
        -- type checks
        Compound "var" [x] -> yesNo (isVar (walk s x))
        Compound "nonvar" [x] -> yesNo (not (isVar (walk s x)))
        Compound "ground" [x] -> yesNo (isGround s x)
        Compound "is_int" [x] -> yesNo (case walk s x of IntLit _ -> True; _ -> False)
        Compound "is_float" [x] -> yesNo (case walk s x of FloatLit _ -> True; _ -> False)
        Compound "is_num" [x] -> yesNo (case walk s x of IntLit _ -> True; FloatLit _ -> True; _ -> False)
        Compound "is_str" [x] -> yesNo (case walk s x of StrLit _ -> True; _ -> False)
        Compound "is_atom" [x] -> yesNo (case walk s x of Atom _ -> True; _ -> False)
        Compound "is_char" [x] -> yesNo (case walk s x of CharLit _ -> True; _ -> False)
        Compound "is_list" [x] -> yesNo (isProperList s x)
        goal -> callPred env fuel st goal
  where
    yesNo True = [Found st]
    yesNo False = []
    isVar (Var _) = True
    isVar _ = False

-- ─── DYNAMIC FACTS ───────────────────────────────────────────────────────────

dynamicKey :: Env -> Subst -> Term -> Either SolveError (PredKey, Term)
dynamicKey env s t =
  let fact = deepWalk s t
   in case functorOf fact of
        Nothing -> Left (TypeError "callable fact" fact)
        Just key@(name, _)
          | nameHasFlag (envProg env) name FlagDynamic -> Right (key, fact)
          | otherwise -> Left (UserError (showPredKey key ++ " is not declared dynamic (add `" ++ name ++ " : dynamic.`)"))

assertFact :: Env -> SolverState -> Term -> Search
assertFact env st t = case dynamicKey env (subst st) t of
  Left err -> [BranchError err]
  Right (key, fact) ->
    let (canon, vs) = canonicalize emptySubst fact
     in [Found st {ssDynamic = Map.insertWith (flip (++)) key [(canon, length vs)] (ssDynamic st)}]

-- | Facts of a dynamic predicate, instantiated with fresh variables.
dynamicFacts :: SolverState -> PredKey -> [(Int, Term, SolverState)]
dynamicFacts st key =
  [ (i, instantiate (ssFresh st) canon, st {ssFresh = ssFresh st + n})
  | (i, (canon, n)) <- zip [0 ..] (Map.findWithDefault [] key (ssDynamic st))
  ]

callDynamic :: SolverState -> PredKey -> Term -> Search
callDynamic st key goal =
  alts [checked st' (storeUnify (ssStore st') goal fact) | (_, fact, st') <- dynamicFacts st key]

retractFact :: SolverState -> Term -> Search
retractFact st t = case functorOf (deepWalk (subst st) t) of
  Nothing -> [BranchError (TypeError "callable fact" t)]
  Just key ->
    alts
      [ checked (dropFact i st') (storeUnify (ssStore st') t fact)
      | (i, fact, st') <- dynamicFacts st key
      ]
  where
    dropFact i st' = st' {ssDynamic = Map.adjust (\fs -> [f | (j, f) <- zip [0 :: Int ..] fs, j /= i]) (fst (functorKey st')) (ssDynamic st')}
    functorKey st' = case functorOf (deepWalk (subst st') t) of Just k -> (k, ()); Nothing -> (("", 0), ())

retractAll :: SolverState -> Term -> Search
retractAll st t = case functorOf (deepWalk (subst st) t) of
  Nothing -> [BranchError (TypeError "callable fact" t)]
  Just key ->
    let keep = [ (canon, n) | (i, fact, st') <- dynamicFacts st key, let (canon, n) = Map.findWithDefault [] key (ssDynamic st) !! i, Nothing <- [unifyPlain (subst st') t fact] ]
     in [Found st {ssDynamic = Map.insert key keep (ssDynamic st)}]

comparison :: (Ordering -> Bool) -> SolverState -> Term -> Term -> Search
comparison ok st a b =
  let s = subst st
   in case (walk s a, walk s b) of
        (CharLit x, CharLit y) -> [Found st | ok (compare x y)]
        (StrLit x, StrLit y) -> [Found st | ok (compare x y)]
        (Atom x, Atom y) -> [Found st | ok (compare x y)]
        _ -> numericComparison ok st a b

numericComparison :: (Ordering -> Bool) -> SolverState -> Term -> Term -> Search
numericComparison ok st a b =
  let s = subst st
   in case (evalNumeric s a, evalNumeric s b) of
        (Left err, _) -> [BranchError err]
        (_, Left err) -> [BranchError err]
        (Right Nothing, _) -> [BranchError (InstantiationError (deepWalk s a))]
        (_, Right Nothing) -> [BranchError (InstantiationError (deepWalk s b))]
        (Right (Just x), Right (Just y)) -> [Found st | ok (compareNumeric x y)]

-- | Run a sub-search whose cuts are local: drop markers, keep everything else.
opaque :: Search -> Search
opaque = filter (not . isMarker)

ifThenElse :: Env -> Int -> SolverState -> Term -> Term -> Term -> Search
ifThenElse env fuel st c t e =
  let sub = solveGoal env fuel st c
   in case firstFound sub of
        (pre, Just st') -> pre ++ solveGoal env fuel st' t
        (pre, Nothing) ->
          let errors = [i | i@(BranchError _) <- pre]
           in if not (null errors)
                then pre
                else
                  if any isExhausted pre
                    then pre
                    else pre ++ solveGoal env fuel st e

negation :: Env -> Int -> SolverState -> Term -> Search
negation env fuel st g = scan [] False sub
  where
    w = envWfs env
    mode = wMode w
    inner = env {envWfs = w {wDepth = wDepth w + 1, wMode = case mode of Top -> Top; Certain -> Possible; Possible -> Certain}}
    sub = solveGoal inner fuel st {ssUndefined = False} g
    notes pre = [i | i <- pre, note i]
    note (ConsumedIncomplete _) = True
    note ThreeValued = True
    note (NewSubgoal _) = True
    note (EstimateRead _) = True
    note (Traced _) = True
    note _ = False
    isMaybe MaybeTrue = True
    isMaybe _ = False
    -- An undefined solution does not refute the negation, it makes it
    -- undefined: look for a true one among the rest.
    scan acc undefined items = case items of
      Found found : rest
        | mode == Top && ssUndefined found -> scan acc True rest
        | otherwise -> notes (reverse acc)
      CutMarker _ : rest -> scan acc undefined rest
      item : rest -> scan (item : acc) undefined rest
      [] ->
        let pre = reverse acc
         in if any isError pre || any isExhausted pre
              then filter (not . isMaybe) pre
              else
                if any isMaybe pre
                  then notes pre
                  else pre ++ [Found st {ssUndefined = ssUndefined st || undefined}]
    isError (BranchError _) = True
    isError _ = False

findAll :: Env -> Int -> SolverState -> Term -> Term -> Term -> Search
findAll env fuel st tmpl g l =
  let sub = opaque (solveGoal env fuel st g)
      founds = [st' | Found st' <- sub]
      -- Each solution is a copy: every variable still unbound in it is
      -- renamed apart, per solution and from everything created after it,
      -- including variables that existed before the findall (3.0).
      (results, fresh') = renameApart (ssFresh st) [deepWalk (subst st') tmpl | st' <- founds]
      pass = passThrough sub
      st1 = st {ssFresh = fresh', ssUndefined = ssUndefined st || any ssUndefined founds}
   in case [e | e@(BranchError _) <- pass] of
        (e : _) -> [i | i <- pass, case i of ConsumedIncomplete _ -> True; _ -> isTraced i] ++ [e]
        [] -> pass ++ checked st1 (storeUnify (ssStore st1) l (mkList results Nothing))

-- Structural copies carry user attributes, preserving sharing through
-- attribute values too. Native CLP domains remain deliberately separate.
copyAttributed :: SolverState -> Term -> Term -> Search
copyAttributed st source target =
  let value=deepWalk(subst st) source
      close ids=let extra=[v | ((owner,_),attr)<-Map.toList(ssAttributes st),owner `elem` ids,v<-termVarIds(deepWalk(subst st)attr)]
                    next=nub(ids++extra)
                in if next==ids then ids else close next
      ids=close(nub(termVarIds value))
      mapping=IM.fromList(zip ids [ssFresh st..])
      rename t=case t of Var v->Var(IM.findWithDefault v v mapping); Compound f xs->Compound f(map rename xs); _->t
      attributes=Map.fromList [((mapping IM.! v,m),rename(deepWalk(subst st)attr)) | ((v,m),attr)<-Map.toList(ssAttributes st),IM.member v mapping]
      storeWithWatch=foldl' (flip watchAttrVar) (ssStore st) [w | ((w,_),_) <- Map.toList attributes]
      copied=st{ssStore=storeWithWatch, ssFresh=ssFresh st+length ids, ssAttributes=Map.union attributes(ssAttributes st)}
  in checked copied(storeUnify(ssStore copied) target(rename value))

-- | Group free goal variables, excluding template and existential variables.
-- Copies of a key and its template share one renaming namespace.
bagOf :: Bool -> Env -> Int -> SolverState -> Term -> Term -> Term -> Search
bagOf unique env fuel st template quantified target =
  let strip t = case walk (subst st) t of
        Compound "^" [v,g] -> let (vs,body) = strip g in (termVarIds (deepWalk (subst st) v) ++ vs,body)
        g -> ([],g)
      (existential,g) = strip quantified
      free = nub [v | v <- termVarIds (deepWalk (subst st) g), v `notElem` (existential ++ termVarIds (deepWalk (subst st) template))]
      sub = opaque (solveGoal env fuel st g)
      founds = [s | Found s <- sub]
      raw = [Compound "$bag" [deepWalk (subst s) (mkList (map Var free) Nothing),deepWalk (subst s) template] | s <- founds]
      -- Every answer is a fresh structural copy, including pre-existing
      -- unbound template variables; collection must not alias caller variables.
      copy next t = let ids = nub (termVarIds t); mapping = IM.fromList (zip ids [next..])
                        go (Var v) = Var (mapping IM.! v)
                        go (Compound f xs) = Compound f (map go xs)
                        go x = x
                    in (next + length ids,go t)
      (next,copies) = mapAccumL copy (ssFresh st) raw
      entries = [(fst (canonicalize emptySubst key),key,value) | Compound "$bag" [key,value] <- copies]
      groups = groupBy (\(a,_,_) (b,_,_) -> a == b) (sortBy (\(a,_,_) (b,_,_) -> Toolkit.compareTerms a b) entries)
      issues = passThrough sub
      base = st {ssFresh=next, ssUndefined = ssUndefined st || any ssUndefined founds}
      answer xs = case xs of
        [] -> []
        (_,key,_):_ ->
          let align search (_,other,_) = bindSearch search (\state -> checked state (storeUnify (ssStore state) key other))
              aligned = foldl' align [Found base] xs
          in bindSearch aligned $ \state ->
               let vals = [deepWalk (subst state) v | (_,_,v) <- xs]
                   sorted = sortBy Toolkit.compareTerms vals
                   values = if unique then [x | x:_ <- groupBy (\a b -> Toolkit.compareTerms a b == EQ) sorted] else vals
               in bindSearch (checked state (storeUnify (ssStore state) (mkList (map Var free) Nothing) key))
                    (\s -> checked s (storeUnify (ssStore s) target (mkList values Nothing)))
  in if any isError issues || any isExhausted issues then issues else issues ++ concatMap answer groups
  where
    isError (BranchError _) = True
    isError _ = False
    isExhausted BranchExhausted = True
    isExhausted _ = False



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

parseBound :: Term -> Maybe Bound
parseBound (IntLit n) = Just (Fin n)
parseBound (Atom "inf") = Just NegInf
parseBound (Atom "sup") = Just PosInf
parseBound _ = Nothing

inDomain :: SolverState -> Term -> Term -> Search
inDomain st x r =
  let s = subst st
   in case deepWalk s r of
        Compound "range" [lo, hi]
          | Just l <- parseBound lo,
            Just h <- parseBound hi ->
              let targets = case deepWalk s x of
                    t@(Compound "cons" _) -> fst (unfoldCons t)
                    t -> [t]
               in checked st (addDomains targets l h (ssStore st))
        other -> [BranchError (TypeError "range (Lo..Hi)" other)]


-- | A Boolean view of an integer constraint. Posting it does not execute a
-- goal or enumerate alternatives: both the relation and its truth value are
-- maintained by the constraint store.
reifyRelation :: SolverState -> Term -> Term -> Search
reifyRelation st relation truth =
  let store = ssStore st
      post rel a b = checked st (addReified rel a b truth store)
   in case walk (subst st) relation of
        Compound "int_eq" [a, b] -> post RelEq a b
        Compound "fd_ne" [a, b] -> post RelNe a b
        Compound "fd_le" [a, b] -> post RelLe a b
        Compound "fd_lt" [a, b] -> post RelLe (Compound "plus" [a, IntLit 1]) b
        Compound "fd_ge" [a, b] -> post RelLe b a
        Compound "fd_gt" [a, b] -> post RelLe (Compound "plus" [b, IntLit 1]) a
        other@(Var _) -> [BranchError (InstantiationError other)]
        other -> [BranchError (TypeError "integer relation (#=, #!=, #<, #<=, #>, #>=)" other)]

-- Each value's attribute hooks (and domain hooks of the variables its
-- propagation narrowed) run before the next variable is chosen, so a hook
-- sees the bindings made so far.
labeling :: Env -> Int -> SolverState -> Term -> Search
labeling env fuel st0 l =
  let s = subst st0
      (xs, _) = unfoldCons (deepWalk s l)
      vars = nub (concatMap termVars xs)
   in go st0 vars
  where
    go st vars =
      let store = ssStore st
          s = stSubst store
          pending = [v | v <- vars, Var w <- [walk s (Var v)], w == v]
       in case pending of
            [] -> [Found st]
            _ ->
              let withSize = [(v, domainOf store v >>= domainSize) | v <- pending]
               in case [v | (v, Nothing) <- withSize] of
                    (v : _) -> [BranchError (UnboundedDomain (Var v))]
                    [] ->
                      let v = case sortOn snd withSize of
                            ((w, _) : _) -> w
                            [] -> error "labeling: no pending variables"
                          values = maybe [] id (domainOf store v >>= domainValues)
                       in alts
                            [ case storeBind store v n of
                                Left err -> [BranchError err]
                                Right Nothing -> []
                                Right (Just store') ->
                                  bindSearch (wakeAttributes env fuel st {ssStore = store'}) (`go` pending)
                            | n <- values
                            ]

-- | Branch-and-bound labeling. Every new branch receives a strict upper
-- bound from the incumbent; propagation can reject it before enumeration.
-- Only finite integer variables may be labeled, and the cost must be ground
-- at a leaf. This returns one optimum, retaining the first encountered on ties.
labelMinimum :: Env -> Int -> SolverState -> Term -> Term -> Search
labelMinimum env fuel st0 cost l =
  let list = deepWalk (subst st0) l
      (xs, tailTerm) = unfoldCons list
   in case tailTerm of
        Just _ -> [BranchError (TypeError "proper list of integer variables" list)]
        Nothing
          | any invalid xs -> [BranchError (TypeError "list of integer variables" list)]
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
                  sizes = [(v, domainOf store v >>= domainSize) | v <- pending]
               in case pending of
                    [] -> case evalIntExpr (subst candidate) cost of
                      Left err -> (best, BranchError err : issues)
                      Right Nothing -> (best, BranchError (InstantiationError (deepWalk (subst candidate) cost)) : issues)
                      Right (Just value) -> (betterMinimum best (value, candidate), issues)
                    _ -> case [v | (v, Nothing) <- sizes] of
                      v : _ -> (best, BranchError (UnboundedDomain (Var v)) : issues)
                      [] -> case sortOn snd sizes of
                        [] -> acc
                        (v, _) : _ -> case domainOf store v of
                          Just (Domain (Fin lo) _ _) -> explore candidate pending v lo acc
                          _ -> (best, BranchError (UnboundedDomain (Var v)) : issues)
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
  Nothing -> [BranchError (TypeError "callable goal" goal)]
  Just key -> case lookupPredOrDefault key (envProg env) of
    Nothing
      | nameHasFlag (envProg env) (fst key) FlagDynamic -> callDynamic st key goal
      | otherwise -> [BranchError (UnknownPredicate key)]
    Just p ->
      let s = subst st
          goalN = normArithArgs (predEvalArgs p) s goal
          args = case goalN of Compound _ as -> as; _ -> []
          argsW = map (deepWalk s) args
          sigCheck =
            if null (predDecls p)
              then Right Nothing
              else Contracts.selectSignature key p argsW
       in case sigCheck of
            Left err -> [BranchError err]
            Right msig ->
              let raw =
                    if predIsTabled (envProg env) p
                      then evalTabled env fuel st p goalN
                      else evalClauses env fuel st p goalN args argsW
                  withOut = case msig of
                    Just sig -> checkOutputs key sig args raw
                    Nothing -> raw
               in applyDeterminism key p msig s args withOut

-- | After the call: output arguments must be ground and every argument must
-- match its declared sort.
checkOutputs :: PredKey -> Signature -> [Term] -> Search -> Search
checkOutputs key sig args = map check
  where
    check (Found st) =
      let s = subst st
          argsW = map (deepWalk s) args
       in case Contracts.checkOutputs key sig argsW of
            Just e -> BranchError e
            Nothing -> Found st
    check item = item

-- | Enforce declared determinism, or commit on soundly inferred semidet.
applyDeterminism :: PredKey -> Pred -> Maybe Signature -> Subst -> [Term] -> Search -> Search
applyDeterminism key p msig s args items = case msig of
  Just sig -> case sigDet sig of
    Det -> requireOne Det (commitFirst items)
    Semidet -> commitFirst items
    Multi -> requireOne Multi items
    Nondet -> items
  Nothing ->
    let inf = predInferred p
        commits =
          sigDet inf == Semidet
            && all (\i -> i < length args && isGround s (args !! i)) (sigSwitch inf)
     in if commits then commitFirst items else items
  where
    requireOne d xs =
      let hasFound = any isFound xs
       in if hasFound then xs else xs ++ [BranchError (DetError key d 0)]
    isFound (Found _) = True
    isFound _ = False

-- | Try the (indexed) candidate clauses of a predicate.
evalClauses :: Env -> Int -> SolverState -> Pred -> Term -> [Term] -> [Term] -> Search
evalClauses env fuel st p goalN args argsW
  | fuel <= 0 = [BranchExhausted]
  | otherwise =
      let s = subst st
          keys = if predIsIndexed (envProg env) p then map (indexKey . walk s) args else []
          cands = candidateClauses p keys
          base = ssFresh st
          attempt ci =
            let inside = enterClause env p ci base
             in traceClause inside p argsW goalN (tryClause inside fuel st base goalN (predClauses p IM.! ci))
       in consumeMarkers base (alts (map attempt cands))

consumeMarkers :: Int -> Search -> Search
consumeMarkers base = filter keep
  where
    keep (CutMarker b) = b /= base
    keep _ = True

tryClause :: Env -> Int -> SolverState -> Int -> Term -> Clause -> Search
tryClause env fuel st base goal cl =
  let hd = renameTerm base (clauseHead cl)
      body = map (renameBody base) (clauseBody cl)
      st1 = st {ssFresh = base + max 1 (clauseNVars cl)}
   in case storeUnify (ssStore st1) goal hd of
        Left err -> [BranchError err]
        Right Nothing -> []
        Right (Just store') -> solveGoals env (fuel - 1) st1 {ssStore = store'} body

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
                ev = evaluate mode certain possible (Subgoals working known untabled) key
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

-- | Tabled evaluation (linear tabling with fixpoint iteration). Positive
-- same-variant linear recursion consumes only the preceding round's new
-- answers. Other recursive shapes retain the general fixpoint evaluator.
-- Calls whose arguments involve constrained variables, and answers that carry
-- constraints, fall back to plain evaluation.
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

    -- A delta is sound only when removing an old derivation cannot change a
    -- later call's behaviour. Keep the initial fast path deliberately narrow:
    -- one self-call first in a clause, exactly the current variant, followed
    -- by acyclic positive goals with no declared contracts, effects or CLP.
    -- In particular this excludes mutual/nonlinear recursion and all control
    -- constructs; their ordering, errors and cuts still use the old evaluator.
    -- A traced call uses the general evaluator, whose last round runs every
    -- clause again: that round is the one whose events are kept.
    deltaClauses
      | not (safeContract p) || inferredCommit || traced = Nothing
      | otherwise = fmap (map fst . filter snd) (mapM classifyClause candidates)
      where
        traced = maybe False (const True) (envTrace env)
        inferredCommit = Contracts.commitsAfterSuccess p Nothing argsW
        candidates = candidateClauses p
          (if predIsIndexed (envProg env) p then map indexKey argsW else [])
        classifyClause ci =
          let cl = predClauses p IM.! ci
           in case clauseBody cl of
                recursive : rest
                  | functorOf recursive == Just (predKey p) ->
                      if all (safeGoal (Set.singleton (predKey p))) rest && sameVariant cl recursive
                        then Just (ci, True)
                        else Nothing
                body
                  | all (safeGoal (Set.singleton (predKey p))) body -> Just (ci, False)
                  | otherwise -> Nothing
        sameVariant cl recursive =
          let base = ssFresh st0
           in case storeUnify store0 goal (renameTerm base (clauseHead cl)) of
                Left _ -> False
                Right Nothing -> True -- This clause cannot contribute.
                Right (Just store) ->
                  let s = stSubst store
                   in fst (canonicalize s (normArithArgs (predEvalArgs p) s (renameTerm base recursive))) == callKey
        safeContract predicate =
          null (predDecls predicate)
            && not (predIsUnsafe (envProg env) predicate)
            && not (predIsDynamic (envProg env) predicate)
        safeGoal _ (Atom name) | name `elem` ["true", "fail"] = True
        safeGoal _ (Compound "unify" [_, _]) = True
        safeGoal seen term = case functorOf term of
          Just key@(name, arity)
            | builtinDet name arity == Nothing && Set.notMember key seen ->
                case lookupPred key (envProg env) of
                  Just predicate ->
                    safeContract predicate
                      && all (all (safeGoal (Set.insert key seen)) . clauseBody)
                        (IM.elems (predClauses predicate))
                  Nothing -> False
          _ -> False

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
    readSubgoal table
      | Set.member callKey (sgPlain table) = plain st0
      | depth == 0 = new ++ ConsumedIncomplete callKey : consumeAnswers st0 (Map.findWithDefault [] callKey (sgWorking table))
      | otherwise = new ++ ThreeValued : EstimateRead callKey : case wMode wfs of
          Certain -> consumeAnswers st0 (Map.findWithDefault [] callKey (wCertain wfs))
          _ -> maybe [MaybeTrue] (consumeAnswers st0) (Map.lookup callKey (wPossible wfs))
      where
        new = [NewSubgoal callKey | not (Set.member callKey (sgKnown table))]

    -- A call that neither depends on an unfinished caller nor met a third
    -- truth value is finished by one fixpoint. A call that met one and
    -- leads its cycle is evaluated again by the subgoal table.
    start
      | envUnstratified env = wellFounded
      | otherwise =
          let mode0 = case wMode wfs of Top -> Possible; m -> m
              first = runRound env {envWfs = wfs {wMode = mode0, wStack = Map.insert callKey depth (wStack wfs)}} (ssTables st0)
           in if rdUnsafe first
                then plain st0
                else
                  if not (null (rdDeps first))
                    then
                      map ConsumedIncomplete (rdDeps first)
                        ++ rdOthers first
                        ++ [ThreeValued | rdThree first]
                        ++ consumeAnswers st0 {ssTables = rdTables first} (rdAnswers first)
                    else
                      if rdThree first
                        then wellFounded
                        else
                          let entry = TableEntry True (rdGaveUp first) (rdAnswers first) (rdSet first)
                           in rdOthers first ++ consumeComplete st0 {ssTables = Map.insert callKey entry (rdTables first)}

    wellFounded =
      let (others, entries, untabled) = subgoalModel env fuel st0 callKey
       in if Set.member callKey untabled
            then plain st0
            else others ++ consumeComplete st0 {ssTables = Map.union entries (ssTables st0)}

    -- One least fixpoint of the call's clauses in a fixed environment.
    runRound envR base = fixpoint (case deltaClauses of Just _ -> True; Nothing -> False) (0 :: Int) base [] Set.empty []
      where
        fixpoint useDelta iteration tables answers answerSet delta =
          let visible = if useDelta then delta else answers
              st1 = st0 {ssTables = Map.insert callKey (TableEntry False False visible answerSet) tables}
              items = case (useDelta && iteration > 0, deltaClauses) of
                (True, Just recursive) ->
                  let base' = ssFresh st1
                   in if fuel <= 0 then [BranchExhausted] else
                        consumeMarkers base' (alts
                          [tryClause envR fuel st1 base' goal (predClauses p IM.! ci) | ci <- recursive])
                _ -> evalClauses envR fuel st1 p goal argsW argsW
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
              -- Resource exhaustion can make an otherwise independent base clause
              -- observable on every round. Restart with the general algorithm
              -- rather than silently dropping such an issue on subsequent rounds.
              deltaIssue = useDelta && (not (null deps) || not (null others))
              blank = Round [] Set.empty [] [] base True False False
           in if deltaIssue
                then fixpoint False 0 base [] Set.empty []
                else if unsafe
                then blank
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
                    else fixpoint useDelta (iteration + 1) tables' answers' answerSet' fresh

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

solveQuery :: Program -> Query -> Search
solveQuery prog = solveQueryIn (mkEnv prog) prog

-- | The same stream with an event for everything that happens on the way.
-- Events come before the result they lead to.
traceQuery :: Program -> Query -> Search
traceQuery prog = solveQueryIn (mkEnv prog) {envTrace = Just (TraceContext [] Nothing)} prog

computeResidualGoals :: Program -> [VarId] -> SolverState -> [Term]
computeResidualGoals prog queryVarIds st =
  let seeds = nub (queryVarIds ++ concatMap (termVarIds . deepWalk (subst st) . Var) queryVarIds)
      close vs =
        let next = nub (vs ++ [w | ((v, _), a) <- Map.toList (ssAttributes st), v `elem` vs, w <- termVarIds (deepWalk (subst st) a)])
         in if next == vs then vs else close next
      visible = close seeds
   in concat [attributeGoals v m value | ((v, m), value) <- Map.toAscList (ssAttributes st), v `elem` visible]
  where
    attributeGoals v m value =
      let key = (m ++ ".attribute_goals", 3)
          next = ssFresh st
          goal = Compound (fst key) [Var v, Var next, nil]
       in case lookupPred key prog of
            Nothing -> [Compound "put_attr" [Var v, Atom m, deepWalk (subst st) value]]
            Just _ -> case [deepWalk (subst s) (Var next) | Found s <- solveGoal (mkEnv prog) maxResolutionDepth st {ssFresh = next + 1} goal] of
              first : _ -> case unfoldCons first of (xs, Nothing) -> xs; _ -> []
              _ -> []

solveQueryIn :: Env -> Program -> Query -> Search
solveQueryIn env prog q =
  let barrier = -1
      goals = map (replaceCuts barrier) (queryGoals q)
   in map residual (consumeMarkers barrier (solveGoals env maxResolutionDepth (initialState (queryNVars q)) goals))
  where
    residual (Found st) = Found st {ssResidualGoals = computeResidualGoals prog (map snd (queryNames q)) st}
    residual item = item

solveAll :: Program -> Query -> QuerySummary
solveAll prog q = summarizeSearch q (solveQuery prog q)

-- | Convenience for tests and scripting: run a query against program text and
-- render the answers.
runInfera :: String -> String -> Either String [String]
runInfera programSrc querySrc = do
  prog <- loadProgramText programSrc
  q <- parseQuery querySrc
  let summary = solveAll prog q
      answers = summaryAnswers summary
      errors = summaryErrors summary
      exhausted = summaryExhausted summary
      rendered = map showAnswer answers
  pure $ case rendered of
    _ : _ -> rendered ++ ["Search depth limit reached; more solutions may exist." | exhausted]
    [] -> case errors of
      err : _ -> ["Error: " ++ showSolveError err]
      []
        | exhausted -> ["Search depth limit reached; the query was not proven false."]
        | otherwise -> ["false."]
