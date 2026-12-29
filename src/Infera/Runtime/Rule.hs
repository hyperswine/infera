{-# LANGUAGE BangPatterns #-}

-- | The clauses of io predicates as the runtime runs them.
module Infera.Runtime.Rule
  ( Rule (..),
    rules,
    matches,
    unmatched,
  )
where

import Control.Monad (guard)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl', mapAccumL)
import qualified Data.Map.Lazy as Map
import Data.Maybe (mapMaybe)
import qualified Data.Set as Set
import Infera.Effects (isEffect)
import Infera.Error (showPredKey)
import Infera.Program
import Infera.Runtime.State (Unified (..), end, unifyWithin, weigh)
import Infera.Syntax
import Infera.Trace
import Infera.Unify

data Rule = Rule
  { -- | The arguments of the head. Variables are @0 .. ruleVars - 1@.
    ruleHead :: [Term],
    ruleBody :: [Term],
    ruleVars :: !Int,
    -- | How much text it has: what entering it adds to a state, apart from
    -- what its goals compute.
    ruleSize :: !Int,
    -- | Different for every clause of the program.
    ruleNumber :: !Int,
    -- | @NAME/N at FILE:LINE:COLUMN@
    rulePlace :: String,
    -- | Its variables as the source named them; empty when unknown.
    ruleNames :: [(String, VarId)]
  }

-- | The clauses of every predicate, each prepared when it is first called.
rules :: Program -> Map.Map PredKey [Rule]
rules prog = Map.fromList (go 0 (programPreds prog))
  where
    io = ioNames prog
    go _ [] = []
    go !n (p : rest) =
      let clauses = IM.elems (predClauses p)
       in (predKey p, zipWith3 (rule p) [n ..] [0 ..] clauses) : go (n + length clauses) rest
    rule p number ordinal clause =
      Rule
        { ruleHead = arguments (clauseHead clause),
          ruleBody = handOver io clause,
          ruleVars = clauseNVars clause,
          ruleSize = clauseNVars clause + weigh (clauseHead clause) + sum (map weigh (clauseBody clause)),
          ruleNumber = number,
          rulePlace =
            -- The name as the source wrote it: an io predicate's world
            -- pair is added by the compiler and is not part of its arity.
            showPredKey (let (name, arity) = predKey p in if Set.member name io then (name, arity - 2) else (name, arity))
              ++ maybe "" ((" at " ++) . renderSourceSpan . sourceClauseSpan) (lookupClauseSource (progSources prog) (predKey p) ordinal),
          ruleNames = maybe [] sourceNames (lookupClauseSource (progSources prog) (predKey p) ordinal)
        }

arguments :: Term -> [Term]
arguments t = case t of
  Compound _ ts -> ts
  _ -> []

-- | Grammar translation ends each arm of a conditional with @S1 = S@: the
-- world after the arm is the world that the goals after the conditional read.
-- Here the last effect or io call of the arm leaves its world in @S@ itself.
-- Nothing is then left to do after it, so a loop that calls itself at the end
-- of an arm needs no stack.
--
-- This is the same program only for a variable that no other goal knows and
-- that the arm uses for nothing but its output world.
handOver :: Set.Set String -> Clause -> [Term]
handOver io clause = snd (mapAccumL goal (occurrences (clauseHead clause : clauseBody clause)) (clauseBody clause))
  where
    -- With how often each variable occurs in the clause as it is by then.
    goal uses t = case t of
      Compound "," [arm, Compound "unify" [Var x, Var y]]
        | (a, b, n) : _ <- mapMaybe (handed uses arm) [(x, y), (y, x)] ->
            goal (IM.insertWith (+) b (n - 1) (IM.delete a uses)) (put a b arm)
      Compound f ts@[_, _] | control f -> Compound f <$> mapAccumL goal uses ts
      _ -> (uses, t)

    handed uses arm (a, b) = do
      let inside = occurrences [arm]
      n <- IM.lookup a inside
      guard (a /= b && IM.notMember b inside && IM.lookup a uses == Just (n + 1) && worldsLeft a arm == n)
      Just (a, b, n)
    occurrences ts = IM.fromListWith (+) [(v, 1 :: Int) | v <- concatMap termVarIds ts]
    put a b t = case t of
      Var v | v == a -> Var b
      Compound f ts -> Compound f (map (put a b) ts)
      _ -> t

    -- How often this variable is the world that a goal leaves.
    worldsLeft a t = case t of
      Compound f [x, y] | control f -> worldsLeft a x + worldsLeft a y
      Compound "unify" [_, Var v] | v == a -> 1
      _ | Just (_, Var v) <- worldPair t, v == a, performs t -> 1 :: Int
      _ -> 0
    performs t = case t of
      Compound "call" _ | Just (Var v, _) <- worldPair t -> IS.member v worlds
      Compound f _ -> isEffect t || Set.member f io
      _ -> False

    -- The variables that stand for a world, found in the order of the goals.
    worlds = foldl' meet (maybe IS.empty (known . fst) (worldPair (clauseHead clause))) (clauseBody clause)
      where known t = IS.fromList [v | Var v <- [t]]
    meet found t = case t of
      Compound f [x, y] | control f -> meet (meet found x) y
      Compound "unify" [Var v, Var w] | IS.member v found -> IS.insert w found
      _ | Just (Var v, Var w) <- worldPair t, IS.member v found -> IS.insert w found
      _ -> found

    worldPair t = case reverse (arguments t) of
      after : before : _ -> Just (before, after)
      _ -> Nothing
    control f = f == "," || f == ";" || f == "->"

-- | Match a head, whose variable @i@ is new and has the number @base + i@,
-- with the arguments of a call. Only the structure counts: constraints and
-- attributes on the variables bound here are up to the caller. Where that
-- takes a unification of more than @most@ steps, it is a goal that is left to
-- do before the clause's own.
matches :: Int -> Int -> Subst -> [Term] -> [Term] -> Maybe (Subst, [Term])
matches most base s0 heads args
  | length heads == length args = go s0 [] (zip heads args)
  | otherwise = Nothing
  where
    -- A variable of the head takes its value on first sight. No value can
    -- contain it yet, so there is no cycle to look for. What would put new
    -- variables into old ones is left until all of these are done.
    go s late [] = finish s [] (reverse late)
    go s late ((h, a) : rest) = case h of
      Var i
        | IM.member v s -> go s ((h, a) : late) rest
        | otherwise -> go (IM.insert v (end s a) s) late rest
        where
          v = base + i
      Compound f hs -> case walk s a of
        Compound g as | f == g, length hs == length as -> go s late (zip hs as ++ rest)
        Var _ -> go s ((h, a) : late) rest
        _ -> Nothing
      _ -> case walk s a of
        Var w -> go (IM.insert w h s) late rest
        t | t == h -> go s late rest
        _ -> Nothing

    finish s left late = case late of
      [] -> Just (s, reverse left)
      (h, a) : rest -> case unifyWithin most s (renameTerm base h) a of
        Unified _ s' -> finish s' left rest
        Different -> Nothing
        Unfinished -> finish s (Compound "$match" [h, renameTerm (negate base) a] : left) rest

-- | The unification that 'matches' has left to do, if this goal is one.
unmatched :: Term -> Maybe Term
unmatched t = case t of
  Compound "$match" sides -> Just (Compound "unify" sides)
  _ -> Nothing
