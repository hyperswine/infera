{-# LANGUAGE BangPatterns #-}

-- | What an io program carries from goal to goal: its bindings, with the
-- constraints, attributes and dynamic facts that go with them.
--
-- An io program can run for days and binds variables all the while, so
-- nothing here keeps a binding only because it was made once. A search is
-- given the part of the state that its goals reach and hands back values for
-- the variables it was asked about; 'restrict' drops what no pending goal
-- reaches any more.
module Infera.Runtime.State
  ( State,
    substitution,
    applied,
    walkS,
    brief,
    end,
    Unified (..),
    unifyWithin,
    weigh,
    unwatched,
    waking,
    concerns,
    undisturbed,
    alone,
    beside,

    -- * Pure searches
    Outcome (..),
    Naming (..),
    ask,
    outward,
    conclude,
    extend,

    -- * Dropping bindings
    restrict,
  )
where

import qualified Data.IntMap.Lazy as Lazy
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl')
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Infera.CLP
import qualified Infera.Core as Core
import qualified Infera.Engine.Types as R
import Infera.Error (SolveError)
import Infera.Program (Program)
import Infera.Syntax
import Infera.Unify (Subst, walk)

type State = R.SolverState

substitution :: State -> Subst
substitution = stSubst . R.ssStore

-- ─── TERMS ───────────────────────────────────────────────────────────────────

-- | Replace variables, strictly: the result does not hold on to what it was
-- made from. A part with nothing to replace is returned as it is, so what
-- terms share stays shared.
replace :: (VarId -> Maybe Term) -> Term -> Term
replace value term
  | any' [term] = fromMaybe term (go term)
  | otherwise = term
  where
    -- Most large terms have nothing to replace. Finding that out takes no
    -- stack, however long a list is.
    any' [] = False
    any' (t : rest) = case t of
      Var v | Just _ <- value v -> True
      Compound _ ts -> any' (ts ++ rest)
      _ -> any' rest
    go t = case t of
      Var v -> value v
      Compound name ts -> case list ts of
        Nothing -> Nothing
        Just ts' -> Just (Compound name ts')
      _ -> Nothing
    list [] = Nothing
    list (t : ts) = case go t of
      Nothing -> case list ts of
        Nothing -> Nothing
        Just ts' -> Just (t : ts')
      Just !t' -> case list ts of
        Nothing -> Just (t' : ts)
        Just ts' -> Just (t' : ts')

-- | A term with every binding applied.
applied :: Subst -> Term -> Term
applied s = replace $ \v -> case IM.lookup v s of
  Nothing -> Nothing
  Just t -> Just (applied s t)

walkS :: State -> Term -> Term
walkS = applied . substitution

-- | A term with the values of its variables, for a message. A long value is
-- left out: it says less than the name of its variable.
brief :: State -> Term -> Term
brief st = replace $ \v -> if short 100 [Var v] then Just (applied s (Var v)) else Nothing
  where
    s = substitution st
    short :: Int -> [Term] -> Bool
    short n terms
      | n < 0 = False
      | otherwise = case terms of
          [] -> True
          Var v : rest | Just t <- IM.lookup v s -> short n (t : rest)
          Compound _ ts : rest -> short (n - 1) (ts ++ rest)
          StrLit text : rest -> short (n - 1 - length (take 100 text)) rest
          _ : rest -> short (n - 1) rest

-- | The end of a chain of variables: what it is bound to if that is a
-- constant, otherwise the last variable. Naming a structure by its variable
-- keeps one copy of it, however many variables stand for it.
end :: Subst -> Term -> Term
end s t = case t of
  Var v -> case IM.lookup v s of
    Nothing -> t
    Just (Compound _ _) -> t
    Just t' -> end s t'
  _ -> t

-- | What came of unifying two terms.
data Unified
  = -- | With so many steps left.
    Unified !Int !Subst
  | Different
  | -- | Not known: it takes more steps than there were.
    Unfinished

-- | Unify two terms in no more than so many steps. That no variable is bound
-- to a term that contains it takes a look at all of the term.
unifyWithin :: Int -> Subst -> Term -> Term -> Unified
unifyWithin most s0 a0 b0 = go most s0 [(a0, b0)]
  where
    go !n !s pairs = case pairs of
      [] -> Unified n s
      _ | n <= 0 -> Unfinished
      (a, b) : rest -> case (walk s a, walk s b) of
        (Var v, Var w)
          | v == w -> go (n - 1) s rest
          | v > w -> go (n - 1) (IM.insert v (Var w) s) rest
          | otherwise -> go (n - 1) (IM.insert w (Var v) s) rest
        (Var v, _) -> bind v b
        (_, Var v) -> bind v a
        (Compound f xs, Compound g ys)
          | f == g && length xs == length ys -> go (n - 1) s (zip xs ys ++ rest)
          | otherwise -> Different
        (x, y)
          | x == y -> go (n - 1) s rest
          | otherwise -> Different
        where
          bind v t = case without (n - 1) v [t] of
            Unified k _ -> go k (IM.insert v (end s t) s) rest
            other -> other
          without !k v ts = case ts of
            [] -> Unified k s
            _ | k <= 0 -> Unfinished
            t : others -> case walk s t of
              Var w | w == v -> Different
              Compound _ xs -> without (k - 1) v (xs ++ others)
              _ -> without (k - 1) v others

-- | The size of a term. It computes the text in it on the way: text that
-- has not been computed yet can hold on to all that it is computed from.
weigh :: Term -> Int
weigh term = go 0 [term]
  where
    go !n [] = n
    go !n (t : rest) = case t of
      Compound _ ts -> go (n + 1) (ts ++ rest)
      StrLit text -> characters (n + 1) text rest
      _ -> go (n + 1) rest
    characters !n [] rest = go n rest
    characters !n (c : cs) rest = c `seq` characters (n + 1) cs rest

-- | What terms reach through a substitution.
data Reach = Reach
  { -- | the bindings on the way, with chains of variables cut short
    near :: !Subst,
    -- | variables without a binding, the last one met first
    loose :: [VarId],
    steps :: !Int
  }

-- | Follow terms through a substitution, or give up after this many steps.
reach :: Int -> Subst -> [Term] -> Maybe Reach
reach most s = go 0 IM.empty IS.empty []
  where
    go !n !kept !met free terms
      | n > most = Nothing
      | otherwise = case terms of
          [] -> Just (Reach kept free n)
          Compound _ ts : rest -> go (n + 1) kept met free (ts ++ rest)
          Var v : rest
            | IS.member v met -> go (n + 1) kept met free rest
            | otherwise ->
                let met' = IS.insert v met
                 in case IM.lookup v s of
                      Nothing -> go (n + 1) kept met' (v : free) rest
                      Just t ->
                        let !t' = end s t
                         in go (n + 1) (IM.insert v t' kept) met' free (t' : rest)
          _ : rest -> go (n + 1) kept met free rest

-- ─── CONSTRAINTS AND ATTRIBUTES ──────────────────────────────────────────────

-- | No variable has a domain, a constraint or an attribute, so binding one
-- wakes nothing.
unwatched :: State -> Bool
unwatched st =
  let store = R.ssStore st
   in IM.null (stDomains store) && null (stConstraints store) && Map.null (R.ssAttributes st)

-- | A variable with attributes was bound or narrowed, and its goals have not
-- run yet.
waking :: State -> Bool
waking st =
  let store = R.ssStore st
   in not (null (stPendingAttrs store)) || not (IS.null (stNarrowedAttrs store))

-- | An unbound variable has a domain, a constraint or an attribute.
concerns :: State -> VarId -> Bool
concerns st v =
  IM.member v (stDomains store) || IM.member v (stDependencies store) || attributed
  where
    store = R.ssStore st
    attributed = case Map.lookupGE (v, "") (R.ssAttributes st) of
      Just ((w, _), _) -> v == w
      Nothing -> False

-- | These bindings, which extend those of the state, are of variables that no
-- constraint or attribute is about: they wake nothing.
undisturbed :: State -> Subst -> Bool
undisturbed st s = unwatched st || not (any bound (IS.toList (watchedVars st)))
  where
    bound v = IM.member v s && IM.notMember v (substitution st)

-- | The state without its constraints and attributes. Goals that reach no
-- variable which 'concerns' the state do the same from here, and what they do
-- goes 'beside' what was left out.
alone :: State -> State
alone st = st {R.ssStore = emptyStore {stSubst = substitution st}, R.ssAttributes = Map.empty}

-- | A state that came from the first one 'alone', with the constraints and
-- attributes of the first.
beside :: State -> State -> State
beside st later =
  later
    { R.ssStore = joinStores (R.ssStore st) (R.ssStore later),
      R.ssAttributes = Map.union (R.ssAttributes st) (R.ssAttributes later)
    }

-- | The variables that constraints, domains and attributes are about. Their
-- bindings matter even when no goal mentions them.
watchedVars :: State -> IS.IntSet
watchedVars st =
  IS.unions
    [ stWatched store,
      stAttrVars store,
      stDirtyVars store,
      stNarrowedAttrs store,
      IS.fromList (stPendingAttrs store)
    ]
  where
    store = trimmed st

-- | The store, watching no variable that it was only once about.
trimmed :: State -> Store
trimmed st =
  store
    { stWatched = IM.keysSet (stDomains store) `IS.union` IM.keysSet (stDependencies store),
      stAttrVars = IS.fromList (map fst (Map.keys (R.ssAttributes st)))
    }
  where
    store = R.ssStore st

-- | Forget all bindings that neither these terms nor the store can reach.
-- Gives up after this many steps; otherwise it says how many it took.
restrict :: Int -> [Term] -> State -> Maybe (State, Int)
restrict most roots st = do
  found <- reach most (substitution st) (roots ++ map Var (IS.toList (watchedVars st)) ++ Map.elems (R.ssAttributes st))
  pure (st {R.ssStore = (trimmed st) {stSubst = near found}}, steps found)

-- ─── PURE SEARCHES ───────────────────────────────────────────────────────────

-- | One item of a pure search. An answer says whether it is undefined in the
-- well-founded model, and gives the state that continues from it and the
-- size of what it added. Forcing the size computes all of it, and lets go
-- of the search.
data Outcome
  = Answer !Bool State Int
  | Failed SolveError
  | DepthLimit

-- | How a search numbers the variables it is given. Text shows an unbound
-- variable by its number, and terms are ordered by it.
data Naming
  = -- | in the order in which the goals mention them
    ByMention
  | -- | in the order in which the program made them
    ByAge

-- | Search for goals from a state. The search gets the variables that its
-- goals and the store reach, numbered from 0, and nothing else, so what it
-- costs does not depend on how long the program has run. It starts without
-- tables: they would grow with every new call, and an answer in one can rest
-- on dynamic facts that have changed since.
ask :: Program -> Naming -> State -> [Term] -> [Outcome]
ask program naming st goals = concatMap outcome (Core.solveGoals program inner (map inward goals))
  where
    s = substitution st
    simple = unwatched st
    watched = if simple then IS.empty else watchedVars st
    found =
      fromMaybe (error "Infera.Runtime.State: a limit on an unlimited walk") $
        reach maxBound s (goals ++ map Var (IS.toList watched) ++ Map.elems (R.ssAttributes st))
    -- Constraints are kept in the order that their variables have.
    names = case naming of
      ByMention | simple -> reverse (loose found)
      _ -> IS.toAscList (IS.union watched (IS.fromList (loose found)))
    n = length names
    number = IM.fromList (zip names [0 ..])
    name = IM.fromDistinctAscList (zip [0 ..] names)

    inward = replace $ \v -> case Lazy.lookup v resolved of
      Nothing -> Var <$> IM.lookup v number
      value -> value
    -- Each binding is applied once, however many terms reach it.
    resolved = Lazy.map inward (near found)
    inner =
      st
        { R.ssStore =
            if simple
              then emptyStore
              else
                (renameStore (number IM.!) (trimmed st))
                  { stSubst = IM.fromList [(number IM.! v, t) | v <- IS.toList watched, Just t <- [Lazy.lookup v resolved]]
                  },
          R.ssFresh = n,
          R.ssAttributes = Map.fromList [((number IM.! v, m), inward t) | ((v, m), t) <- Map.toList (R.ssAttributes st)],
          R.ssResidualGoals = [],
          R.ssTables = Map.empty
        }

    outcome item = case item of
      R.Found answer -> [let (st', size) = outward st name answer in Answer (R.ssUndefined answer) st' size]
      R.BranchError problem -> [Failed problem]
      R.BranchExhausted -> [DepthLimit]
      _ -> []

-- | The state that continues from an answer, and the size of what the answer
-- added. The search had numbered the variables of the state from 0, and was
-- given these. It numbered new ones after them.
outward :: State -> IM.IntMap VarId -> State -> (State, Int)
outward st name answer = (st', added new attributes store)
  where
    base = R.ssFresh st
    n = IM.size name
    inside = substitution answer
    outer i = IM.findWithDefault (base + i - n) i name
    out = replace $ \i -> case Lazy.lookup i values of
      Nothing -> let !v = outer i in Just (Var v)
      value -> value
    values = Lazy.map out inside
    still = not (unwatched answer)
    changed = [0 .. n - 1] ++ (if still then filter (>= n) (IS.toList (watchedVars answer)) else [])
    new = [(outer i, t) | i <- changed, Just t <- [Lazy.lookup i values]]
    attributes = Map.fromList [((outer v, m), out t) | ((v, m), t) <- Map.toList (R.ssAttributes answer)]
    store = if still then renameStore outer (trimmed answer) else emptyStore
    st' =
      answer
        { R.ssStore = store {stSubst = extend (substitution st) new},
          R.ssFresh = base + R.ssFresh answer - n,
          R.ssAttributes = attributes,
          R.ssResidualGoals = [],
          R.ssTables = Map.empty
        }

-- | What a parse adds to the state it started from: values for the variables
-- of its grammar, and what it did to the store. All else that the parse has
-- bound is dropped.
conclude :: State -> State -> [(VarId, Term)] -> (State, Int)
conclude st parsed values = (st', added new attributes store)
  where
    inside = substitution parsed
    still = not (unwatched parsed)
    -- Propagation can bind a variable that the grammar does not mention, and
    -- that can settle the last constraint.
    watched = IS.unions [watchedVars s | s <- [st, parsed], not (unwatched s)]
    new = [(v, applied inside (Var v)) | v <- IS.toList watched, IM.member v inside] ++ values
    attributes = Map.map (applied inside) (R.ssAttributes parsed)
    store = if still then trimmed parsed else emptyStore
    st' = parsed {R.ssStore = store {stSubst = extend (substitution st) new}, R.ssAttributes = attributes}

extend :: Subst -> [(VarId, Term)] -> Subst
extend = foldl' (\s (v, t) -> IM.insert v t s)

added :: [(VarId, Term)] -> Map.Map (VarId, String) Term -> Store -> Int
added new attributes store =
  foldl' (\size (_, t) -> size + 1 + weigh t) 0 new
    + foldl' (\size t -> size + 1 + weigh t) 0 attributes
    + IM.size (stConstraintMap store)
