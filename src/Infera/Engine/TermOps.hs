-- | Primitive operations on exported terms and immutable solver states.
-- This module has no resolver, continuation, trace policy or table scheduler.
module Infera.Engine.TermOps
  ( termOp, checked, callDynamic, pendingHooks )
where

import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl', nub)
import qualified Data.Map.Strict as Map
import Infera.Arith
import Infera.CLP
import Infera.Engine.Builtins (isProperList)
import Infera.Engine.Types
import Infera.Error
import Infera.Program
import Infera.Syntax
import qualified Infera.TermToolkit as Toolkit
import Infera.Unify

subst :: SolverState -> Subst
subst = stSubst . ssStore

checked :: SolverState -> Either SolveError (Maybe Store) -> Search
checked _ (Left err) = [BranchError err]
checked _ (Right Nothing) = []
checked st (Right (Just store)) = [Found st {ssStore = store}]


-- | Collect the wake queue once, in variable and module order. Each engine
-- decides when and how to run these goals.
pendingHooks :: Program -> SolverState -> (SolverState, [Term])
pendingHooks program st =
  let (pending, initial) = drainPendingAttrs (ssStore st)
      (narrowed, clean) = drainNarrowedAttrs initial
      collect (attrs, store, acc) v =
        case walk (stSubst store) (Var v) of
          Var w | w == v -> (attrs, store, acc)
          val ->
            let (entries, remaining) = takeVarAttrs v attrs
                hooks = [Compound (m ++ ".attr_unify_hook") [arg, val] | (m, arg) <- entries]
             in (remaining, unwatchAttrVar v store, hooks : acc)
      (remainingAttrs, final, reversed) =
        foldl' collect (ssAttributes st, clean, []) (IS.toAscList (IS.fromList pending))
      domains =
        [ Compound (m ++ ".domain_hook") [arg, Var v]
        | v <- IS.toAscList narrowed,
          walk (stSubst final) (Var v) == Var v,
          (m, arg) <- fst (takeVarAttrs v remainingAttrs),
          Just _ <- [lookupPred (m ++ ".domain_hook", 2) program]
        ]
   in (st {ssStore = final, ssAttributes = remainingAttrs}, concat (reverse reversed) ++ domains)

-- | Nothing leaves control and user predicates to the caller. Just [] is
-- a recognized primitive with no solutions.
termOp :: Program -> SolverState -> Term -> Maybe Search
termOp program st term =
  let store = ssStore st
      s = stSubst store
      toolkit = Toolkit.toolkit program (ssDynamic st) store (ssFresh st)
      convert (Left err) = BranchError err
      convert (Right (after, next)) = Found st {ssStore = after, ssFresh = next}
   in case term of
        Compound "put_attr" [variable,moduleName,value] -> Just $ case (walk s variable,walk s moduleName) of
          (_, Atom "clpz") -> [BranchError (UserError "clpz is a built-in read-only attribute module; use `in` and `#=` constraints instead of put_attr")]
          (Var v,Atom m) -> [Found st{ssStore=watchAttrVar v store, ssAttributes=Map.insert (v,m) value (ssAttributes st)}]
          (_,other) -> [BranchError(TypeError "unbound variable and attribute module atom" (deepWalk s other))]
        Compound "get_attr" [variable,moduleName,value] -> Just $ case (walk s variable,walk s moduleName) of
          (Var v,Atom "clpz") -> maybe [] (\d -> checked st (storeUnify store value (domainToTerm d))) (attributeDomain store v)
          (Var v,Atom m) -> maybe [] (\x->checked st(storeUnify store value x)) (Map.lookup(v,m)(ssAttributes st))
          _ -> []
        Compound "del_attr" [variable,moduleName] -> Just $ case (walk s variable,walk s moduleName) of
          (_, Atom "clpz") -> [BranchError (UserError "clpz is a built-in read-only attribute module; del_attr is not supported on clpz")]
          (Var v,Atom m) ->
            let attrs' = Map.delete (v,m) (ssAttributes st)
                store' = if hasVarAttrs v attrs' then store else unwatchAttrVar v store
             in [Found st{ssStore=store', ssAttributes=attrs'}]
          (_,other) -> [BranchError(TypeError "unbound variable and attribute module atom" (deepWalk s other))]
        Compound "clpz.attribute_goals" [variable,goals,tailGoals] -> Just $ case walk s variable of
          Var v | Just d <- domainOf store v ->
            checked st (storeUnify store goals (Compound "cons" [Compound "in" [Var v, domainToTerm d], tailGoals]))
          _ -> checked st (storeUnify store goals tailGoals)
        Compound "copy_term" [source,target] -> Just $ copyAttributed st source target
        Compound name [source,target] | name `elem` ["copy_term_nat", "$copy_plain"] ->
          map convert <$> toolkit (Compound "copy_term" [source,target])
        goal | Just result <- toolkit goal -> Just (map convert result)
        -- unification and comparison
        Compound "unify" [a, b] -> Just $ checked st (storeUnify store a b)
        Compound "equiv" [a, b] -> Just $
          if deepWalk s a == deepWalk s b then [Found st] else []
        Compound "neq" [a, b] -> Just $ checked st (addDiseq a b store)
        Compound "is" [lhs, rhs] -> Just $ case evalArithSafe s rhs of
          Left err -> [BranchError err]
          Right Nothing -> [BranchError (InstantiationError (deepWalk s rhs))]
          Right (Just v) -> checked st (storeUnify store lhs v)
        Compound "gt" [a, b] -> Just $ comparison (== GT) st a b
        Compound "lt" [a, b] -> Just $ comparison (== LT) st a b
        Compound "gte" [a, b] -> Just $ comparison (/= LT) st a b
        Compound "lte" [a, b] -> Just $ comparison (/= GT) st a b
        -- CLP(Z)
        Compound "int_eq" [a, b] -> Just $ checked st (addRelation RelEq a b store)
        Compound "fd_ne" [a, b] -> Just $ checked st (addRelation RelNe a b store)
        Compound "fd_le" [a, b] -> Just $ checked st (addRelation RelLe a b store)
        Compound "fd_lt" [a, b] -> Just $ checked st (addRelation RelLe (Compound "plus" [a, IntLit 1]) b store)
        Compound "fd_ge" [a, b] -> Just $ checked st (addRelation RelLe b a store)
        Compound "fd_gt" [a, b] -> Just $ checked st (addRelation RelLe (Compound "plus" [b, IntLit 1]) a store)
        Compound "reify" [relation, truth] -> Just $ reifyRelation st relation truth
        Compound "in" [x, r] -> Just $ inDomain st x r
        Compound name args | globalConstraintArity name == Just (length args) -> Just $
          checked st (addGlobal name args store)
        -- dynamic facts
        Compound "assert" [t] -> Just $ assertFact program st t
        Compound "retract" [t] -> Just $ retractFact st t
        Compound "retractall" [t] -> Just $ retractAll st t
        -- type checks
        Compound "var" [x] -> Just $ yesNo (isVar (walk s x))
        Compound "nonvar" [x] -> Just $ yesNo (not (isVar (walk s x)))
        Compound "ground" [x] -> Just $ yesNo (isGround s x)
        Compound "is_int" [x] -> Just $ yesNo (case walk s x of IntLit _ -> True; _ -> False)
        Compound "is_float" [x] -> Just $ yesNo (case walk s x of FloatLit _ -> True; _ -> False)
        Compound "is_num" [x] -> Just $ yesNo (case walk s x of IntLit _ -> True; FloatLit _ -> True; _ -> False)
        Compound "is_str" [x] -> Just $ yesNo (case walk s x of StrLit _ -> True; _ -> False)
        Compound "is_atom" [x] -> Just $ yesNo (case walk s x of Atom _ -> True; _ -> False)
        Compound "is_char" [x] -> Just $ yesNo (case walk s x of CharLit _ -> True; _ -> False)
        Compound "is_list" [x] -> Just $ yesNo (isProperList s x)
        _ -> Nothing
  where
    yesNo True = [Found st]
    yesNo False = []
    isVar (Var _) = True
    isVar _ = False
