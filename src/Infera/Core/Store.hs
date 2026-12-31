{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE FlexibleContexts #-}

-- | The core resolution store: tagged words in one growable pinned block,
-- a trail of addresses in a second, a boxed-constant table and interned
-- symbol tables.
--
-- Every value is one 'Int' word whose low three bits are a tag:
--
-- > REF  address of a cell; an unbound variable references itself
-- > STR  address of a functor cell, followed by that many argument cells
-- > FUN  functor id and arity, only ever found at the head of a structure
-- > INT  immediate signed integer (61 bits)
-- > ATM  atom id
-- > BOX  index into the boxed table: bignums, floats and strings
-- > CHR  character code point
--
-- The heap, trail and bound-log blocks are pinned 'ForeignPtr' allocations
-- owned by 'IORef's, but the hot path never touches the 'IORef': each
-- block's base address (and capacity) is cached in an unboxed register
-- slot, so a cell access is one register read plus one memory operation,
-- and loops can hoist the base across iterations. A pointer read from a
-- slot ('cellsPtr', 'trailPtr', 'boundPtr') is invalidated by any growth
-- of that block; no pointer survives across an allocation that can grow.
-- Pinning also gives the JIT tier a stable address to hand to native code.
--
-- Binding writes one word. A binding is trailed only when the bound cell is
-- older than the newest choice point ('hb'), and backtracking restores the
-- heap top and unwinds the trail. Nothing is copied to save a branch.
module Infera.Core.Store
  ( -- * Words
    Word',
    tagRef, tagStr, tagFun, tagInt, tagAtm, tagBox, tagChr,
    tagOf, valOf, mkWord, refWord, strWord, funWord, funId, funArity, funKey, funGround, groundBit,
    intWord, atmWord, boxWord, chrWord, fitsImmediate,
    -- * Boxed constants and symbols
    Boxed (..),
    Symbols (..),
    newSymbols, internAtom, internFunctor, atomName, functorName, symbolBoxCount,
    -- * The machine store
    Store (..),
    newStore,
    newSmallStore,
    mayGrow,
    Rooms (..),
    NativeRoom (..),
    recentRoomCount,
    roomForNative,
    resetStore,
    branchStore,
    cellsToLookFor,
    storeBytes,
    copyBytesNeeded,
    newStack,
    outgrown,
    cutDown,
    restingBytes,
    heapTop, setHeapTop, trailTop, setTrailTop, hb, setHb,
    arithData, bumpArithData, freshId, setFreshId,
    readCell, writeCell, pushCell, allocCells, allocSlots, allocFrame, operandWord, operandAt,
    resetSlots, resetFrame, markerWord, logicalId, nameCell, nameCellAs, renameCell,
    replaceLogicalIds, collectionStats, recordCollection,
    readArg, writeArg, saveArgs, writeSavedArgs, loadArgs, reserveCells, groundNowWord,
    readReg, writeReg, rVAL, rGCLIM, rLIMIT, rCLP, rBOUND, rCAP, rTRAILCAP, rLOCALBOX, initialCollectLimit, setCollectLimit, markerVars,
    rOUTER, rWATCHED, roomAbove, mostlyReached,
    drainBound, recordBoundCell,
    -- * Pinned block pointers (invalidated by growth)
    cellsPtr, trailPtr, boundPtr, peekAt, pokeAt,
    deref, derefPtr, bind, unwindTrail, trailIf, trailValueIf,
    structureWord, structure2, structure2WithGround,
    box, boxed, boxIn, boxedIn, localBoxStats,
    -- * Unification and equality
    unify, unifyPtr, equiv, isGroundWord, occursIn,
    -- * Term exchange
    importTerm, importTermWords, exportTerm, exportByAge, exportTermWith, immediateTerm,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Monad (forM_, unless, when)
import Data.Array.Base (getNumElements, unsafeRead, unsafeWrite)
import Data.Array.IO (IOArray, IOUArray, newArray, newArray_)
import Data.Bits (complement, shiftL, shiftR, (.&.), (.|.))
import Data.IORef
import Data.Maybe (fromMaybe)
import Data.Int (Int64)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as Map
import Foreign.C.Types (CInt (..), CULLong (..))
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrArray, mallocForeignPtrBytes, touchForeignPtr)
import Foreign.ForeignPtr.Unsafe (unsafeForeignPtrToPtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, intPtrToPtr, plusPtr, ptrToIntPtr)
import Foreign.Storable (peek, poke, sizeOf)
import Infera.Syntax (Term (..), VarId)
import System.IO.Unsafe (unsafePerformIO)

type Word' = Int

tagRef, tagStr, tagFun, tagInt, tagAtm, tagBox, tagChr :: Int
tagRef = 0
tagStr = 1
tagFun = 2
tagInt = 3
tagAtm = 4
tagBox = 5
tagChr = 6

tagOf :: Word' -> Int
tagOf w = w .&. 7
{-# INLINE tagOf #-}

valOf :: Word' -> Int
valOf w = w `shiftR` 3
{-# INLINE valOf #-}

mkWord :: Int -> Int -> Word'
mkWord tag v = (v `shiftL` 3) .|. tag
{-# INLINE mkWord #-}

refWord, strWord, atmWord, boxWord, chrWord :: Int -> Word'
refWord = mkWord tagRef
strWord = mkWord tagStr
atmWord = mkWord tagAtm
boxWord = mkWord tagBox
chrWord = mkWord tagChr
{-# INLINE refWord #-}
{-# INLINE strWord #-}

intWord :: Int -> Word'
intWord = mkWord tagInt
{-# INLINE intWord #-}

-- | Functor words pack the arity in the low 19 bits of the value; the next
-- bit is the ground memo: set once the structure has been found ground.
funWord :: Int -> Int -> Word'
funWord fid arity = mkWord tagFun ((fid `shiftL` 20) .|. arity)
{-# INLINE funWord #-}

funId :: Word' -> Int
funId w = valOf w `shiftR` 20
{-# INLINE funId #-}

funArity :: Word' -> Int
funArity w = valOf w .&. 0x7FFFF
{-# INLINE funArity #-}

groundBit :: Int
groundBit = 1 `shiftL` 22

-- | The functor word without its ground memo, for comparisons and keys.
funKey :: Word' -> Word'
funKey w = w .&. complement groundBit
{-# INLINE funKey #-}

funGround :: Word' -> Bool
funGround w = w .&. groundBit /= 0
{-# INLINE funGround #-}

fitsImmediate :: Integer -> Bool
fitsImmediate n = n >= -(2 ^ (60 :: Int)) && n < 2 ^ (60 :: Int)
{-# INLINE fitsImmediate #-}

data Boxed = BInt !Integer | BFlt !Double | BStr !String
  deriving (Eq, Show)

-- | Atom, functor and boxed-constant tables. Compilation interns everything a
-- program and query mention; builtins intern the rare constant they create at
-- runtime. A compiled plan bakes these ids into words, so the tables are
-- program-scoped: every query's store shares the tables of the program it
-- runs, and the tables only ever grow. Interning takes the lock because a
-- store may be built and run from more than one thread; the read paths
-- ('atomName', 'functorName', 'boxed') do not.
data Symbols = Symbols
  { atomIds :: !(IORef (Map.Map String Int)),
    atomNames :: !(IORef (IM.IntMap String)),
    functorIds :: !(IORef (Map.Map (String, Int) Int)),
    functorNames :: !(IORef (IM.IntMap (String, Int))),
    -- | bignums, floats and strings referenced by @BOX@ words
    boxTable :: !(IORef (IOArray Int Boxed)),
    boxCount :: !(IORef Int),
    symbolLock :: !(MVar ())
  }

newSymbols :: IO Symbols
newSymbols =
  Symbols <$> newIORef Map.empty <*> newIORef IM.empty <*> newIORef Map.empty <*> newIORef IM.empty
    <*> (newArray_ (0, 255) >>= newIORef) <*> newIORef 0 <*> newMVar ()

-- | Grow a shared table under its lock, publishing the new table before the
-- count that indexes it.
internAtom :: Symbols -> String -> IO Int
internAtom symbols name = withMVar (symbolLock symbols) $ const $ do
  ids <- readIORef (atomIds symbols)
  case Map.lookup name ids of
    Just i -> pure i
    Nothing -> do
      let i = Map.size ids
      writeIORef (atomIds symbols) (Map.insert name i ids)
      modifyIORef' (atomNames symbols) (IM.insert i name)
      pure i

internFunctor :: Symbols -> String -> Int -> IO Int
internFunctor symbols name arity = withMVar (symbolLock symbols) $ const $ do
  ids <- readIORef (functorIds symbols)
  case Map.lookup (name, arity) ids of
    Just i -> pure i
    Nothing -> do
      let i = Map.size ids
      writeIORef (functorIds symbols) (Map.insert (name, arity) i ids)
      modifyIORef' (functorNames symbols) (IM.insert i (name, arity))
      pure i

atomName :: Symbols -> Int -> IO String
atomName symbols i = (IM.! i) <$> readIORef (atomNames symbols)

functorName :: Symbols -> Int -> IO (String, Int)
functorName symbols i = (IM.! i) <$> readIORef (functorNames symbols)

-- Register slots of the unboxed register file. Slot 3 is unused: it held
-- the length of the per-answer output log, which went with output in pure
-- code. Slot 4 holds the query-local boxed arena count.
rH, rTR, rHB, rLOCALBOX, rARITH, rFRESH, rCAP, rVAL :: Int
rH = 0
rTR = 1
rHB = 2
rLOCALBOX = 4
rARITH = 5
rFRESH = 6
rCAP = 7
-- | scratch result register of the integer fast path
rVAL = 8

-- | heap size (cells) above which the next call pauses: to collect, or, when
-- the ticker ("Infera.Core.Share") has put -1 here, to see what it wants. The
-- limit for collecting alone is in 'rLIMIT'.
rGCLIM :: Int
rGCLIM = 9

-- | non-zero once constraints exist: bindings are recorded for the store
rCLP :: Int
rCLP = 10

-- | number of recorded bindings awaiting reconciliation
rBOUND :: Int
rBOUND = 11

-- Register 12 is one past the highest named address (pruning on a lower
-- heap top is needed only below it); registers 13-15 are GC counters.
rIDENT, rGCCOUNT, rGCLIVE, rGCRECLAIM :: Int
rIDENT = 12
rGCCOUNT = 13
rGCLIVE = 14
rGCRECLAIM = 15

-- Pinned-block cache slots. These hold a block's base address (as an
-- 'Int'; see 'ptrAsInt') and, where growth needs it, its capacity in
-- cells, so the hot path reads unboxed memory instead of an 'IORef' and
-- loops can hoist the base across iterations. The 'ForeignPtr' that owns
-- each block lives behind an 'IORef' and is touched only on growth (cold).
-- A pointer read from one of these slots is invalidated by any growth of
-- that block: it must not be cached across an operation that allocates.
rCELLS, rTRAILB, rTRAILCAP, rBOUNDP, rBOUNDCAP :: Int
rCELLS = 16
rTRAILB = 17
rTRAILCAP = 18
rBOUNDP = 19
rBOUNDCAP = 20

-- | the heap size above which to collect; 'rGCLIM' without the ticker's mark
rLIMIT :: Int
rLIMIT = 21

-- Registers of a search that may be shared out ("Infera.Core.Share"), which
-- the ticker's thread reads.

-- | the first choice point inside the outermost findall or count that is
-- running, or 0 when none is (no such choice point has the number 0)
rOUTER :: Int
rOUTER = 22

-- | 1 when there is nothing to do as the next such search begins: the ticker
-- knows this store, or the search is never to be shared out
rWATCHED :: Int
rWATCHED = 23

-- | how many cells compiled code should find in this store ('usualCells')
rUSUAL :: Int
rUSUAL = 24

initialCollectLimit :: Int
initialCollectLimit = 262144

-- | Set the heap size above which to collect. A mark of the ticker is lost;
-- there will be another.
setCollectLimit :: Store -> Int -> IO ()
setCollectLimit s limit = do
  unsafeWrite (regs s) rLIMIT limit
  unsafeWrite (regs s) rGCLIM limit
{-# INLINE setCollectLimit #-}

readReg :: Store -> Int -> IO Int
readReg s = unsafeRead (regs s)
{-# INLINE readReg #-}

writeReg :: Store -> Int -> Int -> IO ()
writeReg s = unsafeWrite (regs s)
{-# INLINE writeReg #-}

-- | The store's blocks. The 'IORef's own the pinned 'ForeignPtr's (cold
-- path only); the register slots above cache their base addresses.
data Store = Store
  { cellsFP :: !(IORef (ForeignPtr Int)),
    trailFP :: !(IORef (ForeignPtr Int)),
    regs :: !(IOUArray Int Int),
    -- | argument registers of the call being made
    argRegs :: !(IOUArray Int Int),
    boundFP :: !(IORef (ForeignPtr Int)),
    -- | The names of the variable cells that have left the heap, by
    -- address (see 'nameCell').
    logicalIds :: !(IORef (IM.IntMap Int)),
    -- | Lazily allocated per-query arena for runtime-boxed values.
    -- Immediate-only queries leave this as 'Nothing' and allocate no array.
    localBoxes :: !(IORef (Maybe (IOArray Int Boxed))),
    -- | the memory of compiled code, and whether the store may take more
    nativeRooms :: !(IORef Rooms),
    -- | The rooms called last, at the low bits of their numbers, so that a
    -- call does not search 'nativeRooms': a search calls a few compiled
    -- predicates millions of times.
    recentRooms :: !(IOArray Int NativeRoom),
    symbols :: !Symbols
  }

data Rooms = Rooms
  { -- | What compiled code needs of its own while it runs for this store, by
    -- compiled predicate.
    byPredicate :: !(IM.IntMap NativeRoom),
    -- | What is asked before the store takes more memory of any kind, with the
    -- number of bytes that it will take then ('storeBytes'). It can refuse that
    -- by an exception ("Infera.Core.Share"). It is not a field of the store,
    -- as those are handed from function to function in the engine's loops.
    beforeGrowth :: !(Int -> IO ())
  }

-- | The memory one compiled predicate works in for one store: the words it
-- is called with (machine state, budgets, arguments, and what it has
-- learned about when to leave a call to the interpreter), and its stack
-- with the stack's size in words. A compiled predicate belongs to a
-- program, and several searches can run the same program at once, each in
-- its own store, so this memory belongs to the store. A predicate that is
-- left with choice points keeps them on this stack until the search comes
-- back for them, which is why two searches cannot take turns with one.
-- The first field is the compiled predicate's number.
data NativeRoom = NativeRoom !Int !(ForeignPtr Int64) !(IORef (ForeignPtr Int64, Int))

-- | The number of places in 'recentRooms', a power of two.
recentRoomCount :: Int
recentRoomCount = 16

-- | What fills 'recentRooms' at first: the room of no compiled predicate.
noRoom :: NativeRoom
noRoom = NativeRoom (-1) (unsafePerformIO (mallocForeignPtrBytes 8)) (unsafePerformIO (newIORef (error "no room", 0)))
{-# NOINLINE noRoom #-}

wordBytes :: Int
wordBytes = sizeOf (undefined :: Int)

-- | A pinned block of @n@ words. The address is stable (this is what the
-- JIT tier will hand to native code); the 'ForeignPtr' owns the memory.
pinnedBlock :: Int -> IO (ForeignPtr Int, Ptr Int)
pinnedBlock n = do
  fp <- mallocForeignPtrBytes (n * wordBytes)
  pure (fp, unsafeForeignPtrToPtr fp)

ptrAsInt :: Ptr Int -> Int
ptrAsInt = fromIntegral . ptrToIntPtr
{-# INLINE ptrAsInt #-}

intAsPtr :: Int -> Ptr Int
intAsPtr = intPtrToPtr . fromIntegral
{-# INLINE intAsPtr #-}

-- Cells are never read before they are written, so the block need not be
-- initialised; untouched pages cost nothing.
initialCells :: Int
initialCells = 1048576

initialTrail, initialBound :: Int
initialTrail = 4096
initialBound = 256

newStore :: Symbols -> IO Store
newStore = storeOf initialCells initialTrail

-- | A store for a search that is expected to be short, as most goals between
-- the effects of an io program are. It grows like any other.
newSmallStore :: Symbols -> IO Store
newSmallStore = storeOf 4096 256

storeOf :: Int -> Int -> Symbols -> IO Store
storeOf cellCount trailCount syms = do
  (csFP, csP) <- pinnedBlock cellCount
  (trFP, trP) <- pinnedBlock trailCount
  rs <- newArray (0, 31) 0
  ar <- newArray (0, 4095) 0
  (bdFP, bdP) <- pinnedBlock initialBound
  unsafeWrite rs rCAP cellCount
  unsafeWrite rs rUSUAL initialCells
  unsafeWrite rs rGCLIM initialCollectLimit
  unsafeWrite rs rLIMIT initialCollectLimit
  unsafeWrite rs rCELLS (ptrAsInt csP)
  unsafeWrite rs rTRAILB (ptrAsInt trP)
  unsafeWrite rs rTRAILCAP trailCount
  unsafeWrite rs rBOUNDP (ptrAsInt bdP)
  unsafeWrite rs rBOUNDCAP initialBound
  Store <$> newIORef csFP <*> newIORef trFP <*> pure rs <*> pure ar
    <*> newIORef bdFP <*> newIORef IM.empty <*> newIORef Nothing <*> newIORef (Rooms IM.empty (const (pure ())))
    <*> newArray (0, recentRoomCount - 1) noRoom <*> pure syms

-- | From now on this is asked before the store takes more memory, or without it
-- nothing is, as at first.
mayGrow :: Store -> Maybe (Int -> IO ()) -> IO ()
mayGrow s ask = modifyIORef' (nativeRooms s) (\rooms -> rooms {beforeGrowth = fromMaybe (const (pure ())) ask})

-- | How many bytes a store takes: its cells and its trail twice, as a
-- collection needs as much again, and the stacks of compiled code. Those begin
-- with 512 KB, and a deep recursion can make one a thousand times as large.
storeBytes :: Store -> IO Int
storeBytes s = do
  cellCount <- unsafeRead (regs s) rCAP
  trailCount <- unsafeRead (regs s) rTRAILCAP
  stacks <- stackWords s
  pure (wordBytes * (2 * (cellCount + trailCount) + stacks))

stackWords :: Store -> IO Int
stackWords s = readIORef (nativeRooms s) >>= fmap sum . mapM (\(NativeRoom _ _ stack) -> snd <$> readIORef stack) . byPredicate

-- | To be called before a store takes so many bytes more.
willGrow :: Store -> Int -> IO ()
willGrow s more = do
  ask <- beforeGrowth <$> readIORef (nativeRooms s)
  present <- storeBytes s
  ask (present + more)

-- | A stack for compiled code with so many words, in the place of one with so
-- many.
newStack :: Store -> Int -> Int -> IO (ForeignPtr Int64)
newStack s size old = do
  willGrow s (wordBytes * (size - old))
  mallocForeignPtrArray size
{-# NOINLINE newStack #-}

-- | The current cells base pointer. Invalidated by any growth of the
-- cells block: never cache it across an operation that allocates cells.
cellsPtr :: Store -> IO (Ptr Int)
cellsPtr s = intAsPtr <$> unsafeRead (regs s) rCELLS
{-# INLINE cellsPtr #-}

-- | The current trail base pointer; same invalidation rule as 'cellsPtr'.
trailPtr :: Store -> IO (Ptr Int)
trailPtr s = intAsPtr <$> unsafeRead (regs s) rTRAILB
{-# INLINE trailPtr #-}

-- | The current bound-log base pointer; same invalidation rule as
-- 'cellsPtr'.
boundPtr :: Store -> IO (Ptr Int)
boundPtr s = intAsPtr <$> unsafeRead (regs s) rBOUNDP
{-# INLINE boundPtr #-}

-- | Read one word from a pinned block. The same unchecked discipline as
-- 'Data.Array.Base.unsafeRead': the caller guarantees the index is within
-- the block's current capacity.
peekAt :: Ptr Int -> Int -> IO Int
peekAt p i = peek (p `plusPtr` (i * wordBytes))
{-# INLINE peekAt #-}

-- | Write one word to a pinned block; unchecked like 'peekAt'.
pokeAt :: Ptr Int -> Int -> Int -> IO ()
pokeAt p i w = poke (p `plusPtr` (i * wordBytes)) w
{-# INLINE pokeAt #-}

readArg :: Store -> Int -> IO Word'
readArg s = unsafeRead (argRegs s)
{-# INLINE readArg #-}

writeArg :: Store -> Int -> Word' -> IO ()
writeArg s = unsafeWrite (argRegs s)
{-# INLINE writeArg #-}

-- | Copy the first @n@ argument registers into cells already reserved at @top@.
writeSavedArgs :: Store -> Int -> Int -> IO ()
writeSavedArgs s !top !n = do
  cells <- cellsPtr s
  let go !i
        | i >= n = pure ()
        | otherwise = unsafeRead (argRegs s) i >>= pokeAt cells (top + i) >> go (i + 1)
  go 0
{-# INLINE writeSavedArgs #-}

-- | Copy the first @n@ argument registers to the heap for a choice point;
-- returns the address of the copy.
saveArgs :: Store -> Int -> IO Int
saveArgs s n = do
  top <- reserveCells s n
  writeSavedArgs s top n
  pure top

loadArgs :: Store -> Int -> Int -> IO ()
loadArgs s addr n = do
  cells <- cellsPtr s
  let go !i
        | i >= n = pure ()
        | otherwise = peekAt cells (addr + i) >>= unsafeWrite (argRegs s) i >> go (i + 1)
  go 0

heapTop, trailTop, hb, arithData, freshId :: Store -> IO Int
heapTop s = unsafeRead (regs s) rH
trailTop s = unsafeRead (regs s) rTR
hb s = unsafeRead (regs s) rHB
arithData s = unsafeRead (regs s) rARITH
-- | The next unused variable name. It never moves back within a query.
freshId s = unsafeRead (regs s) rFRESH
{-# INLINE heapTop #-}
{-# INLINE trailTop #-}
{-# INLINE hb #-}
{-# INLINE freshId #-}

setHeapTop, setTrailTop, setHb, setFreshId :: Store -> Int -> IO ()
setHeapTop s top = do
  -- Only detached slots have sparse identities. Backtracking must discard
  -- identities above its heap mark before those addresses are reused.
  boundary <- unsafeRead (regs s) rIDENT
  when (top < boundary) $ do
    modifyIORef' (logicalIds s) (fst . IM.split top)
    unsafeWrite (regs s) rIDENT top
  unsafeWrite (regs s) rH top
setTrailTop s = unsafeWrite (regs s) rTR
setHb s = unsafeWrite (regs s) rHB
setFreshId s = unsafeWrite (regs s) rFRESH
{-# INLINE setHeapTop #-}
{-# INLINE setTrailTop #-}
{-# INLINE setHb #-}
{-# INLINE setFreshId #-}

-- | Count arithmetic structures constructed as data. While it is zero, no
-- call argument can contain one and the normalisation walk is skipped.
bumpArithData :: Store -> IO ()
bumpArithData s = unsafeRead (regs s) rARITH >>= unsafeWrite (regs s) rARITH . (+ 1)

readCell :: Store -> Int -> IO Word'
readCell s i = do
  p <- cellsPtr s
  peekAt p i
{-# INLINE readCell #-}

writeCell :: Store -> Int -> Word' -> IO ()
writeCell s i w = do
  p <- cellsPtr s
  pokeAt p i w
{-# INLINE writeCell #-}

ensureCells :: Store -> Int -> IO ()
ensureCells s needed = do
  capacity <- unsafeRead (regs s) rCAP
  when (needed > capacity) (growCells s needed)
{-# INLINE ensureCells #-}

growCells :: Store -> Int -> IO ()
growCells s needed = do
  capacity <- unsafeRead (regs s) rCAP
  size' <- pure (max needed (capacity * 4))
  willGrow s (2 * wordBytes * (size' - capacity))
  (fp', p') <- pinnedBlock size'
  old <- cellsPtr s
  top <- heapTop s
  let copy !i
        | i >= top = pure ()
        | otherwise = peekAt old i >>= pokeAt p' i >> copy (i + 1)
  copy 0
  writeIORef (cellsFP s) fp'
  unsafeWrite (regs s) rCELLS (ptrAsInt p')
  unsafeWrite (regs s) rCAP size'

-- | Native code cannot grow a block: it gives up when one is full, and its
-- call is run again on the interpreter. So a small store gets the ordinary
-- size before native code first runs in it, or that of the store which its
-- search was begun in.
roomForNative :: Store -> IO ()
roomForNative s = do
  cellCount <- unsafeRead (regs s) rCAP
  usual <- unsafeRead (regs s) rUSUAL
  when (cellCount < usual) (growCells s usual)
  trailCount <- unsafeRead (regs s) rTRAILCAP
  when (trailCount < initialTrail) (growTrail s initialTrail)

-- | See that there are so many cells above this top, for compiled code that
-- has needed them before. They are not made if that could take the heap above
-- a quarter of its limit: the call is then left to the interpreter, which
-- makes cells as it comes to need them.
roomAbove :: Store -> Int -> Int -> IO ()
roomAbove s top want = when (want > 0) $ do
  capacity <- unsafeRead (regs s) rCAP
  when (top + want > capacity) $ do
    room <- heapHasRoom (fromIntegral (2 * wordBytes * (max (top + want) (capacity * 4) - capacity)))
    when (room /= 0) (growCells s (top + want))

foreign import ccall unsafe "infera_heap_has_room" heapHasRoom :: CULLong -> IO CInt

-- | Whether a quarter or more of the cells from @from@ up to @to@ can be
-- reached from these words. Compiled code asks when it has filled those cells
-- without getting to the end of its call, with the arguments of the call. A
-- collection keeps what can be reached, and after one the heap may grow to
-- four times that before the next. So with a quarter or more the call is
-- making something that stays, like a list, and more cells are what it needs;
-- with less it is leaving most of what it makes behind, and should go on
-- where collections can take place.
--
-- What only the code itself still knew of is not counted: an accumulator, or a
-- result that is put together on the way back. And no more cells below @from@
-- are looked at than there are above it, which is as much as the call has
-- done itself.
mostlyReached :: Store -> Int -> Int -> [Word'] -> IO Bool
mostlyReached s from to roots
  | to <= from = pure False
  | otherwise = do
      cells <- cellsPtr s
      marks <- newArray (0, to - from - 1) False :: IO (IOUArray Int Bool)
      let enough = max 1 ((to - from) `div` 4)
          -- The cells still to look at, how many of the new ones have been
          -- reached, and how many older ones may still be looked at.
          go :: [Int] -> Int -> Int -> IO Bool
          go stack !reached !older
            | reached >= enough = pure True
            | otherwise = case stack of
                [] -> pure False
                a : rest
                  | a >= from && a < to -> do
                      seen <- unsafeRead marks (a - from)
                      if seen
                        then go rest reached older
                        else do
                          unsafeWrite marks (a - from) True
                          w <- peekAt cells a
                          within w a rest (reached + 1) older
                  | a < from && older > 0 -> do
                      w <- peekAt cells a
                      within w a rest reached (older - 1)
                  | otherwise -> go rest reached older
          -- What the cell at this address refers to.
          within w a rest !reached !older
            | tagOf w == tagRef = go (if valOf w == a then rest else valOf w : rest) reached older
            | tagOf w == tagStr = structure (valOf w) rest reached older
            | otherwise = go rest reached older
          structure p rest !reached !older
            | p >= from && p < to = do
                seen <- unsafeRead marks (p - from)
                if seen
                  then go rest reached older
                  else do
                    unsafeWrite marks (p - from) True
                    n <- funArity <$> peekAt cells p
                    go ([p + 1 .. p + n] ++ rest) (reached + 1) older
            | p < from && older > 0 = do
                n <- funArity <$> peekAt cells p
                go ([p + 1 .. p + n] ++ rest) reached (older - 1)
            | otherwise = go rest reached older
          root rest w
            | tagOf w == tagRef = pure (valOf w : rest)
            | tagOf w == tagStr = do
                let p = valOf w
                if p >= to then pure rest else do
                  n <- funArity <$> peekAt cells p
                  when (p >= from) (unsafeWrite marks (p - from) True)
                  pure ([p + 1 .. p + n] ++ rest)
            | otherwise = pure rest
      first <- foldM' root [] roots
      go first 0 (to - from)
  where
    foldM' f z xs = case xs of
      [] -> pure z
      x : more -> f z x >>= \z' -> foldM' f z' more

-- | Ready a store for another search. The cells below @top@ and the first
-- @boxes@ boxed values stay, and nothing may refer to any others.
resetStore :: Store -> Int -> Int -> IO ()
resetStore s top boxes = do
  setHeapTop s top
  writeIORef (logicalIds s) IM.empty
  mapM_ (\r -> unsafeWrite (regs s) r 0) [rTR, rHB, rARITH, rCLP, rBOUND, rIDENT, rGCCOUNT, rGCLIVE, rGCRECLAIM, rOUTER, rWATCHED]
  setCollectLimit s (max initialCollectLimit (4 * top))
  used <- unsafeRead (regs s) rLOCALBOX
  when (used > boxes) $ do
    unsafeWrite (regs s) rLOCALBOX boxes
    readIORef (localBoxes s) >>= mapM_ (clear used)
  where
    clear used table = do
      size <- getNumElements table
      if size > 16 * max initialLocalBoxes boxes
        then do
          smaller <- newArray_ (0, 2 * max initialLocalBoxes boxes - 1)
          mapM_ (\i -> unsafeRead table i >>= unsafeWrite smaller i) [0 .. boxes - 1]
          writeIORef (localBoxes s) (Just smaller)
        else mapM_ (\i -> unsafeWrite table i (BInt 0)) [boxes .. used - 1]

-- | The state that a store had at a choice point, whose heap and trail marks
-- are given, in the memory of a store that is no longer used. A search can go
-- on from there in both. The first store may have moved on since: what it has
-- bound of the older cells is on its trail above the mark, and is undone in
-- the copy. Words mean the same in both, as cells, names and boxed values keep
-- their numbers and the program's tables are shared. The copy has no trail, so
-- it cannot go back beyond this point.
branchStore :: Store -> Int -> Int -> Store -> IO Store
branchStore from top trail unused = do
  let to = unused {symbols = symbols from}
  -- The compiled predicates of another program are of no more use.
  unless (atomIds (symbols from) == atomIds (symbols unused)) $ do
    modifyIORef' (nativeRooms to) (\rooms -> rooms {byPredicate = IM.empty})
    mapM_ (\i -> unsafeWrite (recentRooms to) i noRoom) [0 .. recentRoomCount - 1]
  capacity <- unsafeRead (regs to) rCAP
  when (capacity < top + branchRoom) $ do
    let size = max (2 * top) (max 4096 capacity)
    (fp, p) <- pinnedBlock size
    writeIORef (cellsFP to) fp
    unsafeWrite (regs to) rCELLS (ptrAsInt p)
    unsafeWrite (regs to) rCAP size
  cells <- cellsPtr to
  cellsPtr from >>= \old -> copyBytes cells old (top * wordBytes)
  entries <- trailPtr from
  let undo !i
        | i < trail = pure ()
        | otherwise = do
            entry <- peekAt entries i
            let addr = entry `shiftR` 1
            if even entry
              then when (addr < top) (pokeAt cells addr (refWord addr)) >> undo (i - 1)
              else do
                when (addr < top) (peekAt entries (i - 1) >>= pokeAt cells addr)
                undo (i - 2)
  trailTop from >>= undo . subtract 1
  touchBlocks from
  touchBlocks to
  ids <- fst . IM.split top <$> readIORef (logicalIds from)
  writeIORef (logicalIds to) ids
  boxes <- unsafeRead (regs from) rLOCALBOX
  table <- if boxes == 0 then pure Nothing else readIORef (localBoxes from)
  copied <- case table of
    Nothing -> pure Nothing
    Just old -> do
      new <- newArray_ (0, max initialLocalBoxes (2 * boxes) - 1)
      let copy !i
            | i >= boxes = pure ()
            | otherwise = unsafeRead old i >>= unsafeWrite new i >> copy (i + 1)
      Just new <$ copy 0
  writeIORef (localBoxes to) copied
  mapM_ (\r -> unsafeWrite (regs to) r 0) [rTR, rCLP, rBOUND, rGCCOUNT, rGCLIVE, rGCRECLAIM, rOUTER]
  mapM_ (\r -> unsafeRead (regs from) r >>= unsafeWrite (regs to) r) [rLOCALBOX, rARITH, rFRESH]
  unsafeWrite (regs to) rIDENT (if IM.null ids then 0 else top)
  unsafeWrite (regs to) rH top
  setHb to top
  unsafeRead (regs from) rLIMIT >>= setCollectLimit to
  usualCells from >>= unsafeWrite (regs to) rUSUAL
  pure to

-- | How many cells there should be room for above those that are copied.
branchRoom :: Int
branchRoom = 1024

-- | How many cells compiled code should find in a store that takes over part
-- of the search in this one: as many as it has here, if it has come to need
-- that. The part would be slower otherwise than it is here, where a call that
-- needs more has been left to the interpreter once and never again.
usualCells :: Store -> IO Int
usualCells s = do
  capacity <- unsafeRead (regs s) rCAP
  limit <- unsafeRead (regs s) rLIMIT
  usual <- unsafeRead (regs s) rUSUAL
  -- Compiled code has not run here yet if there are fewer.
  pure (if capacity < usual then usual else max initialCells (min capacity (2 * limit)))

-- | How many cells to look for in a store for a copy of the first ones of this
-- store. If compiled code needs no more than the ordinary number, it may not
-- need any, and a small store does.
cellsToLookFor :: Store -> Int -> IO Int
cellsToLookFor s copied = do
  usual <- usualCells s
  pure (max (copied + branchRoom) (if usual > initialCells then usual else 0))

-- | How many bytes a copy of this store will take, once the same compiled code
-- has run in it.
copyBytesNeeded :: Store -> IO Int
copyBytesNeeded s = do
  top <- heapTop s
  usual <- usualCells s
  stacks <- stackWords s
  pure (wordBytes * (2 * (max usual (2 * top) + initialTrail) + stacks))

-- | Whether a store has grown so large that a new one should take its place,
-- if this many cells are all that is needed of it.
outgrown :: Store -> Int -> IO Bool
outgrown s needed = do
  cellCount <- unsafeRead (regs s) rCAP
  usual <- unsafeRead (regs s) rUSUAL
  trailCount <- unsafeRead (regs s) rTRAILCAP
  boundCount <- unsafeRead (regs s) rBOUNDCAP
  pure (cellCount > max usual (8 * needed) || max trailCount boundCount > 16 * initialTrail)

-- | A search has stopped, and it may go on some time, but probably not. Leave
-- its store only what it needs for that, which is what lies below the tops of
-- its heap and trail. The large blocks that it had and the memory of compiled
-- code become a store of their own, which nobody uses. There is none if that
-- would not make much of a difference.
cutDown :: Store -> IO (Maybe Store)
cutDown s = do
  top <- heapTop s
  entries <- trailTop s
  bytes <- restingBytes s
  let cellCount = top + branchRoom
      trailCount = max 256 (2 * entries)
  if bytes < 4 * wordBytes * (cellCount + trailCount)
    then pure Nothing
    else do
      other <- storeOf cellCount trailCount (symbols s)
      let move count block = do
            from <- block s
            to <- block other
            copyBytes to from (count * wordBytes)
      move top cellsPtr
      move entries trailPtr
      touchBlocks s
      touchBlocks other
      exchange cellsFP other
      exchange trailFP other
      forM_ [rCELLS, rCAP, rTRAILB, rTRAILCAP] $ \r -> do
        mine <- unsafeRead (regs s) r
        unsafeRead (regs other) r >>= unsafeWrite (regs s) r
        unsafeWrite (regs other) r mine
      unsafeRead (regs s) rUSUAL >>= unsafeWrite (regs other) rUSUAL
      rooms <- readIORef (nativeRooms s)
      writeIORef (nativeRooms s) rooms {byPredicate = IM.empty}
      modifyIORef' (nativeRooms other) (\others -> others {byPredicate = byPredicate rooms})
      forM_ [0 .. recentRoomCount - 1] $ \i -> unsafeWrite (recentRooms s) i noRoom
      pure (Just other)
  where
    exchange block other = do
      mine <- readIORef (block s)
      readIORef (block other) >>= writeIORef (block s)
      writeIORef (block other) mine

-- | How many bytes a store takes while no search uses it.
restingBytes :: Store -> IO Int
restingBytes s = do
  cellCount <- unsafeRead (regs s) rCAP
  trailCount <- unsafeRead (regs s) rTRAILCAP
  stacks <- stackWords s
  pure $! wordBytes * (cellCount + trailCount + stacks)

touchBlocks :: Store -> IO ()
touchBlocks s = readIORef (cellsFP s) >>= touchForeignPtr >> readIORef (trailFP s) >>= touchForeignPtr

-- | Append one word and return its address.
pushCell :: Store -> Word' -> IO Int
pushCell s w = do
  top <- heapTop s
  ensureCells s (top + 1)
  writeCell s top w
  unsafeWrite (regs s) rH (top + 1)
  pure top
{-# INLINE pushCell #-}

-- | Reserve @n@ cells without initialising them; the caller writes each one
-- before anything reads it.
reserveCells :: Store -> Int -> IO Int
reserveCells s n = do
  top <- heapTop s
  ensureCells s (top + n)
  unsafeWrite (regs s) rH (top + n)
  pure top
{-# INLINE reserveCells #-}

-- | Is this word ground right now (unbound cells are not; structures use
-- their memo only)?
groundNowWord :: Store -> Word' -> IO Bool
groundNowWord s w = case tagOf w of
  t | t == tagRef -> do
        d <- deref s w
        if tagOf d == tagRef then pure False else groundNowWord s d
    | t == tagStr -> funGround <$> readCell s (valOf w)
    | otherwise -> pure True
{-# INLINE groundNowWord #-}

-- | Reserve @n@ unbound variable cells and return the first address.
allocCells :: Store -> Int -> IO Int
allocCells s n = do
  top <- heapTop s
  ensureCells s (top + n)
  p <- cellsPtr s
  let go !i
        | i >= top + n = pure ()
        | otherwise = pokeAt p i (refWord i) >> go (i + 1)
  go top
  unsafeWrite (regs s) rH (top + n)
  pure top

-- | A marker cell precedes every block of activation variables. Functor
-- words never occur as values, so a marker is unambiguous when scanning
-- down from a variable cell. It packs the block size above bit 40, which
-- tail-call frame reuse reads as the block's capacity. Variable identity
-- is not positional: see 'nameCell'.
markerWord :: Int -> Word'
markerWord n = mkWord tagFun (n `shiftL` 40)
{-# INLINE markerWord #-}

markerVars :: Word' -> Int
markerVars w = valOf w `shiftR` 40

-- | Reserve @n@ variable cells preceded by a marker; returns the address of
-- the first variable.
allocSlots :: Store -> Int -> IO Int
allocSlots s n = do
  top <- heapTop s
  ensureCells s (top + n + 1)
  p <- cellsPtr s
  pokeAt p top (markerWord n)
  let go !i
        | i > top + n = pure ()
        | otherwise = pokeAt p i (refWord i) >> go (i + 1)
  go (top + 1)
  unsafeWrite (regs s) rH (top + n + 1)
  pure (top + 1)
{-# INLINE allocSlots #-}

-- | Allocate a clause activation, clearing only the supplied variable
-- offsets. Every omitted slot must be written by its first head occurrence
-- before a matcher or head constructor reads it. The compiled layout is
-- shared across calls; stable logical-variable allocations use 'allocSlots'.
allocFrame :: Store -> Int -> [Int] -> IO Int
allocFrame s count initialize = do
  top <- heapTop s
  ensureCells s (top + count + 1)
  p <- cellsPtr s
  pokeAt p top (markerWord count)
  let base = top + 1
      go [] = pure ()
      go (offset : offsets) = do
        let addr = base + offset
        pokeAt p addr (refWord addr)
        go offsets
  go initialize
  unsafeWrite (regs s) rH (top + count + 1)
  pure base
{-# INLINE allocFrame #-}

-- | Read an activation operand without exposing its storage cell. A value
-- already installed in the slot can be shared directly; a still-unbound
-- local must first acquire a stable variable cell outside the reusable
-- activation. Redirecting the operand is an ordinary binding, so an older
-- choice restores its self-reference before reclaiming the promoted cell.
--
-- Query cells and captured 'PWord' operands are logical variables already:
-- callers pass only the addresses of live activation operands here.
operandWord :: Store -> Int -> IO Word'
operandWord s addr = do
  value <- readCell s addr >>= deref s
  if value == refWord addr
    then do
      stable <- allocCells s 1
      let word = refWord stable
      bind s addr word
      pure word
    else pure value
{-# INLINE operandWord #-}

-- | The operand accessor for a fresh contiguous activation. Captured plans
-- detached by collection use ready words instead, and must never call this
-- function with a dummy base.
operandAt :: Store -> Int -> Int -> IO Word'
operandAt s base offset = do
  let addr = base + offset
  -- Non-self references were installed from already stable operands. They
  -- can be passed on as references: eagerly dereferencing here adds a walk
  -- that the consuming matcher/builtin would otherwise perform once.
  value <- readCell s addr
  if value == refWord addr
    then do
      stable <- allocCells s 1
      let word = refWord stable
      bind s addr word
      pure word
    else pure value
{-# INLINE operandAt #-}

-- | Reinitialize an otherwise unreachable activation for a tail call.
-- The caller must prove that every slot is at or above the newest choice
-- boundary, and that no argument, continuation, constraint or live term
-- refers to these operand cells. Escaped logical variables have their own
-- cells, allocated by 'operandWord'. The physical capacity may exceed the
-- next clause's variable count; unused slots remain inaccessible.
resetSlots :: Store -> Int -> Int -> IO ()
resetSlots s base capacity = resetFrame s base capacity [0 .. capacity - 1]
{-# INLINE resetSlots #-}

-- | Reset an unreachable tail activation with a compiled initialization
-- layout. The reachability and choice-boundary requirements of 'resetSlots'
-- apply. Omitted offsets must be initialized by first head occurrences before
-- they are read, exactly as for 'allocFrame'.
resetFrame :: Store -> Int -> Int -> [Int] -> IO ()
resetFrame s base capacity initialize = do
  -- An unbound operand is promoted before it escapes, so its slot is not
  -- normally named. Forget any name in the range all the same: a reused
  -- address is a different variable.
  boundary <- unsafeRead (regs s) rIDENT
  when (base < boundary) $ do
    ids <- readIORef (logicalIds s)
    case IM.lookupGE base ids of
      Just (addr, _) | addr < base + capacity ->
        let (before, _, remaining) = IM.splitLookup base ids
            (_, _, after) = IM.splitLookup (base + capacity - 1) remaining
         in writeIORef (logicalIds s) (IM.union before after)
      _ -> pure ()
  p <- cellsPtr s
  pokeAt p (base - 1) (markerWord capacity)
  let go [] = pure ()
      go (offset : offsets) = do
        let addr = base + offset
        pokeAt p addr (refWord addr)
        go offsets
  go initialize
{-# INLINE resetFrame #-}

-- | The name of a variable cell, if it has one. Query cells are named by
-- the caller; any other cell is named when it first leaves the heap (an
-- export, a constraint, a copy), and keeps that name while it lives, except
-- that a findall or count takes back the names it gave to older cells
-- ('renameCell').
logicalId :: Store -> Int -> IO (Maybe Int)
logicalId s addr = IM.lookup addr <$> readIORef (logicalIds s)
{-# INLINE logicalId #-}

-- | The name of a variable cell, giving it the next fresh one if it has
-- none. Names are never reused within a query: the fresh counter does not
-- move back on backtracking, so a name that outlives its branch on a
-- surviving cell cannot collide with a later one.
nameCell :: Store -> Int -> IO Int
nameCell s addr = do
  known <- logicalId s addr
  case known of
    Just v -> pure v
    Nothing -> do
      v <- freshId s
      setFreshId s (v + 1)
      nameCellAs s addr v
      pure v

-- | Give a cell a known name: one the constraint store or a copied answer
-- already uses for this variable.
nameCellAs :: Store -> Int -> Int -> IO ()
nameCellAs s addr v = do
  modifyIORef' (logicalIds s) (IM.insert addr v)
  boundary <- unsafeRead (regs s) rIDENT
  when (addr >= boundary) (unsafeWrite (regs s) rIDENT (addr + 1))
  current <- freshId s
  when (v >= current) (setFreshId s (v + 1))

-- | Give a cell this name, which it had before, instead of the one it has, or
-- none. For when nothing refers to the present one any more.
renameCell :: Store -> Int -> Maybe Int -> IO ()
renameCell s addr v = modifyIORef' (logicalIds s) (IM.alter (const v) addr)

-- | Install the names of the cells that survived a collection, at their
-- new addresses, below the supplied heap top.
replaceLogicalIds :: Store -> Int -> IM.IntMap Int -> IO ()
replaceLogicalIds s boundary ids = do
  writeIORef (logicalIds s) ids
  unsafeWrite (regs s) rIDENT boundary

-- | Collection count, cells retained by the last collection and total
-- reclaimed cells. These counters are outside the query's logical state.
collectionStats :: Store -> IO (Int, Int, Int)
collectionStats s = (,,) <$> readReg s rGCCOUNT <*> readReg s rGCLIVE <*> readReg s rGCRECLAIM

recordCollection :: Store -> Int -> Int -> IO ()
recordCollection s before after = do
  readReg s rGCCOUNT >>= writeReg s rGCCOUNT . (+ 1)
  writeReg s rGCLIVE after
  readReg s rGCRECLAIM >>= writeReg s rGCRECLAIM . (+ (before - after))

-- | Build a structure from a functor word and argument words, setting the
-- ground memo when every argument is ground now.
structureWord :: Store -> Word' -> [Word'] -> IO Word'
structureWord s functor args = do
  ground <- allGround args
  addr <- reserveCells s (funArity functor + 1)
  p <- cellsPtr s
  pokeAt p addr (if ground then functor .|. groundBit else functor)
  let fill !_ [] = pure ()
      fill !i (w : ws) = pokeAt p i w >> fill (i + 1) ws
  fill (addr + 1) args
  pure (strWord addr)
  where
    allGround [] = pure True
    allGround (w : ws) = do
      g <- groundNow w
      if g then allGround ws else pure False
    groundNow w = case tagOf w of
      t | t == tagRef -> do
            d <- deref s w
            if tagOf d == tagRef then pure False else groundNow d
        | t == tagStr -> funGround <$> readCell s (valOf w)
        | otherwise -> pure True

-- | The common two-argument constructor (including cons), with one heap
-- reservation and no intermediate argument list. Keep the raw references:
-- shallow control syntax and rollback depend on their identity.
structure2 :: Store -> Word' -> Word' -> Word' -> IO Word'
structure2 s functor a b = do
  ga <- groundNowWord s a
  ground <- if ga then groundNowWord s b else pure False
  structure2WithGround s functor ground a b
{-# INLINE structure2 #-}

-- | A constructor whose groundness is already known by its caller.
structure2WithGround :: Store -> Word' -> Bool -> Word' -> Word' -> IO Word'
structure2WithGround s functor ground a b = do
  addr <- reserveCells s 3
  p <- cellsPtr s
  pokeAt p addr (if ground then functor .|. groundBit else functor)
  pokeAt p (addr + 1) a
  pokeAt p (addr + 2) b
  pure (strWord addr)

-- | Follow reference chains using a pre-loaded cells base pointer.
derefPtr :: Ptr Int -> Word' -> IO Word'
derefPtr !p !w
  | tagOf w == tagRef = go w
  | otherwise = pure w
  where
    go !v = do
      v' <- peekAt p (valOf v)
      if v' == v || tagOf v' /= tagRef then pure v' else go v'
{-# INLINE derefPtr #-}

-- | Follow reference chains. The result is either a non-REF word or the
-- REF of an unbound cell.
deref :: Store -> Word' -> IO Word'
deref s !w
  | tagOf w == tagRef = do
      p <- cellsPtr s
      derefPtr p w
  | otherwise = pure w
{-# INLINE deref #-}

-- Trail entries: an even entry @2*addr@ resets the cell to unbound; an odd
-- entry @2*addr+1@ restores the word pushed just below it.
pushTrail :: Store -> Int -> IO ()
pushTrail s entry = do
  top <- trailTop s
  size <- unsafeRead (regs s) rTRAILCAP
  when (top >= size) (growTrail s (size * 2))
  p <- trailPtr s
  pokeAt p top entry
  setTrailTop s (top + 1)

growTrail :: Store -> Int -> IO ()
growTrail s size' = do
  present <- unsafeRead (regs s) rTRAILCAP
  willGrow s (2 * wordBytes * (size' - present))
  top <- trailTop s
  p <- trailPtr s
  (fp', p') <- pinnedBlock size'
  let copy !i
        | i >= top = pure ()
        | otherwise = peekAt p i >>= pokeAt p' i >> copy (i + 1)
  copy 0
  writeIORef (trailFP s) fp'
  unsafeWrite (regs s) rTRAILB (ptrAsInt p')
  unsafeWrite (regs s) rTRAILCAP size'

trailIf :: Store -> Int -> IO ()
trailIf s addr = do
  boundary <- hb s
  when (addr < boundary) (pushTrail s (addr * 2))
{-# INLINE trailIf #-}

-- | Record the previous word of a cell whose value changes in place (the
-- ground memo), so backtracking restores it.
trailValueIf :: Store -> Int -> Word' -> IO ()
trailValueIf s addr old = do
  boundary <- hb s
  when (addr < boundary) (pushTrail s old >> pushTrail s (addr * 2 + 1))
{-# INLINE trailValueIf #-}

-- | Bind the unbound cell at @addr@ to @w@. With constraints active the
-- address is recorded for the next reconciliation.
bind :: Store -> Int -> Word' -> IO ()
bind s addr w = do
  writeCell s addr w
  trailIf s addr
  flag <- unsafeRead (regs s) rCLP
  when (flag /= 0) (recordBound s addr)
{-# INLINE bind #-}

-- | Record a cell for reconciliation (used when relocating pending ones).
recordBoundCell :: Store -> Int -> IO ()
recordBoundCell = recordBound

recordBound :: Store -> Int -> IO ()
recordBound s addr = do
  top <- unsafeRead (regs s) rBOUND
  size <- unsafeRead (regs s) rBOUNDCAP
  p <- boundPtr s
  p' <-
    if top < size
      then pure p
      else do
        let size' = size * 2
        (fp', p'') <- pinnedBlock size'
        let copy !i
              | i >= top = pure ()
              | otherwise = peekAt p i >>= pokeAt p'' i >> copy (i + 1)
        copy 0
        writeIORef (boundFP s) fp'
        unsafeWrite (regs s) rBOUNDP (ptrAsInt p'')
        unsafeWrite (regs s) rBOUNDCAP size'
        pure p''
  pokeAt p' top addr
  unsafeWrite (regs s) rBOUND (top + 1)

-- | Take the recorded bindings, oldest first, and clear the record.
drainBound :: Store -> IO [Int]
drainBound s = do
  top <- unsafeRead (regs s) rBOUND
  p <- boundPtr s
  addrs <- mapM (peekAt p) [0 .. top - 1]
  unsafeWrite (regs s) rBOUND 0
  pure addrs

-- | Reset every trailed cell above @mark@ to unbound and restore the mark.
-- No allocation happens here, so both block bases are cached for the walk.
unwindTrail :: Store -> Int -> IO ()
unwindTrail s mark = do
  top <- trailTop s
  tr <- trailPtr s
  cells <- cellsPtr s
  let go !i
        | i < mark = pure ()
        | otherwise = do
            entry <- peekAt tr i
            if even entry
              then do
                let addr = entry `shiftR` 1
                pokeAt cells addr (refWord addr)
                go (i - 1)
              else do
                old <- peekAt tr (i - 1)
                pokeAt cells (entry `shiftR` 1) old
                go (i - 2)
  go (top - 1)
  setTrailTop s mark

initialLocalBoxes :: Int
initialLocalBoxes = 64

-- | Append a runtime-created value to this query's lazily allocated boxed
-- arena. Query-local boxes use negative indices (@-1, -2, ...@) so they are
-- disjoint from program-scoped constants in 'Symbols' (@0, 1, ...@). Entries
-- stay alive for the lifetime of the 'Store' and are never rolled back on
-- backtracking.
box :: Store -> Boxed -> IO Word'
box s value = do
  top <- readReg s rLOCALBOX
  mTable <- readIORef (localBoxes s)
  table <- case mTable of
    Nothing -> do
      arr <- newArray_ (0, initialLocalBoxes - 1)
      writeIORef (localBoxes s) (Just arr)
      pure arr
    Just arr -> do
      size <- getNumElements arr
      if top < size
        then pure arr
        else do
          grown <- newArray_ (0, size * 2 - 1)
          let copy !i
                | i >= top = pure ()
                | otherwise = unsafeRead arr i >>= unsafeWrite grown i >> copy (i + 1)
          copy 0
          writeIORef (localBoxes s) (Just grown)
          pure grown
  unsafeWrite table top value
  writeReg s rLOCALBOX (top + 1)
  pure (boxWord (negate (top + 1)))

-- | Append a constant to the program's boxed table. The table is shared by
-- every query's store, so a @BOX@ word compiled at load time means the same
-- value in every run; growth publishes the new table before the count that
-- indexes it.
boxIn :: Symbols -> Boxed -> IO Word'
boxIn syms value = withMVar (symbolLock syms) $ const $ do
  table <- readIORef (boxTable syms)
  top <- readIORef (boxCount syms)
  size <- getNumElements table
  table' <-
    if top < size
      then pure table
      else do
        grown <- newArray_ (0, size * 2 - 1)
        let copy !i
              | i >= top = pure ()
              | otherwise = unsafeRead table i >>= unsafeWrite grown i >> copy (i + 1)
        copy 0
        writeIORef (boxTable syms) grown
        pure grown
  unsafeWrite table' top value
  writeIORef (boxCount syms) (top + 1)
  pure (boxWord top)

-- | Decode a @BOX@ word from either the program-scoped constant table
-- (non-negative index) or this query's local boxed arena (negative index).
boxed :: Store -> Word' -> IO Boxed
boxed s w =
  let !i = valOf w
   in if i >= 0
        then do
          table <- readIORef (boxTable (symbols s))
          unsafeRead table i
        else do
          mTable <- readIORef (localBoxes s)
          case mTable of
            Just table -> unsafeRead table (negate i - 1)
            Nothing -> fail "boxed: query-local box referenced without a local arena"
{-# INLINE boxed #-}

boxedIn :: Symbols -> Word' -> IO Boxed
boxedIn syms w = do
  table <- readIORef (boxTable syms)
  unsafeRead table (valOf w)
{-# INLINE boxedIn #-}

-- | Number of program-scoped boxed constants retained by 'Symbols'.
symbolBoxCount :: Symbols -> IO Int
symbolBoxCount syms = readIORef (boxCount syms)

-- | Whether this query allocated a local boxed arena and how many runtime
-- boxes it holds.
localBoxStats :: Store -> IO (Bool, Int)
localBoxStats s = do
  allocated <- (/= Nothing) . fmap (const ()) <$> readIORef (localBoxes s)
  count <- readReg s rLOCALBOX
  pure (allocated, count)

-- | Unify two words. Bindings made before a failure stay on the trail and
-- are undone by the caller's backtracking, exactly as in a WAM.
unify :: Store -> Word' -> Word' -> IO Bool
unify s a0 b0 = do
  p <- cellsPtr s
  unifyPtr s p a0 b0
{-# INLINE unify #-}

-- | 'unify' with a pre-loaded cells base pointer. No cell allocation takes
-- place during unification, so @p@ remains valid throughout.
unifyPtr :: Store -> Ptr Int -> Word' -> Word' -> IO Bool
unifyPtr s !p = go
  where
    go a0 b0 = do
      a <- derefPtr p a0
      b <- derefPtr p b0
      if a == b
        then pure True
        else case (tagOf a, tagOf b) of
          (ta, tb)
            | ta == tagRef && tb == tagRef -> do
                -- Bind the younger cell to the older one, as a WAM does: the
                -- older cell outlives it on backtracking and collection keeps
                -- address order, so no reference can outlive its target.
                if valOf a > valOf b
                  then bindAt (valOf a) b >> pure True
                  else bindAt (valOf b) a >> pure True
            | ta == tagRef -> bindChecked (valOf a) b tb
            | tb == tagRef -> bindChecked (valOf b) a ta
            | ta == tagStr && tb == tagStr -> do
                fa <- peekAt p (valOf a)
                fb <- peekAt p (valOf b)
                if funKey fa /= funKey fb
                  then pure False
                  else args (valOf a + 1) (valOf b + 1) (funArity fa)
            | ta == tagBox && tb == tagBox -> do
                x <- boxed s a
                y <- boxed s b
                pure (sameBoxed x y)
            | otherwise -> pure False
    bindAt addr value = do
      pokeAt p addr value
      trailIf s addr
      flag <- unsafeRead (regs s) rCLP
      when (flag /= 0) (recordBound s addr)
    -- Cyclic bindings fail: the language keeps the occurs check.
    bindChecked addr value tag
      | tag == tagStr = do
          cyclic <- occursInPtr s p addr value
          if cyclic then pure False else bindAt addr value >> pure True
      | otherwise = bindAt addr value >> pure True
    args !i !j !n
      | n == 0 = pure True
      | otherwise = do
          x <- peekAt p i
          y <- peekAt p j
          -- Lists can be long, so nothing is left to do after the last one.
          if n == 1 then go x y else do
            ok <- go x y
            if ok then args (i + 1) (j + 1) (n - 1) else pure False

-- Floats unify by value: signed zeros unify, NaN never unifies with itself.
sameBoxed :: Boxed -> Boxed -> Bool
sameBoxed (BInt x) (BInt y) = x == y
sameBoxed (BFlt x) (BFlt y) = x == y
sameBoxed (BStr x) (BStr y) = x == y
sameBoxed _ _ = False

-- | Structural equality without binding (the @==@ builtin). Distinct
-- unbound variables are different.
equiv :: Store -> Word' -> Word' -> IO Bool
equiv s a0 b0 = do
  p <- cellsPtr s
  let go x0 y0 = do
        a <- derefPtr p x0
        b <- derefPtr p y0
        if a == b
          then pure True
          else case (tagOf a, tagOf b) of
            (ta, tb)
              | ta == tagStr && tb == tagStr -> do
                  fa <- peekAt p (valOf a)
                  fb <- peekAt p (valOf b)
                  if funKey fa /= funKey fb then pure False else args (valOf a + 1) (valOf b + 1) (funArity fa)
              | ta == tagBox && tb == tagBox -> sameBoxed <$> boxed s a <*> boxed s b
              | otherwise -> pure False
      args !i !j !n
        | n == 0 = pure True
        | otherwise = do
            x <- peekAt p i
            y <- peekAt p j
            if n == 1 then go x y else do
              ok <- go x y
              if ok then args (i + 1) (j + 1) (n - 1) else pure False
  go a0 b0

-- | Groundness, memoised in the functor cell: a structure found ground is
-- marked, and the mark is trailed when a choice point could undo a binding
-- inside it.
--
-- A list is a chain of structures, each the last argument of the one before,
-- and can be a million long. So such a chain is followed in a loop, and its
-- structures are marked when the end is known to be ground.
isGroundWord :: Store -> Word' -> IO Bool
isGroundWord s w0 = do
  p <- cellsPtr s
  let go u0 = do
        w <- derefPtr p u0
        case tagOf w of
          t | t == tagRef -> pure False
            | t == tagStr -> do
                f <- peekAt p (valOf w)
                if funGround f then pure True else chain (valOf w) 1 (valOf w) f
            | otherwise -> pure True
      -- The structure at @at@ is the last of @count@ from the first on.
      chain !first !count !at !f = do
        ok <- args (at + 1) (funArity f - 1)
        if not ok then pure False else do
          w <- lastArgument p at f
          case tagOf w of
            t | t == tagRef -> pure False
              | t == tagStr -> do
                  g <- peekAt p (valOf w)
                  if funGround g then marked first count else chain first (count + 1) (valOf w) g
              | otherwise -> marked first count
      marked first count = True <$ markGround s p first count
      args !i !n
        | n <= 0 = pure True
        | otherwise = do
            ok <- go =<< peekAt p i
            if ok then args (i + 1) (n - 1) else pure False
  go w0

-- | The last argument of the structure at an address, given its functor. One
-- without arguments ends a chain like an atom.
lastArgument :: Ptr Int -> Int -> Word' -> IO Word'
lastArgument p at f
  | funArity f == 0 = pure (atmWord 0)
  | otherwise = peekAt p (at + funArity f) >>= derefPtr p
{-# INLINE lastArgument #-}

-- | Mark so many structures of a chain as ground, from this one on.
markGround :: Store -> Ptr Int -> Int -> Int -> IO ()
markGround s !p = go
  where
    go !at !count
      | count == 0 = pure ()
      | otherwise = do
          f <- peekAt p at
          -- One that occurs in the chain more than once can have it already.
          unless (funGround f) $ do
            pokeAt p at (f .|. groundBit)
            trailValueIf s at f
          when (count > 1) $ lastArgument p at f >>= \w -> go (valOf w) (count - 1)

-- | Does the unbound cell @addr@ occur in @w@?
--
-- A structure the walk finds free of @addr@ and of every unbound cell gets
-- the ground mark, as in 'isGroundWord', so the next check over the same
-- subterm stops at its functor. Without it, building a term around an
-- existing one (a tree insert, an accumulator) re-walked the old term on
-- every binding and made such loops quadratic.
occursIn :: Store -> Int -> Word' -> IO Bool
occursIn s addr w0 = do
  p <- cellsPtr s
  occursInPtr s p addr w0
{-# INLINE occursIn #-}

occursInPtr :: Store -> Ptr Int -> Int -> Word' -> IO Bool
occursInPtr s !p addr w0 = (== OccHit) <$> occursWalk s p addr w0
{-# INLINE occursInPtr #-}

data Occ = OccHit | OccGround | OccOpen
  deriving (Eq)

occursWalk :: Store -> Ptr Int -> Int -> Word' -> IO Occ
occursWalk s !p addr = go
  where
    go w0 = do
      w <- derefPtr p w0
      case tagOf w of
        t | t == tagRef -> pure (if valOf w == addr then OccHit else OccOpen)
          | t == tagStr -> do
              f <- peekAt p (valOf w)
              if funGround f then pure OccGround else chain (valOf w) 0 True (valOf w) f
          | otherwise -> pure OccGround
    -- The @count@ structures from the first on have only ground arguments, up
    -- to the one at @at@, and the third argument is whether all before the
    -- first do.
    chain !first !count !allGround !at !f = do
      r <- args (at + 1) (funArity f - 1) True
      case r of
        OccHit -> pure OccHit
        _ -> do
          w <- lastArgument p at f
          let ground = r == OccGround
              more = if ground then count + 1 else 0
              ends = (if allGround && ground then OccGround else OccOpen) <$ markGround s p first more
          case tagOf w of
            t | t == tagRef -> pure (if valOf w == addr then OccHit else OccOpen)
              | t == tagStr -> do
                  g <- peekAt p (valOf w)
                  if funGround g then ends else chain (if ground then first else valOf w) more (allGround && ground) (valOf w) g
              | otherwise -> ends
    args !i !n !allGround
      | n <= 0 = pure (if allGround then OccGround else OccOpen)
      | otherwise = do
          r <- go =<< peekAt p i
          case r of
            OccHit -> pure OccHit
            OccGround -> args (i + 1) (n - 1) allGround
            OccOpen -> args (i + 1) (n - 1) False

-- | Build a term on the heap. Variables map through the supplied cell table;
-- unknown variables get fresh cells and extend the table.
importTerm :: Store -> IORef (IM.IntMap Int) -> Term -> IO Word'
importTerm s table term = do
  words' <- newIORef . IM.map refWord =<< readIORef table
  w <- importTermWords s words' term
  final <- readIORef words'
  writeIORef table (IM.map valOf final)
  pure w

-- | 'importTerm' with a table of arbitrary words for known variables.
importTermWords :: Store -> IORef (IM.IntMap Word') -> Term -> IO Word'
importTermWords s table term = case term of
  Var v -> do
    known <- readIORef table
    case IM.lookup v known of
      Just w -> pure w
      Nothing -> do
        addr <- allocCells s 1
        modifyIORef' table (IM.insert v (refWord addr))
        pure (refWord addr)
  Atom a -> atmWord <$> internAtom (symbols s) a
  IntLit n
    | fitsImmediate n -> pure (intWord (fromInteger n))
    | otherwise -> box s (BInt n)
  FloatLit d -> box s (BFlt d)
  CharLit c -> pure (chrWord (fromEnum c))
  StrLit str -> box s (BStr str)
  Compound f as -> do
    fid <- internFunctor (symbols s) f (length as)
    words' <- mapM (importTermWords s table) as
    structureWord s (funWord fid (length as)) words'

-- | Read a term back. Unbound cells already in @names@ keep that name.
-- With @stable@, any other cell is named by 'nameCell' and keeps the name;
-- without, it is numbered by first occurrence from @next@ for this export
-- only.
exportTermWith :: Store -> Bool -> IORef (IM.IntMap VarId) -> IORef VarId -> Word' -> IO Term
exportTermWith s stable names next = exportNaming s $ \addr -> do
  known <- readIORef names
  case IM.lookup addr known of
    Just v -> pure v
    Nothing -> do
      v <-
        if stable
          then nameCell s addr
          else do
            v <- readIORef next
            writeIORef next (v + 1)
            pure v
      modifyIORef' names (IM.insert addr v)
      pure v

-- | Read a term back to compare it with others. Unbound cells are named by
-- their addresses, which puts variables in the order of their age. (The names
-- of 'nameCell' are given when they are first needed, so the order of those
-- depends on what else the query has done.)
exportByAge :: Store -> Word' -> IO Term
exportByAge s = exportNaming s pure

-- | Read a term back, with this name for each unbound cell.
exportNaming :: Store -> (Int -> IO VarId) -> Word' -> IO Term
exportNaming s nameOf w0 = do
  w <- deref s w0
  case tagOf w of
    t | t == tagRef -> Var <$> nameOf (valOf w)
      | t == tagInt || t == tagAtm || t == tagChr -> immediateTerm (symbols s) w
      | t == tagBox -> do
          value <- boxed s w
          pure $ case value of
            BInt n -> IntLit n
            BFlt d -> FloatLit d
            BStr str -> StrLit str
      | t == tagStr -> do
          f <- readCell s (valOf w)
          (name, arity) <- functorName (symbols s) (funId f)
          as <- mapM (\i -> readCell s (valOf w + i) >>= exportNaming s nameOf) [1 .. arity]
          pure (Compound name as)
      | otherwise -> fail "exportTerm: functor word outside a structure"

-- | The term of an integer, an atom or a character, which its word holds.
immediateTerm :: Symbols -> Word' -> IO Term
immediateTerm syms w
  | t == tagInt = pure (IntLit (toInteger (valOf w)))
  | t == tagAtm = Atom <$> atomName syms (valOf w)
  | t == tagChr = pure (CharLit (toEnum (valOf w)))
  | otherwise = fail "immediateTerm: not an immediate word"
  where
    t = tagOf w

exportTerm :: Store -> Word' -> IO Term
exportTerm s w = do
  names <- newIORef IM.empty
  next <- newIORef 0
  exportTermWith s False names next w
