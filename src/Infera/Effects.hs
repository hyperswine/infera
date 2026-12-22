-- | The single registry shared by checking and the effect runner.
module Infera.Effects (effectKeys, isEffect, effectViolations, clauseEffectViolations, surfaceEffectIn, pureQueryMessage) where
import Infera.Syntax
import Infera.Program
import Infera.Error (showPredKey)
import qualified Data.IntMap.Strict as IM
import qualified Data.Set as Set

-- Arities include the hidden world pair.
effectKeys :: [(String,Int)]
effectKeys = [("open",5),("close",3),("say",3),("say",4),("say_to",4),("say_to",5),
  ("write",5),("write_bytes",5),("read_line",4),("read_chars",5),("read_bytes",5),
  ("phrase_from",4),("phrase_from_file",4),("accept",4),("wait",5),("send_to",6),("recv_from",5),
  ("getenv",4),("now",3),("monotonic",3),("sleep",3),("random_seed",3),
  ("list_dir",4),("stat",4),("remove",4),("rename",5),("make_dir",4),("halt",3),
  ("handle_address",4)]
-- | A goal written in surface syntax (without the world pair) that performs
-- an effect or calls an io predicate.
surfaceEffectIn :: Program -> Term -> Bool
surfaceEffectIn p t=case t of
  Compound name xs | (name,length xs+2) `elem` effectKeys -> True
  Compound name xs | name `elem` [",",";","->"] ->any (surfaceEffectIn p) xs
  _->case functorOf t of
    Just(name,n)->nameHasFlag p name FlagIo && maybe False(const True)(lookupPred(name,n+2)p)
    _->False

pureQueryMessage :: String
pureQueryMessage = "I can't run this effect here because queries are pure. Use `infera run` with an io predicate or `:do` in the REPL."

isEffect :: Term -> Bool
isEffect t = maybe False (`Set.member` effectKeySet) (functorOf t)

effectKeySet :: Set.Set (String,Int)
effectKeySet = Set.fromList effectKeys

-- Check explicit world use and provable effects in nondeterministic contexts.
-- Runtime checks remain authoritative for dynamic calls and aliasing.
effectViolations :: Program -> [(PredKey,String)]
effectViolations p =
  [ (predKey pred, msg)
  | pred <- programPreds p,
    cl <- IM.elems (predClauses pred),
    (_, msg) <- clauseEffectViolations p pred cl
  ]

-- | Effect violations for one clause, paired with the offending goal when one
-- can be pinpointed.
clauseEffectViolations :: Program -> Pred -> Clause -> [(Maybe Term, String)]
clauseEffectViolations p pred cl =
  [ (Just g, "I found an IO effect in `" ++ showPredKey (predKey pred)
      ++ "`, which isn't declared `io`. Add `" ++ fst (predKey pred)
      ++ " : io.` and write its clauses with `->`.")
  | not (io pred), g <- take 1 (concatMap findEffect (clauseBody cl)) ]
  ++ [ (Just g, "I can't run an IO effect inside `" ++ scope
        ++ "`, because it backtracks or collects answers. Move the effect outside `"
        ++ scope ++ "` so it runs once on the linear world chain.")
     | (g, scope) <- take 1 (concatMap findForbidden (clauseBody cl)) ]
  ++ [ (Nothing, linearityMessage)
     | io pred, not (linear cl) ]
  where
    io q = FlagIo `elem` effectiveFlags p q
    effect t = isEffect t || case functorOf t >>= (`lookupPred` p) of
      Just q -> io q
      _ -> False
    contains t = effect t || case t of Compound _ xs -> any contains xs; _ -> False
    findEffect t
      | effect t = [t]
      | Compound f [a, b] <- t, f `elem` [",", ";", "->"] = findEffect a ++ findEffect b
      | Compound _ xs <- t = concatMap findEffect xs
      | otherwise = []
    collectingScopes = ["findall","bagof","setof","not","forall","minimize","delimited.reset","delimited.shift","delimited.run","reset","shift"]
    findForbidden t = case t of
      Compound f xs | f `elem` collectingScopes, any contains xs -> [(t, f)]
      Compound f [a, b] | f `elem` [",", ";", "->"] -> findForbidden a ++ findForbidden b
      Compound _ xs -> concatMap findForbidden xs
      _ -> []
    linearityMessage = case clauseHead cl of
      Compound _ hs | length hs >= 2 ->
        "I couldn't verify that the world values in `" ++ showPredKey (predKey pred)
          ++ "` form one linear chain. Write `io` clauses with `->` (for example `"
          ++ fst (predKey pred) ++ " ... -> ... .`) or pass the world variables through each effect in order."
      _ ->
        "I expected `" ++ showPredKey (predKey pred)
          ++ "` to thread an input and output world, because it is declared `io`. Write its clauses with `->` so the world pair is added automatically."
    -- The DCG translator guarantees this for ordinary grammar syntax. Check
    -- manually written io clauses too, without inferring from variable names.
    linear cl' = case clauseHead cl' of
      Compound _ hs | length hs >= 2 ->
        case paths (hs !! (length hs-2)) [] (clauseBody cl') of
          Nothing -> False
          Just ends -> all (\(end,pairs)->canonical pairs end == canonical pairs (last hs)) ends
      _ -> False
    canonical pairs (Var v)=Var(root pairs v)
    canonical _ t=t
    root pairs v = minimum (closure [v])
      where closure seen = let next=seen ++ [b | (a,b)<-pairs,a `elem` seen,b `notElem` seen]
                                         ++ [a | (a,b)<-pairs,b `elem` seen,a `notElem` seen]
                           in if length next==length seen then seen else closure next
    paths current pairs [] = Just [(current,pairs)]
    paths current pairs (g:gs) = case g of
      Compound "," [a,b] -> paths current pairs (a:b:gs)
      Compound ";" [Compound "->" [c,t],e] | not(contains c) -> do
        conditions<-paths current pairs [c]
        yes<-concat <$> mapM (\(w,ps)->paths w ps [t]) conditions
        no<-paths current pairs [e]
        concat <$> mapM (\(w,ps)->paths w ps gs) (yes++no)
      Compound "->" [c,t] | not(contains c) -> paths current pairs (c:t:gs)
      Compound ";" [a,b] | not(contains g) -> do
        left<-paths current pairs [a]; right<-paths current pairs [b]
        concat <$> mapM (\(w,ps)->paths w ps gs) (left++right)
      Compound "unify" [Var a,Var b] -> paths current ((a,b):pairs) gs
      Compound _ xs | effect g, length xs >= 2 ->
        let a=canonical pairs (xs !! (length xs-2)); b=canonical pairs(last xs)
        in if a == canonical pairs current && a /= b then paths b pairs gs else Nothing
      _ | contains g -> Nothing
        | otherwise -> paths current pairs gs
