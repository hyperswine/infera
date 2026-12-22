-- | Termination verdicts for reports, using the compiler's groundness facts.
-- They may prove more than the ones that decide tabling (see "Infera.Infer").
module Infera.Termination
  ( module Infera.Termination.Analysis, verdicts ) where
import Infera.Termination.Analysis
import Infera.Infer (groundDependencies, inferProgram, builtinDet)
import Infera.Program
import qualified Data.Map.Strict as Map
verdicts :: Program -> Map.Map PredKey Verdict
verdicts p = let inferred = inferProgram p in verdictsWith ForReports builtinDet (groundDependencies inferred) inferred
