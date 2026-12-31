{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE UnliftedFFITypes #-}

-- | Doing one search on several cores.
--
-- The engine ("Infera.Core.Run") knows which part of a running findall or
-- count can be done apart from the rest, and makes a 'Share' of it. Here is
-- what does not depend on the engine: which cores are free, the threads that
-- do the shares, and the ticker, which makes a running search stop now and
-- then to see whether it should give something away. The program has no say
-- in it and cannot tell, except by the time it takes.
--
-- See docs/2026-12-31-PARALLEL-FINDALL.md.
module Infera.Core.Share
  ( -- * Whether to share
    Sharing (..),
    sharing,
    setSharing,
    sharesGiven,
    sharesHandedBack,
    searchesRunning,
    describe,

    -- * Searches
    Search,
    newSearch,
    overseen,
    giveWay,
    stopIfCancelled,

    -- * Whether it is worth it
    clock,
    beginWork,
    affordable,
    charge,
    passOver,
    caughtUp,
    slice,

    -- * Shares
    Share,
    newShare,
    withCore,
    reclaim,
    beginsAgain,
    isExpected,
    cameToNothing,
    discard,
    discardAll,

    -- * What comes of them
    Following,
    leave,
    Harvest (..),
    harvest,
    harvestUntil,

    -- * Stores to work in
    spareStore,
    returnStore,

    -- * Memory
    roomFor,
    handBack,
    guardHeap,
    awaitGuard,
    takeSomeBack,
  )
where

import Control.Concurrent
import Control.Exception (AsyncException (HeapOverflow), Exception, SomeException, allowInterrupt, evaluate, fromException, mask, mask_, throwIO, try, uninterruptibleMask_)
import Control.Monad (filterM, forM, forM_, forever, unless, void, when)
import Data.Array.Base (unsafeRead, unsafeWrite)
import Data.Array.IO (IOUArray)
import Data.IORef (IORef, atomicWriteIORef, modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (partition, stripPrefix)
import Data.Maybe (isJust, isNothing, mapMaybe)
import Foreign.C.Types (CInt (..), CUInt (..), CULLong (..))
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.StablePtr (newStablePtr)
import Foreign.Storable (pokeElemOff)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Exts (Weak#)
import GHC.Weak (Weak (..), deRefWeak)
import Infera.Core.Atomic (change)
import Infera.Core.Jit.IR (stateNStackLimIdx)
import Infera.Core.Store (NativeRoom (..), Rooms (byPredicate), Store (nativeRooms, regs), Symbols, copyBytesNeeded, initialCollectLimit, mayGrow, newSmallStore, outgrown, rCAP, rGCLIM, rLIMIT, storeBytes)
import System.Environment (lookupEnv)
import System.IO.Unsafe (unsafeInterleaveIO, unsafePerformIO)
import System.Mem (performMajorGC)
import Text.Read (readMaybe)

-- ─── whether to share ────────────────────────────────────────────────────────

data Sharing
  = -- | one step after the other, on one core (@INFERA_PARALLEL=0@)
    Alone
  | -- | once a search has lasted long enough, whenever a core is free
    WhenWorthwhile
  | -- | For tests: at every so many calls, whatever the cost. With True the
    -- shares go to other threads, and with False the search that gave one away
    -- does it itself when it needs the result, so that a run can be repeated.
    -- (@INFERA_PARALLEL=threads:N@ and @INFERA_PARALLEL=here:N@)
    AtEveryCall !Int !Bool
  deriving (Eq, Show)

sharingRef :: IORef Sharing
sharingRef = unsafePerformIO $ do
  setting <- lookupEnv "INFERA_PARALLEL"
  newIORef $ case setting of
    Just "0" -> Alone
    Just text
      | Just every <- stripPrefix "here:" text >>= readMaybe, every > 0 -> AtEveryCall every False
      | Just every <- stripPrefix "threads:" text >>= readMaybe, every > 0 -> AtEveryCall every True
    _ -> WhenWorthwhile
{-# NOINLINE sharingRef #-}

sharing :: IO Sharing
sharing = readIORef sharingRef

-- | For tests. It holds for the whole process, from the next search on.
setSharing :: Sharing -> IO ()
setSharing = atomicWriteIORef sharingRef

givenRef :: IORef Int
givenRef = unsafePerformIO (newIORef 0)
{-# NOINLINE givenRef #-}

-- | How many shares the process has made.
sharesGiven :: IO Int
sharesGiven = readIORef givenRef

handedBackRef :: IORef Int
handedBackRef = unsafePerformIO (newIORef 0)
{-# NOINLINE handedBackRef #-}

-- | How many of them ended without a result, so that the work had to be done
-- by the search that had given it away. For tests.
sharesHandedBack :: IO Int
sharesHandedBack = readIORef handedBackRef

-- | How many searches run now that may be shared. For tests.
-- | The state of all this in a line, for a test that has stopped getting on.
describe :: IO String
describe = do
  cores <- getNumCapabilities
  given <- sharesGiven
  back <- sharesHandedBack
  runners <- readIORef running
  places <- readIORef busy
  present <- readIORef ticker
  asleep <- traverse (readIORef . tiAsleep) present
  kept <- spStores <$> readIORef spares
  pure (unwords
    [ "cores", show cores, "given", show given, "handed back", show back, "running", show (IM.keys runners),
      "busy", show (IM.toList places), "ticker", show (fmap (\t -> (tiHome t, tiCores t)) present, asleep),
      "spares", show (fmap length kept) ])

searchesRunning :: IO Int
searchesRunning = IM.size <$> readIORef running

-- ─── searches ────────────────────────────────────────────────────────────────

-- | A search that may give parts of itself away: the query's own, or the work
-- on a share. Its shares have results of type @a@.
data Search a = Search
  { seKey :: !Int,
    -- | the account of the query's own search, which its shares are part of
    seLedger :: !(IORef Ledger),
    -- | The registers of the store that it works in. Not the store itself:
    -- whoever waits to fetch the result of a share holds on to its search.
    seRegisters :: !(IOUArray Int Int),
    -- | when it began to pass over solutions
    sePassing :: !(IORef Began),
    -- | How long the search has worked, if it is the work on a share, and all
    -- those whose results it has used.
    seWork :: !(IORef Int),
    -- | whether it is the query's own
    seAlone :: !Bool,
    -- | whether it is entered as one that runs now, see 'goOn'
    seRuns :: !(IORef Bool),
    -- | whether its result is wanted
    seInterest :: !(IORef Interest),
    -- | what it has given away and not got back yet
    seGiven :: !(IORef [Share a])
  }

-- | Whether the result of a search is wanted.
data Interest
  = Wanted
  | -- | Something has interrupted the search that wants it. Whoever wants that
    -- one may come back to it or not.
    Interrupted
  | -- | Nobody will ever want it. The search that gave this work away does it
    -- itself, if it does not end as well.
    Unwanted
  deriving (Eq)

lastKey :: IORef Int
lastKey = unsafePerformIO (newIORef 0)
{-# NOINLINE lastKey #-}

newKey :: IO Int
newKey = change lastKey (\n -> (n + 1, n + 1))

-- | A search in this store, on behalf of another if it is the work on a share.
newSearch :: Maybe (Search a) -> Store -> IO (Search a)
newSearch giver store = do
  began <- beginWork
  search <- Search
    <$> newKey
    <*> maybe (newIORef (Ledger (beTime began) 0 0 0 0)) (pure . seLedger) giver
    <*> pure (regs store)
    <*> newIORef began
    <*> newIORef 0
    <*> pure (isNothing giver)
    <*> newIORef False
    <*> newIORef Wanted
    <*> newIORef []
  unless (isNothing giver) $ mayGrow store (Just (claimRoom search))
  pure search

-- ─── whether it is worth it ──────────────────────────────────────────────────

-- | What a query's search and all its shares have cost together. All times are
-- in nanoseconds.
data Ledger = Ledger
  { leBegan :: !Int,
    -- | how many of them are running now
    leRunning :: !Int,
    -- | The time they have worked is this and the present time for each that runs.
    leWorked :: !Int,
    -- | how much of it went into giving work away
    leSpent :: !Int,
    -- | and how much was in vain: it went into passing over solutions that
    -- belong to others, or into work that was not finished
    lePassed :: !Int
  }

-- | The time in nanoseconds, from some fixed moment on.
clock :: IO Int
clock = fromIntegral <$> getMonotonicTimeNSec

-- | When a thread began with something: the time, the processor time that the
-- thread had used until then, and how many collections there had been.
data Began = Began {beTime :: !Int, beUsed :: !Int, beCollections :: !Int}

beginWork :: IO Began
beginWork = Began <$> clock <*> (fromIntegral <$> threadTime) <*> (fromIntegral <$> collections)

-- | How long the thread has worked since then. If another program had the core
-- in the meantime, that does not count.
workSince :: Began -> Began -> Int
workSince began now =
  -- A thread of the program can move to another one of the system, of which
  -- nothing is known then but the time.
  max 0 (min (beTime now - beTime began) (beUsed now - beUsed began))

foreign import ccall unsafe "infera_thread_time" threadTime :: IO CULLong

foreign import ccall unsafe "infera_collections" collections :: IO CULLong

update :: Search a -> (Ledger -> Ledger) -> IO ()
update search f = change (seLedger search) (\ledger -> (f ledger, ()))

-- | Whether a search may now spend so much time on giving work away. That is
-- to take no more than a sixteenth of all the time that the query has worked,
-- so that it lasts hardly longer than it would alone, whatever comes of it.
-- What the shares do in vain besides may take a quarter: it keeps nobody
-- waiting, but other programs could use the cores too.
affordable :: Search a -> Int -> Int -> IO Bool
affordable search now cost = do
  ledger <- readIORef (seLedger search)
  let worked = leWorked ledger + now * leRunning ledger
  pure (16 * (leSpent ledger + cost) <= worked && 4 * (leSpent ledger + lePassed ledger) <= worked)

-- | The work since then went into giving something away, whether or not
-- anything came of it. It was expected to take so long. That is what counts if
-- there was a collection in the meantime: the thread may have waited for
-- milliseconds until all others had stopped, and that is work to the system.
charge :: Search a -> Began -> Int -> IO ()
charge search began expected = do
  now <- beginWork
  let spent = workSince began now
      cost = if beCollections now == beCollections began then spent else min expected spent
  update search (\l -> l {leSpent = leSpent l + cost})

-- | A search passes over solutions from here on, which others have found.
passOver :: Search a -> IO ()
passOver search = beginWork >>= writeIORef (sePassing search)

-- | It is done with that, and can give some of its own away from now on. The
-- result is the time.
caughtUp :: Search a -> IO Int
caughtUp search = do
  now <- beginWork
  began <- readIORef (sePassing search)
  inVain search (workSince began now)
  askIfFree search
  pure (beTime now)

-- | So much work has been done in vain.
inVain :: Search a -> Int -> IO ()
inVain search work = update search (\l -> l {lePassed = lePassed l + work})

-- | How much work a search should keep for itself when it gives the rest away
-- at this cost: enough to make that worth it, and in a long search so much
-- that every core has to come back for more a few times, which makes them end
-- at about the same time.
slice :: Search a -> Int -> Int -> IO Int
slice search now cost = do
  cores <- getNumCapabilities
  ledger <- readIORef (seLedger search)
  pure (max (16 * cost) ((now - leBegan ledger) `div` (2 * cores)))

-- ─── searches that run ───────────────────────────────────────────────────────

-- | A search that runs and may give something away.
data Runner = Runner
  { ruStore :: !Store,
    -- | how much memory its store may take, in bytes, if it is the work on a
    -- share (see 'claimRoom')
    ruClaim :: !Int,
    -- | 'takeBack' and 'keptBelow', if it is a query's own search
    ruTakeBack :: !(Maybe (Bool -> IO Bool)),
    ruKept :: !(Maybe (IO (IM.IntMap Int)))
  }

-- | All of them, by key.
running :: IORef (IM.IntMap Runner)
running = unsafePerformIO (newIORef IM.empty)
{-# NOINLINE running #-}

-- | Run a search that may be shared: the ticker looks after it meanwhile, and
-- when an exception ends it, the work on its shares ends too.
--
-- An answer is worked out inside a lazy list. If something interrupts that
-- from outside, such as a time limit, the runtime keeps the unfinished work,
-- and whoever looks at the list again goes on from there. So the exception is
-- passed on in the same way, as one from outside, and the search can be taken
-- up again here, shares and all. It may then be in the middle of a share that
-- it was doing itself.
--
-- If there is no room for the work on a share ('handBack'), that ends, and the
-- result is nothing.
--
-- Nothing can interrupt what is done here before and after.
overseen :: Search a -> Store -> IO r -> IO (Maybe r)
overseen search store body = do
  found <- unsafeInterleaveIO body
  let go = do
        outcome <- mask $ \restore -> do
          wantShares search
          claimed <- if seAlone search then pure 0 else storeBytes store
          let own x = if seAlone search then Just x else Nothing
              runner = Runner store claimed (own (takeBack search)) (own (keptBelow search))
          change running (\others -> (IM.insert (seKey search) runner others, ()))
          goOn search
          wakeTicker
          began <- beginWork
          outcome <- try (restore (evaluate found))
          now <- beginWork
          modifyIORef' (seWork search) (+ workSince began now)
          change running (\others -> (IM.delete (seKey search) others, ()))
          pause search
          case outcome of
            Right r -> pure (Just (Just r))
            Left failure
              -- An overflow is raised here if the work wanted a block that is
              -- larger than the heap may be.
              | Just NoRoom <- fromException failure -> Just Nothing <$ handedBack
              | isOverflow failure && not (seAlone search) -> Just Nothing <$ handedBack
              | otherwise -> Nothing <$ interrupted search failure
        maybe go pure outcome
      handedBack = do
        discardAll search
        readIORef (seWork search) >>= inVain search
        change handedBackRef (\n -> (n + 1, ()))
  go

-- | This has interrupted a search, which is not entered as one that runs any
-- more. Pass it on. If this returns, someone has come back to the search.
interrupted :: Search a -> SomeException -> IO ()
interrupted search failure = do
  unwanted <- (== Unwanted) <$> readIORef (seInterest search)
  if unwanted then discardAll search else stopShares search
  interruptMyself failure

interruptMyself :: Exception e => e -> IO ()
interruptMyself failure = myThreadId >>= \self -> throwTo self failure

isOverflow :: SomeException -> Bool
isOverflow failure = case fromException failure of
  Just HeapOverflow -> True
  _ -> False

data Cancelled = Cancelled deriving (Show)

instance Exception Cancelled

-- | A search that has waited for a share may want to go on on this core.
giveWay :: IO ()
giveWay = yield

-- | To be called at each stop, after anything that was given away there.
stopIfCancelled :: Search a -> IO ()
stopIfCancelled search = readIORef (seInterest search) >>= \interest -> case interest of
  Wanted -> pure ()
  Interrupted -> interruptMyself Cancelled
  Unwanted -> handBack

isWanted :: Search a -> IO Bool
isWanted search = (== Wanted) <$> readIORef (seInterest search)

-- ─── shares ──────────────────────────────────────────────────────────────────

-- | A part of a search that someone else may do. Whoever claims it first does
-- it: the thread that was started for it, or the search that gave it away and
-- finds that nobody has begun.
data Share a = Share
  { shBy :: !(IORef By),
    -- | Filled once the thread that claimed it has stopped working on it.
    shStopped :: !(MVar End),
    -- | the search that the work consists of
    shSearch :: !(Search a),
    -- | The work itself, which can be interrupted and then taken up again by
    -- any thread (see 'overseen'), until the result has been fetched. There is
    -- none if there was no room for it.
    shWork :: !(IORef (Maybe a)),
    -- | what to do with its store if nobody ever begins
    shUnused :: !(IORef (IO ())),
    -- | what it is part of, once the search that gave it away has left it to
    -- others
    shPart :: !(IORef (Maybe (Following a)))
  }

-- | Who does a share.
data By
  = Nobody
  | Another
  | -- | the search that needs the result, in the store that was made for it
    Itself
  deriving (Eq)

-- | How the thread that claimed a share has left it.
data End
  = -- | something has stopped it, and whoever needs the result goes on with it
    Unfinished
  | -- | with a result
    Done
  | -- | without one, so that the work has to be done again
    Nought
  deriving (Eq)

-- | Give away work, which is done by the second search, on behalf of the
-- first. The last argument is for the case that nobody ever begins.
newShare :: Search a -> Search a -> IO (Maybe a) -> IO () -> IO (Share a)
newShare giver search work unused = change givenRef (\n -> (n + 1, ())) >> shareOf giver search work unused

shareOf :: Search a -> Search a -> IO (Maybe a) -> IO () -> IO (Share a)
shareOf giver search work unused = do
  share <- Share <$> newIORef Nobody <*> newEmptyMVar <*> pure search <*> (unsafeInterleaveIO work >>= newIORef) <*> newIORef unused <*> newIORef Nothing
  readIORef (seGiven giver) >>= filterM (fmap not . isOver) >>= setGiven giver . (share :)
  pure share
  where
    -- Nobody wants it, and nobody works on it any more.
    isOver share = do
      expected <- isExpected share
      by <- readIORef (shBy share)
      working <- isNothing <$> tryReadMVar (shStopped share)
      pure (not expected && not (by == Another && working))

-- | Change what a search has given away. The list is worked out here, as it
-- would keep what is not on it any more otherwise, and all that has come of it.
setGiven :: Search a -> [Share a] -> IO ()
setGiven search shares = length shares `seq` atomicWriteIORef (seGiven search) shares

-- | Whether nobody has begun with a share, who is claiming it now. What is to
-- be done in that case with a store that nobody uses comes with it.
claim :: By -> Share a -> IO (Maybe (IO ()))
claim who share = do
  mine <- change (shBy share) (\by -> if by == Nobody then (who, True) else (by, False))
  if mine then Just <$> readIORef (shUnused share) <* writeIORef (shUnused share) (pure ()) else pure Nothing

-- | Take a share back with which nobody has begun yet, if that is so.
reclaim :: Search a -> Share a -> IO Bool
reclaim search share = claim Itself share >>= \mine -> case mine of
  Nothing -> pure False
  Just unused -> do
    writeIORef (shWork share) Nothing
    received search share False
    True <$ unused

-- | The search does again what it has done since it gave this share away.
beginsAgain :: Search a -> Share a -> IO ()
beginsAgain search share = do
  now <- clock
  began <- readIORef (sePassing (shSearch share))
  inVain search (now - beTime began)

-- | Whether there may still be a result. Another thread can put an end to that
-- at any time ('relieve').
isExpected :: Share a -> IO Bool
isExpected share = (/= Unwanted) <$> readIORef (seInterest (shSearch share))

-- | Whether it is known already that there will be no result.
cameToNothing :: Share a -> IO Bool
cameToNothing share = do
  expected <- isExpected share
  if expected then (== Just Nought) <$> tryReadMVar (shStopped share) else pure True

-- | The result of a share, for the search that needs it, which gets it once.
-- If there is none, the work has to be done again, from where it was given
-- away.
result :: Search a -> Share a -> IO (Maybe a)
result search share = do
  mine <- claim Itself share
  when (isNothing mine) $ do
    ready <- tryReadMVar (shStopped share)
    when (isNothing ready) $ do
      -- This core is free for others in the meantime.
      pause search
      _ <- readMVar (shStopped share)
      goOn search
      stopIfCancelled search
    atomicWriteIORef (shBy share) Itself
  -- What is not done yet is done here. The time is that search's then.
  countTime search False
  found <- readIORef (shWork share) >>= evaluate
  countTime search True
  writeIORef (shWork share) Nothing
  received search share (isJust found)
  pure found

-- | A search does not have to think of this share any more. If there was a
-- result, it has to think of what that search has left to others instead.
-- Only the thread that does the search changes its list, all at once.
received :: Search a -> Share a -> Bool -> IO ()
received search share came = do
  others <- filter ((/= key share) . key) <$> readIORef (seGiven search)
  below <- if came then readIORef (seGiven (shSearch share)) else pure []
  setGiven search (below ++ others)
  -- That search may go on once more ('harvest').
  work <- readIORef (seWork (shSearch share))
  writeIORef (seWork (shSearch share)) 0
  when came $ modifyIORef' (seWork search) (+ work)
  where
    key = seKey . shSearch

-- | Stop the work on a share and on all that it has given away. The first
-- argument is why.
stop :: Interest -> Share a -> IO ()
stop interest share = do
  let search = shSearch share
  -- A search puts a share on its list before it looks at this. So either it
  -- sees it and stops that share itself, or the share is on the list here.
  _ <- changeInterest interest search
  poke search
  readIORef (seGiven search) >>= mapM_ (stop interest)

-- | What is unwanted stays so. The result is what it is now.
changeInterest :: Interest -> Search a -> IO Interest
changeInterest interest search = change (seInterest search) $ \present ->
  let new = if present == Unwanted then Unwanted else interest in (new, new)

-- | The result of a share will never be wanted, so nothing of it is kept, nor
-- of what it has given away.
discard :: Share a -> IO ()
discard share = do
  stop Unwanted share
  forget share
  where
    forget s = do
      writeIORef (shWork s) Nothing
      writeIORef (shUnused s) (pure ())
      below <- readIORef (seGiven (shSearch s))
      mapM_ letGoOf below
      mapM_ forget below

-- | The same for everything that a search has given away, which will not go on
-- with any of it itself.
discardAll :: Search a -> IO ()
discardAll search = readIORef (seGiven search) >>= mapM_ (\share -> letGoOf share >> discard share)

-- | Something has interrupted a search. Stop the work on all that it has given
-- away.
stopShares :: Search a -> IO ()
stopShares search = readIORef (seGiven search) >>= mapM_ (stop Interrupted)

-- | Someone has come back to it. What still runs can go on, and the search
-- itself will do what has stopped, when it comes to that.
wantShares :: Search a -> IO ()
wantShares search = readIORef (seGiven search) >>= mapM_ (\share -> do
  now <- changeInterest Wanted (shSearch share)
  when (now == Wanted) (wantShares (shSearch share)))

-- ─── what is left to others ──────────────────────────────────────────────────

-- A share usually gives something away as well, and so does the search that
-- does that, and so on: with ten cores there can be a thousand of them in ten
-- seconds. If each waited for the next one, none of their stores would be free
-- before the last one is done, and there would soon be no memory for more. So
-- a search on behalf of another one ends when all that it has left to do is
-- what it has given away. Whoever fetches its result has to fetch what follows
-- ('harvest').
--
-- If nothing comes of one of these shares, the search that gave it away goes
-- on with it. It keeps what it needs for that, but only until the share is
-- done. So of all these searches only those are still there which gave away
-- something that is being worked on now.

-- | Something that a search has left to others. The shares that belong
-- together come one after the other.
data Following a = Following
  { foShares :: ![Share a],
    -- | How the search goes on if nothing has come of one of them. Nobody
    -- needs that any more, or there is no memory for it, if it is not there.
    foInstead :: !(IORef (Maybe (Instead a)))
  }

data Instead a = Instead
  { -- | The search does the work of all of these shares. It is told whether
    -- that is on behalf of the query's own search.
    inWork :: Bool -> IO (Maybe a),
    inSearch :: !(Search a),
    -- | how many bytes the search has kept for this and everything else that
    -- it has left
    inBytes :: !Int,
    -- | for how much of that it may still be needed
    inNeeded :: !(IORef Int),
    -- | whether it has gone on once
    inUsed :: !(IORef Bool),
    -- | what to do with its store if it is never needed
    inUnused :: IO ()
  }

-- | A search on behalf of another one has stopped, and this is what it leaves
-- to others: groups of shares, each with what to do if nothing comes of one of
-- them. If nothing of that kind can happen any more, the store is free
-- (@free@). If it can, the search keeps only what it needs (@keep@), which
-- tells how many bytes that is, and what to do if it is never needed.
leave :: Search a -> IO () -> IO (Int, IO ()) -> [([Share a], Bool -> IO (Maybe a))] -> IO [Following a]
leave search free keep groups = do
  finished <- and <$> mapM (haveCome . fst) groups
  if finished
    then do
      free
      forM groups $ \(shares, _) -> Following shares <$> newIORef Nothing
    else do
      (bytes, unused) <- keep
      needed <- newIORef (length groups)
      used <- newIORef False
      forM groups $ \(shares, work) -> do
        part <- Following shares <$> newIORef (Just (Instead work search bytes needed used unused))
        forM_ shares $ \share -> atomicWriteIORef (shPart share) (Just part)
        letGoIfDone part
        pure part

-- | Whether there is a result of each of them.
haveCome :: [Share a] -> IO Bool
haveCome shares = and <$> mapM (fmap (== Just Done) . tryReadMVar . shStopped) shares

-- | To be called when one of the shares is done.
letGoIfDone :: Following a -> IO ()
letGoIfDone part = haveCome (foShares part) >>= \done -> when done (letGo part)

-- | The search that has left this to others will not go on with it.
letGo :: Following a -> IO ()
letGo part = change (foInstead part) (\instead -> (Nothing, instead)) >>= mapM_ (\instead -> do
  others <- change (inNeeded instead) (\n -> (n - 1, n - 1))
  used <- readIORef (inUsed instead)
  when (others == 0 && not used) (inUnused instead))

-- | The same for what a share is part of.
letGoOf :: Share a -> IO ()
letGoOf share = readIORef (shPart share) >>= mapM_ letGo

-- | How many bytes searches have kept to be able to go on with something that
-- they have left to others, of all that is done on behalf of this one, by
-- their keys.
keptBelow :: Search a -> IO (IM.IntMap Int)
keptBelow search = readIORef (seGiven search) >>= fmap IM.unions . mapM (\share -> do
  instead <- readIORef (shPart share) >>= maybe (pure Nothing) (readIORef . foInstead)
  let own = maybe IM.empty (\i -> IM.singleton (seKey (inSearch i)) (inBytes i)) instead
  IM.union own <$> keptBelow (shSearch share))

-- | What has come of some shares and of all that follows them.
data Harvest a
  = -- | the results, the last one first
    Harvest [a]
  | -- | this one, which ends the whole search
    TheEnd a
  | -- | All of that has to be done again.
    NoHarvest

-- | Fetch the results of these shares for a search, one after the other, and
-- each time what follows on it before the next one. The first argument tells
-- what follows on a result, or that it ends the whole search.
harvest :: (a -> Maybe [Following a]) -> Search a -> [Share a] -> IO (Harvest a)
harvest = harvestUntil (const False)

-- | The same, but a result of which the first argument says so is enough:
-- nothing that comes after it in order is fetched or wanted any more. A
-- negation asks for this, which its first solution ends. Without it, a later
-- part that never ends would be waited for, which one core never gets to.
harvestUntil :: (a -> Bool) -> (a -> Maybe [Following a]) -> Search a -> [Share a] -> IO (Harvest a)
harvestUntil enough following search wanted = newIORef False >>= \satisfied -> harvestWith satisfied enough following search wanted

harvestWith :: IORef Bool -> (a -> Bool) -> (a -> Maybe [Following a]) -> Search a -> [Share a] -> IO (Harvest a)
harvestWith satisfied enough following search = together []
  where
    unwanted parts = forM_ parts (\rest -> letGo rest >> mapM_ discard (foShares rest))
    -- @before@ are the results so far.
    together before [] = pure (Harvest before)
    together before shares@(share : later) = do
      done <- readIORef satisfied
      -- If nothing comes of one, the others are of no use.
      hopeless <- or <$> mapM cameToNothing shares
      came <-
        if
          | done -> Harvest before <$ mapM_ discard shares
          | hopeless -> pure NoHarvest
          | otherwise -> result search share >>= maybe (pure NoHarvest) (onwards before)
      case came of
        Harvest results | done -> pure (Harvest results)
        Harvest results -> together results later
        TheEnd _ -> pure came
        NoHarvest -> NoHarvest <$ mapM_ discard shares
    onwards before found = case following found of
      Nothing -> pure (TheEnd found)
      Just parts
        | enough found -> Harvest (found : before) <$ (writeIORef satisfied True >> unwanted parts)
        | otherwise -> partByPart (found : before) parts
    partByPart before [] = pure (Harvest before)
    partByPart before parts@(part : later) = do
      done <- readIORef satisfied
      if done then Harvest before <$ unwanted parts else do
        worked <- readIORef (seWork search)
        came <- together before (foShares part)
        came' <- case came of
          NoHarvest -> do
            -- What had come of the others is not used either.
            now <- readIORef (seWork search)
            inVain search (now - worked)
            writeIORef (seWork search) worked
            instead part >>= maybe (pure NoHarvest) (onwards before)
          _ -> came <$ letGo part
        case came' of
          Harvest results -> partByPart results later
          TheEnd _ -> pure came'
          NoHarvest -> NoHarvest <$ unwanted later
    -- Nothing has come of a share. The search that had given it away goes on.
    instead part = do
      kept <- readIORef (foInstead part)
      -- From now on nobody else may use its store.
      forM_ kept (\i -> atomicWriteIORef (inUsed i) True)
      mine <- change (foInstead part) (\i -> (Nothing, i))
      case mine of
        Nothing -> pure Nothing
        Just i -> do
          change (inNeeded i) (\n -> (n - 1, ()))
          -- What it had given away is on this search's list now.
          atomicWriteIORef (seGiven (inSearch i)) []
          share <- shareOf search (inSearch i) (inWork i (seAlone search)) (pure ())
          -- Whoever stopped this search before that did not see it there.
          stopIfCancelled search
          result search share

-- ─── cores ───────────────────────────────────────────────────────────────────

-- | The core that each search runs on, by its key. A search that waits for a
-- share is not here.
busy :: IORef (IM.IntMap Int)
busy = unsafePerformIO (newIORef IM.empty)
{-# NOINLINE busy #-}

currentCore :: IO Int
currentCore = fst <$> (myThreadId >>= threadCapability)

-- | A search runs on this core from now on. That may be known already, if it
-- was interrupted while it waited, and likewise with 'pause'.
goOn :: Search a -> IO ()
goOn search = mask_ $ do
  core <- currentCore
  change busy (\places -> (IM.insert (seKey search) core places, ()))
  countTime search True

-- | It does not run any more, or waits.
pause :: Search a -> IO ()
pause search = mask_ $ countTime search False >> vacate (seKey search)

-- | Whether the time counts from now on as time that the search has worked.
countTime :: Search a -> Bool -> IO ()
countTime search runs = mask_ $ do
  before <- readIORef (seRuns search)
  unless (runs == before) $ do
    writeIORef (seRuns search) runs
    now <- clock
    update search $ \l ->
      if runs
        then l {leRunning = leRunning l + 1, leWorked = leWorked l - now}
        else l {leRunning = leRunning l - 1, leWorked = leWorked l + now}

-- | Take back what is entered under this key. If its core has nothing to do
-- now, ask the running searches for something at once.
vacate :: Int -> IO ()
vacate key = do
  idle <- change busy $ \places ->
    let others = IM.delete key places
     in (others, maybe False (`notElem` IM.elems others) (IM.lookup key places))
  when idle $ do
    searches <- readIORef running
    unless (IM.null searches) $ do
      mapM_ (pokeStore . ruStore) searches
      wakeTicker

-- | The cores that shares may have. If there are enough, the one with the
-- ticker is left to other programs: all threads stop for a collection, so if
-- one of them has lost its core for a while, all others wait for it. Four
-- cores are not enough for that, but the ticker's is the last to be taken.
openCores :: IO [Int]
openCores = do
  cores <- getNumCapabilities
  home <- fmap tiHome <$> readIORef ticker
  let (others, ticking) = partition ((/= home) . Just) [0 .. cores - 1]
  pure (if cores > 4 then others else others ++ ticking)

freeCores :: [Int] -> IM.IntMap Int -> [Int]
freeCores open places = filter (`IS.notMember` IS.fromList (IM.elems places)) open

-- | If a core has nothing to do, start the share there that this action makes,
-- if it makes one. The result is whether it did and there are more such cores.
-- No time limit interrupts this, as the core would then count as busy for ever.
withCore :: IO (Maybe (Share a)) -> IO Bool
withCore make = mask_ $ do
  open <- openCores
  own <- currentCore
  key <- newKey
  claimed <- change busy $ \places ->
    case filter (/= own) (freeCores open places) of
      core : others -> (IM.insert key core places, Just (core, not (null others)))
      [] -> (places, Nothing)
  case claimed of
    Nothing -> pure False
    Just (core, more) -> do
      made <- make
      case made of
        Just share -> more <$ launch key core share
        Nothing -> False <$ change busy (\places -> (IM.delete key places, ()))

-- | Do a share on a core that was claimed for it. The runtime starts a thread
-- on an idle core at once, but only if it is told which one. If other programs
-- use the core as well, that can take milliseconds. It does no harm: nobody
-- works meanwhile, and if the result is needed before this has begun, whoever
-- needs it does the share.
launch :: Int -> Int -> Share a -> IO ()
launch key core first = void $ forkOnWithUnmask core $ \unmask -> do
  let work share = do
        let search = shSearch share
        wanted <- isWanted search
        end <- if not wanted then pure Unfinished else do
          passOver search
          -- From here on the core is entered for the search itself, which lets
          -- it go when it waits or is done (see 'overseen').
          change busy (\places -> (IM.insert (seKey search) core (IM.delete key places), ()))
          askIfFree search
          -- What an exception has stopped can be taken up again.
          outcome <- try (unmask (readIORef (shWork share) >>= evaluate))
          vacate (seKey search)
          -- Worked out here, or it would keep what has come of the work.
          pure $! either (\e -> const Unfinished (e :: SomeException)) (maybe Nought (const Done)) outcome
        putMVar (shStopped share) end
        when (end == Done) $ do
          readIORef (shPart share) >>= mapM_ letGoIfDone
          -- If the thread for what follows has not come to it yet, this one
          -- may as well go on.
          readIORef (seGiven search) >>= next >>= mapM_ work
      next shares = case shares of
        [] -> pure Nothing
        share : others -> do
          expected <- isExpected share
          mine <- if expected then isJust <$> claim Another share else pure False
          if mine then pure (Just share) else next others
  mine <- isJust <$> claim Another first
  when mine (work first)
  vacate key

-- | If a core is free, make this search stop at its next call. The ticker would
-- do so a little later.
askIfFree :: Search a -> IO ()
askIfFree search = do
  open <- openCores
  places <- readIORef busy
  unless (null (freeCores open places)) (poke search)

-- ─── the ticker ──────────────────────────────────────────────────────────────

-- | Make a search stop at its next call, or if it does not run yet, at its
-- first.
poke :: Search a -> IO ()
poke search = do
  unsafeWrite (seRegisters search) rGCLIM (-1)
  readIORef running >>= mapM_ (pokeStore . ruStore) . IM.lookup (seKey search)

-- | The heap seems to be above the limit at which the search would collect. If
-- it is in compiled code, the stack of that code seems to be full. Such code
-- may miss it if it is just being called, but it is asked again for as long as
-- there is a reason to.
pokeStore :: Store -> IO ()
pokeStore store = do
  unsafeWrite (regs store) rGCLIM (-1)
  readIORef (nativeRooms store) >>= mapM_ fill . byPredicate
  where
    fill (NativeRoom _ state stack) = do
      (_, size) <- readIORef stack
      -- Only clause units have a stack, and the limit is where they keep it.
      when (size > 0) $ withForeignPtr state $ \p -> pokeElemOff p stateNStackLimIdx 0

-- | The thread that makes the running searches stop every millisecond. Those
-- that have something to give away can do so if a core is free. And if compiled
-- code was stopped, it goes on in such a way that collections do not have to
-- wait for it.
data Ticker = Ticker
  { -- | the core that it runs on, and how many there were when it began
    tiHome :: !Int,
    tiCores :: !Int,
    tiAsleep :: !(IORef Bool),
    tiCall :: !(MVar ())
  }

-- | The present one. If it has been replaced, a ticker ends.
ticker :: IORef (Maybe Ticker)
ticker = unsafePerformIO (newIORef Nothing)
{-# NOINLINE ticker #-}

-- | See to it that the ticker is awake, on a core where no search runs if
-- there is one. On the others it may have to wait for up to 20 ms until it can
-- go on, and beside compiled code for as long as that runs, as it is the
-- ticker that would stop it.
wakeTicker :: IO ()
wakeTicker = do
  cores <- getNumCapabilities
  places <- readIORef busy
  present <- readIORef ticker
  let free = freeCores [cores - 1, cores - 2 .. 0] places
  case (present, free) of
    (Just t, _) | tiCores t == cores, null free || tiHome t `elem` free -> do
      asleep <- readIORef (tiAsleep t)
      when asleep $ do
        atomicWriteIORef (tiAsleep t) False
        void (tryPutMVar (tiCall t) ())
    (_, core : _) -> startTicker cores core
    _ -> startTicker cores (cores - 1)

startTicker :: Int -> Int -> IO ()
startTicker cores home = do
  new <- Ticker home cores <$> newIORef False <*> newEmptyMVar
  old <- change ticker (\t -> (Just new, t))
  _ <- forkOn home (tick new 0)
  forM_ old (\t -> tryPutMVar (tiCall t) ())

-- | It goes on for a while when there are no searches, so that a program with
-- one short search after the other does not wake it for each, and then sleeps.
-- Between two ticks it sleeps in a call of its own: the thread that looks
-- after 'threadDelay' usually lives on the first core, beside the program's
-- own search.
tick :: Ticker -> Int -> IO ()
tick me !quiet = do
  _ <- usleep 1000
  present <- readIORef ticker
  when (fmap tiCall present == Just (tiCall me)) $ do
    searches <- readIORef running
    if
      | not (IM.null searches) -> mapM_ (pokeStore . ruStore) searches >> dropOldSpares >> tick me 0
      | quiet < 20 -> tick me (quiet + 1)
      | otherwise -> do
          dropSpares
          atomicWriteIORef (tiAsleep me) True
          later <- readIORef running
          if IM.null later
            then takeMVar (tiCall me)
            else atomicWriteIORef (tiAsleep me) False
          tick me 0

foreign import ccall safe "unistd.h usleep" usleep :: CUInt -> IO CInt

-- ─── stores ──────────────────────────────────────────────────────────────────

-- | Stores that finished shares have left behind, by the number of cells that
-- they have room for. A store that compiled code has run in has 8 MB of cells
-- and the stacks of that code, which take longer to make than a short share
-- takes. Memory of that size also makes the runtime collect sooner.
data Spares = Spares
  { -- | when one was last taken or put there
    spUsed :: !Int,
    spStores :: !(IM.IntMap [Store])
  }

spares :: IORef Spares
spares = unsafePerformIO (newIORef (Spares 0 IM.empty))
{-# NOINLINE spares #-}

-- | Let go of all of them.
dropSpares :: IO ()
dropSpares = atomicWriteIORef spares (Spares 0 IM.empty)

-- | The same if nobody has used one for 20 ms.
dropOldSpares :: IO ()
dropOldSpares = do
  now <- clock
  change spares (\kept -> (if now - spUsed kept > 20000000 then Spares 0 IM.empty else kept, ()))

-- | A store to copy so many cells to: the smallest one that has the room, or
-- else the largest, which has at least the stacks.
spareStore :: Symbols -> Int -> IO Store
spareStore symbols cells = do
  now <- clock
  spare <- change spares $ \(Spares _ kept) -> case maybe (IM.lookupMax kept) Just (IM.lookupGE cells kept) of
    Just (room, store : others) -> (Spares now (withRoom room others kept), Just store)
    _ -> (Spares now kept, Nothing)
  maybe (newSmallStore symbols) pure spare
  where
    withRoom room stores = if null stores then IM.delete room else IM.insert room stores

-- | Keep a store that nothing refers to any more for the next share, unless it
-- has grown far beyond the usual and what was copied to it. There are two for
-- each core at most, one for a search that runs there and one for a search
-- that waits, and those with the most room are kept: until nobody has used one
-- for a while or memory is short.
returnStore :: Store -> Int -> IO ()
returnStore store copied = do
  mayGrow store Nothing
  large <- outgrown store copied
  room <- unsafeRead (regs store) rCAP
  cores <- getNumCapabilities
  now <- clock
  unless large $ change spares $ \(Spares _ kept) ->
    let more = IM.insertWith (\_ others -> store : others) room [store] kept
     in (Spares now (if sum (length <$> more) > 2 * cores then IM.updateMin rest more else more), ())
  where
    rest stores = case stores of
      _ : others@(_ : _) -> Just others
      _ -> Nothing

-- ─── memory ──────────────────────────────────────────────────────────────────

-- Each part of a search may take as much memory as the whole would take alone,
-- so together they could reach the heap limit where one after the other they
-- would not. Three things see to it that a divided search needs no higher
-- limit than one that is not:
--
-- * Work is given away only while the heap is small.
-- * The stores of all shares together may take half of what can be in use,
--   along with what those keep that have ended and left something to others.
--   A share that needs more is handed back, and the search that gave it away
--   does it when it comes to that.
-- * If the heap is full all the same, because the query's own search has
--   grown or there are many results, everything is taken back.

-- | There is no room for the store that the work on a share needs.
data NoRoom = NoRoom deriving (Show)

instance Exception NoRoom

-- | End the work on a share, which is to be done by the search that gave it
-- away.
handBack :: IO a
handBack = throwIO NoRoom

-- | How many bytes the stores of shares may take together.
forShares :: IO Int
forShares = do
  usable <- fromIntegral <$> heapUsable
  pure (if usable == 0 then maxBound else usable `div` 2)

-- | The store of the work on a share is going to take so many bytes. If there
-- is no room for that, hand the share back. Claims are entered one at a time,
-- so that the shares cannot all find the same room free.
claimRoom :: Search a -> Int -> IO ()
claimRoom search bytes = do
  most <- subtract <$> keptBytes <*> forShares
  let enter = change running $ \runners ->
        let others = sum [ruClaim runner | (key, runner) <- IM.toList runners, key /= seKey search]
         in if bytes <= most - others
              then (IM.adjust (\runner -> runner {ruClaim = bytes}) (seKey search) runners, True)
              else (runners, False)
  kept <- spareBytes
  when (kept > 0) $ do
    others <- sum . fmap ruClaim <$> readIORef running
    when (bytes > most - others - kept) dropSpares
  fits <- enter
  unless fits handBack

-- | What searches have kept that have left work to others.
keptBytes :: IO Int
keptBytes = readIORef running >>= fmap (sum . IM.unions) . sequence . mapMaybe ruKept . IM.elems

-- | What the stores take that are kept for later.
spareBytes :: IO Int
spareBytes = readIORef spares >>= fmap sum . mapM storeBytes . concat . IM.elems . spStores

-- | Whether there is memory for a copy of this store.
roomFor :: Store -> IO Bool
roomFor store = do
  bytes <- copyBytesNeeded store
  most <- subtract <$> keptBytes <*> forShares
  claimed <- sum . fmap ruClaim <$> readIORef running
  room <- (/= 0) <$> heapHasRoom (fromIntegral bytes)
  unless room dropSpares
  pure (room && bytes <= most - claimed)

-- | Let a thread of its own see to a full heap. The runtime tells one thread of
-- it, by an exception, and that is the program's main one unless another is
-- named. The main one, which has to call this, is also the one that works on a
-- query, and it could be interrupted in the middle of something that takes a
-- deep stack: to keep that and then to go on from there takes twice as much
-- memory, which there is not. So the new thread takes back what the searches
-- have given away while they go on, and passes the exception on to the main
-- one if there is nothing of that.
guardHeap :: IO ()
guardHeap = do
  program <- myThreadId >>= mkWeakThreadId
  cores <- getNumCapabilities
  -- The last core is the one that is the most likely to be free.
  guard <- mask_ (forkOn (cores - 1) (newEmptyMVar >>= forever . watch program))
  -- It has to be there for as long as the program.
  _ <- newStablePtr guard
  Weak named <- mkWeakThreadId guard
  setHeapThread named
  where
    watch program never = do
      _ <- try (takeMVar never) :: IO (Either SomeException ())
      takeMVar guarding
      -- It may be over since.
      full <- heapFull
      when full $ do
        relieved <- relieve
        still <- heapFull
        when (still && not relieved) $ do
          deRefWeak program >>= mapM_ (\thread -> uninterruptibleMask_ (throwTo thread HeapOverflow))
          noMore
      putMVar guarding ()
    -- The collection has found the heap full too and told this thread so, and
    -- others may have since. That is the same news.
    noMore = try allowInterrupt >>= either (\e -> const noMore (e :: SomeException)) pure

-- | Empty while the guard sees to a full heap. Nobody else takes it.
guarding :: MVar ()
guarding = unsafePerformIO (newMVar ())
{-# NOINLINE guarding #-}

-- | Wait until the guard is not about to tell the program that the heap is full.
-- The program has to do that before it leaves the part that has a handler for
-- it, and at the start of the handler: it can also find the heap full by
-- itself, if it wants a block that is larger than the heap may be. An exception
-- that came later would end it.
awaitGuard :: IO ()
awaitGuard = try (readMVar guarding) >>= either again pure
  where
    again failure = if isOverflow failure then awaitGuard else throwIO failure

-- | Whether the runtime would find now that the heap is full, if it collected
-- and all of it were in use.
heapFull :: IO Bool
heapFull = do
  usable <- heapUsable
  (\used -> usable /= 0 && used > usable) <$> heapUsed

-- | The heap is full. Make room if anything can be taken back, and collect. In
-- any case do that: work can also have ended just before, and what it had is in
-- the heap until a collection. The result is whether there was anything.
relieve :: IO Bool
relieve = do
  taken <- takeSomeBack
  kept <- not . IM.null . spStores <$> readIORef spares
  dropSpares
  (taken || kept) <$ performMajorGC

-- | Take back what others have not finished of what the running searches have
-- given away, or if there is nothing of that, all the rest that is outside
-- their own stores. The result is whether there was anything.
takeSomeBack :: IO Bool
takeSomeBack = do
  owners <- mapMaybe ruTakeBack . IM.elems <$> readIORef running
  unfinished <- or <$> mapM ($ False) owners
  if unfinished then pure True else or <$> mapM ($ True) owners

-- | Take back what a search has given away, everything or only what others
-- have not finished, and wait until they have stopped, while the search goes
-- on. It will do that part itself when it comes to that. If it is the query's
-- own, it goes on alone from now on, until it has done several times the work
-- that has been done so far. The result is whether there was anything.
takeBack :: Search a -> Bool -> IO Bool
takeBack search everything = do
  now <- clock
  when (seAlone search) $ update search (\l -> l {lePassed = max (lePassed l) (leWorked l + now * leRunning l)})
  given <- readIORef (seGiven search)
  gone <- filterM toGo given
  when everything (mapM_ letGoOf given)
  mapM_ discard gone
  mapM_ stopped gone
  -- What shares referred to had to stay where it was in the store. So that
  -- may have grown more than it would have otherwise.
  when (seAlone search && not (null gone)) $ do
    limit <- unsafeRead (seRegisters search) rLIMIT
    when (limit > initialCollectLimit) $ do
      unsafeWrite (seRegisters search) rLIMIT initialCollectLimit
      poke search
  -- If it is doing a share itself, that goes on, without help. And what is
  -- done may have left something to others that is not.
  others <- filterM isExpected given
  below <- mapM (\share -> takeBack (shSearch share) everything) others
  pure (not (null gone) || or below)
  where
    toGo share = do
      expected <- isExpected share
      by <- readIORef (shBy share)
      end <- tryReadMVar (shStopped share)
      pure $
        if expected
          then everything || (by /= Itself && maybe True (== Unfinished) end)
          else by == Another && isNothing end
    stopped share = do
      -- Nobody begins with it from now on.
      fresh <- claim Another share
      when (isJust fresh) (putMVar (shStopped share) Unfinished)
      by <- readIORef (shBy share)
      when (by == Another) (await (shStopped share))
      readIORef (seGiven (shSearch share)) >>= mapM_ stopped
    -- It cannot be long, and one more overflow is no news.
    await end = try (readMVar end) >>= either (\e -> if isOverflow e then await end else throwIO e) (const (pure ()))

-- | Name the thread that the runtime tells when the heap is full. It looks into
-- the weak pointer, so nothing may be moved meanwhile, and only a pointer to a
-- thread will do.
foreign import ccall unsafe "rts_setMainThread" setHeapThread :: Weak# ThreadId -> IO ()

foreign import ccall unsafe "infera_heap_has_room" heapHasRoom :: CULLong -> IO CInt

foreign import ccall unsafe "infera_heap_usable" heapUsable :: IO CULLong

foreign import ccall unsafe "infera_heap_used" heapUsed :: IO CULLong
