{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE MultiWayIf #-}

-- | What is left to do of a search that is under way in compiled code.
--
-- Compiled clauses keep their choices in frames on a stack of their own
-- ("Infera.Core.Jit.Clause"), out of sight of the engine. When such a search
-- has been made to stop, the functions here find the oldest choice frame that
-- has anything left ('oldest'), make a value of it from which it can be done
-- elsewhere ('suspend'), and leave the search without it, or with a part of it
-- ('keep'). The same compiled code can go on from there in another store
-- ('takeUp'). For the interpreter, the value says which clauses are left, and
-- what follows the calls that the choice was made in.
--
-- Only the oldest one is ever given away. So when the search comes back to it,
-- nothing is left at all, and what was given away follows in order. Everything
-- newer belongs to the branch that the search is following.
module Infera.Core.Jit.Frames
  ( -- * In the search
    Oldest (..),
    Numbers (..),
    oldest,
    number,
    keep,

    -- * Somewhere else
    Suspended (..),
    suspend,
    suspendedWord,
    argumentWord,
    takeUp,
    caughtUp,
  )
where

import Control.Monad (forM_, when)
import Data.Bits (shiftR)
import qualified Data.IntMap.Strict as IM
import Data.IORef (readIORef, writeIORef)
import Data.Int (Int64)
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrArray, withForeignPtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, intPtrToPtr, ptrToIntPtr)
import Foreign.Storable (peekElemOff, pokeElemOff)
import Infera.Core.Jit (ClauseUnit (..), JitKernel (..), withRoomOf)
import Infera.Core.Jit.Clause
import Infera.Core.Jit.IR
import Infera.Core.Store

-- | A choice frame of a search that has stopped.
data Oldest = Oldest
  { olFrame :: !Int64,
    -- | how many words of the stack there are up to its end
    olWords :: !Int,
    olRetry :: !Retry,
    -- | where its call returns to
    olReturn :: !Int64,
    -- | the calls that it was made in, innermost first, and the frames of the
    -- clauses that made them
    olCalls :: [(Return, Int64)],
    -- | the tops of the heap and the trail when it was made
    olHeap :: !Int,
    olTrail :: !Int,
    -- | the solutions of its call, if they are being counted
    olNumbers :: !(Maybe Numbers)
  }

-- | How many solutions of a call there have been since this time, and how many
-- more are wanted, which is 'maxBound' if all are.
data Numbers = Numbers {nuSeen :: !Int, nuLeft :: !Int, nuBegan :: !Int}

-- | The oldest choice frame of a stopped search with something left to do, if
-- it can be done by someone else: whatever happens in the search, it will be
-- needed, and all of its solutions go on for good. A frame that must have only
-- a certain number of solutions and has had them is done with.
oldest :: Store -> JitKernel -> IO (Maybe Oldest)
oldest s kernel = withRoomOf s kernel $ \unit state stackRef -> do
  (stack, _) <- readIORef stackRef
  withForeignPtr stack $ \base -> do
    let find = do
          allowed <- peekElemOff state stateAllowChoicesIdx
          newest <- peekElemOff state stateBIdx
          frame <- if allowed == 0 then pure 0 else before newest 0
          if frame == 0 then pure Nothing else examine frame
        -- The choice frames, from the newest on back.
        before frame found
          | frame == 0 = pure found
          | otherwise = do
              next <- word frame frameNextAlt
              older <- word frame framePrevB
              before older (if next == cuGiven unit then found else frame)
        examine frame = do
          next <- word frame frameNextAlt
          ret <- word frame frameRet
          link <- word frame frameLink
          -- A frame that is not known belongs to a condition or a negation,
          -- and the search is inside of it.
          case IM.lookup (fromIntegral next) (cuRetries unit) of
            Just retry | rtOpen retry -> do
              let numbers = addressOf (state `plusWords` stateNumberIdx)
              if ret /= cuNumbered unit then describe frame retry ret link Nothing else do
                seen <- word numbers numberSeen
                from <- word numbers numberFrom
                to <- word numbers numberTo
                began <- word numbers numberBegan
                if
                  | from > 0 && seen <= from -> pure Nothing
                  | seen >= to -> put frame frameNextAlt (cuGiven unit) >> find
                  | otherwise -> do
                      ret' <- word numbers frameRet
                      link' <- word numbers frameLink
                      let left = if to == maxBound then maxBound else fromIntegral (to - seen)
                      describe frame retry ret' link' (Just (Numbers (fromIntegral seen) left (fromIntegral began)))
            _ -> pure Nothing
        describe frame retry ret link numbers = do
          calls <- follow ret link
          case calls of
            Nothing -> pure Nothing
            Just known -> do
              heap <- word frame frameH
              trail <- word frame frameTR
              pure (Just (Oldest frame (offset base frame + rtFrame retry) retry ret known (fromIntegral heap) (fromIntegral trail) numbers))
        follow ret link
          | ret == cuDone unit = pure (Just [])
          | Just place <- IM.lookup (fromIntegral ret) (cuReturns unit) = do
              ret' <- word link frameRet
              link' <- word link frameLink
              fmap ((place, link) :) <$> follow ret' link'
          | otherwise = pure Nothing
    find

