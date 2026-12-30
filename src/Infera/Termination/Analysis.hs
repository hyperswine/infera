-- | Total recursion inference (docs/2026-11-16-TOTAL-RECURSION.md).
--
-- Every predicate gets a 'Verdict' saying whether its recursion always ends,
-- and under which condition on its arguments. Proofs use size-change
-- termination (Lee, Jones and Ben-Amram): each recursive call contributes a
-- graph of how the callee's arguments relate in size to the caller's, and
-- the recursion ends when every infinite sequence of calls has an argument
-- thread that decreases infinitely often. That accepts permuted arguments,
-- lexicographic descent, merges that shrink a different argument at each
-- call and mutual recursion, and it rejects recursion that shrinks one
-- argument while growing another one that a later call shrinks back.
--
-- Supported norms are term size, list length, bounded linear integer values,
-- pair sums and guard differences. Verified successful-answer relations carry
-- size and groundness through callees. Proof search is deliberately incomplete:
-- a rejected candidate yields a warning, never an assumed termination proof.
--
-- The analysis has two strengths. 'ForTabling' decides which recursive
-- predicates are tabled, which 3.x freezes (docs/2026-12-17-V3-PLAN.md, §2),
-- so what it proves must not change. 'ForReports' feeds the diagnostics and
-- may prove more: it also tracks closed lists, which findall returns however
-- unbound their elements are.
module Infera.Termination.Analysis
  ( Verdict (..),
    Proof (..),
    Strength (..),
    verdictsWith,
    Grounding, grounding, verdictsUsing, callSitesUsing,
    CallSite (..), callSites, calledPredicates,
    hasMeasure,
    renderVerdict,
    verdictStatus,
  )
where

