{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnboxedTuples #-}

-- | Values that several threads change: what searches that are done on several
-- cores have in common ("Infera.Core.Share"), and compiled code.
module Infera.Core.Atomic (change) where

import GHC.Exts (casMutVar#, isTrue#, readMutVar#, (==#))
import GHC.IO (IO (..))
import GHC.IORef (IORef (..))
import GHC.STRef (STRef (..))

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
