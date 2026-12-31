{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE ScopedTypeVariables #-}
-- | Explicit, resource-scoped execution of effect grammars. The pure Search
-- API never performs external effects and cannot resume a consumed world.
module Infera.Runtime (runProgram, runEffectQuery, queryEffects, pureQueryMessage) where

import qualified Control.Exception as E
import Control.Monad (unless, when, foldM, void)
import Control.Concurrent (threadDelay)
import Data.Data (Typeable)
import Data.IORef
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as Map
import Data.List (find, foldl', intercalate, tails)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import qualified Data.Set as Set
import Data.Unique (newUnique, hashUnique)
import Foreign.C.Types
import Foreign.Marshal.Array (withArrayLen, allocaArray, peekArray)
import Foreign.Ptr (Ptr)
import qualified GHC.IO.FD as FD
import GHC.IO.Handle.FD (handleToFd)
import qualified Data.ByteString as BS
import GHC.Clock (getMonotonicTimeNSec)
import qualified Network.Socket as N
import qualified Network.Socket.ByteString as NB
import qualified System.Directory as D
import System.Environment (lookupEnv)
import System.Exit (exitWith, ExitCode(..))
import qualified System.IO as H
import System.IO.Error
import qualified System.Posix.IO as PIO
import System.Posix.Types (Fd(..))
import Data.Time.Clock.POSIX (getPOSIXTime)
import Infera.Syntax
import Infera.Program
import Infera.Module (loadRunnable)
import Infera.Diagnostic (loadFailureReport)
import Infera.Core.Share (awaitGuard)
import Infera.Error
import qualified Infera.Engine.Types as R
import Infera.Runtime.Kept
import Infera.Runtime.Rule
import Infera.Runtime.State
import Infera.Stratification (needsWellFounded)
import Infera.CLP
import Infera.Unify
import Infera.Effects

-- Safe: it blocks for the caller's timeout.
foreign import ccall safe "infera_poll_many" pollMany :: Ptr CInt -> CInt -> CLLong -> Ptr CInt -> IO CInt

data Failure = Fault SolveError Term Where | Halt Int | InputFailure deriving (Show,Typeable)

-- | Where a fault happened: the clauses that led to it, the innermost one
-- first, and the source names of the variables those clauses own. Both are
-- built only when a fault is printed.
data Where = Where [String] (IM.IntMap String)
instance Show Where where show (Where frames _) = show frames

-- | No clause has been entered.
nowhere :: Where
nowhere = Where [] IM.empty

-- Intent: a fault reads in the program's own words. The goal is printed as
-- the source wrote it: with the clause's variable names, and without the
-- world pair that the compiler adds to an effect or an io call. A variable
-- no listed clause owns is printed as `_`.
faultReport :: SolveError -> Term -> Where -> String
faultReport err goal (Where frames names) =
  "Fault: " ++ showSolveErrorWith name err ++  "\nGoal: " ++ showTermWith (fromMaybe "_" . name) (written goal) ++ "\n" ++ intercalate "\n" frames
  where
    name v = IM.lookup v names
    written t = case t of
      Compound f args | (front, [Compound "$world" _, _]) <- splitAt (length args - 2) args ->
        if null front then Atom f else Compound f front
      _ -> t
instance E.Exception Failure

data Object = Stream H.Handle | SocketStream N.Socket H.Handle | Listener N.Socket | Datagram N.Socket
  | -- | A text: what is still to be read, and if it is wanted when the handle
    -- is closed, the pieces that were written, the last one first.
    Memory (IORef String) (Maybe (Term, IORef [String]))
data Resource = Resource Object Bool
data Runner = Runner { program :: Program,
  -- | The clauses of its predicates, and the names of the io predicates.
  clausesOf :: Map.Map PredKey [Rule], ioPredicates :: Set.Set String,
  naming :: Naming, kept :: Kept,
  resources :: IORef (IM.IntMap Resource),
  serial :: Int, world :: IORef Int, nextHandle :: IORef Int,
  parseCaches :: IORef (IM.IntMap (IORef (IM.IntMap Char, Bool, Int))),
  positions :: IORef (IM.IntMap Int),
  -- | Set once a committed pure answer (or if-then-else condition) rests on
  -- an undefined goal of the well-founded model, so 'runProgram' can tell an
  -- undefined @main@ from a true one.
  sawUndefined :: IORef Bool }

runProgram :: FilePath -> [String] -> IO ()
runProgram file args = do
  loaded <- loadRunnable file
  case loaded of
    Left err -> loadFailureReport file err >>= H.hPutStr H.stderr >> exitWith (ExitFailure 2)
    Right p -> do
      result <- E.bracket (newRunner p) cleanup $ \r -> E.try $ (do
        let w = worldTerm r 0
            goal = Compound "main" [mkList (map StrLit args) Nothing,w,Var 0]
        unless (nameHasFlag p "main" FlagIo) (fault goal nowhere (CodedError "main-not-io" "I can't run this program because `main` is not declared `io`."))
        outcome <- (execute r [] (R.initialState 1) [goal] <* awaitGuard) `E.catch` \e -> case e of
          E.HeapOverflow -> awaitGuard >> fault goal nowhere (CodedError "out-of-memory" (outOfMemoryMessage "program"))
          other -> E.throwIO other
        undefinedMain <- readIORef (sawUndefined r)
        -- An undefined @main@ is neither true nor false, so it is not a
        -- success. It exits 1 like a failed @main@ (the documented "main did
        -- not succeed" status, which scripts already treat as failure) rather
        -- than a new code, and says so on stderr, because a failed @main@ is
        -- silent and the two would otherwise be indistinguishable.
        when (isJust outcome && undefinedMain) $
          H.hPutStrLn H.stderr "undefined: main is undefined in the well-founded model"
        pure (case outcome of Just _ | not undefinedMain -> 0; _ -> 1)) `E.catch` \(e::E.IOException) -> fault (Atom "main") nowhere (CodedError "io-failure" (show (reason e)))
      code <- case result of
        Right n -> pure n
        Left (Halt n) -> pure n
        Left InputFailure -> pure 1
        Left (Fault err goal frames) -> do
          H.hPutStrLn H.stderr (faultReport err goal frames)
          pure 2
      exitWith (if code == 0 then ExitSuccess else ExitFailure code)

-- | Whether a query calls an effect or an io predicate. Queries are pure in
-- 3.0: effects run under @infera run@, or with @:do@ in the REPL.
queryEffects :: Program -> Query -> Bool
queryEffects p q = any (surfaceEffectIn p) (queryGoals q)


-- The REPL's :do accepts the surface effect grammar syntax directly.
-- Ordinary logic goals are lifted into pure braces before DCG translation.
runEffectQuery :: Program -> Query -> IO (Maybe R.QuerySummary)
runEffectQuery p q
  | not(any surfaceEffect(queryGoals q)) = pure Nothing
  | otherwise = do
      result<-E.bracket(newRunner p) cleanup $ \r->E.try $ do
        let combine []=Atom "nil"
            combine [x]=x
            combine(x:xs)=Compound ","[x,combine xs]
            liftGoal t=case t of
              Compound name xs | name `elem` [",",";","->"] ->Compound name(map liftGoal xs)
              Compound "{}" [_] -> t
              _ | surfaceEffect t -> t
                | otherwise ->Compound "{}"[t]
            n=queryNVars q
            (head',body,next)=desugarDCG n (Atom "$inline") (combine(map liftGoal(queryGoals q)))
            input=case head' of Compound _ (w:_)->w; _->Var n
            state=R.initialState next
        start<-requireBind (Atom "$inline") nowhere state input(worldTerm r 0)
        execute r [0 .. n - 1] start body
      case result of
        Right found->pure(Just(R.summarizeSearch q (maybe [] (\s->[R.Found s]) found)))
        Left InputFailure->pure(Just(R.summarizeSearch q []))
        Left(Halt n)->exitWith(if n==0 then ExitSuccess else ExitFailure n)
        Left(Fault err goal frames)->do
          H.hPutStrLn H.stderr(faultReport err goal frames)
          exitWith(ExitFailure 2)
  where
    surfaceEffect=surfaceEffectIn p

newRunner :: Program -> IO Runner
newRunner p = Runner p (rules p) (ioNames p) order <$> newKept p order <*> newIORef (IM.fromList [(0,Resource (Stream H.stdin) False),(1,Resource (Stream H.stdout) False),(2,Resource (Stream H.stderr) False)])
  <*> (hashUnique <$> newUnique) <*> newIORef 0 <*> newIORef 3 <*> newIORef IM.empty <*> newIORef IM.empty
  <*> newIORef False
  where order = if needsWellFounded p || not (null (dynamicNames p)) then ByAge else ByMention

cleanup :: Runner -> IO ()
cleanup r = readIORef (resources r) >>= mapM_ (\(Resource o owned) -> when owned (ignore (closeObject o))) . IM.elems
  where ignore a = a `E.catch` \(_ :: E.IOException) -> pure ()
-- | Closing always succeeds. Every successful write has already flushed, so
-- data left in a buffer at close belongs to a write that reported err (for
-- example to a peer that has gone); flushing it again would fail the same
-- way, so that error is dropped.
closeObject :: Object -> IO ()
closeObject (Stream h) = quietly (H.hClose h)
closeObject (SocketStream s h) = quietly (H.hClose h) `E.finally` N.close s
closeObject (Listener s) = N.close s
closeObject (Datagram s) = N.close s
closeObject Memory {} = pure ()

quietly :: IO () -> IO ()
quietly action = action `E.catch` \(_ :: E.IOException) -> pure ()

fault :: Term -> Where -> SolveError -> IO a
fault g frames e = E.throwIO (Fault e g frames)
worldTerm :: Runner -> Int -> Term
worldTerm r n = Compound "$world" [IntLit (fromIntegral (serial r)),IntLit (fromIntegral n)]
bind :: Term -> Where -> State -> Term -> Term -> IO (Maybe State)
bind g frames s a b = case storeUnify (R.ssStore s) a b of
  Left e -> fault g frames e
  Right Nothing -> pure Nothing
  Right (Just store) -> pure (Just s {R.ssStore=store})
requireBind :: Term -> Where -> State -> Term -> Term -> IO State
requireBind g frames s a b = bind g frames s a b >>= maybe (fault g frames (CodedError "effect-output-mismatch" "The value this effect produced does not unify with the output written for it.")) pure

-- ─── EXECUTION ───────────────────────────────────────────────────────────────
--
-- An io program runs on a stack of its own, because a server's loop never
-- returns. A call that ends its list of goals leaves nothing on the stack. An
-- effect forgets the alternatives from before it: failing after an effect is
-- a fault, so they could never be tried. And bindings that no goal on the
-- stack reaches are dropped now and then.

-- | A list of goals being run, and what surrounds it. Variable @i@ in the
-- goals is variable @mBase + i@ of the state, so the goals of a clause are
-- shared by all its calls. All of it is strict: a field that was still to be
-- computed would hold on to the machine it is computed from.
data Machine = Machine
  { mState :: !State,
    mBase :: !Int,
    mGoals :: ![Goal],
    -- | The clauses entered since the last frame, the latest one first. One
    -- that a tail call enters again is listed once.
    mRules :: ![Rule],
    mFrames :: !Frames,
    mChoices :: !Choices,
    -- | The last goal to have changed the world.
    mBlame :: !Blame,
    -- | The clause that owns the variables from 'mBase', for naming them in
    -- a fault.
    mScope :: !Scope,
    -- | How much has been bound since bindings were last dropped, and how
    -- much it takes to drop them again.
    mVolume, mLimit :: !Int
  }

-- | A goal that is being run by other goals.
data Frame = Frame
  { fBase :: !Int,
    fGoal :: !Term,
    -- | What to go on with after it.
    fRest :: ![Goal],
    fRules :: ![Rule],
    -- | The world and the number of choices when it started.
    fWorld, fHeight :: !Int,
    -- | It is a disjunction running its first arm.
    fFirstArm :: !Bool,
    fScope :: !Scope,
    fOuter :: !Frames
  }

-- | The clause whose variables start at a base.
data Scope
  = NoScope
  | Scope !Int Rule

-- | The innermost one first.
data Frames
  = Outermost
  | Inside !Frame

-- | Where to go on when a goal fails, the latest one first, each with the
-- number of those from it on.
data Choices
  = NoChoice
  | Choice !Int !State ![Rule] !Frames !Alternative !Choices

data Alternative
  = -- | other clauses for a call with these arguments
    Clauses Term [Term] [Rule]
  | -- | the second arm of a disjunction
    Arm !Int !Scope !Goal

data Blame
  = Nobody
  | Blame !Int !Term ![Rule] !Frames

height :: Choices -> Int
height found = case found of
  NoChoice -> 0
  Choice n _ _ _ _ _ -> n

-- | The choices from when there were this many.
downTo :: Int -> Choices -> Choices
downTo n found = case found of
  Choice k _ _ _ _ older | k > n -> downTo n older
  _ -> found

-- | The clauses that led to a goal, the innermost one first.
places :: [Rule] -> Frames -> Where
places = placesIn id NoScope

-- | The same, with the clause that is running now. A variable is named
-- after what it stands for now: an unbound variable that a clause shares
-- with its caller takes the name of the innermost clause that mentions it,
-- so the name is the one in the clause the fault points at.
placesIn :: (Term -> Term) -> Scope -> [Rule] -> Frames -> Where
placesIn value scope entered outer =
  Where (listed entered outer) (IM.fromListWith (\_ inner -> inner) (concatMap standsFor (named scope ++ waiting outer)))
  where
    standsFor (v, n) = (v, n) : case value (Var v) of
      Var u | u /= v -> [(u, n)]
      _ -> []
    listed rs fs =
      map rulePlace rs ++ case fs of
        Outermost -> []
        Inside f -> listed (fRules f) (fOuter f)
    named s = case s of
      NoScope -> []
      Scope base rule -> [(base + v, n) | (n, v) <- ruleNames rule]
    waiting fs = case fs of
      Outermost -> []
      Inside f -> named (fScope f) ++ waiting (fOuter f)

-- | Run goals up to their first result. The caller reads these variables
-- from it.
execute :: Runner -> [VarId] -> State -> [Term] -> IO (Maybe State)
execute r wanted start body =
  step
    Machine
      { mState = start, mBase = 0, mGoals = map ready body, mRules = [], mFrames = Outermost, mChoices = NoChoice,
        mBlame = Nobody, mScope = NoScope, mVolume = 0, mLimit = smallest }
  where
    smallest = 4096
    -- A goal that no clause of the program holds: one given to run, or one
    -- found behind a variable.
    ready = prepare (ioPredicates r) (clausesOf r)
    -- Whether a goal with this base can change the world. For a goal of a
    -- clause this was settled when the clause was prepared.
    stirs st b g = case goalEffect g of
      Never -> False
      Always -> True
      Depends -> effectful r st b (goalTerm g)
    here m = placesIn (walkS (mState m)) (mScope m) (mRules m) (mFrames m)

    step m
      | waking (mState m) = wake m
      | otherwise = proceed m

    wake m = do
      let hook = Atom "$attribute_boundary"
      found <- pureSearch r (mState m) [] >>= answer r hook (here m)
      case found of
        Nothing -> failed m
        Just (st, size, more) -> do
          again <- another hook (here m) more
          when again (fault hook (here m) (CodedError "effect-choice-point" "An attribute hook left a choice point at an effect."))
          proceed m {mState = st, mVolume = mVolume m + size}

    -- A maximal pure prefix is searched before the next irreversible
    -- operation.
    proceed m
      | mVolume m > mLimit m = prune m >>= proceed
      | otherwise = case break (stirs (mState m) (mBase m)) (mGoals m) of
          ([], []) -> leave m
          ([], goal : rest) -> run m goal rest
          (first : others, rest) -> search m (goalTerm first) (map goalTerm others) rest

    -- Any remaining alternatives at the effect boundary violate linearity.
    search m first others rest = case passing r (mState m) (mBase m) (first : others) of
      Nothing -> failed m
      Just (st, []) -> proceed m {mState = st, mGoals = rest}
      Just (st0, left) -> do
        let shown = brief st0 . renameTerm (mBase m)
            goal = shown (fromMaybe first (find (isNothing . unmatched) (first : others)))
        found <- pureSearch r st0 (map (called (mBase m)) left) >>= answer r goal (here m)
        case found of
          Nothing -> failed m
          Just (st, size, more) -> do
            again <- another goal (here m) more
            when again (fault (maybe goal (shown . goalTerm) (listToMaybe rest)) (here m) (CodedError "effect-backtrack" "I can't backtrack across an effect or an `io` return."))
            step m {mState = st, mGoals = rest, mVolume = mVolume m + size}

    run m goal rest = do
      now <- readIORef (world r)
      let s = substitution (mState m)
          waiting firstArm =
            Inside Frame
              { fBase = mBase m, fGoal = goalTerm goal, fRest = rest, fRules = mRules m, fWorld = now,
                fHeight = height (mChoices m), fFirstArm = firstArm, fScope = mScope m, fOuter = mFrames m }
          -- Run goals in place of this one. The last goal of a list needs no
          -- frame: what waits for the list waits for it.
          inside b instead
            | null rest = m {mBase = b, mGoals = instead}
            | otherwise = m {mBase = b, mGoals = instead, mRules = [], mFrames = waiting False}
          known b t = applied s (renameTerm b t)
          -- The first answer of a condition decides, for good.
          choose b c yes no = do
            when (stirs (mState m) b c) (fault (known b (goalTerm c)) (here m) (CodedError "effect-in-condition" "I can't run an effect in a condition."))
            found <- case passing r (mState m) b [goalTerm c] of
              Nothing -> pure Nothing
              Just (st, []) -> pure (Just (st, 0, []))
              Just (st, left) -> pureSearch r st (map (called b) left) >>= answer r (known b (goalTerm c)) (here m)
            step $ case found of
              Just (st, size, _) -> yes {mState = st, mVolume = mVolume m + size}
              Nothing -> no
          go b g = case goalShape g of
            Variable | (b', t') <- resolve s b t, not (isVar t') -> go b' (ready t')
            Conj x y -> step (inside b [x, y])
            Then c x -> choose b c (inside b [x]) (inside b [ready (Atom "fail")])
            Or x y
              | Then c z <- goalShape x -> choose b c (inside b [z]) (inside b [y])
              | Variable <- goalShape x, (b', Compound "->" [c, z]) <- resolve s b (goalTerm x) ->
                  choose b' (ready c) (inside b' [ready z]) (inside b [y])
              | otherwise ->
                  let second = inside b [y]
                   in step m
                        { mBase = b, mGoals = [x], mRules = [], mFrames = waiting True,
                          mChoices = Choice (height (mChoices m) + 1) (mState m) (mRules second) (mFrames second) (Arm b (mScope m) y) (mChoices m) }
            Performs name args -> do
              (st, size) <- perform r (here m) (mState m) name (map (known b) args)
              step m
                { mState = st, mGoals = rest, mChoices = NoChoice, mVolume = mVolume m + size,
                  mBlame = Blame (mBase m) (goalTerm goal) (mRules m) (mFrames m) }
            Meta callee extra -> case resolve s b callee of
              (_, Atom f) -> go b (ready (Compound f extra))
              (b', Compound f args) -> go b' (ready (Compound f (args ++ map (renameTerm (b - b')) extra)))
              _ -> fault (known b t) (here m) (InstantiationError (known b t))
            Known candidates ->
              enter (inside b []) (known b t) (case t of Compound _ args -> map (renameTerm b) args; _ -> []) candidates
            -- No goal at all, or a variable that stands for nothing yet.
            _ -> fault (known b t) (here m) (maybe (TypeError CallableGoal (known b t)) UnknownPredicate (functorOf t))
            where
              t = goalTerm g
      go (mBase m) goal

    -- Enter the first clause whose head matches the arguments. The others
    -- are worth remembering only if one of them matches too.
    enter m goal args candidates =
      case [(rule, later, found) | rule : later <- tails candidates, Just found <- [matches (patience (kept r)) new (substitution st) (ruleHead rule) args]] of
        [] -> failed m
        (rule, _, (s, left)) : others -> do
          let m' = case others of
                [] -> m
                (other, later, _) : _ ->
                  m {mChoices = Choice (height (mChoices m) + 1) st (mRules m) (mFrames m) (Clauses goal args (other : later)) (mChoices m)}
              with store goals =
                step m'
                  { mState = st {R.ssStore = store, R.ssFresh = new + ruleVars rule}, mBase = new, mScope = Scope new rule, mGoals = map ready goals ++ ruleBody rule,
                    mRules = atop rule (mRules m), mVolume = mVolume m + ruleSize rule }
          if undisturbed st s
            then with (R.ssStore st) {stSubst = s} left
            else case storeUnify (R.ssStore st) (Compound "head" args) (Compound "head" (map (renameTerm new) (ruleHead rule))) of
              Left problem -> fault goal (here m) problem
              Right Nothing -> failed m'
              Right (Just store) -> with store []
      where
        st = mState m
        new = R.ssFresh st

    -- A goal is done: it keeps its first result, whatever came of its other
    -- alternatives.
    leave m = case mFrames m of
      Outermost -> pure (Just (mState m))
      Inside f
        | fFirstArm f ->
            fault (walkS (mState m) (renameTerm (fBase f) (fGoal f))) (places (fRules f) (fOuter f))
              (CodedError "io-disjunction" "This `io` disjunction can leave a choice point. Use if-then-else.")
        | otherwise -> do
            now <- readIORef (world r)
            let after = m {mBase = fBase f, mScope = fScope f, mGoals = fRest f, mRules = fRules f, mFrames = fOuter f}
            proceed $
              if now /= fWorld f
                then after {mChoices = NoChoice, mBlame = Blame (fBase f) (fGoal f) (fRules f) (fOuter f)}
                else after {mChoices = downTo (fHeight f) (mChoices m)}

    failed m = case mChoices m of
      Choice _ st entered outer next older -> do
        -- The scope is the failed goal's: its variable numbers are free
        -- to be given out again, so it must not name them.
        let back = m {mState = st, mScope = NoScope, mRules = entered, mFrames = outer, mChoices = older}
        case next of
          Arm b scope goal -> proceed back {mBase = b, mScope = scope, mGoals = [goal]}
          Clauses goal args candidates -> enter back goal args candidates
      NoChoice -> case mBlame m of
        Nobody -> pure Nothing
        Blame b goal entered outer ->
          fault (brief (mState m) (renameTerm b goal)) (places entered outer) (CodedError "io-grammar-failed" "This `io` grammar failed after an effect, which I can't undo.")

    -- Dropping bindings takes as long as there are bindings to keep, so it is
    -- done when at least as much has been bound since the last time. Lists
    -- that share their ends can take longer: then it waits for more.
    prune m = case restrict (4 * mVolume m) (map Var wanted ++ pending (mBase m) (map goalTerm (mGoals m)) ++ waiting (mFrames m)) (mState m) of
      Nothing -> pure m {mLimit = 2 * mVolume m}
      Just (st, size) -> m {mState = st, mVolume = 0, mLimit = max smallest size} <$ settle (kept r) st size
      where
        pending b ts = [Var (b + v) | v <- concatMap termVarIds ts]
        waiting outer = case outer of
          Outermost -> []
          -- The goal itself is shown if its first arm succeeds.
          Inside f -> pending (fBase f) ([fGoal f | fFirstArm f] ++ map goalTerm (fRest f)) ++ waiting (fOuter f)

-- | Put a clause first, once.
atop :: Rule -> [Rule] -> [Rule]
atop rule entered = case entered of
  latest : _ | same latest -> entered
  _ -> let !rest = without entered in rule : rest
  where
    same other = ruleNumber other == ruleNumber rule
    without [] = []
    without (x : xs)
      | same x = xs
      | otherwise = let !xs' = without xs in x : xs'

isVar :: Term -> Bool
isVar t = case t of
  Var _ -> True
  _ -> False

-- | A goal behind a variable, with the base of its own variables.
resolve :: Subst -> Int -> Term -> (Int, Term)
resolve s b t = case t of
  Var v -> (0, walk s (Var (b + v)))
  _ -> (b, t)

-- | A goal as the engine is given it. Goals with base 0 come from data or the
-- command line, not from a clause that their cuts could belong to.
called :: Int -> Term -> Term
called b
  | b == 0 = id
  | otherwise = renameBody b

-- | Do the goals at the front that only pass values along: they need no
-- search, unless the values are large. The goals that are left come with the
-- state; Nothing means that one failed.
--
-- Intent: a search costs some fifty thousand instructions to set up, whatever
-- its goals are, and the commonest block of an `io` loop is a guard and a
-- step, @{ N < Max, M is N + 1 }@. Comparisons and `is` over integers that
-- are already known are therefore decided here ('wholeNumber'). Only the
-- plain case is: an operand that is unbound, not an integer, or a divisor of
-- zero leaves the goal, and all after it, to the search, so every fault and
-- every answer with a float or a constraint is the engine's own.
passing :: Runner -> State -> Int -> [Term] -> Maybe (State, [Term])
passing r st b =
  \ts -> bound ts <$> go (patience (kept r)) (substitution st) ts
  where
    -- A binding that wakes a goal or a constraint is up to a search.
    bound ts (s, left')
      | undisturbed st s = (st {R.ssStore = (R.ssStore st) {stSubst = s}}, left')
      | otherwise = (st, ts)
    go n s ts = case ts of
      Compound "," [x, y] : rest -> go n s (x : y : rest)
      Compound "unify" [x, y] : rest -> case unifyWithin n s (renameTerm b x) (renameTerm b y) of
        Unified n' s' -> go n' s' rest
        Different -> Nothing
        Unfinished -> left s ts
      Atom "true" : rest -> go n s rest
      Atom "fail" : _ -> Nothing
      Compound op [x, y] : rest
        | Just holds <- comparison op, Just i <- wholeNumber s b x, Just j <- wholeNumber s b y ->
            if holds (compare i j) then go n s rest else Nothing
      Compound "is" [x, y] : rest | Just i <- wholeNumber s b y -> case walk s (renameTerm b x) of
        target@(Var _) -> case unifyWithin n s target (IntLit i) of
          Unified n' s' -> go n' s' rest
          _ -> left s ts
        IntLit j -> if i == j then go n s rest else Nothing
        _ -> left s ts
      _ -> left s ts
    left s ts = Just (s, [fromMaybe t (unmatched t) | t <- ts])

comparison :: String -> Maybe (Ordering -> Bool)
comparison op = case op of
  "lt" -> Just (== LT)
  "gt" -> Just (== GT)
  "lte" -> Just (/= GT)
  "gte" -> Just (/= LT)
  _ -> Nothing

-- | The value of an arithmetic expression written in a clause with this base,
-- if it is an integer that needs nothing but its variables' values: each
-- variable stands for an integer now, and nothing divides by zero. Nothing
-- for everything else, which is not a judgement on the expression. Powers
-- are left out, since their size has no bound worth working out here.
wholeNumber :: Subst -> Int -> Term -> Maybe Integer
wholeNumber s b = go
  where
    go t = case t of
      IntLit i -> Just i
      Var v -> case walk s (Var (b + v)) of
        IntLit i -> Just i
        _ -> Nothing
      Compound "plus" [x, y] -> (+) <$> go x <*> go y
      Compound "minus" [x, y] -> (-) <$> go x <*> go y
      Compound "mul" [x, y] -> (*) <$> go x <*> go y
      Compound "min" [x, y] -> min <$> go x <*> go y
      Compound "max" [x, y] -> max <$> go x <*> go y
      Compound "neg" [x] -> negate <$> go x
      Compound "abs" [x] -> abs <$> go x
      Compound "div" [x, y] -> divided div x y
      Compound "mod" [x, y] -> divided mod x y
      _ -> Nothing
    divided f x y = do
      i <- go x
      j <- go y
      if j == 0 then Nothing else Just (f i j)

effectful :: Runner -> State -> Int -> Term -> Bool
effectful r st = go
  where
    s = substitution st
    go b t = case t of
      Var _ -> let (b', t') = resolve s b t in not (isVar t') && go b' t'
      Compound "call" (callee : extra) -> case resolve s b callee of
        (_, Atom f) -> go b (Compound f extra)
        (b', Compound f args) -> go b' (Compound f (args ++ map (renameTerm (b - b')) extra))
        _ -> True
      Compound f args | f `elem` [",", ";", "->", "once", "not", "findall", "bagof", "setof", "forall"] -> any (go b) args
      _ -> isEffect t || maybe False ((`Set.member` ioPredicates r) . fst) (functorOf t)

-- | A pure search between effects, of which only the first answer counts.
pureSearch :: Runner -> State -> [Term] -> IO [Outcome]
pureSearch r = seek (kept r) Nothing

-- | The first answer of a pure search, its size, and the rest of the search.
-- The size is computed here, so the answer does not hold on to the search.
answer :: Runner -> Term -> Where -> [Outcome] -> IO (Maybe (State, Int, [Outcome]))
answer r goal frames outcomes = case outcomes of
  [] -> pure Nothing
  Answer isUndefined st size : rest -> do
    -- Commitment keeps this answer and no other, so only its truth value
    -- matters: a true answer later in the search cannot rescue an undefined
    -- first one. An undefined condition takes the first branch, and marks
    -- the result too (see the well-founded doc).
    when isUndefined (writeIORef (sawUndefined r) True)
    size `seq` pure (Just (st, size, rest))
  Failed problem : _ -> fault goal frames problem
  DepthLimit : _ -> fault goal frames (CodedError "depth-limit" runDepthLimitMessage)

-- | Whether a search has another answer. An error on the way to it is never
-- hidden by commitment.
another :: Term -> Where -> [Outcome] -> IO Bool
another goal frames outcomes = case outcomes of
  [] -> pure False
  Answer {} : _ -> pure True
  Failed problem : _ -> fault goal frames problem
  DepthLimit : _ -> fault goal frames (CodedError "depth-limit" runDepthLimitMessage)

-- Every effect consumes precisely the current world and produces its successor.
perform :: Runner -> Where -> State -> String -> [Term] -> IO (State, Int)
perform r frames s name args = do
  let (inputs,tokens)=splitAt (length args-2) args
      goal=Compound name args
  case tokens of
    [before,after] -> do
      n <- readIORef (world r)
      unless (before == worldTerm r n) (fault goal frames (CodedError "world-not-current" "This effect did not receive the current world."))
      unless (isVar after) (fault goal frames (CodedError "world-not-fresh" "I expected a fresh output world from this effect."))
      let next = worldTerm r (n+1)
      s' <- requireBind goal frames s after next
      writeIORef (world r) (n+1)
      (s'', size) <- action r frames s' goal name inputs
      pure (s'', size + 1 + weigh next)
    _ -> fault goal frames (CodedError "effect-arity" "This effect call has the wrong number of arguments.")

atom :: Term -> Where -> Term -> IO String
atom g f (Atom x) = pure x
atom g f x = fault g f (TypeError AnAtom x)
text :: Term -> Where -> Term -> IO String
text _ _ (StrLit x) = pure x
text g f x = fault g f (TypeError AString x)
integer :: Term -> Where -> Term -> IO Int
integer _ _ (IntLit n) | n >= 0, n <= fromIntegral (maxBound::Int) = pure (fromInteger n)
integer g f x = fault g f (TypeError SmallNatural x)

handleTerm :: Runner -> Int -> Term
handleTerm r n = Compound "$handle" [IntLit (fromIntegral (serial r)),IntLit (fromIntegral n)]
handleId :: Runner -> Term -> Where -> Term -> IO Int
handleId _ _ _ (Atom "stdin") = pure 0
handleId _ _ _ (Atom "stdout") = pure 1
handleId _ _ _ (Atom "stderr") = pure 2
handleId r g f (Compound "$handle" [IntLit session,IntLit n]) | session == fromIntegral (serial r), n>=0, n<=fromIntegral(maxBound::Int) = pure (fromInteger n)
handleId _ g f x = fault g f (TypeError LiveHandle x)
object :: Runner -> Term -> Where -> Term -> IO (Int,Resource)
object r g f h = do
  k <- handleId r g f h
  rs <- readIORef (resources r)
  maybe (fault g f (CodedError "invalid-handle" "This handle is closed or invalid.")) (pure . (,) k) (IM.lookup k rs)
register :: Runner -> Object -> IO Term
register r obj = do
  k <- atomicModifyIORef' (nextHandle r) (\n -> (n+1,n))
  modifyIORef' (resources r) (IM.insert k (Resource obj True))
  pure (handleTerm r k)

reason :: E.IOException -> Term
reason e = Atom $ if isDoesNotExistError e then "enoent" else if isPermissionError e then "eacces"
  else if isAlreadyExistsError e then "eexist" else if isEOFError e then "eof"
  else if "Connection refused" `contains` show e then "econnrefused"
  else if "Address already in use" `contains` show e then "eaddrinuse"
  else if "timed out" `contains` show e then "etimedout" else "eio"
  where contains needle hay = any (\xs -> take (length needle) xs == needle) (tails hay)
attempt :: IO Term -> IO Term
attempt a = (Compound "ok" . (:[]) <$> a) `E.catch` \(e::E.IOException) -> pure (Compound "err" [reason e])
unitAttempt :: IO () -> IO Term
unitAttempt a = (a >> pure (Atom "ok")) `E.catch` \(e::E.IOException) -> pure (Compound "err" [reason e])

modeOf :: Term -> Where -> Term -> IO (H.IOMode,Bool)
modeOf g f (Compound "binary" [m]) = do (mode,_) <- modeOf g f m; pure (mode,True)
modeOf _ _ (Atom "read") = pure (H.ReadMode,False)
modeOf _ _ (Atom "write") = pure (H.WriteMode,False)
modeOf _ _ (Atom "append") = pure (H.AppendMode,False)
modeOf _ _ (Atom "update") = pure (H.ReadWriteMode,False)
modeOf g f t = fault g f (TypeError OpenMode t)

openObject :: Runner -> Term -> Where -> Term -> Term -> IO Term
openObject r g f address mode = do
  (m,binary) <- modeOf g f mode
  let setup h = H.hSetBinaryMode h binary >> unless binary (H.hSetEncoding h H.utf8) >> pure h
      connectAddr addr = do
        s <- N.socket (family addr) (kind addr) N.defaultProtocol
        (N.connect s addr >> socketStream s) `E.onException` N.close s
      family (N.SockAddrUnix _) = N.AF_UNIX
      family (N.SockAddrInet _ _) = N.AF_INET
      family _ = N.AF_INET6
      kind _ = N.Stream
      socketStream sock = do
        -- Duplicate the descriptor, retaining the Socket for readiness and
        -- ownership. Never operate on a Socket consumed by socketToHandle.
        fd <- N.withFdSocket sock (PIO.dup . Fd)
        h <- PIO.fdToHandle fd >>= setup
        register r (SocketStream sock h)
      hostPort host port passive = do
        h <- text g f host
        n <- integer g f port
        when (n>65535) (fault g f (TypeError PortNumber port))
        as <- N.getAddrInfo (Just N.defaultHints {N.addrSocketType=N.Stream,N.addrFlags=[N.AI_PASSIVE | passive]}) (if null h then Nothing else Just h) (Just (show n))
        case as of a:_ -> pure (N.addrAddress a); [] -> E.ioError (userError "address resolution failed")
      listenAddr addr = do
        sock <- N.socket (family addr) N.Stream N.defaultProtocol
        (N.setSocketOption sock N.ReuseAddr 1 >> N.bind sock addr >> N.listen sock 128 >> register r (Listener sock)) `E.onException` N.close sock
  case address of
    Atom n | n `elem` ["stdin","stdout","stderr"] -> pure (Atom n)
    Compound "file" [path] -> text g f path >>= \p -> E.bracketOnError (H.openFile p m) H.hClose (\h -> setup h >>= register r . Stream)
    Compound "string" [initial] -> do
      value <- case initial of Var _ | m==H.WriteMode -> pure ""; _ -> text g f initial
      rest <- newIORef (if m==H.WriteMode || m==H.AppendMode then "" else value)
      written <- newIORef []
      register r (Memory rest (case initial of Var _ -> Just (initial,written); _ -> Nothing))
    Compound "tcp" [host,port] -> hostPort host port False >>= connectAddr
    Compound "unix" [path] -> text g f path >>= connectAddr . N.SockAddrUnix
    Compound "listen" [port] -> hostPort (StrLit "") port True >>= listenAddr
    Compound "listen" [host,port] -> hostPort host port True >>= listenAddr
    Compound "listen" [Compound "unix" [path]] -> text g f path >>= listenAddr . N.SockAddrUnix
    Compound "udp" [port] -> do
      n <- integer g f port
      when (n>65535) (fault g f (TypeError PortNumber port))
      sock <- N.socket N.AF_INET N.Datagram N.defaultProtocol
      (N.bind sock (N.SockAddrInet (fromIntegral n) (N.tupleToHostAddress (0,0,0,0))) >> register r (Datagram sock)) `E.onException` N.close sock
    _ -> fault g f (TypeError HandleAddress address)

readChar :: Term -> Where -> Object -> IO (Maybe Char)
readChar _ _ (Memory rest _) = readIORef rest >>= \xs -> case xs of
  [] -> pure Nothing
  c:cs -> writeIORef rest cs >> pure (Just c)
readChar g f obj = do
  h <- streamHandle g f obj
  (Just <$> H.hGetChar h) `E.catch` \(e::E.IOException) -> if isEOFError e then pure Nothing else E.throwIO e
streamHandle :: Term -> Where -> Object -> IO H.Handle
streamHandle _ _ (Stream h)=pure h
streamHandle _ _ (SocketStream _ h)=pure h
streamHandle g f _=fault g f (TypeError TextOrByteStream g)
readChars :: Term -> Where -> Object -> Int -> IO String
readChars _ _ _ 0 = pure ""
readChars g f o n = readChar g f o >>= maybe (pure "") (\c -> (c:) <$> readChars g f o (n-1))
-- Direct reads share the parser's cached read-ahead and committed cursor. No
-- parse goes back before the cursor, so what they pass leaves the cache.
logicalChar :: Runner -> Term -> Where -> Int -> Object -> IO (Maybe Char)
logicalChar r g f key obj = do
  caches<-readIORef(parseCaches r)
  case IM.lookup key caches of
    Nothing->readChar g f obj
    Just cache->do
      pos<-IM.findWithDefault 0 key <$> readIORef(positions r)
      (known,eof,count)<-readIORef cache
      let advance c=modifyIORef'(positions r)(IM.insert key(pos+1))>>pure(Just c)
      case IM.lookup pos known of
        Just c->writeIORef cache(IM.delete pos known,eof,count)>>advance c
        Nothing | eof->pure Nothing
        Nothing->do
          c<-readChar g f obj
          case c of
            Nothing->writeIORef cache(known,True,count)>>pure Nothing
            Just ch->writeIORef cache(known,False,pos+1)>>advance ch

charsUsing :: IO (Maybe Char) -> Int -> IO String
charsUsing _ 0=pure ""
charsUsing reader n=reader >>= maybe(pure "")(\c->(c:) <$> charsUsing reader(n-1))
lineUsing :: IO (Maybe Char) -> IO (Maybe String)
lineUsing reader=reader >>= maybe(pure Nothing)(\c->if c=='\n' then pure(Just "") else Just . (c:) . maybe "" id <$> lineUsing reader)

writeText :: Term -> Where -> Object -> String -> IO ()
writeText _ _ (Memory rest wanted) xs = do
  -- It takes the place of as much text. It is computed now, or it would hold
  -- on to what it is computed from.
  let !n = foldl' (\k c -> c `seq` k+1) 0 xs
  modifyIORef' rest (drop n)
  mapM_ (\(_,written) -> modifyIORef' written (xs:)) wanted
writeText g f obj xs = streamHandle g f obj >>= \h -> H.hPutStr h xs >> H.hFlush h
bytes :: Term -> Where -> Term -> IO BS.ByteString
bytes g f t = case unfoldCons t of
  (xs,Nothing) -> BS.pack <$> mapM one xs
  _ -> fault g f (TypeError ByteList t)
  where one (IntLit n) | n>=0,n<=255 = pure(fromInteger n)
        one x = fault g f (TypeError ByteValue x)
byteTerm :: BS.ByteString -> Term
byteTerm = flip mkList Nothing . map (IntLit . fromIntegral) . BS.unpack

-- | The text of a grammar, the state after it, and the size of what it bound.
renderGrammar :: Runner -> Term -> Where -> State -> Term -> IO (String,State,Int)
renderGrammar _ _ _ s (StrLit xs)=pure(xs,s,0)
renderGrammar r g f s nt = do
  let v=R.ssFresh s; target=Var v
      goal=case nt of Atom n->Compound n [target,nil]; Compound n as->Compound n (as++[target,nil]); _->Compound "call" [nt,target,nil]
  found<-seek (kept r) (Just v) s {R.ssFresh=v+1} [goal] >>= answer r g f
  case found of
    Nothing->fault g f (CodedError "text-grammar-failed" "This text grammar failed.")
    Just (s',size,_)->case unfoldCons(walkS s' target) of
      -- No goal can ask for the text again, so the state does not keep it.
      (xs,Nothing) | all isChar xs -> let !s''=s'{R.ssStore=(R.ssStore s'){stSubst=IM.delete v (substitution s')}} in pure([c | CharLit c<-xs],s'',size)
      _ ->fault g f (TypeError CharacterGrammar nt)
  where isChar(CharLit _)=True; isChar _=False

-- | Readable without blocking because input is already buffered in the
-- object itself. Listeners and datagram sockets buffer nothing.
bufferedNow :: Term -> Where -> Object -> IO Bool
bufferedNow _ _ Memory{}=pure True
bufferedNow _ _ (Listener _)=pure False
bufferedNow _ _ (Datagram _)=pure False
bufferedNow g f obj=streamHandle g f obj >>= \h -> H.hWaitForInput h 0 `E.catch` \(e::E.IOException) -> if isEOFError e then pure True else E.throwIO e

-- | The descriptor 'wait' polls; Nothing for an object that never blocks.
descriptor :: Object -> IO (Maybe CInt)
descriptor Memory{}=pure Nothing
descriptor (Listener sock)=Just <$> N.withFdSocket sock pure
descriptor (Datagram sock)=Just <$> N.withFdSocket sock pure
descriptor (SocketStream sock _)=Just <$> N.withFdSocket sock pure
descriptor (Stream h)=(Just . FD.fdFD <$> handleToFd h) `E.catch` \(_::E.SomeException)->pure Nothing


-- Result-bearing operations return expected environmental failures as values.
-- The result includes the size of what was bound.
action :: Runner -> Where -> State -> Term -> String -> [Term] -> IO (State,Int)
action r f s g name args = case (name,args) of
  ("open",[address,mode,out]) -> attempt (openObject r g f address mode) >>= outBind out
  ("close",[h]) -> do
    (k,Resource obj owned)<-object r g f h
    unless owned (fault g f (CodedError "process-stream" "I can't close a process stream (`stdin`, `stdout` or `stderr`)."))
    closeObject obj
    modifyIORef' (resources r) (IM.delete k)
    modifyIORef' (parseCaches r) (IM.delete k)
    modifyIORef' (positions r) (IM.delete k)
    case obj of
      Memory _ (Just (target,written)) -> readIORef written >>= outBind target . StrLit . concat . reverse
      _ -> pure (s,0)
  ("read_line",[h,out]) -> do
    (key,Resource obj _)<-object r g f h
    value <- (lineUsing (logicalChar r g f key obj) >>= pure . maybe (Atom "eof") (Compound "ok" . (:[]) . StrLit)) `E.catch` \(e::E.IOException)->pure(Compound "err"[reason e])
    outBind out value
  ("read_chars",[h,count,out]) -> do
    n<-integer g f count; (key,Resource obj _)<-object r g f h
    value<-attempt (StrLit <$> charsUsing (logicalChar r g f key obj) n)
    outBind out (if n>0 && value==Compound "ok"[StrLit ""] then Atom "eof" else value)
  ("read_bytes",[h,count,out]) -> do
    n<-integer g f count; (_,Resource obj _)<-object r g f h
    value<-attempt $ case obj of
      Memory{} -> byteTerm . BS.pack . map (fromIntegral . fromEnum) <$> readChars g f obj n
      _ -> streamHandle g f obj >>= fmap byteTerm . flip BS.hGet n
    outBind out (if n>0 && value==Compound "ok"[nil] then Atom "eof" else value)
  ("write",[h,t,out]) -> do
    xs<-text g f t; (_,Resource obj _)<-object r g f h
    unitAttempt (writeText g f obj xs) >>= outBind out
  ("write_bytes",[h,t,out]) -> do
    bs<-bytes g f t; (_,Resource obj _)<-object r g f h
    result<-unitAttempt $ case obj of
      Memory{} -> writeText g f obj (map (toEnum . fromIntegral) (BS.unpack bs))
      _ -> streamHandle g f obj >>= \h' -> BS.hPut h' bs >> H.hFlush h'
    outBind out result
  ("say",[nt]) -> say (Atom "stdout") nt Nothing
  ("say",[nt,out]) -> say (Atom "stdout") nt (Just out)
  ("say_to",[h,nt]) -> say h nt Nothing
  ("say_to",[h,nt,out]) -> say h nt (Just out)
  ("phrase_from",[h,nt]) -> parseHandle r f s g h nt
  ("phrase_from_file",[nt,path]) -> do
    result<-attempt(openObject r g f (Compound "file"[path]) (Atom "read"))
    case result of
      Compound "ok"[h]->do
        -- A complete-file parse needs no incremental reads: read the text
        -- and parse it with phrase on the Core, like an inline query.
        (key,Resource obj _)<-object r g f h
        content<-(streamHandle g f obj >>= H.hGetContents') `E.finally` (closeObject obj >> modifyIORef'(resources r)(IM.delete key))
        found<-pureSearch r s [Compound "phrase"[nt,StrLit content]] >>= answer r g f
        maybe (E.throwIO InputFailure) (\(s',size,_)->pure (s',size)) found
      _->fault g f(CodedError "input-failure" ("I couldn't read this input: `"++show result++"`. Use `open` to handle environmental errors."))
  ("accept",[h,out]) -> do
    (_,Resource obj _)<-object r g f h
    case obj of
      Listener sock -> attempt (do
        (peer,_)<-N.accept sock
        (do fd<-N.withFdSocket peer (PIO.dup . Fd); handle<-PIO.fdToHandle fd
            H.hSetEncoding handle H.utf8
            register r (SocketStream peer handle)) `E.onException` N.close peer) >>= outBind out
      _ -> fault g f (TypeError ListeningHandle h)
  ("handle_address",[h,out]) -> do
    (_,Resource obj _)<-object r g f h
    let socket = case obj of SocketStream sk _->Just sk; Listener sk->Just sk; Datagram sk->Just sk; _->Nothing
    case socket of
      Nothing->fault g f (TypeError SocketHandle h)
      Just sk->do
        addr<-N.getSocketName sk
        let value=case (obj,addressTerm addr) of
              (Datagram _,x)->x
              (_,Compound "udp" xs)->Compound "tcp" xs
              (_,x)->x
        outBind out value
  ("wait",[hs,t,out]) -> do
    -- Milliseconds; a negative timeout waits until a handle is ready.
    timeout<-case t of
      IntLit n | n < 0 -> pure (-1)
      _ -> integer g f t
    handles<-case unfoldCons hs of (xs,Nothing)->pure xs; _->fault g f(TypeError HandleList hs)
    objects<-mapM (object r g f) handles
    -- Input already buffered (a parser's read-ahead, an in-memory string, a
    -- handle's buffer) is ready now; otherwise one blocking poll covers
    -- every descriptor until one is readable or the timeout passes.
    buffered<-mapM (\(key,Resource o _)->do
      caches<-readIORef(parseCaches r)
      pos<-IM.findWithDefault 0 key <$> readIORef(positions r)
      cached<-case IM.lookup key caches of Nothing->pure False; Just c->do (_,eof,count)<-readIORef c; pure(eof || pos<count)
      if cached then pure True else bufferedNow g f o) objects
    -- With input already buffered somewhere, the others are polled without
    -- blocking, so every ready handle is reported in the order given (a
    -- listener first in the list is seen alongside a client's data).
    descriptors<-mapM (\(_,Resource o _)->descriptor o) objects
    let pending=[d | (Just d,False)<-zip descriptors buffered]
        limit=if or buffered then 0 else timeout
    flags<-if null pending then (when (not (or buffered) && timeout>=0) (threadDelay (min (maxBound `div` 1000) timeout*1000)) >> pure [])
      else withArrayLen pending $ \n fds->allocaArray n $ \outs->do
        rc<-pollMany fds (fromIntegral n) (fromIntegral limit) outs
        when (rc<0) (fault g f(CodedError "poll-failed" ("Waiting on these handles failed (errno "++show (negate rc)++").")))
        map (/=0) <$> peekArray n outs
    let assign ((_,True):rest) xs=True:assign rest xs
        assign ((Just _,False):rest) (x:xs)=x:assign rest xs
        assign ((Just _,False):rest) []=False:assign rest []
        assign ((Nothing,False):rest) xs=True:assign rest xs
        assign [] _=[]
        available=assign (zip descriptors buffered) flags
    outBind out (mkList [h | (h,True)<-zip handles available] Nothing)
  ("send_to",[h,address,payload,out]) -> do
    (_,Resource obj _)<-object r g f h; bs<-bytes g f payload
    case obj of
      Datagram sock -> do
        addr<-udpAddress g f address
        unitAttempt (void(NB.sendTo sock bs addr)) >>= outBind out
      _->fault g f(TypeError DatagramHandle h)
  ("recv_from",[h,count,out]) -> do
    n<-integer g f count; (_,Resource obj _)<-object r g f h
    case obj of
      Datagram sock -> attempt (do (bs,addr)<-NB.recvFrom sock n; pure(Compound "packet"[addressTerm addr,byteTerm bs])) >>= outBind out
      _->fault g f(TypeError DatagramHandle h)
  ("getenv",[key,out]) -> do
    k<-text g f key; v<-lookupEnv k
    outBind out (maybe (Compound "err"[Atom "enoent"]) (Compound "ok" . (:[]) . StrLit) v)
  ("now",[out]) -> getPOSIXTime >>= outBind out . FloatLit . realToFrac
  ("monotonic",[out]) -> getMonotonicTimeNSec >>= outBind out . IntLit . fromIntegral
  ("sleep",[ms]) -> integer g f ms >>= \n -> threadDelay (min (maxBound `div` 1000) n*1000) >> pure (s,0)
  ("random_seed",[out]) -> getMonotonicTimeNSec >>= outBind out . IntLit . fromIntegral
  ("list_dir",[path,out]) -> text g f path >>= \p -> attempt (flip mkList Nothing . map StrLit <$> D.listDirectory p) >>= outBind out
  ("stat",[path,out]) -> do
    p<-text g f path
    attempt (do directory<-D.doesDirectoryExist p; exists<-D.doesPathExist p
                unless exists (E.ioError (mkIOError doesNotExistErrorType "stat" Nothing (Just p)))
                size<-if directory then pure 0 else D.getFileSize p
                pure(Compound "stat"[Atom(if directory then "directory" else "file"),IntLit size])) >>= outBind out
  ("remove",[path,out]) -> text g f path >>= \p -> unitAttempt (D.removeFile p) >>= outBind out
  ("rename",[a,b,out]) -> do x<-text g f a; y<-text g f b; unitAttempt(D.renamePath x y)>>=outBind out
  ("make_dir",[path,out]) -> text g f path >>= \p -> unitAttempt (D.createDirectory p) >>= outBind out
  ("halt",[n]) -> integer g f n >>= E.throwIO . Halt
  _ -> fault g f (UnknownPredicate(name,length args))
  where
    -- Weighing the value also computes it: text still to be computed would
    -- hold on to what it was read into.
    outBind target value=do
      let !size=weigh value
      s'<-requireBind g f s target value
      pure (s',size)
    say h nt out=do
      (xs,s',size)<-renderGrammar r g f s nt
      (_,Resource obj _)<-object r g f h
      result<-unitAttempt(writeText g f obj xs)
      case out of
        Just target->(\s''->(s'',size+weigh result)) <$> requireBind g f s' target result
        Nothing->if result==Atom "ok" then pure (s',size) else fault g f (CodedError "output-failure" ("I couldn't write this output: `"++show result++"`. Use the form of `say` that returns a result to handle the error."))

addressTerm :: N.SockAddr -> Term
addressTerm (N.SockAddrInet port host)=let(a,b,c,d)=N.hostAddressToTuple host in Compound "udp"[StrLit(intercalate "."(map show[a,b,c,d])),IntLit(fromIntegral port)]
addressTerm (N.SockAddrUnix path)=Compound "unix"[StrLit path]
addressTerm other=StrLit(show other)
udpAddress :: Term -> Where -> Term -> IO N.SockAddr
udpAddress g f (Compound "udp"[host,port])=do
  h<-text g f host; n<-integer g f port
  when(n>65535)(fault g f(TypeError PortNumber port))
  as<-N.getAddrInfo (Just N.defaultHints{N.addrSocketType=N.Datagram,N.addrFamily=N.AF_INET}) (Just h)(Just(show n))
  case as of a:_->pure(N.addrAddress a); _->E.ioError(userError "address resolution failed")
udpAddress g f t=fault g f(TypeError UdpAddress t)

-- Implemented below: the parser keeps read-ahead in a handle-owned cache so
-- grammar alternatives can rewind without repeating external reads.
parseHandle :: Runner -> Where -> State -> Term -> Term -> Term -> IO (State,Int)
parseHandle r f s g h nt = do
  (key,Resource obj _)<-object r g f h
  caches<-readIORef(parseCaches r)
  cache<-case IM.lookup key caches of
    Just c->pure c
    Nothing->do c<-newIORef(IM.empty,False,0); modifyIORef'(parseCaches r)(IM.insert key c); pure c
  pos<-IM.findWithDefault 0 key <$> readIORef(positions r)
  let input=Compound "$input"[IntLit(fromIntegral key),IntLit(fromIntegral pos)]
      out=Var(R.ssFresh s)
      target=case nt of Atom n->Compound n[input,out]; Compound n as->Compound n(as++[input,out]); _->Compound "call"[nt,input,out]
  result<-parseGoals r f key obj cache s{R.ssFresh=R.ssFresh s+1} [target] (pure . Just)
  case result of
    Nothing->E.throwIO InputFailure
    Just found->do
      let force n=do
            (known,eof,count)<-readIORef cache
            case IM.lookup n known of
              Just c->(c:) <$> force(n+1)
              Nothing | eof->pure []
              Nothing->do
                c<-readChar g f obj
                case c of
                  Nothing->writeIORef cache(known,True,count)>>pure []
                  Just ch->writeIORef cache(IM.insert n ch known,False,count+1)>>force n
          materialize term=case term of
            Compound "$input"[IntLit k,IntLit n] | k==fromIntegral key -> mkList . map CharLit <$> force(fromInteger n) <*> pure Nothing
            Compound name xs->Compound name <$> mapM materialize xs
            _->pure term
      values<-mapM (\v->(,) v <$> materialize(walkS found(Var v))) (IS.toList(IS.fromList(termVarIds nt)))
      stop<-case walkS found out of
        Compound "$input"[IntLit k,IntLit n] | k==fromIntegral key ->pure(fromInteger n)
        Atom "nil" -> do _<-force pos; (_,_,n)<-readIORef cache; pure n
        rest->fault g f(TypeError StreamRemainder rest)
      modifyIORef'(positions r)(IM.insert key stop)
      modifyIORef' cache (\(known,eof,n)->(IM.filterWithKey (\k _->k>=stop) known,eof,n))
      -- A variable the grammar left unbound stays so: bound to itself, it
      -- would never dereference.
      pure (conclude s found [(v,t) | (v,t)<-values, t/=Var v])

-- CPS depth-first parsing, with an immutable substitution per alternative.
-- Only head/list unification asks the stream for another character.
parseGoals :: Runner -> Where -> Int -> Object -> IORef(IM.IntMap Char,Bool,Int) -> State -> [Term] -> (State -> IO(Maybe State)) -> IO(Maybe State)
parseGoals _ _ _ _ _ s [] done=done s
parseGoals r f key obj cache s (goal:goals) done = do
  let next st=parseGoals r f key obj cache st goals done
      one t cont=parseGoals r f key obj cache s [t] cont
      behind=walk(substitution s)
      -- Goals are looked at one level at a time: they can hold long lists.
      g=behind goal
      problem=fault(walkS s goal) f
      tryAnswers outcomes=case outcomes of
        []->pure Nothing
        Answer _ st size:rest->size `seq` next st >>= maybe (tryAnswers rest)(pure . Just)
        Failed e:_->problem e
        DepthLimit:_->problem(CodedError "depth-limit" "I reached the search depth limit while parsing with this grammar.")
  case g of
    Atom "true"->next s
    Atom "fail"->pure Nothing
    Compound ","[a,b]->parseGoals r f key obj cache s (a:b:goals) done
    Compound ";"[a,b]
      | Compound "->"[c,t]<-behind a->do
          found<-one c (pure . Just)
          maybe (one b next)(\st->parseGoals r f key obj cache st [t] next) found
      | otherwise->one a next >>= maybe (one b next)(pure . Just)
    Compound "->"[c,t]->one(Compound ";"[Compound "->"[c,t],Atom "fail"]) next
    Compound "once"[a]->one a (pure . Just) >>= maybe (pure Nothing) next
    Compound "not"[a]->one a (pure . Just) >>= maybe (next s)(const(pure Nothing))
    Compound "unify"[a,b]->streamUnify r f key obj cache s a b >>= maybe(pure Nothing) next
    Compound "seq"[xs,a,b]->case behind xs of
      v@(Var _)->prefixes s [] a b v next
      _->case unfoldCons(walkS s xs) of
        (cs,Nothing)->streamUnify r f key obj cache s a (mkList cs(Just b)) >>= maybe(pure Nothing) next
        _->problem(TypeError TerminalList(walkS s xs))
    Compound "call"(callee:extra)->case behind callee of
      Atom n->one(Compound n extra) next
      Compound n as->one(Compound n(as++extra)) next
      _->problem(InstantiationError(walkS s goal))
    _ | isEffect g->problem(CodedError "effect-in-text" "I can't run an effect inside a text grammar.")
      | Just p<-functorOf g >>= (`lookupPred` program r) ->
          let clauses []=pure Nothing
              clauses(cl:rest)=do
                let base=R.ssFresh s; st=s{R.ssFresh=base+clauseNVars cl}
                matched<-streamUnify r f key obj cache st g (renameTerm base(clauseHead cl))
                found<-maybe(pure Nothing)(\st'->parseGoals r f key obj cache st' (map(renameBody base)(clauseBody cl)) next) matched
                maybe(clauses rest)(pure . Just) found
          in clauses(IM.elems(predClauses p))
      | otherwise->tryAnswers(ask (program r) (naming r) s [g])
  where
    prefixes st rev input output target next=do
      candidate<-streamUnify r f key obj cache st input output
      result<-case candidate of Nothing->pure Nothing; Just st'->bind goal f st' target(mkList(reverse rev)Nothing)>>=maybe(pure Nothing) next
      case result of
        Just _->pure result
        Nothing->do
          let v=R.ssFresh st; c=Var v; tail'=Var(v+1)
          matched<-streamUnify r f key obj cache st{R.ssFresh=v+2} input(cons c tail')
          maybe(pure Nothing)(\st'->prefixes st' (walkS st' c:rev) (walkS st' tail') output target next) matched

streamUnify :: Runner -> Where -> Int -> Object -> IORef(IM.IntMap Char,Bool,Int) -> State -> Term -> Term -> IO(Maybe State)
streamUnify r f key obj cache s a0 b0 =
  let a=walk(stSubst(R.ssStore s)) a0; b=walk(stSubst(R.ssStore s)) b0
      input t=case t of Compound "$input"[IntLit k,IntLit n] | k==fromIntegral key->Just(fromInteger n); _->Nothing
      materialize n=do
        (known,eof,count)<-readIORef cache
        case IM.lookup n known of
          Just c->pure(cons(CharLit c)(Compound "$input"[IntLit(fromIntegral key),IntLit(fromIntegral(n+1))]))
          Nothing | eof->pure nil
          Nothing | n==count->do
            c<-readChar a0 f obj
            case c of
              Nothing->writeIORef cache(known,True,count)>>pure nil
              Just ch->writeIORef cache(IM.insert n ch known,False,count+1)>>materialize n
          _->fault a0 f(CodedError "stream-offset" "This stream offset is invalid.")
  in case (a,b) of
    (Var _,_)->bind a0 f s a b
    (_,Var _)->bind a0 f s a b
    _ | a==b->pure(Just s)
      | Just n<-input a -> materialize n >>= \x->streamUnify r f key obj cache s x b
      | Just n<-input b -> materialize n >>= \x->streamUnify r f key obj cache s a x
    (Compound x xs,Compound y ys) | x==y,length xs==length ys ->foldM (\state pair->case state of Nothing->pure Nothing; Just st->uncurry(streamUnify r f key obj cache st) pair)(Just s)(zip xs ys)
    _->bind a0 f s a b
