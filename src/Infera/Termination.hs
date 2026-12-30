-- | Termination verdicts for reports, using the compiler's groundness facts.
-- They may prove more than the ones that decide tabling (see "Infera.Infer").
module Infera.Termination
  ( module Infera.Termination.Analysis, verdicts, Reports (..), reports ) where
import Infera.Termination.Analysis
import Infera.Infer (inferProgramDeps, builtinDet)
import Infera.Program
import qualified Data.Map.Strict as Map
verdicts :: Program -> Map.Map PredKey Verdict
verdicts = reportVerdicts . reports

-- | Everything a report on a program is made from: the program with its
-- inferred signatures, the grounding relations and the verdicts.
--
-- Intent: a @check@ ran inference three times and the grounding relations
-- twice, because the verdicts, the call-site report and the diagnostics each
-- asked for their own. Inference reads nothing that inference writes (it
-- works from the clauses and the declarations), so inferring an inferred
-- program gives the same program, and one run serves all three.
data Reports = Reports
  { reportProgram :: Program,
    reportGrounding :: Grounding,
    reportVerdicts :: Map.Map PredKey Verdict
  }

reports :: Program -> Reports
reports p = Reports inferred relations (verdictsUsing relations builtinDet inferred)
  where
    (inferred, raw) = inferProgramDeps p
    relations = grounding ForReports builtinDet raw inferred
