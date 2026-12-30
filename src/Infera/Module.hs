-- | Loading files: imports by path, editor buffer overrides, and the checks
-- that run before a program is built. Name resolution is in
-- "Infera.Standard" ('linkProgram').
module Infera.Module
  ( loadSource,
    loadFile,
    loadRunnable,
    loadLocatedFile,
    loadLocatedWithSources,
    linkText,
    builtinClash,
    buildChecked,
    hasOldExtension,
    oldExtensionMessage,
  )
where

import System.IO.Error (ioeGetErrorString)
import qualified Control.Exception as CE
import Control.Monad (forM_)
import Data.Functor.Identity (runIdentity)
import Data.IORef (modifyIORef', newIORef, readIORef)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import Infera.Effects (effectKeys, effectViolations)
import Infera.Standard (linkProgram, linkProgramScoped, noFileImports)
import Infera.Infer (builtinDet, inferProgramWith)
import Infera.ProofCache (Measures, proofCacheFor)
import Infera.Trace (sourceMap)
import Infera.Purity (describeViolation, programViolations)
import Infera.Program
import Infera.Syntax
import System.Directory (canonicalizePath, doesFileExist, getCurrentDirectory)
import System.FilePath (takeDirectory, takeExtension, (<.>), (</>))

-- | Whether a source file still has the 2.x extension. 3.x reads both, so
-- this only decides whether to warn; 4.0 stops reading it.
hasOldExtension :: FilePath -> Bool
hasOldExtension path = takeExtension path == ".nprolog"

oldExtensionMessage :: String
oldExtensionMessage = "The `.nprolog` extension is deprecated and Infera 4.0 won't read it. Rename this file to `.infera`."

-- | Build and analyse a program, refusing it when a predicate performs
-- effects without an @unsafe@ declaration.
buildChecked :: [TopLevel] -> Either String Program
buildChecked = buildCheckedWith id

-- | As 'buildChecked', taking the tabling proofs through the given function
-- (the proof cache, for a program that is run from a file).
buildCheckedWith :: (Measures -> Measures) -> [TopLevel] -> Either String Program
buildCheckedWith proofs items =
  let prog = inferProgramWith proofs (buildProgram items)
   in case effectViolations prog of
        (_,msg):_ -> Left msg
        [] -> case programViolations prog of
          [] -> case dynamicWithClauses prog of
            [] -> Right prog
            key : _ -> Left (dynamicWithClausesMessage key)
          ((key, g) : _) -> Left (describeViolation prog key g)

-- | Load program source text. Relative imports resolve from the current
-- folder, as if the text were a file there.
loadSource :: String -> IO (Either String (Program, [Query]))
loadSource src = do
  here <- getCurrentDirectory
  let root = here </> "<source>"
  case parseLocatedFile root src of
    Left (_, err) -> pure (Left err)
    Right items -> do
      linked <- CE.try (linkProgramScoped (resolveFile Map.empty (readSource Map.empty)) root items)
      case linked of
        Left err -> pure (Left (show (err :: CE.IOException)))
        Right (Left (_, err)) -> pure (Left err)
        Right (Right (located, scope)) -> case checkBuiltins located >> buildChecked (map locatedItem located) of
          Left err -> pure (Left err)
          Right prog -> do
            let queries = [query | item <- located, TLQuery query <- [locatedItem item]]
                sourced = prog {progSources = sourceMap located, progScope = QueryScope scope}
            pure (Right (sourced, queries))

-- | Link program text that imports no files (standard modules only).
linkText :: FilePath -> [LocatedTopLevel] -> Either String [LocatedTopLevel]
linkText name items = either (Left . snd) Right (runIdentity (linkProgram noFileImports name items))

-- Run mode loads code and source maps without reading any legacy literal
-- paths or inline-query inputs ahead of execution.
loadRunnable :: FilePath -> IO (Either String Program)
loadRunnable path = do
  (loaded, texts) <- loadLocatedRead [] path
  proofs <- cached path loaded texts
  pure $ do
    (items, scope) <- either (Left . snd) Right loaded
    checkBuiltins items
    p <- buildCheckedWith proofs (map locatedItem items)
    pure p {progSources = sourceMap items, progScope = QueryScope scope}

-- The proof cache for a file that loaded; nothing for one that did not.
cached :: FilePath -> Either e a -> [(FilePath, String)] -> IO (Measures -> Measures)
cached path loaded texts = case loaded of
  Right _ -> proofCacheFor path texts
  Left _ -> pure id

loadFile :: FilePath -> IO (Either String (Program, [Query]))
loadFile path = do
  (result, texts) <- loadLocatedRead [] path
  proofs <- cached path result texts
  case result of
    Left (_, err) -> pure (Left err)
    Right (located, scope) -> case checkBuiltins located >> buildCheckedWith proofs (map locatedItem located) of
      Left err -> pure (Left err)
      Right program -> do
        let queries = [query | item <- located, TLQuery query <- [locatedItem item]]
            sourced = program {progSources = sourceMap located, progScope = QueryScope scope}
        pure (Right (sourced, queries))

-- | Load a file and everything it imports, keeping each item's file and range.
-- Queries of imported files are dropped.
loadLocatedFile :: FilePath -> IO (Either (SourceSpan, String) [LocatedTopLevel])
loadLocatedFile = loadLocatedWithSources []

-- | Source overrides use the original file's identity and import context.
-- This lets editors check unsaved roots and dependencies without replacing
-- their files on disk. Paths are canonicalised before lookup.
loadLocatedWithSources :: [(FilePath, String)] -> FilePath -> IO (Either (SourceSpan, String) [LocatedTopLevel])
loadLocatedWithSources sources path = fmap fst <$> loadLocatedScoped sources path

-- | 'loadLocatedWithSources', with the root file's reading of a name (see
-- 'linkProgramScoped').
loadLocatedScoped :: [(FilePath, String)] -> FilePath -> IO (Either (SourceSpan, String) ([LocatedTopLevel], String -> Either String String))
loadLocatedScoped sources path = fst <$> loadLocatedRead sources path

