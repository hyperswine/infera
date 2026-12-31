{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE MultiWayIf #-}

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

    -- * Searches
    Search,
    newSearch,
    overseen,
    stopIfCancelled,
    cancelAll,

    -- * Whether it is worth it
    clock,
    affordable,
    charge,
    caughtUp,
    slice,

    -- * Shares
    Share,
    newShare,
    withCore,
    result,

    -- * Stores to work in
    spareStore,
    returnStore,

    -- * Memory
    roomFor,
    awaitRoom,
  )
where

import Control.Concurrent
import Control.Exception (Exception, SomeException, evaluate, mask_, try)
import Control.Monad (forM_, unless, void, when)
import Data.Array.Base (unsafeRead, unsafeWrite)
import Data.Array.IO (IOUArray)
import Data.IORef
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (stripPrefix)
import Data.Maybe (isNothing)
import Foreign.C.Types (CInt (..), CUInt (..), CULLong (..))
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Storable (pokeElemOff)
import GHC.Clock (getMonotonicTimeNSec)
import Infera.Core.Jit.IR (stateNStackLimIdx)
import Infera.Core.Store (NativeRoom (..), Store (nativeRooms, regs), Symbols, newSmallStore, outgrown, rCAP, rGCLIM)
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
    -- | when it began
    seBegan :: !(IORef Int),
    -- | whether it is the query's own
    seAlone :: !Bool,
    -- | the search that needs the result of this one to go on
    seWantedBy :: !(IORef (Maybe (Search a))),
    -- | nobody wants the result any more
    seCancelled :: !(IORef Bool),
    -- | everything it has given away
    seGiven :: !(IORef [Share a])
  }