-- | Count the solutions of the frame's call from this time on.
number :: Store -> JitKernel -> Oldest -> Int -> IO ()
number s kernel found = renumber s kernel found maxBound

-- | Leave the search only so many of the solutions that the frame's call has
-- left, or none, from this time on.
keep :: Store -> JitKernel -> Oldest -> Int -> Int -> IO ()
keep s kernel found count now
  | count == 0 = withRoomOf s kernel $ \unit _ _ -> put (olFrame found) frameNextAlt (cuGiven unit)
  | otherwise = renumber s kernel found (fromIntegral count) now

-- | The frame that numbers solutions is free to use for this one: every older
-- choice frame has been given away or is done with.
renumber :: Store -> JitKernel -> Oldest -> Int64 -> Int -> IO ()
renumber s kernel found to now = withRoomOf s kernel $ \unit state _ -> do
  let numbers = addressOf (state `plusWords` stateNumberIdx)
      frame = olFrame found
  ret <- word frame frameRet
  when (ret /= cuNumbered unit) $ do
    put numbers frameRet ret
    word frame frameLink >>= put numbers frameLink
    put frame frameRet (cuNumbered unit)
    put frame frameLink numbers
  put numbers numberSeen 0
  put numbers numberFrom 0
  put numbers numberTo to
  put numbers numberBegan (fromIntegral now)

-- | What was left to do at a choice frame when its search was stopped, given
-- the heap as it was then.
data Suspended = Suspended
  { -- | a copy of the stack up to the end of the frame, and how much that is
    suStack :: !(ForeignPtr Int64),
    suWords :: !Int,
    -- | where the frame begins in it
    suFrame :: !Int,
    suRetry :: !Retry,
    suReturn :: !Int64,
    -- | the calls that it was made in, innermost first, and where the frames
    -- of the clauses that made them begin
    suCalls :: [(Return, Int)],
    -- | how much was left of the depth for its own call
    suDepth :: !Int,
    -- | The first of its solutions that is wanted, the one after the last, and
    -- when they began to be counted. As long as some have to be passed over
    -- that is how long they would have taken, as a negative number.
    suRange :: !(Maybe (Int, Int, Int))
  }

-- | Make a value of what is left at a choice frame, or of these solutions.
suspend :: Store -> JitKernel -> Oldest -> Maybe (Int, Int, Int) -> IO Suspended
suspend s kernel found range = withRoomOf s kernel $ \_ _ stackRef -> do
  (stack, _) <- readIORef stackRef
  copy <- mallocForeignPtrArray (olWords found)
  depth <- word (olFrame found) frameDepth
  withForeignPtr stack $ \from -> withForeignPtr copy $ \to -> do
    copyBytes to from (8 * olWords found)
    pure
      Suspended
        { suStack = copy,
          suWords = olWords found,
          suFrame = offset from (olFrame found),
          suRetry = olRetry found,
          suReturn = olReturn found,
          suCalls = [(place, offset from frame) | (place, frame) <- olCalls found],
          suDepth = fromIntegral depth,
          suRange = range
        }

