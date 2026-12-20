-- The Python driver owns the independent model and process limits. This worker
-- sees only source, never expected answers. Use one request at a time so a
-- timeout or an unexpected line of output belongs to exactly one seed.
module Generated (worker) where

import Control.Exception (evaluate)
import Control.Monad (replicateM, unless, when)
import qualified Data.Map.Strict as Map
import Infera.Core.Compile (Goal (..))
import qualified Infera.Core.Run as Core
import Infera.Diagnostic
import qualified Infera.Engine.Reference as Reference
import Infera.Module (buildChecked, linkText)
import Infera.Program (Program)
import Infera.Syntax
import qualified ParityAnswersTest as Trace
import System.CPUTime (getCPUTime)
import System.IO (hFlush, isEOF, stdout)
import Text.Read (readMaybe)

-- Deny indirect calls, output (including note), and updates before dispatch.
relational :: Goal -> Bool
relational goal = case goal of
  GCall {} -> True
  GCallFacts {} -> True
  GTabled {} -> True
  GAnd {} -> True
  GUnify {} -> True
  GCheck {} -> True
  GTrue -> True
  GFail -> True
  GLeaf "str_length" _ -> True  -- exercises the delegation guard in tests
  _ -> False

worker :: IO ()
worker = do
  -- Exercise the actual dispatch guards. Neither path may produce a line
  -- of output or an ordinary empty search.
  program <- either fail pure (buildChecked [])
  let blocked text reason = do
        q <- either fail pure (parseQuery text)
        (rejected, first) <- Core.runCoreRestricted relational program q
        step <- first
        case (rejected, step) of
          (Nothing, Core.Abandon actual) | actual == reason -> pure ()
          _ -> fail ("missing dispatch guard for " ++ text ++ " " ++ show rejected)
  blocked "note 42?" "forbidden goal: note"
  blocked "str_length \"abc\" X?" "reference delegation"
  ds <- checkSource "canary.infera" "main : io.\nmain _ -> say \"unexpected output\".\n" []
  unless (null ds) (fail (show ds))
  send "ready"
  loop
  where
    send line = putStrLn line >> hFlush stdout
    loop = do
      done <- isEOF
      unless done $ do
        header <- getLine
        case traverse readMaybe (words header) of
          Just [n, k] | all (\x -> x > 0 && x <= 64) [n, k] -> do
            good <- unlines <$> replicateM n getLine
            bad <- unlines <$> replicateM k getLine
            runPair good bad >>= send
          _ -> fail "bad generated case header"
        loop

-- No file resolver or execution of a negative sibling, even on false
-- acceptance. Check the parsed program again before either engine sees it.
checked :: String -> ([Diagnostic], [TopLevel], Bool)
checked source = case parseLocatedFile "generated.infera" source of
  Left (loc, msg) -> ([Diagnostic loc Error "load-error" msg], [], False)
  Right raw -> case linkText "generated.infera" raw of
    Left msg -> error ("unexpected link error: " ++ msg)
    Right items -> (diagnose items, map locatedItem items, all (allowed . locatedItem) raw)

allowed :: TopLevel -> Bool
allowed item = case item of
  TLDirective [Atom "noprelude"] -> True
  TLDirective _ -> False
  TLDecl d -> declName d `elem` names && all (`elem` [FlagNoTable, FlagTable]) (declFlags d)
  TLQuery q -> all goal (queryGoals q)
  TLClause c -> relation (clauseHead c) && all goal (clauseBody c)
  where
    names = ["price", "row", "link", "units", "unused"]
    relation (Compound name args) = name `elem` names && all scalar args
    relation _ = False
    goal (Compound "unify" [a,b]) = scalar a && scalar b
    goal t = relation t
    scalar (IntLit _) = True
    scalar (Atom _) = True
    scalar (Var _) = True
    scalar _ = False

runPair :: String -> String -> IO String
runPair good bad = do
  start <- getCPUTime
  let (valid, items, safe) = checked good
      (broken, _, _) = checked bad
      diagnostics = "{\"valid\":" ++ diagnosticsJSON valid ++ ",\"invalid\":" ++ diagnosticsJSON broken
  _ <- evaluate (length diagnostics)
  middle <- getCPUTime
  let queries = [q | TLQuery q <- items]
  answers <- if any ((== Error) . diagnosticSeverity) valid then pure [] else do
    unless (safe && length queries == 2) (fail ("outside generated subset: " ++ good))
    program <- either fail pure (buildChecked items)
    mapM (solve program) (queries ++ queries)
  let rendered = show answers
  _ <- evaluate (length rendered)
  end <- getCPUTime
  pure (diagnostics ++ ",\"answers\":" ++ rendered ++ ",\"check_ps\":" ++ show (middle - start)
        ++ ",\"query_ps\":" ++ show (end - middle) ++ "}")

solve :: Program -> Query -> IO [Integer]
solve program query = do
  (unsupported, first) <- Core.runCoreRestricted relational program query
  maybe (pure ()) (fail . ("unsupported: " ++)) unsupported
  stream <- collect (64 :: Int) first
  let actual = Trace.observe query stream
      reference = Trace.observe query (take 65 (Reference.solveQuery program query))
  unless (actual == reference) $
    fail ("engine mismatch: " ++ show (actual, reference))
  mapM binding actual
  where
    collect left action = action >>= \step -> case step of
      Core.Stop -> pure []
      Core.Abandon reason -> fail ("abandon: " ++ reason)
      Core.Yield item rest -> do
        when (left == 0) (fail "event limit")
        (item :) <$> collect (left - 1) rest
    binding (Trace.Answer [(name, IntLit x)] [] db)
      | Map.null db, [name] == map fst (queryNames query) = pure x
    binding other = fail ("unexpected event: " ++ show other)
