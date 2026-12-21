-- | Public solver facade: queries and tracing run on the core resolution engine.
-- The reference implementation ('Infera.Engine.Reference') remains exported
-- separately for parity tests and explicit developer comparison.
module Infera.Engine
  ( -- * State and results
    SolverState (..),
    TableEntry (..),
    SearchItem (..),
    Search,
    initialState,
    maxResolutionDepth,

    -- * Solving and tracing
    solveQuery,
    traceQuery,

    -- * Answers
    Answer (..),
    QuerySummary (..),
    projectAnswer,
    summarizeSearch,
    solveAll,
    showAnswer,
    runInfera,
    loadProgramText,
  )
where

import qualified Infera.Core as Core
import Infera.Engine.Types
import Infera.Error (showSolveError)
import Infera.Program (Program)
import Infera.Syntax (Query, parseQuery)

-- | Queries run on the Core engine (including well-founded semantics).
solveQuery :: Program -> Query -> Search
solveQuery = Core.solveQuery

-- | Source-located tracing owned by the Core engine.
traceQuery :: Program -> Query -> Search
traceQuery = Core.traceQuery

solveAll :: Program -> Query -> QuerySummary
solveAll program query = summarizeSearch query (solveQuery program query)

runInfera :: String -> String -> Either String [String]
runInfera programSrc querySrc = do
  prog <- loadProgramText programSrc
  q <- parseQuery querySrc
  let summary = solveAll prog q
      answers = summaryAnswers summary
      errors = summaryErrors summary
      exhausted = summaryExhausted summary
      rendered = map showAnswer answers
  pure $ case rendered of
    _ : _ -> rendered ++ ["Search depth limit reached; more solutions may exist." | exhausted]
    [] -> case errors of
      err : _ -> ["Error: " ++ showSolveError err]
      []
        | exhausted -> ["Search depth limit reached; the query was not proven false."]
        | otherwise -> ["false."]
