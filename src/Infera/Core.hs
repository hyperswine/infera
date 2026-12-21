-- | The core resolution engine behind the public lazy 'Search' boundary.
--
-- 'solveQuery' returns the same immutable item stream as the reference
-- engine. Internally one mutable machine runs in 'IO' and the
-- list is produced by interleaved resumption: each element forces the
-- previous one, so the sequence is a function of the program and query
-- alone, consuming a prefix is safe, and a retained 'Found' state stays
-- valid because it was exported when it was produced.
--
-- Core owns normal execution, well-founded negation, and source-located
-- tracing without importing or falling back to 'Infera.Engine.Reference'.
module Infera.Core
  ( solveQuery,
    solveQueryWith,
    solveGoals,
    traceQuery,
    coreSupports,
    coreOutcome,
  )
where

import Infera.Core.Compile (CoreProgram (..), Unsupported (..), compileProgram, programScope)
import Infera.Core.Run (Step (..), runCore, runCoreWith, solveGoalsFromState)
import Infera.Core.Trace (traceQuery)
import Infera.Core.WFS (solveGoalsWFS, solveQueryWFS)
import Infera.Engine.Types (Search, SearchItem (..), SolverState)
import Infera.Error (SolveError (..))
import Infera.Program (Program)
import Infera.Stratification (needsWellFounded)
import Infera.Syntax (Query, Term (..))
import System.IO.Unsafe (unsafeInterleaveIO, unsafePerformIO)

-- | Solve a query on the Core engine (using 'Infera.Core.WFS' when the
-- program has negation through tabled recursion). Never falls back to the
-- reference interpreter.
solveQuery :: Program -> Query -> Search
solveQuery = solveWith runCore

-- | 'solveQuery' with an explicit initial collection threshold in cells.
solveQueryWith :: Int -> Program -> Query -> Search
solveQueryWith limit = solveWith (runCoreWith limit)

-- | Solve goals from an existing 'SolverState' on the Core engine.
solveGoals :: Program -> SolverState -> [Term] -> Search
solveGoals program st goals
  | needsWellFounded program = solveGoalsWFS program st goals
  | otherwise = solveGoalsFromState program st goals

solveWith :: (Program -> Query -> IO (a, IO Step)) -> Program -> Query -> Search
solveWith _ program query | needsWellFounded program = solveQueryWFS program query
solveWith start program query = unsafePerformIO $ do
  (_, first) <- start program query
  stream first
  where
    stream next = unsafeInterleaveIO $ do
      step <- next
      case step of
        Stop -> pure []
        Yield item continue -> (item :) <$> stream continue
        Abandon reason -> pure [BranchError (TypeError ("core: " ++ reason) (Atom "core"))]
{-# NOINLINE solveWith #-}

-- | Nothing when every construct of this program and query runs on the
-- core, otherwise the first unsupported construct.
coreSupports :: Program -> Query -> Maybe String
coreSupports program _ | needsWellFounded program = Nothing
coreSupports program query = unsafePerformIO $ do
  scope <- programScope program
  compiled <- compileProgram scope query
  pure $ case compiled of
    Left (Unsupported reason) -> Just reason
    Right core -> cpUnsupported core
{-# NOINLINE coreSupports #-}

-- | Run a query to completion on the core alone: the item count, or the
-- reason the run was abandoned.
coreOutcome :: Program -> Query -> IO (Either String Int)
coreOutcome program query | needsWellFounded program =
  pure (Right (length (solveQueryWFS program query)))
coreOutcome program query = do
  (_, first) <- runCore program query
  let go count next = do
        step <- next
        case step of
          Stop -> pure (Right count)
          Yield _ continue -> go (count + 1 :: Int) continue
          Abandon reason -> pure (Left reason)
  go 0 first
