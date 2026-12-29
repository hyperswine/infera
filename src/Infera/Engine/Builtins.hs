-- | Pure leaf builtins (strings, characters, DCG formatting) shared between
-- the core engine and the reference interpreter.
module Infera.Engine.Builtins
  ( evalPureBuiltin,
    showValue,
    phraseGoal,
    charList,
    isProperList,
    formatText,
  )
where

import Data.Char (toLower, toUpper)
import Infera.CLP (Store, stSubst, storeUnify)
import Infera.Engine.Types (Search, SearchItem (..), SolverState (..))
import Infera.Error (SolveError (..))
import Infera.Syntax (Term (..), mkList, parseTerm, unfoldCons)
import Infera.Unify (Subst, deepWalk, walk)

checked :: SolverState -> Either SolveError (Maybe Store) -> Search
checked _ (Left err) = [BranchError err]
checked _ (Right Nothing) = []
checked st (Right (Just store)) = [Found st {ssStore = store}]

-- | Evaluate a pure string, character, or DCG leaf builtin against a solver
-- state. Returns 'Nothing' if the goal is not one of these leaf builtins.
evalPureBuiltin :: SolverState -> Term -> Maybe Search
evalPureBuiltin st goal =
  let store = ssStore st
      s = stSubst store
   in case walk s goal of
        Compound "seq" [cs, s0, s1] -> Just (seqGoal st cs s0 s1)
        Compound "wr" [x, s0, s1] -> Just (dcgText st (showValue (deepWalk s x)) s0 s1)
        Compound "nl" [s0, s1] -> Just (dcgText st "\n" s0 s1)
        Compound "sp" [s0, s1] -> Just (dcgText st " " s0 s1)
        Compound "padl" [x, w, s0, s1] -> Just (padGoal True st x w s0 s1)
        Compound "padr" [x, w, s0, s1] -> Just (padGoal False st x w s0 s1)
        Compound "fmt" [f, args, s0, s1] -> Just $ case formatText s f args of
          Left err -> [BranchError err]
          Right text -> dcgText st text s0 s1
        Compound "char_code" [c, n] -> Just $ case (walk s c, walk s n) of
          (CharLit ch, _) -> checked st (storeUnify store n (IntLit (fromIntegral (fromEnum ch))))
          (_, IntLit code) -> checked st (storeUnify store c (CharLit (toEnum (fromIntegral code))))
          (other, _) -> [BranchError (InstantiationError (deepWalk s other))]
        Compound "term_str" [t, str] ->
          Just (checked st (storeUnify store str (StrLit (showValue (deepWalk s t)))))
        Compound "str_lines" [a, l] -> Just $ case walk s a of
          StrLit str -> checked st (storeUnify store l (mkList (map StrLit (lines str)) Nothing))
          other -> [BranchError (TypeError "string" (deepWalk s other))]
        Compound "str_concat" [a, b, c] -> Just (strConcat st a b c)
        Compound "str_length" [a, n] -> Just $ case walk s a of
          StrLit str -> checked st (storeUnify store n (IntLit (fromIntegral (length str))))
          other -> [BranchError (TypeError "string" (deepWalk s other))]
        Compound "str_chars" [a, cs] -> Just $ case walk s a of
          StrLit str -> checked st (storeUnify store cs (mkList (map CharLit str) Nothing))
          Var _ -> case deepWalk s cs of
            t | Just chars <- charList t -> checked st (storeUnify store a (StrLit chars))
            other -> [BranchError (InstantiationError other)]
          other -> [BranchError (TypeError "string" (deepWalk s other))]
        Compound "str_atom" [a, b] -> Just $ case (walk s a, walk s b) of
          (StrLit str, _) -> checked st (storeUnify store b (Atom str))
          (_, Atom at) -> checked st (storeUnify store a (StrLit at))
          (other, _) -> [BranchError (InstantiationError (deepWalk s other))]
        Compound "str_num" [a, b] -> Just $ case (walk s a, walk s b) of
          (StrLit str, _) -> case parseTerm str of
            Right n@(IntLit _) -> checked st (storeUnify store b n)
            Right n@(FloatLit _) -> checked st (storeUnify store b n)
            _ -> []
          (_, n@(IntLit _)) -> checked st (storeUnify store a (StrLit (show n)))
          (_, n@(FloatLit _)) -> checked st (storeUnify store a (StrLit (show n)))
          (other, _) -> [BranchError (InstantiationError (deepWalk s other))]
        Compound "str_upper" [a, b] -> Just (strMap toUpper st a b)
        Compound "str_lower" [a, b] -> Just (strMap toLower st a b)
        _ -> Nothing

showValue :: Term -> String
showValue (StrLit s) = s
showValue t = show t

-- | The goal that runs a DCG non-terminal between two list arguments.
phraseGoal :: Term -> Term -> Term -> Term
phraseGoal nt s0 s = case nt of
  Atom f -> Compound f [s0, s]
  Compound f as -> Compound f (as ++ [s0, s])
  other -> Compound "call" [other, s0, s]