-- | A word of the copied stack.
suspendedWord :: Suspended -> Int -> IO Word'
suspendedWord suspended at = withForeignPtr (suStack suspended) $ \p -> fromIntegral <$> peekElemOff p at

-- | An argument of the frame's call.
argumentWord :: Suspended -> Int -> IO Word'
argumentWord suspended i = case rtFirst (suRetry suspended) of
  Just constant | i == 0 -> pure (fromIntegral constant)
  _ -> suspendedWord suspended (suFrame suspended + frameHeader + i)

-- | Let compiled code go on from there: put the frames on its stack in this
-- store, which has the heap as it was then and an empty trail, and make that
-- one its newest and oldest choice frame.
takeUp :: Store -> JitKernel -> Suspended -> IO ()
takeUp s kernel suspended = withRoomOf s kernel $ \unit state stackRef -> do
  roomForNative s
  top <- heapTop s
  (_, size) <- readIORef stackRef
  usual <- readIORef (cuStack unit)
  let wanted = max usual (2 * suWords suspended)
  when (size < wanted) $ do
    larger <- mallocForeignPtrArray wanted
    writeIORef stackRef (larger, wanted)
  (stack, _) <- readIORef stackRef
  withForeignPtr stack $ \base -> do
    withForeignPtr (suStack suspended) $ \from -> copyBytes base from (8 * suWords suspended)
    let numbers = addressOf (state `plusWords` stateNumberIdx)
        address at = addressOf (base `plusWords` at)
        frame = address (suFrame suspended)
        -- Where nothing is older, the choices of others do not count, and no
        -- one takes back what is on the heap.
        settle at = do
          put at framePrevB 0
          put at frameTR 0
          put at frameH (fromIntegral top)
          put at frameHB (fromIntegral top)
        -- The outermost clause was called by the engine and links to itself.
        connect at (caller : callers) = put at frameLink caller >> settle at >> connect caller callers
        connect at [] = put at frameLink at >> settle at
    connect frame [address at | (_, at) <- suCalls suspended]
    put frame frameRet (suReturn suspended)
    forM_ (suRange suspended) $ \(from, to, began) -> do
      word frame frameLink >>= put numbers frameLink
      put numbers frameRet (suReturn suspended)
      put frame frameLink numbers
      put frame frameRet (cuNumbered unit)
      put numbers numberSeen 0
      put numbers numberFrom (fromIntegral from)
      put numbers numberTo (fromIntegral to)
      put numbers numberBegan (fromIntegral began)
    pokeElemOff state stateBIdx frame
    pokeElemOff state stateHBIdx (fromIntegral top)
    pokeElemOff state stateClpIdx 0
    pokeElemOff state stateNStackBaseIdx (addressOf base)

-- | Whether the search has just passed over the solutions that are left to
-- others. If so, what this action gives is when it was, and they are counted
-- as if it had found them in the time that they take.
caughtUp :: Store -> JitKernel -> IO Int -> IO ()
caughtUp s kernel time = withRoomOf s kernel $ \unit state _ -> do
  at <- peekElemOff state stateStopAtIdx
  when (at == cuNumberedOn unit) $ do
    now <- time
    let numbers = addressOf (state `plusWords` stateNumberIdx)
    began <- word numbers numberBegan
    put numbers numberBegan (began + fromIntegral now)

-- | A word of a frame.
word :: Int64 -> Int -> IO Int64
word frame = peekElemOff (intPtrToPtr (fromIntegral frame))
{-# INLINE word #-}

put :: Int64 -> Int -> Int64 -> IO ()
put frame = pokeElemOff (intPtrToPtr (fromIntegral frame))
{-# INLINE put #-}

addressOf :: Ptr Int64 -> Int64
addressOf = fromIntegral . ptrToIntPtr
{-# INLINE addressOf #-}

plusWords :: Ptr Int64 -> Int -> Ptr Int64
plusWords p n = intPtrToPtr (ptrToIntPtr p + fromIntegral (n * 8))
{-# INLINE plusWords #-}

-- | How many words after the start of the stack a frame begins.
offset :: Ptr Int64 -> Int64 -> Int
offset base frame = fromIntegral ((frame - addressOf base) `shiftR` 3)
{-# INLINE offset #-}