lastKey :: IORef Int
lastKey = unsafePerformIO (newIORef 0)
{-# NOINLINE lastKey #-}

newKey :: IO Int
newKey = atomicModifyIORef' lastKey (\n -> (n + 1, n + 1))

-- | A search in this store, on behalf of another if it is the work on a share.
newSearch :: Maybe (Search a) -> Store -> IO (Search a)
newSearch giver store = do
  now <- clock
  Search
    <$> newKey
    <*> maybe (newIORef (Ledger now 0 0 0 0)) (pure . seLedger) giver
    <*> pure (regs store)
    <*> newIORef now
    <*> pure (isNothing giver)
    <*> newIORef Nothing
    <*> newIORef False
    <*> newIORef []

-- ─── whether it is worth it ──────────────────────────────────────────────────

-- | What a query's search and all its shares have cost together. All times are
-- in nanoseconds.
data Ledger = Ledger
  { leBegan :: !Int,
    -- | how many of them are running now
    leRunning :: !Int,
    -- | The time they have worked is this and the present time for each that runs.
    leWorked :: !Int,
    -- | how much of it went into giving work away and into starting on it
    leSpent :: !Int,
    -- | and how much into passing over solutions that belong to others
    lePassed :: !Int
  }

-- | The time in nanoseconds, from some fixed moment on.
clock :: IO Int
clock = fromIntegral <$> getMonotonicTimeNSec

update :: Search a -> (Ledger -> Ledger) -> IO ()
update search f = atomicModifyIORef' (seLedger search) (\ledger -> (f ledger, ()))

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

-- | The time since then went into giving work away, whether or not anything
-- came of it.
charge :: Search a -> Int -> IO ()
charge search since = do
  now <- clock
  update search (\l -> l {leSpent = leSpent l + now - since})

-- | The work on a share has passed over the solutions that belong to others.
-- The result is the time.
caughtUp :: Search a -> IO Int
caughtUp search = do
  now <- clock
  began <- readIORef (seBegan search)
  update search (\l -> l {lePassed = lePassed l + now - began})
  pure now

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

-- | The stores of the searches that run and may give something away, by key.
running :: IORef (IM.IntMap Store)
running = unsafePerformIO (newIORef IM.empty)
{-# NOINLINE running #-}

-- | Run a search that may be shared: the ticker looks after it meanwhile, and
-- when an exception ends it, the work on its shares ends too.
--
-- An answer is worked out inside a lazy list. If something interrupts that
-- from outside, such as a time limit, the runtime keeps the unfinished work,
-- and whoever looks at the list again goes on from there. So the exception is
-- passed on in the same way, as one from outside, and the search can be taken
-- up again here, shares and all.
overseen :: Search a -> Store -> IO r -> IO r
overseen search store body = do
  found <- unsafeInterleaveIO body
  let go = do
        atomicModifyIORef' running (\others -> (IM.insert (seKey search) store others, ()))
        goOn search
        wakeTicker
        outcome <- try (evaluate found)
        atomicModifyIORef' running (\others -> (IM.delete (seKey search) others, ()))
        pause search
        case outcome of
          Right r -> pure r
          Left failure -> do
            cancelAll search
            interruptMyself (failure :: SomeException)
            go
  go

interruptMyself :: Exception e => e -> IO ()
interruptMyself failure = myThreadId >>= \self -> throwTo self failure

data Cancelled = Cancelled deriving (Show)

instance Exception Cancelled

-- | To be called at each stop, after anything that was given away there.
stopIfCancelled :: Search a -> IO ()
stopIfCancelled search = do
  stop <- readIORef (seCancelled search)
  when stop (interruptMyself Cancelled)

-- ─── shares ──────────────────────────────────────────────────────────────────

-- | A part of a search that someone else may do. Whoever claims it first does
-- it: the thread that was started for it, or the search that needs the result
-- and finds that nobody has begun.
data Share a = Share
  { shClaimed :: !(IORef Bool),
    -- | filled once the thread that claimed it has stopped working on it
    shStopped :: !(MVar ()),
    -- | the search that the work consists of
    shSearch :: !(Search a),
    -- | The work itself, which can be interrupted and then taken up again by
    -- any thread (see 'overseen'), until the result has been fetched.
    shWork :: !(IORef a)
  }

-- | Give away work, which is done by the second search, on behalf of the first.
newShare :: Search a -> Search a -> IO a -> IO (Share a)
newShare giver search work = do
  atomicModifyIORef' givenRef (\n -> (n + 1, ()))
  share <- Share <$> newIORef False <*> newEmptyMVar <*> pure search <*> (unsafeInterleaveIO work >>= newIORef)
  atomicModifyIORef' (seGiven giver) (\others -> (share : others, ()))
  pure share

claim :: Share a -> IO Bool
claim share = atomicModifyIORef' (shClaimed share) (\taken -> (True, not taken))

-- | The result of a share, for the search that gave it away or one that has
-- taken over from it. It can be had once, as the memory it takes is not kept.
result :: Search a -> Share a -> IO a
result search share = do
  atomicWriteIORef (seWantedBy (shSearch share)) (Just search)
  mine <- claim share
  unless mine $ do
    ready <- tryReadMVar (shStopped share)
    when (ready == Nothing) $ do
      -- This core is free for others in the meantime.
      pause search
      readMVar (shStopped share)
      goOn search
      stopIfCancelled search
  -- If the share was cancelled, someone has come back to the search after all.
  atomicWriteIORef (seCancelled (shSearch share)) False
  found <- readIORef (shWork share) >>= evaluate
  writeIORef (shWork share) (error "the result of a share is wanted twice")
  pure found

-- | Nobody needs the result of a share: stop the work on it, and on everything
-- it has given away.
cancel :: Share a -> IO ()
cancel share = do
  -- A search puts a share on its list before it looks at the flag. So either
  -- it sees the flag and cancels that share itself, or the share is on the
  -- list here.
  atomicWriteIORef (seCancelled (shSearch share)) True
  poke (shSearch share)
  cancelAll (shSearch share)

-- | Nobody needs anything of what a search has given away.
cancelAll :: Search a -> IO ()
cancelAll search = readIORef (seGiven search) >>= mapM_ cancel

-- ─── cores ───────────────────────────────────────────────────────────────────

-- | The core that each search runs on, by its key. A search that waits for a
-- share is not here.
busy :: IORef (IM.IntMap Int)
busy = unsafePerformIO (newIORef IM.empty)
{-# NOINLINE busy #-}

currentCore :: IO Int
currentCore = fst <$> (myThreadId >>= threadCapability)

-- | A search runs on this core from now on.
goOn :: Search a -> IO ()
goOn search = do
  core <- currentCore
  atomicModifyIORef' busy (\places -> (IM.insert (seKey search) core places, ()))
  now <- clock
  update search (\l -> l {leRunning = leRunning l + 1, leWorked = leWorked l - now})

-- | It does not run any more, or waits.
pause :: Search a -> IO ()
pause search = do
  now <- clock
  update search (\l -> l {leRunning = leRunning l - 1, leWorked = leWorked l + now})
  vacate (seKey search)

-- | A core has nothing to do. Ask the running searches for something at once.
vacate :: Int -> IO ()
vacate key = do
  atomicModifyIORef' busy (\places -> (IM.delete key places, ()))
  readIORef running >>= mapM_ pokeStore

freeCores :: Int -> IM.IntMap Int -> [Int]
freeCores cores places = filter (`IS.notMember` IS.fromList (IM.elems places)) [0 .. cores - 1]

-- | If a core has nothing to do, start the share there that this action makes,
-- if it makes one. No time limit interrupts this, as the core would then count
-- as busy for ever.
withCore :: IO (Maybe (Share a)) -> IO ()
withCore make = mask_ $ do
  cores <- getNumCapabilities
  own <- currentCore
  key <- newKey
  claimed <- atomicModifyIORef' busy $ \places ->
    case filter (/= own) (freeCores cores places) of
      core : _ -> (IM.insert key core places, Just core)
      [] -> (places, Nothing)
  forM_ claimed $ \core -> do
    made <- make
    now <- clock
    case made of
      Just share -> launch key core now share
      Nothing -> atomicModifyIORef' busy (\places -> (IM.delete key places, ()))

-- | Do a share on a core that was claimed for it at this time. The runtime
-- starts a thread on an idle core at once, but only if it is told which one.
launch :: Int -> Int -> Int -> Share a -> IO ()
launch key core given share = void $ forkOnWithUnmask core $ \unmask -> do
  mine <- claim share
  when mine $ do
    stop <- readIORef (seCancelled (shSearch share))
    unless stop $ do
      charge (shSearch share) given
      clock >>= writeIORef (seBegan (shSearch share))
      -- From here on the search itself is counted (see 'overseen'). It can
      -- give some of its work away at once if there are more free cores.
      free <- atomicModifyIORef' busy (\places -> let rest = IM.delete key places in (rest, rest))
      cores <- getNumCapabilities
      unless (length (freeCores cores free) <= 1) (poke (shSearch share))
      -- An exception stays in the work, for whoever asks for the result.
      outcome <- try (unmask (readIORef (shWork share) >>= evaluate))
      either (\e -> const (pure ()) (e :: SomeException)) (const (pure ())) outcome
    putMVar (shStopped share) ()
  vacate key

-- ─── the ticker ──────────────────────────────────────────────────────────────

-- | Make a search stop at its next call, or if it does not run yet, at its
-- first.
poke :: Search a -> IO ()
poke search = do
  unsafeWrite (seRegisters search) rGCLIM (-1)
  readIORef running >>= mapM_ pokeStore . IM.lookup (seKey search)

-- | The heap seems to be above the limit at which the search would collect. If
-- it is in compiled code, the stack of that code seems to be full. Such code
-- may miss it if it is just being called, but it is asked again for as long as
-- there is a reason to.
pokeStore :: Store -> IO ()
pokeStore store = do
  unsafeWrite (regs store) rGCLIM (-1)
  readIORef (nativeRooms store) >>= mapM_ stop
  where
    stop (NativeRoom _ state stack) = do
      (_, size) <- readIORef stack
      -- Only clause units have a stack, and the limit is where they keep it.
      when (size > 0) $ withForeignPtr state $ \p -> pokeElemOff p stateNStackLimIdx 0

tickerAsleep :: IORef Bool
tickerAsleep = unsafePerformIO (newIORef False)
{-# NOINLINE tickerAsleep #-}

tickerCall :: MVar ()
tickerCall = unsafePerformIO newEmptyMVar
{-# NOINLINE tickerCall #-}

wakeTicker :: IO ()
wakeTicker = do
  _ <- evaluate ticker
  asleep <- readIORef tickerAsleep
  when asleep $ do
    atomicWriteIORef tickerAsleep False
    void (tryPutMVar tickerCall ())

-- | While a core is free, ask the running searches for work every millisecond.
-- The ticker goes on for a while when there are none, so that a program with
-- one short search after the other does not wake it for each, and then sleeps.
--
-- It runs on the last core, where a search starts only when all others are
-- busy: a thread that wakes up where another is at work may have to wait for
-- up to 20 ms. For the same reason it sleeps in a call of its own. The thread
-- that looks after 'threadDelay' usually lives on the first core, beside the
-- program's own search.
ticker :: ThreadId
ticker = unsafePerformIO (getNumCapabilities >>= start)
  where
    start cores = forkOn (cores - 1) (tick cores (0 :: Int))
    tick cores !quiet = do
      _ <- usleep 1000
      searches <- readIORef running
      now <- getNumCapabilities
      if
        | now /= cores -> void (start now)
        | not (IM.null searches) -> do
            free <- freeCores now <$> readIORef busy
            unless (null free) (mapM_ pokeStore searches)
            tick cores 0
        | quiet < 20 -> tick cores (quiet + 1)
        | otherwise -> sleep >> tick cores 0
    sleep = do
      atomicWriteIORef tickerAsleep True
      searches <- readIORef running
      if IM.null searches
        then takeMVar tickerCall
        else atomicWriteIORef tickerAsleep False
{-# NOINLINE ticker #-}

foreign import ccall safe "unistd.h usleep" usleep :: CUInt -> IO CInt

-- ─── stores ──────────────────────────────────────────────────────────────────

-- | Stores that finished shares have left behind. A store that compiled code
-- has run in has 8 MB of cells and the stacks of that code, which take longer
-- to make than a short share takes.
spares :: IORef [Store]
spares = unsafePerformIO (newIORef [])
{-# NOINLINE spares #-}

spareStore :: Symbols -> IO Store
spareStore symbols = do
  spare <- atomicModifyIORef' spares $ \kept -> case kept of
    store : rest -> (rest, Just store)
    [] -> ([], Nothing)
  maybe (newSmallStore symbols) pure spare

-- | Keep a store that nothing refers to any more for the next share, unless
-- there is one for each core or it has grown far beyond the usual.
returnStore :: Store -> IO ()
returnStore store = do
  large <- outgrown store 0
  cores <- getNumCapabilities
  unless large $
    atomicModifyIORef' spares (\kept -> (if length kept < cores then store : kept else kept, ()))

-- ─── memory ──────────────────────────────────────────────────────────────────

-- Each part of a search may take as much memory as the whole would take alone,
-- so together they could reach the heap limit where one after the other they
-- would not. To prevent that, they are to take a quarter of it at most: beyond
-- that no more work is given away, and a share that needs more waits. Only the
-- part that comes first in order never waits, and has the rest for itself.

-- | Whether there is memory for one more store like this one.
roomFor :: Store -> IO Bool
roomFor store = do
  capacity <- unsafeRead (regs store) rCAP
  (/= 0) <$> heapHasRoom (fromIntegral (2 * 8 * capacity))

foreign import ccall unsafe "infera_heap_has_room" heapHasRoom :: CULLong -> IO CInt

-- | The store of this search is about to grow. If it is the work on a share,
-- wait until there is memory for that or everything before it is done.
awaitRoom :: Search a -> Store -> IO ()
awaitRoom search store = do
  let ready = (||) <$> roomFor store <*> isNext search
  now <- ready
  unless now $ do
    -- Stores that have been left behind count until the next major collection.
    performMajorGC
    freed <- ready
    unless freed $ do
      pause search
      let wait = do
            _ <- usleep 1000
            stop <- readIORef (seCancelled search)
            go <- if stop then pure True else ready
            unless go wait
      wait
      goOn search

-- | Whether everything that comes before a search in order is done, so that
-- the query waits for this one.
isNext :: Search a -> IO Bool
isNext search
  | seAlone search = pure True
  | otherwise = readIORef (seWantedBy search) >>= maybe (pure False) isNext