-- | As 'loadLocatedScoped', with every file that was read: its path and its
-- text, the root first. Together with the standard modules, which are part
-- of the program that runs this, they determine the linked program, and the
-- proof cache keys on them.
loadLocatedRead :: [(FilePath, String)] -> FilePath -> IO (Either (SourceSpan, String) ([LocatedTopLevel], String -> Either String String), [(FilePath, String)])
loadLocatedRead sources path = do
  texts <- newIORef []
  let noting overrides file = do
        src <- readSource overrides file
        either (const (pure ())) (\text -> modifyIORef' texts ((file, text) :)) src
        pure src
  result <- CE.try $ do
    overrides <- Map.fromList <$> mapM (\(file, src) -> do
      absolute <- canonicalizePath file
      pure (absolute, src)) sources
    absolute <- canonicalizePath path
    root <- noting overrides absolute
    case root of
      Left err -> pure (Left (SourceSpan path 1 1 1 2, err))
      Right src -> case parseLocatedFile absolute src of
        Left err -> pure (Left err)
        Right items -> do
          linkProgramScoped (resolveFile overrides (noting overrides)) absolute items
  seen <- reverse <$> readIORef texts
  pure (case result of
    Left ex -> Left (SourceSpan path 1 1 1 2, show (ex :: CE.IOException))
    Right value -> value, seen)

readSource :: Map.Map FilePath String -> FilePath -> IO (Either String String)
readSource overrides file = case Map.lookup file overrides of
  Just src -> pure (Right src)
  Nothing -> do
    r <- CE.try (readFile file >>= \s -> length s `seq` pure s)
    -- The operating system's reason, without the exception's own layout.
    pure (either (\ex -> Left ("I can't read `" ++ file ++ "`: " ++ ioeGetErrorString (ex :: CE.IOException) ++ ".")) Right r)

-- | Find an imported file: the reference is relative to the importing file and
-- has no extension. @.infera@ is tried first, then the 2.x @.nprolog@.
--
-- The reader is given so that a caller can note what was read.
resolveFile :: Map.Map FilePath String -> (FilePath -> IO (Either String String)) -> FilePath -> String -> IO (Either (Maybe SourceSpan, String) (FilePath, [LocatedTopLevel]))
resolveFile overrides reader importer ref = do
  let base = takeDirectory importer </> ref
      candidates = [base <.> "infera", base <.> "nprolog"]
  found <- firstExisting candidates
  case found of
    Nothing -> pure (Left (Nothing, "I can't find the import `" ++ ref ++ "`. I looked for `" ++ (base <.> "infera") ++ "`."))
    Just file -> do
      absolute <- canonicalizePath file
      src <- reader absolute
      pure $ case src of
        Left err -> Left (Just (SourceSpan absolute 1 1 1 2), err)
        Right text -> case parseLocatedFile absolute text of
          Left (at, err) -> Left (Just at, err)
          Right items -> Right (absolute, items)
  where
    firstExisting [] = pure Nothing
    firstExisting (p : ps) = do
      inOverride <- (\a -> Map.member a overrides) <$> canonicalizePath p
      e <- doesFileExist p
      if e || inOverride then pure (Just p) else firstExisting ps

-- | Defining a builtin is an error: calls always go to the builtin, so the
-- clauses would never run.
builtinClash :: [LocatedTopLevel] -> Either (SourceSpan, String) ()
builtinClash located =
  forM_ located $ \item -> case locatedItem item of
    TLClause c
      | Just key@(name, arity) <- clauseKey c,
        isBuiltinKey key,
        not (isLibrary (spanFile (locatedSpan item))) ->
          Left (maybe (locatedSpan item) id (locatedHeadSpan item),
            "You can't define `" ++ name ++ "/" ++ show arity ++ "` because it's a builtin. "
              ++ (if locatedIsDCG item
                    then "A DCG rule adds two arguments, so rename the nonterminal (for example `my_" ++ name ++ "`)."
                    else "Rename the predicate (for example `my_" ++ name ++ "`)."))
    _ -> Right ()
  where
    isLibrary file = take 5 file == "<std/"

checkBuiltins :: [LocatedTopLevel] -> Either String ()
checkBuiltins = either (\(sp, err) -> Left (spanFile sp ++ ":" ++ show (spanLine sp) ++ ": " ++ err)) Right . builtinClash

isBuiltinKey :: (String, Int) -> Bool
isBuiltinKey ("call", n) = n >= 1
isBuiltinKey (n, a) = isJust (builtinDet n a) || (n, a) `elem` effectKeys