-- ─── DYNAMIC FACTS ───────────────────────────────────────────────────────────

dynamicKey :: Program -> Subst -> Term -> Either SolveError (PredKey, Term)
dynamicKey program s t =
  let fact = deepWalk s t
   in case functorOf fact of
        Nothing -> Left (TypeError "callable fact" fact)
        Just key@(name, _)
          | nameHasFlag program name FlagDynamic -> Right (key, fact)
          | otherwise -> Left (UserError (showPredKey key ++ " is not declared dynamic (add `" ++ name ++ " : dynamic.`)"))

assertFact :: Program -> SolverState -> Term -> Search
assertFact program st t = case dynamicKey program (subst st) t of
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
  concat [checked st' (storeUnify (ssStore st') goal fact) | (_, fact, st') <- dynamicFacts st key]

retractFact :: SolverState -> Term -> Search
retractFact st t = case functorOf (deepWalk (subst st) t) of
  Nothing -> [BranchError (TypeError "callable fact" t)]
  Just key ->
    concat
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

-- Structural copies carry user attributes, preserving sharing through
-- attribute values too. Native CLP domains remain deliberately separate.
copyAttributed :: SolverState -> Term -> Term -> Search
copyAttributed st source target =
  let value = deepWalk (subst st) source
      close current =
        let extra = [v | ((owner, _), attr) <- Map.toList (ssAttributes st),
                         owner `elem` current, v <- termVarIds (deepWalk (subst st) attr)]
            next = nub (current ++ extra)
         in if next == current then current else close next
      ids = close (nub (termVarIds value))
      mapping = IM.fromList (zip ids [ssFresh st ..])
      rename (Var v) = Var (IM.findWithDefault v v mapping)
      rename (Compound f xs) = Compound f (map rename xs)
      rename t = t
      attributes = Map.fromList
        [ ((new, m), rename (deepWalk (subst st) attr))
        | ((v, m), attr) <- Map.toList (ssAttributes st), Just new <- [IM.lookup v mapping] ]
      watched = foldl' (flip watchAttrVar) (ssStore st) (map fst (Map.keys attributes))
      copied = st {ssStore = watched, ssFresh = ssFresh st + length ids,
                   ssAttributes = Map.union attributes (ssAttributes st)}
   in checked copied (storeUnify watched target (rename value))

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
