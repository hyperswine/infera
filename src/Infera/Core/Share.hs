{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE UnboxedTuples #-}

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
    searchesRunning,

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
    caughtUp,
    slice,

    -- * Shares
    Share,
    newShare,
    withCore,
    result,
    discard,
    discardAll,

    -- * Stores to work in
    spareStore,
    returnStore,

    -- * Memory
    roomFor,
    awaitRoom,
  )
where

import Control.Concurrent
import Control.Exception (Exception, SomeException, evaluate, mask, mask_, try)
import Control.Monad (forM_, unless, void, when)
import Data.Array.Base (unsafeRead, unsafeWrite)
import Data.Array.IO (IOUArray)
import Data.IORef (atomicWriteIORef, newIORef, readIORef, writeIORef)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (partition, stripPrefix)
import Data.Maybe (isNothing)
import Foreign.C.Types (CInt (..), CUInt (..), CULLong (..))
import Foreign.ForeignPtr (withForeignPtr)
import Foreign.Storable (pokeElemOff)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Exts (casMutVar#, isTrue#, readMutVar#, (==#))
import GHC.IO (IO (..))
import GHC.IORef (IORef (..))
import GHC.STRef (STRef (..))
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

-- | How many searches run now that may be shared. For tests.
searchesRunning :: IO Int
searchesRunning = IM.size <$> readIORef running

-- ─── what the threads share ──────────────────────────────────────────────────

-- | Change something that other threads look at, all at once, if they do not
-- change it in the meantime, and otherwise try again. What they see is always
-- worked out. That is not so with 'Data.IORef.atomicModifyIORef\'': it puts in
-- the new value first and works it out then. If its thread is interrupted in
-- between, everybody who looks has to wait for it, and every thread that has
-- to wait interrupts others. When ten searches stop at the same time, that can
-- go on for longer than all of their work takes.
change :: IORef a -> (a -> (a, b)) -> IO b
change (IORef (STRef var)) f = IO attempt
  where
    attempt s0 = case readMutVar# var s0 of
      (# s1, old #) -> case f old of
        (new, found) -> case new `seq` casMutVar# var old new s1 of
          (# s2, changed, _ #)
            | isTrue# (changed ==# 0#) -> (# s2, found #)
            | otherwise -> attempt s2
{-# NOINLINE change #-}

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
    seBegan :: !(IORef Began),
    -- | whether it is the query's own
    seAlone :: !Bool,
    -- | whether it is entered as one that runs now, see 'goOn'
    seRuns :: !(IORef Bool),
    -- | the search that needs the result of this one to go on
    seWantedBy :: !(IORef (Maybe (Search a))),
    -- | whether that is so
    seInterest :: !(IORef Interest),
    -- | everything it has given away
    seGiven :: !(IORef [Share a])
  }

-- | Whether the result of a search is wanted.
data Interest
  = Wanted
  | -- | Something has interrupted the search that wants it. Whoever wants that
    -- one may come back to it or not.
    Interrupted
  | -- | Nobody will ever want it.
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
  Search
    <$> newKey
    <*> maybe (newIORef (Ledger (beTime began) 0 0 0 0)) (pure . seLedger) giver
    <*> pure (regs store)
    <*> newIORef began
    <*> pure (isNothing giver)
    <*> newIORef False
    <*> newIORef Nothing
    <*> newIORef Wanted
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
    -- | how much of it went into giving work away
    leSpent :: !Int,
    -- | and how much into passing over solutions that belong to others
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

-- | The work on a share has passed over the solutions that belong to others,
-- and can give some of its own away from now on. The result is the time.
caughtUp :: Search a -> IO Int
caughtUp search = do
  now <- beginWork
  began <- readIORef (seBegan search)
  update search (\l -> l {lePassed = lePassed l + workSince began now})
  askIfFree search
  pure (beTime now)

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
-- up again here, shares and all. It may then be in the middle of a share that
-- it was doing itself.
--
-- Nothing can interrupt what is done here before and after.
overseen :: Search a -> Store -> IO r -> IO r
overseen search store body = do
  found <- unsafeInterleaveIO body
  let go = do
        outcome <- mask $ \restore -> do
          wantShares search
          change running (\others -> (IM.insert (seKey search) store others, ()))
          goOn search
          wakeTicker
          outcome <- try (restore (evaluate found))
          change running (\others -> (IM.delete (seKey search) others, ()))
          pause search
          case outcome of
            Right r -> pure (Just r)
            Left failure -> do
              stopShares search
              interruptMyself (failure :: SomeException)
              -- Someone has come back to it.
              pure Nothing
        maybe go pure outcome
  go

interruptMyself :: Exception e => e -> IO ()
interruptMyself failure = myThreadId >>= \self -> throwTo self failure

data Cancelled = Cancelled deriving (Show)

instance Exception Cancelled

-- | A search that has waited for a share may want to go on on this core.
giveWay :: IO ()
giveWay = yield

-- | To be called at each stop, after anything that was given away there.
stopIfCancelled :: Search a -> IO ()
stopIfCancelled search = do
  wanted <- isWanted search
  unless wanted (interruptMyself Cancelled)

isWanted :: Search a -> IO Bool
isWanted search = (== Wanted) <$> readIORef (seInterest search)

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
  change givenRef (\n -> (n + 1, ()))
  share <- Share <$> newIORef False <*> newEmptyMVar <*> pure search <*> (unsafeInterleaveIO work >>= newIORef)
  change (seGiven giver) (\others -> (share : others, ()))
  pure share

claim :: Share a -> IO Bool
claim share = change (shClaimed share) (\taken -> (True, not taken))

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
  found <- readIORef (shWork share) >>= evaluate
  writeIORef (shWork share) (error "the result of a share is wanted twice")
  pure found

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

-- | The result of a share will never be wanted, so nothing of it is kept.
discard :: Share a -> IO ()
discard share = do
  stop Unwanted share
  writeIORef (shWork share) (error "the result of a share that was not wanted")

-- | The same for everything that a search has given away.
discardAll :: Search a -> IO ()
discardAll search = readIORef (seGiven search) >>= mapM_ discard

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
  runs <- readIORef (seRuns search)
  unless runs $ do
    writeIORef (seRuns search) True
    now <- clock
    update search (\l -> l {leRunning = leRunning l + 1, leWorked = leWorked l - now})

-- | It does not run any more, or waits.
pause :: Search a -> IO ()
pause search = mask_ $ do
  runs <- readIORef (seRuns search)
  when runs $ do
    writeIORef (seRuns search) False
    now <- clock
    update search (\l -> l {leRunning = leRunning l - 1, leWorked = leWorked l + now})
  vacate (seKey search)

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
      mapM_ pokeStore searches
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
launch key core share = void $ forkOnWithUnmask core $ \unmask -> do
  let search = shSearch share
  mine <- claim share
  wanted <- isWanted search
  when (mine && wanted) $ do
    beginWork >>= writeIORef (seBegan search)
    -- From here on the core is entered for the search itself, which lets it go
    -- when it waits or is done (see 'overseen').
    change busy (\places -> (IM.insert (seKey search) core (IM.delete key places), ()))
    askIfFree search
    -- An exception stays in the work, for whoever asks for the result.
    outcome <- try (unmask (readIORef (shWork share) >>= evaluate))
    either (\e -> const (pure ()) (e :: SomeException)) (const (pure ())) outcome
    vacate (seKey search)
  when mine (putMVar (shStopped share) ())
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
  readIORef running >>= mapM_ pokeStore . IM.lookup (seKey search)

-- | The heap seems to be above the limit at which the search would collect. If
-- it is in compiled code, the stack of that code seems to be full. Such code
-- may miss it if it is just being called, but it is asked again for as long as
-- there is a reason to.
pokeStore :: Store -> IO ()
pokeStore store = do
  unsafeWrite (regs store) rGCLIM (-1)
  readIORef (nativeRooms store) >>= mapM_ fill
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
      | not (IM.null searches) -> mapM_ pokeStore searches >> tick me 0
      | quiet < 20 -> tick me (quiet + 1)
      | otherwise -> do
          atomicWriteIORef spares IM.empty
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
spares :: IORef (IM.IntMap [Store])
spares = unsafePerformIO (newIORef IM.empty)
{-# NOINLINE spares #-}

-- | A store to copy so many cells to: the smallest one that has the room, or
-- else the largest, which has at least the stacks.
spareStore :: Symbols -> Int -> IO Store
spareStore symbols cells = do
  spare <- change spares $ \kept -> case maybe (IM.lookupMax kept) Just (IM.lookupGE cells kept) of
    Just (room, store : others) -> (withRoom room others kept, Just store)
    _ -> (kept, Nothing)
  maybe (newSmallStore symbols) pure spare
  where
    withRoom room stores = if null stores then IM.delete room else IM.insert room stores

-- | Keep a store that nothing refers to any more for the next share, unless it
-- has grown far beyond the usual and what was copied to it. There are two for
-- each core at most, one for a search that runs there and one for a search
-- that waits, and those with the most room are kept: until the ticker falls
-- asleep or memory is short.
returnStore :: Store -> Int -> IO ()
returnStore store copied = do
  large <- outgrown store copied
  room <- unsafeRead (regs store) rCAP
  cores <- getNumCapabilities
  unless large $ change spares $ \kept ->
    let more = IM.insertWith (\_ others -> store : others) room [store] kept
     in (if sum (length <$> more) > 2 * cores then IM.updateMin rest more else more, ())
  where
    rest stores = case stores of
      _ : others@(_ : _) -> Just others
      _ -> Nothing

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
  room <- (/= 0) <$> heapHasRoom (fromIntegral (2 * 8 * capacity))
  unless room (atomicWriteIORef spares IM.empty)
  pure room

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
            wanted <- isWanted search
            go <- if wanted then ready else pure True
            unless go wait
      wait
      goOn search

-- | Whether everything that comes before a search in order is done, so that
-- the query waits for this one.
isNext :: Search a -> IO Bool
isNext search
  | seAlone search = pure True
  | otherwise = readIORef (seWantedBy search) >>= maybe (pure False) isNext