import Data.Graph (SCC (..), stronglyConnComp)
import Data.List (foldl', nub, zip3, isSuffixOf)
import qualified Data.IntMap.Strict as IM
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import Data.Set (Set)
import qualified Data.Set as Set
import Infera.Error (showPredKey)
import Infera.Program
import Infera.Syntax

-- | A proof that a recursive predicate's calls always end.
data Proof = Proof
  { -- | Alternative conditions: the recursion ends when every position
    -- (1-based) of at least one of these sets is ground at the call.
    proofConditions :: [[Int]],
    -- | The predicate calls a closure it was given, so its calls end only
    -- when that closure's calls do.
    proofClosures :: Bool,
    -- Integer-norm proofs additionally require these positions to be integers.
    proofIntegers :: [[Int]],
    -- | Further alternatives: every position of one of these sets is closed
    -- (see 'spineClosed'). Ground arguments are closed too, so a set here
    -- covers the same set in 'proofConditions'. Empty for 'ForTabling'.
    proofLists :: [[Int]],
    proofReason :: String
  }
  deriving (Eq, Show)

data Verdict
  = -- | The predicate cannot reach itself.
    NotRecursive
  | Total Proof
  | TotalByTable
  | -- | Why no proof was found, naming the call that defeats it.
    Unproven String
  | -- | An io predicate whose recursion was not proven: it runs for as long
    -- as the world feeds it, which is what an effect loop is for.
    Reactive
  deriving (Eq, Show)

verdictStatus :: Verdict -> String
verdictStatus v = case v of
  NotRecursive -> "not-recursive"
  Total _ -> "total"
  TotalByTable -> "total-tabled"
  Unproven _ -> "unproven"
  Reactive -> "reactive"

renderVerdict :: Verdict -> String
renderVerdict v = case v of
  NotRecursive -> "not recursive"
  Reactive -> "reactive: an io loop that runs while the world feeds it"
  Unproven why -> "recursion not proven total: " ++ why
  TotalByTable -> "total by tabling over a finite ground domain"
  Total (Proof conds closures ints lists reason) ->
    "total when "
      ++ joinWith " or " (map listCondition lists
           ++ [condition cs ++ integerCondition ns | (cs,ns)<-zip conds ints, not (null ns && any (all (`elem` cs)) lists)])
      ++ " (" ++ reason ++ ")"
      ++ (if closures then ", given that its closure arguments and invoked attribute hooks are total" else "")
  where
    integerCondition [] = ""
    integerCondition ns = "; integer arguments " ++ joinWith ", " (map show ns)
    listCondition [i] = "argument " ++ show i ++ " is a list"
    listCondition is = "arguments " ++ joinWith ", " (map show is) ++ " are lists"
    condition [] = "called in any mode"
    condition [i] = "argument " ++ show i ++ " is ground"
    condition is = "arguments " ++ joinWith ", " (map show is) ++ " are ground"
    joinWith sep = foldr1' (\a b -> a ++ sep ++ b)
    foldr1' _ [] = ""
    foldr1' f xs = foldr1 f xs

-- ─── Calls ───────────────────────────────────────────────────────────────────

-- | A call made from a clause body, with the goals that certainly ran before
-- it in the same clause (the head unification is implicit).
data Call = Call
  { callClause :: Int,
    callHead :: [Term],
    callBefore :: [Term],
    callTarget :: Target,
    callGoal :: Term
  }

data Target
  = -- | A statically known user predicate and the arguments passed to it.
    -- An argument the call cannot see (supplied later by a meta-predicate)
    -- is 'Nothing'.
    CallUser PredKey [Maybe Term]
  | -- | A closure the predicate received in head position.
    CallParameter
  | -- | A goal built at run time: it could call anything.
    CallOpaque

-- | Meta-argument positions: position i (0-based) of a predicate is called
-- as a closure with n extra arguments.
type Meta = Map PredKey (Set (Int, Int))

-- | Goals with their dominating goals: a goal G is reported together with
-- the goals that must have succeeded, in this clause, before G runs. Goals
-- under negation, findall and the like are still calls, but bind nothing.
dominated :: [Term] -> [(Term, [Term])]
dominated = go []
  where
    go _ [] = []
    go dom (g : gs) = inner dom g ++ go (dom ++ definite g) gs
    inner dom g = case g of
      Compound "," [a, b] -> go dom [a, b]
      Compound ";" [Compound "->" [c, t], e] -> inner dom c ++ go (dom ++ definite c) [t] ++ go (dom ++ opposite c) [e]
      Compound ";" [a, b] -> inner dom a ++ inner dom b
      Compound "->" [c, t] -> inner dom c ++ go (dom ++ definite c) [t]
      Compound "not" [a] -> inner dom a
      Compound "once" [a] -> inner dom a
      Compound "forall" [a, b] -> inner dom a ++ go (dom ++ definite a) [b]
      Compound "findall" [_, a, _] -> inner dom a
      Compound f [_, a, _] | f `elem` ["bagof", "setof", "std_native_bagof", "std_native_setof"] -> inner dom (strip a)
      Compound "minimize" [_, a] -> inner dom a
      _ -> [(g, dom)]
    opposite (Compound op as) = case lookup op [("lt","gte"),("lte","gt"),("gt","lte"),("gte","lt")] of
      Just inverse->[Compound inverse as]
      _->[]
    opposite _=[]
    definite g = case g of
      Compound "," [a, b] -> definite a ++ definite b
      Compound "once" [a] -> definite a
      Compound "->" [a, b] -> definite a ++ definite b
      Compound ";" _ -> []
      Compound "not" _ -> []
      Compound "forall" _ -> []
      Compound "findall" _ -> [g]
      Compound f [_, _, out] | f `elem` ["bagof", "setof", "std_native_bagof", "std_native_setof"] -> [Compound closedMark [out]]
      Compound "minimize" _ -> []
      _ -> [g]
    strip (Compound "^" [_, a]) = strip a
    strip a = a

headArgs :: Clause -> [Term]
headArgs cl = case clauseHead cl of
  Compound _ as -> as
  _ -> []

-- | Resolve a closure term called with @n@ extra arguments.
closureTarget :: Program -> [Term] -> Term -> Int -> [Maybe Term] -> Target
closureTarget prog hs c n extra = case c of
  Atom f -> user (f, n) []
  Compound f as -> user (f, length as + n) as
  Var v | Var v `elem` hs -> CallParameter
  _ -> CallOpaque
  where
    user k captured = CallUser k (map Just captured ++ extra)

-- | The calls a clause makes, including closures passed to meta-predicates.
clauseCalls :: Program -> Meta -> Int -> Clause -> [Call]
clauseCalls prog meta ci cl = concatMap call (dominated (clauseBody cl))
  where
    hs = headArgs cl
    mk dom g t = Call ci hs dom t g
    call (g, dom) = case g of
      Var v | Var v `elem` hs -> [mk dom g CallParameter]
      Var _ -> [mk dom g CallOpaque]
      Compound "call" (c : extra) -> [mk dom g (closureTarget prog hs c (length extra) (map Just extra))]
      Compound "phrase" [c, s0] -> [mk dom g (closureTarget prog hs c 2 [Just s0, Just nil])]
      Compound "phrase" [c, s0, s] -> [mk dom g (closureTarget prog hs c 2 [Just s0, Just s])]
      _ -> case functorOf g of
        Just k | isJust (lookupPred k prog) ->
          let args = case g of
                Compound _ as -> as
                _ -> []
              direct = mk dom g (CallUser k (map Just args))
              closures =
                [ mk dom g (closureTarget prog hs c n (metaArguments prog k i args n))
                | (i, n) <- Set.toList (Map.findWithDefault Set.empty k meta),
                  i < length args,
                  let c = args !! i
                ]
           in direct : closures
        Just k -> [mk dom g (CallUser k (map Just (case g of Compound _ as -> as; _ -> [])))]
        _ -> []

-- | Meta-argument positions of every predicate, to a fixpoint: a head
-- variable is a closure when the body calls it, or passes it on in a
-- meta-argument position of another predicate.
metaPositions :: Program -> Meta
metaPositions prog = go Map.empty
  where
    preds = programPreds prog
    go meta =
      let meta' = Map.fromList [(predKey p, positions meta p) | p <- preds]
          nonEmpty = Map.filter (not . Set.null) meta'
       in if nonEmpty == meta then meta else go nonEmpty
    positions meta p =
      Set.fromList
        [ (i, n)
        | cl <- IM.elems (predClauses p),
          let hs = headArgs cl,
          (i, Var v) <- zip [0 ..] hs,
          (g, _) <- dominated (clauseBody cl),
          n <- usesAt meta v g
        ]
    usesAt meta v g = case g of
      Var u | u == v -> [0]
      Compound "call" (Var u : extra) | u == v -> [length extra]
      Compound "phrase" (Var u : _) | u == v -> [2]
      _ -> case (functorOf g, g) of
        (Just k, Compound _ as) ->
          [n | (j, n) <- Set.toList (Map.findWithDefault Set.empty k meta), j < length as, as !! j == Var v]
        _ -> []

-- ─── Size-change graphs ──────────────────────────────────────────────────────

-- | Arcs from caller positions to callee positions: (i, j, strict). A strict
-- arc means the callee's argument j is a proper subterm of the caller's
-- argument i; a non-strict arc means it is equal.
type Arcs = Set (Int, Int, Bool)

data SCG = SCG
  { scgFrom :: PredKey,
    scgTo :: PredKey,
    scgArcs :: Arcs,
    -- | The first call of the path this graph summarises, for reports.
    scgCall :: (PredKey, Call)
  }

-- | The size-change graph of a call, given the caller positions that are
-- ground at this call, and the callee positions that are ground as a result.
structuralGraph :: Deps -> Set Int -> Call -> [Maybe Term] -> (Arcs, Set Int)
structuralGraph deps rigid c args = (arcs, groundOut)
  where
    hs = callHead c
    ground = groundVars deps rigid hs (callBefore c)
    groundOut = Set.fromList [j | (j, Just a) <- zip [0 ..] args, all (`Set.member` ground) (termVarIds a)]
    arcs =
      Set.fromList
        [ (4*i, 4*j, strict)
        | (i, h) <- zip [0 ..] hs,
          Set.member i rigid,
          let (equal, smaller) = relatives h (callBefore c),
          (j, Just a) <- zip [0 ..] args,
          strict <- [True | Set.member a smaller] ++ [False | Set.member a equal, not (Set.member a smaller)]
        ]

-- | Arguments ground after a successful call when all the others were
-- ground at the call ('groundDependencies').
type RawDeps = Map PredKey [Bool]
data Deps = Deps
  { depsStrength :: Strength,
    depsRaw :: RawDeps,
    depsModes :: Map PredKey [([Int], [Int])]
  }

-- | What the verdicts are for; see the module header.
data Strength = ForTabling | ForReports deriving (Eq, Show)

-- | The fixpoint of a round that recomputes every predicate's value from the
-- values of the round before: the same rounds, and so the same answer, as
--
-- > fixed old = let next = Map.mapWithKey (\k _ -> step old k) old
-- >              in if next == old then old else fixed next
--
-- Intent: the relations below were each computed that way, and every round
-- verified every predicate of the program again, though after the first
-- round only a few had anything new to look at. On examples/breadboard.infera
-- that was more than half of a @check@. A predicate's value in a round
-- depends only on its own value and on the values of the predicates its
-- clause bodies name, so one whose inputs did not change in the last round
-- keeps its value, and is not computed again. Nothing else about the rounds
-- changes, which matters because what 'ForTabling' proves is frozen.
--
-- @lookups@ gives, for a predicate, every key its step may look up, itself
-- excepted ('mentioned' is a safe over-estimate).
changedRounds :: Eq v => (PredKey -> Set PredKey) -> (Map PredKey v -> PredKey -> v) -> Map PredKey v -> Map PredKey v
changedRounds lookups step start = go start (Map.keys start)
  where
    readers = Map.fromListWith (++) [(d, [k]) | k <- Map.keys start, d <- Set.toList (lookups k), Map.member d start, d /= k]
    go old due = case [(k, v) | k <- due, let v = step old k, Map.lookup k old /= Just v] of
      [] -> old
      changes ->
        go (foldl' (\m (k, v) -> Map.insert k v m) old changes)
           (Set.toList (Set.fromList (concat [k : Map.findWithDefault [] k readers | (k, _) <- changes])))

-- | Every name and arity that occurs anywhere in a predicate's clause
-- bodies, at any depth: more than the goals its clauses can run, and so at
-- least every predicate whose relations a step over its clauses looks up.
mentioned :: Pred -> Set PredKey
mentioned q = Set.fromList (concatMap inside (concatMap clauseBody (IM.elems (predClauses q))))
  where
    inside t = case t of
      Compound f as -> (f, length as) : concatMap inside as
      Atom f -> [(f, 0)]
      _ -> []

mentionedBy :: [Pred] -> PredKey -> Set PredKey
mentionedBy ps = \k -> Map.findWithDefault Set.empty k table
  where table = Map.fromList [(predKey q, mentioned q) | q <- ps]

-- Successful-answer groundness, independently verified for each singleton
-- input mode. Greatest fixpoint is induction on finite successful derivations;
-- it makes no claim that the callee terminates.
modeDependencies :: Strength -> (String -> Int -> Maybe Det) -> RawDeps -> Program -> Deps
modeDependencies strength builtin raw p = Deps strength ds (changedRounds (mentionedBy ps) step initial)
  where
    ds = Map.filterWithKey (\(n,a) _ -> builtin n a == Nothing) raw
    ps = [q | q <- programPreds p, builtin (fst(predKey q)) (snd(predKey q)) == Nothing, not (predIsDynamic p q), not (IM.null (predClauses q))]
    positions q = [0 .. snd (predKey q)-1]
    modes q = nub ([[]] ++ [[i] | i <- positions q] ++ [positions q])
    initial = Map.fromList [(predKey q, [(ins, positions q) | ins <- modes q]) | q <- ps]
    paths = Map.fromList [(predKey q, [(headArgs cl, goals) | cl <- IM.elems (predClauses q), goals <- successPaths (clauseBody cl)]) | q <- ps]
    step old k = [(ins, filter (verified (groundAtEnd old k ins)) outs) | (ins,outs) <- Map.findWithDefault [] k old]
    -- What each successful path leaves ground, given the inputs. It is the
    -- same for every output that is tested against it, so it is worked out
    -- once for the inputs and not once for each output.
    groundAtEnd old k ins = [(hs, close goals (groundVars (Deps strength ds old) (Set.fromList ins) hs goals)) | (hs, goals) <- Map.findWithDefault [] k paths]
    verified ends out = all (\(hs, ground) -> out < length hs && all (`Set.member` ground) (termVarIds (hs!!out))) ends
    close goals g = let next = aliases goals g in if next==g then g else close goals next
    aliases goals g = foldl' (\known t -> case t of
      Compound "unify" [x,y]
        | all (`Set.member` known) (termVarIds x) -> Set.union known (Set.fromList (termVarIds y))
        | all (`Set.member` known) (termVarIds y) -> Set.union known (Set.fromList (termVarIds x))
      _ -> known) g goals

-- | Variables certainly ground at the call: those of ground head arguments,
-- closed in order under the unifications, evaluations and calls that ran
-- before it. A call grounds argument j when its other arguments were ground
-- and the callee's dependencies say j follows from them.
groundVars :: Deps -> Set Int -> [Term] -> [Term] -> Set VarId
groundVars deps rigid hs before = foldl' (groundStep deps) (headVars rigid hs) before

headVars :: Set Int -> [Term] -> Set VarId
headVars rigid hs = Set.fromList (concat [termVarIds h | (i, h) <- zip [0 ..] hs, Set.member i rigid])

-- | The ground variables after one more goal has succeeded.
groundStep :: Deps -> Set VarId -> Term -> Set VarId
groundStep (Deps strength deps modes) = step
  where
    groundIn g t = all (`Set.member` g) (termVarIds t)
    step g goal = case goal of
      Compound "," [a, b] | strength == ForReports -> step (step g a) b
      Compound "unify" [a, b]
        | groundIn g a -> Set.union g (Set.fromList (termVarIds b))
        | groundIn g b -> Set.union g (Set.fromList (termVarIds a))
      Compound "is" [v, e] | groundIn g e -> Set.union g (Set.fromList (termVarIds v))
      Compound "findall" [template,inner,out]
        | groundIn (step g inner) template -> Set.union g (Set.fromList(termVarIds out))
      Compound "is_int" [a] -> Set.union g (Set.fromList(termVarIds a))
      Compound f as | f `elem` ["str_chars","str_num","str_atom","str_length","char_code","gt","gte","lt","lte","std_native_between"] ->
        Set.union g (Set.fromList(concatMap termVarIds as))
      Compound f as ->
        let ds=Map.findWithDefault [] (f,length as) deps
            dependencyOutputs=[j | (j,True)<-zip[0..]ds, and[groundIn g b | (i,b)<-zip[0..]as,i/=j]]
            modeOutputs=concat [outs | (ins,outs)<-Map.findWithDefault [] (f,length as) modes,
                                 all(\i->i<length as && groundIn g(as!!i))ins]
        in Set.union g(Set.fromList(concat[termVarIds(as!!j) | j<-dependencyOutputs++modeOutputs,j<length as]))
      _ -> g

-- ─── Closed lists ────────────────────────────────────────────────────────────

-- | A term is closed when its list spine does not end in an unbound variable:
-- @[X, Y]@ and @foo@ are closed, @[X | Xs]@ is closed when @Xs@ is. Binding
-- variables cannot change the length of a closed list, so list-length descent
-- needs no more than this, where term-size descent needs a ground term.
spineClosed :: Set VarId -> Term -> Bool
spineClosed closed = all (`Set.member` closed) . spineEnd

-- | The variable a list spine ends in, if any.
spineEnd :: Term -> [VarId]
spineEnd t = case t of
  Var v -> [v]
  Compound "cons" [_, xs] -> spineEnd xs
  _ -> []

-- | Stands for a solution collector that 'dominated' does not report as a
-- goal: its result is a closed list, and nothing else is known.
closedMark :: String
closedMark = "$closed"

-- | For every predicate, input positions and the positions that are closed
-- after success when those inputs were closed at the call.
type Spines = Map PredKey [([Int], [Int])]

-- | Variables whose lists are certainly closed at the call. Groundness is
-- carried along goal by goal, because a guarantee may only use what was known
-- before the goal that gives it.
closedVars :: Deps -> Spines -> Set Int -> Set Int -> [Term] -> [Term] -> Set VarId
closedVars deps spines ground closed hs before = known
  where
    (_, known) = foldl' step (g0, Set.union g0 (Set.fromList (concat [spineEnd h | (i, h) <- zip [0 ..] hs, Set.member i closed]))) before
    g0 = headVars ground hs
    step (g, c) goal = let g' = groundStep deps g goal in (g', Set.union g' (closedStep spines c goal))

closedStep :: Spines -> Set VarId -> Term -> Set VarId
closedStep spines c goal = case goal of
  Compound "," [a, b] -> closedStep spines (closedStep spines c a) b
  Compound "unify" [a, b]
    | spineClosed c a -> add [b]
    | spineClosed c b -> add [a]
  Compound f as -> add [as !! j | j <- builtinLists (f, length as) ++ promised f as, j < length as]
  _ -> c
  where
    add ts = Set.union c (Set.fromList (concatMap spineEnd ts))
    promised f as = concat
      [ outs
      | (ins, outs) <- Map.findWithDefault [] (f, length as) spines,
        all (\i -> i < length as && spineClosed c (as !! i)) ins
      ]

-- | Arguments that a builtin leaves holding a closed list when it succeeds.
builtinLists :: PredKey -> [Int]
builtinLists k = case k of
  ("findall", 3) -> [2]
  ("bagof", 3) -> [2]
  ("setof", 3) -> [2]
  ("std_native_bagof", 3) -> [2]
  ("std_native_setof", 3) -> [2]
  ("std_native_msort", 2) -> [0, 1]
  ("std_native_sort", 2) -> [0, 1]
  ("std_native_sort_by", 4) -> [2, 3]
  ("str_chars", 2) -> [1]
  ("str_lines", 2) -> [1]
  ("term_variables", 2) -> [1]
  ("univ", 2) -> [1]
  (f, 1) | f == closedMark -> [0]
  _ -> []

-- | Verified like 'modeDependencies': start from every candidate and delete
-- those some successful clause path does not justify, which is induction on
-- finite derivations and says nothing about the callee's termination.
spineRelations :: (String -> Int -> Maybe Det) -> Deps -> Program -> Spines
spineRelations builtin deps p = changedRounds (mentionedBy ps) step initial
  where
    ps = [q | q <- programPreds p, uncurry builtin (predKey q) == Nothing, not (predIsDynamic p q), not (IM.null (predClauses q))]
    positions q = [0 .. snd (predKey q) - 1]
    initial = Map.fromList
      [ (predKey q, [(ins, filter (`notElem` ins) (positions q)) | ins <- [[]] ++ subsetsOf 1 (positions q) ++ subsetsOf 2 (positions q)])
      | q <- ps
      ]
    paths = Map.fromList [(predKey q, [(headArgs cl, path) | cl <- IM.elems (predClauses q), path <- collectorPaths (clauseBody cl)]) | q <- ps]
    step old k = [(ins, filter (verified (closedAtEnd old k ins)) outs) | (ins, outs) <- Map.findWithDefault [] k old]
    -- As in 'modeDependencies': once for the inputs, not once for each output.
    closedAtEnd old k ins = [(hs, settle path (closedVars deps old Set.empty (Set.fromList ins) hs path)) | (hs, path) <- Map.findWithDefault [] k paths]
    verified ends out = all (\(hs, closed) -> out < length hs && spineClosed closed (hs !! out)) ends
    -- An alias made before its other side was closed still holds afterwards.
    settle path c =
      let c' = foldl' (closedStep Map.empty) c [g | g@(Compound "unify" _) <- path]
       in if c' == c then c else settle path c'

-- | Terms equal to a head argument, and terms that are proper subterms of
-- it, following the unifications that ran before the call.
relatives :: Term -> [Term] -> (Set Term, Set Term)
relatives h = foldl' step (Set.singleton h, Set.fromList (properSubterms h))
  where
    step (eq, sm) goal = case goal of
      Compound "unify" [a, b] -> pair (pair (eq, sm) a b) b a
      _ -> (eq, sm)
    pair (eq, sm) a b
      | Set.member a eq = (Set.insert b eq, Set.union sm (Set.fromList (properSubterms b)))
      | Set.member a sm = (eq, Set.insert b (Set.union sm (Set.fromList (properSubterms b))))
      | otherwise = (eq, sm)

properSubterms :: Term -> [Term]
properSubterms t = case t of
  Compound _ as -> concatMap (\a -> a : properSubterms a) as
  _ -> []

compose :: SCG -> SCG -> SCG
compose g1 g2 = SCG (scgFrom g1) (scgTo g2) arcs (scgCall g1)
  where
    -- A path through any strict arc is strict; keep one arc per pair.
    arcs =
      Set.fromList
        [ (i, k, s)
        | ((i, k), s) <-
            Map.toList
              ( Map.fromListWith
                  (||)
                  [ ((i, k), s1 || s2)
                  | (i, j, s1) <- Set.toList (scgArcs g1),
                    (j', k, s2) <- Set.toList (scgArcs g2),
                    j == j'
                  ]
              )
        ]

-- | Closure of a set of graphs under composition, keyed by (from, to, arcs).
closure :: [SCG] -> Maybe (Map (PredKey, PredKey, Arcs) SCG)
closure base = grow initial (Map.elems initial)
  where
    key g = (scgFrom g, scgTo g, scgArcs g)
    initial = Map.fromListWith (\_ old -> old) [(key g, g) | g <- base]
    grow known [] = Just known
    grow known _ | Map.size known > 4096 = Nothing
    grow known (g : pending) =
      let new =
            [ h
            | b <- base,
              scgTo g == scgFrom b,
              let h = compose g b,
              not (Map.member (key h) known)
            ]
          known' = foldl' (\m h -> Map.insertWith (\_ old -> old) (key h) h m) known new
       in grow known' (pending ++ new)

-- | A failing idempotent graph from the predicate to itself, if any.
violation :: PredKey -> Map (PredKey, PredKey, Arcs) SCG -> Maybe SCG
violation k gs =
  case [ g
       | g <- Map.elems gs,
         scgFrom g == k,
         scgTo g == k,
         scgArcs (compose g g) == scgArcs g,
         not (any (\(i, j, s) -> s && i == j) (Set.toList (scgArcs g)))
       ] of
    (g : _) -> Just g
    [] -> Nothing

-- ─── Verdicts ────────────────────────────────────────────────────────────────

-- | The kind of entry condition a proof attempt assumes of its positions.
data Entry = GroundEntry | IntegerEntry | ListEntry deriving (Eq)

-- | What succeeding calls leave ground and closed, for every predicate of a
-- program: the part of the analysis that the verdicts and the call-site
-- report ('callSites') both need.
--
-- Intent: each of the two computed it for itself, and it is most of the
-- cost of either, so a @check@ paid for it twice.
data Grounding = Grounding Deps Spines

grounding :: Strength -> (String -> Int -> Maybe Det) -> RawDeps -> Program -> Grounding
grounding strength builtin raw prog = Grounding deps (spineRelations builtin deps prog)
  where deps = modeDependencies strength builtin raw prog

verdictsWith :: Strength -> (String -> Int -> Maybe Det) -> RawDeps -> Program -> Map PredKey Verdict
verdictsWith strength builtin raw prog = verdictsUsing (grounding strength builtin raw prog) builtin prog

-- | 'verdictsWith', given the program's 'grounding'.
verdictsUsing :: Grounding -> (String -> Int -> Maybe Det) -> Program -> Map PredKey Verdict
verdictsUsing (Grounding deps spines) builtin prog = foldl' component Map.empty sccs
  where
    strength = depsStrength deps
    reports = strength == ForReports
    meta = metaPositions prog
    domains = finiteDomainRelations builtin prog
    sizes = Map.filterWithKey (\(n,a) _->builtin n a==Nothing) (sizeRelations builtin prog)
    preds = [p | p <- programPreds prog, not (IM.null (predClauses p))]
    callsOf = Map.fromList [(predKey p, concat [clauseCalls prog meta ci cl | (ci,cl)<-zip [1..] (IM.elems(predClauses p))]) | p<-preds]
    calls k = Map.findWithDefault [] k callsOf
    edges k = nub [t | Call{callTarget=CallUser t _}<-calls k,Map.member t callsOf]
    sccs = stronglyConnComp [(predKey p,predKey p,edges(predKey p)) | p<-preds]
    component known scc =
      let ks=case scc of AcyclicSCC k->[k]; CyclicSCC xs->xs
          group=Set.fromList ks
          cyclic k=k `elem` edges k || length ks>1
          values=[(k,finish known group k (cyclic k)) | k<-ks]
      in Map.union (Map.fromList values) known
    finish known group k recursive
      | Just p<-lookupPred k prog, predIsDynamic prog p = Unproven "its clauses can change at run time"
      | Just p<-lookupPred k prog, FlagIo `elem` effectiveFlags prog p = Reactive
      | (c:_)<-[c | m<-Set.toList group,c<-calls m,CallOpaque<-[callTarget c]] =
          Unproven ("clause "++show(callClause c)++" of `"++showPredKey k++"` calls a goal built at run time, which could call back")
      | otherwise =
          let allPositions=[0..snd k-1]
              parameter=any (\m->any (\c->case callTarget c of CallParameter->True; _->False) (calls m)) (Set.toList group)
              hooks=any (isSuffixOf ".attr_unify_hook" . fst . predKey) preds
              attempt kind positions = prove known group k (Set.fromList positions) kind
              candidates = nub ([[]] ++ [[i] | i<-allPositions] ++ subsetsOf 2 allPositions ++ subsetsOf 3 allPositions ++ [allPositions])
              minimal kind start = foldl' (\found s -> if any (\a->all (`elem` s) a) found then found else case attempt kind s of Right ()->found++[s]; _->found) start candidates
              structural=minimal GroundEntry []
              integers=drop (length structural) (minimal IntegerEntry structural)
              found=structural++integers
              lists=if reports && structural/=[[]] then minimal ListEntry [] else []
              proof=Proof (map(map(+1))found) (parameter || hooks) (replicate (length structural) [] ++ map (map(+1)) integers) (map(map(+1))lists)
                (if null integers then "subterm/list-length size-change descent" else "structural/integer/guard-difference size-change descent")
              table=finiteTable builtin prog group
          in case found of
            _:_ | not recursive && found==[[]] && not parameter && not hooks -> NotRecursive
                | otherwise -> Total proof
            [] | not (null lists) -> Total proof
               | recursive && table -> TotalByTable
               | otherwise -> case attempt GroundEntry allPositions of Left why->Unproven why; Right ()->Unproven "I found no entry mode with a finite measure"
    prove known group entry entrySet kind = do
      let numeric=kind==IntegerEntry
          entryRigid=if kind==ListEntry then Set.empty else entrySet
      if numeric && any (\cl->any (\i->i<length(headArgs cl) && case headArgs cl!!i of Var _->False; IntLit _->False; _->True) (Set.toList entryRigid))
             (maybe [] (IM.elems . predClauses) (lookupPred entry prog))
        then Left "the integer measure needs a head argument that can be an integer" else Right ()
      let rigid=groundFixpoint group entry entryRigid
          ints=if numeric then integerFixpoint group entry entryRigid else Map.empty
          closed=if reports then closedFixpoint rigid group entry entrySet else Map.empty
          closedIn m=Map.findWithDefault Set.empty m closed
          usable t node=all (`Set.member` Map.findWithDefault Set.empty t rigid) positions
            || isLengthNode (snd t) node && all (`Set.member` closedIn t) positions
            where positions=nodePositions (snd t) node
          graphs=[SCG m t (Set.filter (\(_,node,_)->usable t node) (Set.union arcs (lengthArcs sizes (closedIn m) c args))) (m,c)
            | m<-Set.toList group,c<-calls m,CallUser t args<-[callTarget c],Set.member t group,
              let (arcs,_)=callGraph sizes (predEvalArgs <$> lookupPred t prog) deps
                    (Map.findWithDefault Set.empty m rigid) (Map.findWithDefault Set.empty m ints) c args]
          failures=[(m,c,why) | m<-Set.toList group,c<-calls m,why<-outside known group rigid ints closed m c]
      case failures of
        (m,c,why):_->Left ("the call `"++show(callGoal c)++"` in clause "++show(callClause c)++" of `"++showPredKey m++"` blocks the proof: "++why)
        []->pure ()
      completed<-maybe (Left "the size-change analysis ran out of its budget, so I have no proof") Right (closure graphs)
      case [g | m<-Set.toList group,Just g<-[violation m completed]] of
        []->Right ()
        g:_->let (m,c)=scgCall g in Left ("no argument of the call `"++show(callGoal c)++"` in clause "++show(callClause c)++" of `"++showPredKey m++"` certainly gets smaller; an integer that counts down needs a lower/upper guard before the call")
    outside known group rigid ints closed m c = case callTarget c of
      CallOpaque->["it calls a closure I can't see"]
      CallParameter->[]
      CallUser t args | Set.member t group->[]
        | otherwise ->
          let ground=groundVars deps (Map.findWithDefault Set.empty m rigid) (callHead c) (callBefore c)
              integer=integerVars (Map.findWithDefault Set.empty m ints) (callHead c) (callBefore c)
              closedHere=closedVars deps spines (Map.findWithDefault Set.empty m rigid) (Map.findWithDefault Set.empty m closed) (callHead c) (callBefore c)
              valid proof=any (all (closedArgument closedHere args . subtract 1)) (proofLists proof) || any (\(positions,ip)->all (groundArgument ground args . subtract 1) positions && all (integerArgument integer args . subtract 1) ip) (zip(proofConditions proof)(proofIntegers proof))
          in case if builtin (fst t) (snd t) /= Nothing then Nothing else Map.lookup t known of
            Just NotRecursive->[]
            Just TotalByTable->[]
            Just(Total p) | valid p->[]
            Just(Reactive)->["reactive io call"]
            Just _->["`"++showPredKey t++"` is not proven to terminate in this mode"]
            Nothing | fst t == "label", Just value <- if null args then Nothing else last args,
                      all (`Set.member` domainVars domains ground (callBefore c)) (termVarIds (expand False (callBefore c) value)) -> []
                    | builtin (fst t) (snd t) /= Nothing -> builtinFailure t ground integer args
                    | t==("length",2) -> ["length requires a bound list or bound integer length" | not(groundArgument ground args 0 || integerArgument integer args 1)]
                    | otherwise->["`"++showPredKey t++"` has no definition"]
    groundFixpoint group entry seed = fixIncoming group entry seed (\rigid c args -> snd(structuralGraph deps rigid c args))
    closedFixpoint rigid group entry seed = go (Map.fromList[(m,if m==entry then seed else Set.fromList[0..snd m-1]) | m<-Set.toList group])
      where
        go r = let incoming=Map.fromListWith Set.intersection[(t,out m (Map.findWithDefault Set.empty m r) c args) | m<-Set.toList group,c<-calls m,CallUser t args<-[callTarget c],Set.member t group]
                   next=Map.mapWithKey(\m vs->maybe vs (Set.intersection vs)(Map.lookup m incoming)) r
               in if next==r then r else go next
        out m cs c args = let known=closedVars deps spines (Map.findWithDefault Set.empty m rigid) cs (callHead c) (callBefore c)
                          in Set.fromList[j | j<-[0..length args-1],closedArgument known args j]
    integerFixpoint group entry seed = fixIncoming group entry seed (\rigid c args -> Set.fromList[j | (j,a)<-zip[0..]args,maybe False (\term -> numericActual (case callTarget c of CallUser t _->predEvalArgs <$> lookupPred t prog; _->Nothing) j term && integerTerm(integerVars rigid(callHead c)(callBefore c)) term) a])
    fixIncoming group entry seed out = go (Map.fromList[(m,if m==entry then seed else Set.fromList[0..snd m-1]) | m<-Set.toList group])
      where
        go r = let incoming=Map.fromListWith Set.intersection[(t,out (Map.findWithDefault Set.empty m r) c args) | m<-Set.toList group,c<-calls m,CallUser t args<-[callTarget c],Set.member t group]
                   next=Map.mapWithKey(\m vs->maybe vs (Set.intersection vs)(Map.lookup m incoming)) r
               in if next==r then r else go next

hasMeasure :: Verdict -> Bool
hasMeasure(Total _)=True
hasMeasure NotRecursive=True
hasMeasure _=False

groundArgument :: Set VarId -> [Maybe Term] -> Int -> Bool
groundArgument ground args i = i<length args && maybe False (all (`Set.member` ground) . termVarIds) (args!!i)
closedArgument :: Set VarId -> [Maybe Term] -> Int -> Bool
closedArgument closed args i = i<length args && maybe False (spineClosed closed) (args!!i)
integerArgument :: Set VarId -> [Maybe Term] -> Int -> Bool
integerArgument ints args i = i<length args && maybe False (integerTerm ints) (args!!i)

builtinFailure :: PredKey -> Set VarId -> Set VarId -> [Maybe Term] -> [String]
builtinFailure (name,_) ground ints args
  | name `elem` ["repeat"] = ["unbounded builtin generator"]
  | name `elem` ["std_native_between","between"] = ["between needs bound integer limits" | not(integerArgument ints args 0 && integerArgument ints args 1)]
  | name == "label" = ["labeling needs a finite CLP domain that I can verify"]
  | name `elem` ["std_native_bagof","std_native_setof","aggregate_all"] = ["collection requires a statically total goal"]
  | name `elem` ["call","phrase","put_attr","coroutine.freeze","coroutine.when"] = ["it calls a closure or attribute hook I can't see"]
  | otherwise = []

subsetsOf :: Int -> [a] -> [[a]]
subsetsOf 0 _ = [[]]
subsetsOf _ [] = []
subsetsOf n (x : xs) = map (x :) (subsetsOf (n - 1) xs) ++ subsetsOf n xs


-- ─── Verified norms and callee relations ────────────────────────────────────

data Norm = TermSize | ListLength deriving (Eq,Ord,Show)
data Expr = Expr !Integer (Map VarId Integer) deriving (Eq,Ord,Show)
plus :: Expr -> Expr -> Expr
plus (Expr a x) (Expr b y)=Expr(a+b)(Map.filter(/=0)(Map.unionWith(+) x y))
scale :: Integer -> Expr -> Expr
scale n(Expr c xs)=Expr(n*c)(Map.filter(/=0)(Map.map(*n)xs))
minus :: Expr -> Expr -> Expr
minus a b=plus a(scale (-1)b)
constant :: Integer -> Expr
constant n=Expr n Map.empty
variable :: VarId -> Expr
variable v=Expr 0(Map.singleton v 1)

-- Only dominating equalities/evaluations are substituted. A cyclic equation
-- is not an assignment and never causes the analysis itself to recurse.
expand :: Bool -> [Term] -> Term -> Term
expand arithmetic before = go Set.empty
  where
    bindings=Map.fromListWith(\_ old->old)
      (concatMap binding before)
    binding(Compound "unify" [Var v,t]) | t/=Var v=[(v,t)]
    binding(Compound "unify" [t,Var v]) | t/=Var v=[(v,t)]
    binding(Compound "is" [Var v,t]) | arithmetic=[(v,t)]
    binding _=[]
    go seen(Var v) | not(Set.member v seen),Just t<-Map.lookup v bindings=go(Set.insert v seen)t
    go seen(Compound f xs)=Compound f(map(go seen)xs)
    go _ t=t

norm :: Norm -> Term -> Expr
norm _ (Var v)=variable v
norm ListLength (Compound "cons" [_,xs])=plus(constant 1)(norm ListLength xs)
norm ListLength _=constant 0
norm TermSize (Compound f xs)=foldl' plus (constant 1)(map(norm TermSize)xs)
norm TermSize _=constant 1
linear :: Term -> Maybe Expr
linear(IntLit n)=Just(constant n)
linear(Var v)=Just(variable v)
linear(Compound "plus"[a,b])=plus <$> linear a <*> linear b
linear(Compound "minus"[a,b])=minus <$> linear a <*> linear b
linear(Compound "neg"[a])=scale (-1) <$> linear a
linear(Compound "mul"[IntLit n,a])=scale n <$> linear a
linear(Compound "mul"[a,IntLit n])=scale n <$> linear a
linear _=Nothing

nonnegative :: Norm -> Expr -> Maybe Bool
nonnegative kind (Expr c vs)
  | all(>=0)(Map.elems vs), lower>=0 = Just(lower>0)
  | otherwise=Nothing
  where lower=c+if kind==TermSize then sum(Map.elems vs) else 0

-- | Size relations closed under transitivity: (a, b, strict) says that a is
-- at least b, or larger. Closing them is the costly part of a comparison, so
-- all comparisons at one point of a clause have to share one 'Bounds'.
newtype Bounds = Bounds [(Expr,Expr,Bool)]

compareNorm :: Norm -> Bounds -> Expr -> Expr -> Maybe Bool
compareNorm kind (Bounds closed) source target =
  case nonnegative kind(minus source target) of
    Just answer->Just answer
    Nothing->case [strict || extra | (a,b,strict)<-closed,
                     Just extra<-[nonnegative kind(minus(minus source a)(minus target b))]] of
      []->Nothing
      xs->Just(or xs)

-- | Relations of more than 512 pairs are left as they were one step before.
-- Which proofs are found depends on that, and tabling on the proofs, so the
-- steps are part of the behaviour. Expressions are numbered to compare fast.
closeBounds :: [(Expr,Expr,Bool)] -> Bounds
closeBounds []=Bounds []
closeBounds edges=Bounds[(name a,name b,s) | (a,row)<-IM.toList(close initial),(b,s)<-IM.toList row]
  where
    names=Map.fromList(zip(Set.toList(Set.fromList(concat[[a,b] | (a,b,_)<-edges])))[0..])
    name=(IM.!)(IM.fromList[(i,e) | (e,i)<-Map.toList names])
    initial=IM.fromListWith(IM.unionWith(||))[(names Map.! a,IM.singleton(names Map.! b)s) | (a,b,s)<-edges]
    close known=
      let step row=IM.unionsWith(||)(row:[if s then True <$ onward else onward | (b,s)<-IM.toList row,Just onward<-[IM.lookup b known]])
          next=IM.map step known
      in if next==known || sum(map IM.size(IM.elems next))>512 then known else close next

-- Each relation is verified for every successful clause path. Starting from
-- all candidates and deleting failures is induction on finite derivations;
-- no termination assumption about the recursive callee is used here.
type Relations = Map PredKey (Set (Int,Int,Norm,Bool))
sizeRelations :: (String -> Int -> Maybe Det) -> Program -> Relations
sizeRelations builtin p=changedRounds (mentionedBy ps) step start
  where
    ps=[q | q<-programPreds p,builtin(fst(predKey q))(snd(predKey q))==Nothing]
    initial=Map.fromList[(predKey q,Set.fromList[(i,j,k,s) | i<-[0..snd(predKey q)-1],j<-[0..snd(predKey q)-1],i/=j,k<-[TermSize,ListLength],s<-[False,True]]) | q<-ps,not(predIsDynamic p q)]
    -- A dynamic predicate has no candidates. It is a key all the same, as
    -- it was after the first round when every round rebuilt the whole map.
    start=Map.union initial (Map.fromList[(predKey q,Set.empty) | q<-ps])
    byKey=Map.fromList[(predKey q,q) | q<-ps]
    step old k=let holds=valid old (byKey Map.! k) in Set.filter holds(Map.findWithDefault Set.empty k old)
    -- What a path knows is computed once, for all candidates of the predicate.
    valid old q=
      let known=[(length(headArgs cl),paths TermSize,paths ListLength)
                 | cl<-IM.elems(predClauses q),
                   let paths kind=[(bounds old kind path,map(norm kind . expand False path)(headArgs cl)) | path<-successPaths(clauseBody cl)]]
          -- A candidate and its strict twin ask for the same comparisons,
          -- so the answers are kept by position pair and norm. The list is
          -- lazy: a candidate still stops at its first failing path.
          compared=Map.fromList[((i,j,kind),concat[if i<n && j<n
                       then [compareNorm kind facts(sizes!!i)(sizes!!j) | (facts,sizes)<-(case kind of TermSize->terms; ListLength->lengths)]
                       else [Nothing] | (n,terms,lengths)<-known])
                     | (i,j,kind)<-Set.toList(Set.map (\(i,j,kind,_)->(i,j,kind)) (Map.findWithDefault Set.empty(predKey q)old))]
      in \(i,j,kind,strict)->all (\answer->case answer of Just s->not strict || s; Nothing->False)
           (Map.findWithDefault [Nothing] (i,j,kind) compared)

successPaths :: [Term] -> [[Term]]
successPaths = pathsWith (const [])

-- | 'successPaths' that keep the goals collecting solutions into a list.
collectorPaths :: [Term] -> [[Term]]
collectorPaths = pathsWith (\g->case g of
  Compound "findall" _->[g]
  Compound f [_,_,out] | f `elem` ["bagof","setof","std_native_bagof","std_native_setof"]->[Compound closedMark [out]]
  _->[])

pathsWith :: (Term -> [Term]) -> [Term] -> [[Term]]
pathsWith opaque = conjunction
  where
    conjunction = foldl' (\paths g->[a++b | a<-paths,b<-one g]) [[]]
    one(Compound ","[a,b])=conjunction[a,b]
    one(Compound ";"[Compound "->"[c,t],e])=conjunction[c,t]++conjunction[e]
    one(Compound ";"[a,b])=conjunction[a]++conjunction[b]
    one(Compound "->"[c,t])=conjunction[c,t]
    one(Compound "once"[a])=conjunction[a]
    one g@(Compound f _) | f `elem` ["not","forall","findall","bagof","setof","std_native_bagof","std_native_setof","minimize"]=[opaque g]
    one g=[[g]]

bounds :: Relations -> Norm -> [Term] -> Bounds
bounds relations kind path=closeBounds
  [(norm kind(expand False path(as!!i)),norm kind(expand False path(as!!j)),s)
   | Compound name as<-path,(i,j,k,s)<-Set.toList(Map.findWithDefault Set.empty(name,length as)relations),k==kind,i<length as,j<length as]

pairs :: Int -> [(Int,Int)]
pairs n=[(i,j) | i<-[0..n-1],j<-[i+1..n-1]]
nodePositions :: Int -> Int -> [Int]
nodePositions arity node
  | node<4*arity=[node `div` 4]
  | index<length(pairs arity)=let(i,j)=pairs arity!!index in [i,j]
  | otherwise=[]
  where index=(node-4*arity) `div` 4

callGraph :: Relations -> Maybe [Bool] -> Deps -> Set Int -> Set Int -> Call -> [Maybe Term] -> (Arcs,Set Int)
callGraph relations evaluated deps rigid integer c args=(Set.unions[old,ordinary,sums,numeric,differences,elements],groundOut)
  where
    hs=callHead c
    n=length hs
    target=length args
    before=callBefore c
    sizeFacts=bounds relations TermSize before
    lengthFacts=bounds relations ListLength before
    facts kind=case kind of TermSize->sizeFacts; ListLength->lengthFacts
    (old,groundOut)=structuralGraph deps rigid c args
    ordinary=Set.fromList[(4*i+tag,4*j+tag,s) | (i,h)<-zip[0..]hs,Set.member i rigid,(j,Just a)<-zip[0..]args,(kind,tag)<-[(TermSize,0),(ListLength,1)],
      Just s<-[compareNorm kind(facts kind)(norm kind(expand False before h))(norm kind(expand False before a))]]
    sums=Set.fromList[(4*n+4*ix+tag,4*target+4*jx+tag,s) |
      (ix,(i,j))<-zip[0..](pairs n),all (`Set.member` rigid)[i,j],
      (jx,(a,b))<-zip[0..](pairs target),target<=6 || (i,j)==(a,b),
      Just x<-[args!!a],Just y<-[args!!b],(kind,tag)<-[(ListLength,0),(TermSize,1)],
      let normed t=norm kind(expand False before t),
      Just s<-[compareNorm kind(facts kind)(plus(normed(hs!!i))(normed(hs!!j)))(plus(normed x)(normed y))]]
    ivars=integerVars integer hs before
    isInteger t=integerTerm ivars t
    actual j t=case t of Var _->True; IntLit _->True; _->maybe False (\xs->j<length xs && xs!!j) evaluated
    numeric=Set.fromList[(4*i+tag,4*j+tag,s) | (i,h)<-zip[0..]hs,Set.member i integer,
      (j,Just a)<-zip[0..]args,actual j a,isInteger(expand True before a),
      Just x<-[linear(expand True before h)],Just y<-[linear(expand True before a)],
      (direction,tag)<-[(1,2),(-1,3)],Just s<-[numericArc before (scale direction x)(scale direction y)]]
    differences=Set.fromList[(4*n+4*ix+tag,4*target+4*jx+tag,s) |
      (ix,(i,j))<-zip[0..](pairs n),all (`Set.member` integer)[i,j],
      (jx,(a,b))<-zip[0..](pairs target),target<=6 || (i,j)==(a,b),
      Just x<-[args!!a],Just y<-[args!!b],actual a x,actual b y,
      isInteger(expand True before x),isInteger(expand True before y),
      Just hi<-[linear(expand True before(hs!!j))],Just lo<-[linear(expand True before(hs!!i))],
      Just hi'<-[linear(expand True before y)],Just lo'<-[linear(expand True before x)],
      (direction,tag)<-[(1,2),(-1,3)],
      Just s<-[numericArc before(scale direction(minus hi lo))(scale direction(minus hi' lo'))]]
    elements=Set.fromList[(4*i,4*j,True) | (i,h)<-zip[0..]hs,Set.member i rigid,(j,Just(Compound "$element"[list]))<-zip[0..]args,
      let(eq,sm)=relatives h before,Set.member list eq || Set.member list sm]

-- | Whether a size-change node measures list length, alone or summed over a
-- pair of arguments; the tags are the ones 'callGraph' gives.
isLengthNode :: Int -> Int -> Bool
isLengthNode arity node
  | node < 4 * arity = node `mod` 4 == 1
  | otherwise = (node - 4 * arity) `mod` 4 == 0

-- | The list-length arcs of a call from arguments that are only closed.
lengthArcs :: Relations -> Set Int -> Call -> [Maybe Term] -> Arcs
lengthArcs relations closed c args
  | Set.null closed = Set.empty
  | otherwise = Set.fromList (single ++ paired)
  where
    n = length (callHead c)
    before = callBefore c
    size t = norm ListLength (expand False before t)
    sources = [(i, size h) | (i, h) <- zip [0 ..] (callHead c), Set.member i closed]
    targets = [(j, size a) | (j, Just a) <- zip [0 ..] args]
    known = bounds relations ListLength before
    single = [(4*i+1, 4*j+1, s) | (i, x) <- sources, (j, y) <- targets, Just s <- [compareNorm ListLength known x y]]
    paired =
      [ (4*n+4*ix, 4*length args+4*jx, s)
      | (ix, (i, j)) <- zip [0 ..] (pairs n), Just x <- [lookup i sources], Just x' <- [lookup j sources],
        (jx, (a, b)) <- zip [0 ..] (pairs (length args)), length args <= 6 || (i, j) == (a, b),
        Just y <- [lookup a targets], Just y' <- [lookup b targets],
        Just s <- [compareNorm ListLength known (plus x x') (plus y y')]
      ]

numericArc :: [Term] -> Expr -> Expr -> Maybe Bool
numericArc before source target=case minus source target of
  Expr delta vs | Map.null vs,delta>=0 ->Just(delta>0 && bounded)
  _->Nothing
  where
    bounded=any guards before
    guards (Compound op [a,b]) | op `elem` ["gt","gte","lt","lte"] =
      case (linear(expand True before a),linear(expand True before b)) of
        (Just x,Just y)->let lower=if op `elem` ["gt","gte"] then minus x y else minus y x
                        in case minus source lower of Expr _ vs->Map.null vs
        _->False
    guards _=False

integerTerm :: Set VarId -> Term -> Bool
integerTerm _ (IntLit _)=True
integerTerm vars(Var v)=Set.member v vars
integerTerm vars(Compound f xs) | f `elem` ["plus","minus","mul","div","mod","neg","abs","min","max"] = all(integerTerm vars)xs
integerTerm _ _=False
integerVars :: Set Int -> [Term] -> [Term] -> Set VarId
integerVars rigid hs=foldl' step initial
  where
    initial=Set.fromList(concat[termVarIds h | (i,h)<-zip[0..]hs,Set.member i rigid])
    step known(Compound "is"[Var v,e]) | integerTerm known e=Set.insert v known
    step known(Compound "is_int"[Var v])=Set.insert v known
    step known(Compound "unify"[a,b]) | integerTerm known a=Set.union known(Set.fromList(termVarIds b))
                                         | integerTerm known b=Set.union known(Set.fromList(termVarIds a))
    step known _=known

-- Statically verified correspondence between a closure's extra parameters
-- and the meta-predicate's head. Element roles are inferred from cons heads,
-- not from the name maplist (which a user may shadow).
metaArguments :: Program -> PredKey -> Int -> [Term] -> Int -> [Maybe Term]
metaArguments p key closurePosition supplied count=case lookupPred key p of
  Nothing->replicate count Nothing
  Just q ->
    let observations=[(headArgs cl,extra) | cl<-IM.elems(predClauses q),closurePosition<length(headArgs cl),
          Var v<-[headArgs cl!!closurePosition],(Compound "call"(Var u:extra),_)<-dominated(clauseBody cl),v==u,length extra==count]
        role hs value=case [(j,False) | (j,x)<-zip[0..]hs,x==value] ++
                          [(j,True) | (j,Compound "cons"[x,_])<-zip[0..]hs,x==value] of
          first:_->Just first
          _->Nothing
        directOnly=all (\cl -> case drop closurePosition (headArgs cl) of
          Var v:_ -> all (\(g,_) -> case g of
            Compound "call" (Var u:_) | u==v -> True
            Compound name xs | (name,length xs)==key,closurePosition<length xs,xs!!closurePosition==Var v -> True
            _ -> v `notElem` termVarIds g) (dominated(clauseBody cl))
          _ -> True) (IM.elems(predClauses q))
        preserved (j,_) = all (\cl -> all (\(g,before) -> case g of
          Compound name xs | (name,length xs)==key,j<length xs,j<length(headArgs cl) ->
            let (equal,smaller)=relatives(headArgs cl!!j)before
            in Set.member(xs!!j)equal || Set.member(xs!!j)smaller
          _ -> True) (dominated(clauseBody cl))) (IM.elems(predClauses q))
        at i=case [role hs(xs!!i) | (hs,xs)<-observations,directOnly] of
          Just r:rs | all(==Just r)rs,preserved r,let(j,element)=r,j<length supplied -> Just(if element then Compound "$element"[supplied!!j] else supplied!!j)
          _->Nothing
    in map at [0..count-1]

-- Finite-domain tabling is a syntactic Datalog proof. Calls may only use
-- constants or variables, facts are ground, and each head variable must be
-- range-restricted by a positive finite relation in every successful branch.
finiteTable :: (String -> Int -> Maybe Det) -> Program -> Set PredKey -> Bool
finiteTable builtin p group=go Set.empty(Set.toList group)
  where
    atomArg(Compound _ _)=False
    atomArg _=True
    go _ []=True
    go seen(k:ks) | Set.member k seen=go seen ks
    go seen(k:ks)=case lookupPred k p of
      Nothing->False
      Just q | predIsDynamic p q || not(predPure q) || FlagNoTable `elem` effectiveFlags p q && predRecursive q ->False
      Just q | predRecursive q && not(progTableDefault p || FlagTable `elem` effectiveFlags p q)->False
      Just q ->
        let clauses=IM.elems(predClauses q)
            hs cl=headArgs cl
            safe cl=all atomArg(hs cl) && if null(clauseBody cl) then null(concatMap termVarIds(hs cl))
                    else all (\path->all allowed path && all (`elem` concatMap termVarIds path) (concatMap termVarIds(hs cl))) (successPaths(clauseBody cl))
            bounded (Compound f [IntLit _,IntLit _,value]) | f `elem` ["between","std_native_between"] = atomArg value &&
              (f=="std_native_between" || not(isJust(lookupPred(f,3)p)))
            bounded (Compound "unify" [x,y]) = atomArg x && atomArg y && (null(termVarIds x) || null(termVarIds y))
            bounded _ = False
            allowed t=bounded t || case t of
              Compound f as->all atomArg as && builtin f (length as)==Nothing && isJust(lookupPred(f,length as)p)
              Atom f->builtin f 0==Nothing && isJust(lookupPred(f,0)p)
              _->False
            deps'=[target | cl<-clauses,path<-successPaths(clauseBody cl),g<-path,not(bounded g),Just target<-[functorOf g]]
        in not(null clauses) && all safe clauses && go(Set.insert k seen)(deps'++ks)

-- ─── Source-grounded call-site modes ────────────────────────────────────────
data CallSite = CallSite
  { siteCaller :: PredKey, siteClause :: Int, siteGoal :: Term,
    siteCallee :: Maybe PredKey, siteCovered :: Bool, siteReason :: String }
  deriving(Eq,Show)

callSites :: (String -> Int -> Maybe Det) -> RawDeps -> Program -> Map PredKey Verdict -> [CallSite]
callSites builtin raw p = callSitesUsing (grounding ForReports builtin raw p) p

-- | 'callSites', given a 'grounding' for reports. The grounding may be that
-- of the program without some of its predicates, as long as no clause calls
-- one of those: a predicate's relations depend only on its own clauses and
-- on the predicates they name, and the call sites of a predicate look up
-- its callees' relations, never its own.
callSitesUsing :: Grounding -> Program -> Map PredKey Verdict -> [CallSite]
callSitesUsing (Grounding deps spines) p found=
  [CallSite (predKey pred) (callClause c) (callGoal c) (target c) covered why |
   pred<-programPreds p,(ci,cl)<-zip[1..](IM.elems(predClauses pred)),c<-clauseCalls p(metaPositions p)ci cl,
   let (covered,why)=check pred c]
  where
    target c=case callTarget c of CallUser k _->Just k; _->Nothing
    check pred c=case callTarget c of
      CallUser k args->case Map.lookup k found of
        Just(Total proof)->
          let declared=Set.fromList[i | i<-[0..snd(predKey pred)-1],not(null(predDecls pred)),all(\s->i<length(sigArgs s) && argMode(sigArgs s!!i)==ModeIn)(predDecls pred)]
              declaredInts=Set.fromList[i | i<-Set.toList declared,all(\s->argSort(sigArgs s!!i)==SInt)(predDecls pred)]
              modes=case Map.lookup(predKey pred)found of
                Just(Total own)->[(ps,ns,[]) | (ps,ns)<-zip(proofConditions own)(proofIntegers own)] ++ [([],[],ls) | ls<-proofLists own]
                _->[([],[],[])]
              coveredMode (positions,ip,ls)=
                let rigid=Set.union declared(Set.fromList(map(subtract 1)positions))
                    integers=Set.union declaredInts(Set.fromList(map(subtract 1)ip))
                    ground=groundVars deps rigid(callHead c)(callBefore c)
                    ints=integerVars integers(callHead c)(callBefore c)
                    closed=closedVars deps spines rigid(Set.fromList(map(subtract 1)ls))(callHead c)(callBefore c)
                in any(all(closedArgument closed args . subtract 1))(proofLists proof) || any(\(ps,ns)->all(groundArgument ground args . subtract 1)ps && all(integerArgument ints args . subtract 1)ns)(zip(proofConditions proof)(proofIntegers proof))
          in (all coveredMode modes,renderVerdict(Total proof))
        Just(Unproven why)->(False,why)
        _->(True,"")
      CallOpaque->(False,"it calls a closure I can't see")
      CallParameter->(True,"conditional on a total closure")

numericActual :: Maybe [Bool] -> Int -> Term -> Bool
numericActual _ _ (Var _)=True
numericActual _ _ (IntLit _)=True
numericActual flags j _=maybe False (\xs->j<length xs && xs!!j) flags

calledPredicates :: Program -> Map PredKey [PredKey]
calledPredicates p = Map.fromList [(predKey q,nub [k | (ci,cl)<-zip[1..](IM.elems(predClauses q)),c<-clauseCalls p(metaPositions p)ci cl,CallUser k _<-[callTarget c]]) | q<-programPreds p]

-- Every variable of a finite-domain argument ranges over finitely many
-- integers. This is distinct from groundness: CLP variables remain unbound.
type Domains = Map PredKey (Set Int)
finiteDomainRelations :: (String -> Int -> Maybe Det) -> Program -> Domains
finiteDomainRelations builtin p = fixed initial
  where
    ps=[q | q<-programPreds p,builtin(fst(predKey q))(snd(predKey q))==Nothing,not(predIsDynamic p q),not(IM.null(predClauses q))]
    initial=Map.fromList[(predKey q,Set.fromList[0..snd(predKey q)-1]) | q<-ps]
    fixed old=let next=Map.fromList[(predKey q,Set.filter (valid old q) (Map.findWithDefault Set.empty(predKey q)old)) | q<-ps]
              in if next==old then old else fixed next
    valid old q i=all (\cl->all (\path->i<length(headArgs cl) &&
      all (`Set.member` domainVars old Set.empty path) (termVarIds(expand False path(headArgs cl!!i))))
      (successPaths(clauseBody cl))) (IM.elems(predClauses q))

domainVars :: Domains -> Set VarId -> [Term] -> Set VarId
domainVars relations initial path=foldl' step initial path
  where
    vars t=Set.fromList(termVarIds(expand False path t))
    step known(Compound "in" [value,Compound "range" [IntLit _,IntLit _]])=Set.union known(vars value)
    step known(Compound name args)=Set.union known(Set.unions[vars(args!!i) |
      i<-Set.toList(Map.findWithDefault Set.empty(name,length args)relations),i<length args])
    step known _=known