-- | Unify @s0@ with the characters of a text followed by @s@.
dcgText :: SolverState -> String -> Term -> Term -> Search
dcgText st text s0 s = checked st (storeUnify (ssStore st) s0 (mkList (map CharLit text) (Just s)))

-- | @seq Xs@ as a DCG: the elements of Xs (a list or a string) in sequence.
-- With Xs unbound and a proper input list, enumerates prefixes.
seqGoal :: SolverState -> Term -> Term -> Term -> Search
seqGoal st cs s0 s =
  let store = ssStore st
      sub = stSubst store
   in case deepWalk sub cs of
        StrLit str -> dcgText st str s0 s
        t | (xs, Nothing) <- unfoldCons t -> checked st (storeUnify store s0 (mkList xs (Just s)))
        _ -> case deepWalk sub s0 of
          t0 | (xs, Nothing) <- unfoldCons t0 ->
            concat
              [ checked st (storeUnify store cs (mkList pre Nothing) >>= maybe (Right Nothing) (\st' -> storeUnify st' s (mkList rest Nothing)))
              | i <- [0 .. length xs],
                let (pre, rest) = splitAt i xs
              ]
          other -> [BranchError (InstantiationError other)]

padGoal :: Bool -> SolverState -> Term -> Term -> Term -> Term -> Search
padGoal left st x w s0 s =
  let sub = stSubst (ssStore st)
      text = showValue (deepWalk sub x)
   in case walk sub w of
        IntLit n ->
          let fill = replicate (fromIntegral n - length text) ' '
           in dcgText st (if left then fill ++ text else text ++ fill) s0 s
        other -> [BranchError (TypeError "integer width" other)]

-- | @fmt Format Args@: ~w term, ~s string or character list, ~d integer,
-- ~a atom, ~n newline, ~~ tilde.
formatText :: Subst -> Term -> Term -> Either SolveError String
formatText s f args = case (walk s f, unfoldCons (deepWalk s args)) of
  (StrLit format, (as, Nothing)) -> go format as
  (StrLit _, _) -> Left (TypeError "argument list" (deepWalk s args))
  (other, _) -> Left (TypeError "format string" other)
  where
    go ('~' : '~' : rest) as = ('~' :) <$> go rest as
    go ('~' : 'n' : rest) as = ('\n' :) <$> go rest as
    go ('~' : c : rest) (a : as) | c `elem` "wsda" = do
      piece <- directive c (deepWalk s a)
      (piece ++) <$> go rest as
    go ('~' : c : _) [] | c `elem` "wsda" = Left (CodedError "fmt-arguments" "This `fmt` string has more directives than arguments.")
    go ('~' : c : _) _ = Left (CodedError "fmt-directive" ("I don't know the `fmt` directive `~" ++ [c] ++ "`."))
    go (c : rest) as = (c :) <$> go rest as
    go [] [] = Right []
    go [] _ = Left (CodedError "fmt-arguments" "This `fmt` string has fewer directives than arguments.")
    directive 'w' t = Right (showValue t)
    directive 'a' (Atom a) = Right a
    directive 'd' (IntLit n) = Right (show n)
    directive 's' (StrLit str) = Right str
    directive 's' t | Just str <- charList t = Right str
    directive c t = Left (TypeError (case c of 'd' -> "integer for ~d"; 'a' -> "atom for ~a"; _ -> "string for ~s") t)

charList :: Term -> Maybe String
charList t = case unfoldCons t of
  (xs, Nothing) -> mapM (\x -> case x of CharLit c -> Just c; _ -> Nothing) xs
  _ -> Nothing

isProperList :: Subst -> Term -> Bool
isProperList s t = case walk s t of
  Atom "nil" -> True
  Compound "cons" [_, tl] -> isProperList s tl
  _ -> False

strConcat :: SolverState -> Term -> Term -> Term -> Search
strConcat st a b c =
  let store = ssStore st
      s = stSubst store
   in case (walk s a, walk s b, walk s c) of
        (StrLit x, StrLit y, _) -> checked st (storeUnify store c (StrLit (x ++ y)))
        (_, _, StrLit z) ->
          concat
            [ checked st (storeUnify store a (StrLit x) >>= maybe (Right Nothing) (\st' -> storeUnify st' b (StrLit y)))
            | (x, y) <- [splitAt i z | i <- [0 .. length z]]
            ]
        (x, y, _) -> [BranchError (InstantiationError (deepWalk s (if isStr x then y else x)))]
  where
    isStr (StrLit _) = True
    isStr _ = False

strMap :: (Char -> Char) -> SolverState -> Term -> Term -> Search
strMap f st a b = case walk (stSubst (ssStore st)) a of
  StrLit x -> checked st (storeUnify (ssStore st) b (StrLit (map f x)))
  other -> [BranchError (TypeError "string" (deepWalk (stSubst (ssStore st)) other))]
