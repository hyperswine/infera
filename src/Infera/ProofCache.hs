{-# LANGUAGE ScopedTypeVariables #-}
-- | A cache on disk of what a run needs from the termination analysis.
--
-- Intent: every start of a program repeated the size-change proofs, though
-- they depend on the program's text alone. For a counter loop that uses
-- @std/assoc@ that was more than half of all the work of the run. A run
-- needs one fact per predicate from the analysis: whether its recursion is
-- proven to end, which decides tabling. This module keeps those facts
-- between runs.
--
-- What makes a stored answer valid: the fingerprint of every file that was
-- read to load the program, path and text, together with the version, size
-- and modification time of the running @infera@, which holds the standard
-- modules and the analysis itself. Any change to either gives another
-- fingerprint, and the stored answer is then ignored and replaced.
--
-- The cache costs nothing when the facts are never asked for: the program
-- is fingerprinted and the file read at the first demand, as the analysis
-- itself was run at the first demand before. A cache that cannot be read or
-- written is not an error; the analysis runs as it did.
--
-- How large the folder gets: one file is kept per program path, so an edit
-- replaces an answer and adds none. An answer is of use only while its
-- program exists, so whenever an answer is written, those whose program file
-- is gone are deleted. The folder therefore holds at most one small file for
-- each program that still exists, whatever is run from temporary folders.
-- @INFERA_PROOF_CACHE=0@ turns the cache off.
module Infera.ProofCache
  ( Measures,
    proofCacheFor,
    cacheFileFor,
  )
where

import qualified Control.Exception as CE
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Version (showVersion)
import GHC.Fingerprint (Fingerprint, fingerprintFingerprints, fingerprintString)
import Infera.Error (PredKey)
import Paths_infera (version)
import System.Directory
  ( XdgDirectory (XdgCache),
    canonicalizePath,
    createDirectoryIfMissing,
    doesFileExist,
    listDirectory,
    removeFile,
    getFileSize,
    getModificationTime,
    getXdgDirectory,
    renameFile,
  )
import System.Environment (getExecutablePath, lookupEnv)
import System.FilePath (takeDirectory, takeExtension, (<.>), (</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Process (getProcessID)
import Text.Read (readMaybe)

-- | For each predicate with clauses, whether its recursion is proven to end.
type Measures = Map PredKey Bool

-- | The file that holds the stored answer for the program at this path.
cacheFileFor :: FilePath -> IO FilePath
cacheFileFor path = snd <$> placeFor path

placeFor :: FilePath -> IO (FilePath, FilePath)
placeFor path = do
  folder <- getXdgDirectory XdgCache ("infera" </> "proofs")
  real <- canonicalizePath path
  pure (real, folder </> show (fingerprintString real) <.> "proofs")

-- What a file holds: the fingerprint, the program's path, and the facts.
type Stored = (String, FilePath, [(String, Int, Bool)])

-- | Given the program at a path and the files read to load it, a function from the
-- analysis's answer to the answer to use. The argument is not forced when a
-- valid stored answer exists; otherwise it is forced, stored and returned.
proofCacheFor :: FilePath -> [(FilePath, String)] -> IO (Measures -> Measures)
proofCacheFor path texts = do
  setting <- lookupEnv "INFERA_PROOF_CACHE"
  if setting == Just "0"
    then pure id
    else do
      prepared <- CE.try $ do
        (real, file) <- placeFor path
        exe <- getExecutablePath
        size <- getFileSize exe
        time <- getModificationTime exe
        pure (real, file, fingerprintString (showVersion version ++ "\n" ++ show size ++ "\n" ++ show time))
      pure $ case prepared of
        Left (_ :: CE.IOException) -> id
        Right (real, file, build) -> through real file (fingerprintFingerprints (build : concat [[fingerprintString name, fingerprintString text] | (name, text) <- texts]))

-- The read, and the write after a miss, happen when the answer is first
-- demanded. Both only ever make the same answer available sooner, so it does
-- not matter to the program when, or whether, they happen.
through :: FilePath -> FilePath -> Fingerprint -> Measures -> Measures
through program file key computed = unsafePerformIO $ do
  stored <- readStored file
  case stored of
    Just (found, _, rows) | found == show key ->
      pure (Map.fromList [((name, arity), total) | (name, arity, total) <- rows])
    _ -> do
      _ <- CE.evaluate computed
      written <- CE.try $ do
        createDirectoryIfMissing True (takeDirectory file)
        pid <- getProcessID
        let temporary = file <.> show pid
            entry = (show key, program, [(name, arity, total) | ((name, arity), total) <- Map.toList computed]) :: Stored
        -- Written beside the file and renamed, so a reader never sees half.
        writeFile temporary (show entry) `CE.onException` (CE.try (removeFile temporary) :: IO (Either CE.IOException ()))
        renameFile temporary file
        sweep (takeDirectory file) file
      case written of
        Left (_ :: CE.IOException) -> pure computed
        Right () -> pure computed
{-# NOINLINE through #-}

readStored :: FilePath -> IO (Maybe Stored)
readStored file = do
  text <- CE.try (readFile file >>= \t -> CE.evaluate (length t `seq` t))
  pure $ case text of
    Right t -> readMaybe t
    Left (_ :: CE.IOException) -> Nothing

-- Delete the answers whose program is gone, and files that are not answers.
-- The one just written is left alone.
sweep :: FilePath -> FilePath -> IO ()
sweep folder kept = do
  names <- listDirectory folder
  mapM_ consider [folder </> name | name <- names, takeExtension name == ".proofs", folder </> name /= kept]
  where
    consider file = do
      stored <- readStored file
      alive <- case stored of
        Just (_, program, _) -> doesFileExist program
        Nothing -> pure False
      if alive then pure () else ignoring (removeFile file)
    ignoring act = CE.try act >>= \r -> case r of
      Left (_ :: CE.IOException) -> pure ()
      Right () -> pure ()
