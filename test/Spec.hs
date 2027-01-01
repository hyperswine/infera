module Main (main, replay) where

import Control.Concurrent (getNumCapabilities, setNumCapabilities)
import Control.Exception (finally)
import Control.Monad (unless, when)
import System.Environment (lookupEnv, setEnv)
import Data.String (fromString)
import Hedgehog
import InferaTest (inferaGroup)
import CorrectnessTest (correctnessGroup)
import MinesweeperTest (minesweeperGroup)
import InferenceTest (inferenceGroup)
import CLPPerformanceTest (clpPerformanceGroup)
import BreadboardTest (breadboardGroup)
import BreadboardPlanTest (breadboardPlanGroup)
import TablingTest (tablingGroup)
import TerminationTest (terminationGroup)
import WellFoundedTest (wellFoundedGroup)
import PerformanceDiagnosticTest (performanceDiagnosticGroup)
import JitEncodingTest (jitEncodingGroup, jitNativeGroup)
import CoreTest (coreGroup)
import CoreArenaTest (coreArenaGroup)
import CoreConstraintTest (coreConstraintGroup)
import LongListTest (longListGroup)
import SplitTest (splitGroup)
import MutableCLPTest (mutableCLPGroup)
import CoreDecisionTest (coreDecisionGroup)
import CoreDeltaTest (coreDeltaGroup)
import CoreLivenessTest (coreLivenessGroup)
import CoreSlotsTest (coreSlotsGroup)
import System.Environment (getArgs, getExecutablePath)
import System.Process (callProcess)
import qualified Generated
import ParityBreadboardTest (parityBreadboardGroup)
import ParityBuiltinTest (parityBuiltinGroup)
import ParityAnswersTest (parityAnswersGroup)
import ParityCLPTest (parityCLPGroup)
import ParityControlTest (parityControlGroup)
import ParityGraphReuseTest (parityGraphReuseGroup)
import ParitySubsearchTest (paritySubsearchGroup)
import ParityTableTest (parityTableGroup)
import TraceTest (traceGroup)
import Data.List (isPrefixOf)
import System.Exit (exitFailure)

groups :: [(String, Group)]
groups =
  [ ("core", inferaGroup), ("models", correctnessGroup), ("mines", minesweeperGroup),
    ("inference", inferenceGroup), ("clp", clpPerformanceGroup), ("breadboard", breadboardGroup), ("breadboard-plan", breadboardPlanGroup),
    ("tabling", tablingGroup), ("termination", terminationGroup), ("well-founded", wellFoundedGroup),
    ("diagnostics", performanceDiagnosticGroup),
    ("jit-encoding", jitEncodingGroup),
    ("jit-native", jitNativeGroup),
    ("core-engine", coreGroup),
    ("core-split", splitGroup),
    ("core-long-lists", longListGroup),
    ("core-arena", coreArenaGroup),
    ("core-native-clp", coreConstraintGroup),
    ("mutable-clp", mutableCLPGroup),
    ("core-decisions", coreDecisionGroup),
    ("core-delta", coreDeltaGroup),
    ("core-liveness", coreLivenessGroup),
    ("core-slots", coreSlotsGroup),
    ("trace", traceGroup),
    ("parity-breadboard", parityBreadboardGroup),
    ("parity-builtin", parityBuiltinGroup),
    ("parity-answers", parityAnswersGroup),
    ("parity-clp", parityCLPGroup),
    ("parity-control", parityControlGroup),
    ("parity-graphreuse", parityGraphReuseGroup),
    ("parity-subsearch", paritySubsearchGroup),
    ("parity-table", parityTableGroup)
  ]

main :: IO ()
main = do
  -- The engine has no depth limit by default: an infinite tail loop runs
  -- forever in constant memory. Tests that drive the default entry point
  -- into such loops choose an explicit bound, as a user would.
  depth <- lookupEnv "INFERA_MAX_DEPTH"
  maybe (setEnv "INFERA_MAX_DEPTH" "100000") (const (pure ())) depth
  arguments <- getArgs
  case arguments of
    ["--generated-worker"] -> Generated.worker
    "--generated":args -> generated args
    "--generated-constraints":args -> generatedConstraints args
    "--generated-io":args -> generatedIo args
    "--replay-case":_ -> generated arguments
    _ -> runGroups arguments
  where
    generated args = do
      binary <- getExecutablePath
      callProcess "python3" (["test/generated.py", "--worker", binary] ++ args)
    generatedConstraints args =
      callProcess "python3" (["test/generated_constraints.py"] ++ args)
    generatedIo args =
      callProcess "python3" (["test/generated_io.py"] ++ args)

runGroups :: [String] -> IO ()
runGroups arguments = do
  selected <- case arguments of
    [] -> pure groups
    ["--group", prefix] | not (null prefix), let matches = filter (isPrefixOf prefix . fst) groups,
      not (null matches) -> pure matches
    _ -> fail "Usage: infera-test [--group NAME_PREFIX]"
  -- A group may leave another number of cores behind ('SplitTest.sharing');
  -- the next one begins with the number this program was started with.
  cores <- getNumCapabilities
  let restored = do
        now <- getNumCapabilities
        when (now /= cores) (setNumCapabilities cores)
  results <- mapM (\(_, group) -> checkSequential group `finally` restored) selected
  unless (and results) exitFailure

-- Paste the property name, seed and shrink path from a failure report into
-- GHCi to reproduce precisely the minimized counterexample.
replay :: String -> Seed -> String -> IO ()
replay name seed path =
  case lookup (fromString name) (concatMap (groupProperties . snd) groups) of
    Nothing -> fail ("Unknown property: " ++ name)
    Just prop -> recheckAt seed (fromString path) prop
