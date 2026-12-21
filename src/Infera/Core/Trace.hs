-- | Source-located execution tracing owned by Core.
--
-- Emits 'Infera.Trace.TraceEvent' items (Call, Exit, Redo, Fail, Cut,
-- Exception) with activation frames and source spans without consulting
-- 'Infera.Engine.Reference'.
module Infera.Core.Trace
  ( traceQuery,
  )
where

import Infera.Core.WFS (traceQueryCore)
import Infera.Engine.Types (Search)
import Infera.Program (Program)
import Infera.Syntax (Query)

-- | Run a query with full port tracing and source locations.
traceQuery :: Program -> Query -> Search
traceQuery = traceQueryCore
