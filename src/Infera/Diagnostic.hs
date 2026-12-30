-- | Compiler-owned diagnostics shared by the CLI and language server.
module Infera.Diagnostic
  ( Severity (..), Diagnostic (..), checkFile, checkSource, diagnose,
    loadFailureReport, sourceFrame,
    renderDiagnostic, diagnosticsJSON,
    PredicateFact (..), checkFileReport, checkSourceReport, predicateFacts, reportJSON,
  ) where

import qualified Control.Exception as CE
import Data.Char (isDigit, isPrint, ord)
import qualified Data.IntMap.Strict as IM
import Data.List (mapAccumL, intercalate, nub, isInfixOf, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import Infera.Error (removedName, showPredKey, unknownPredicateMessage)
import Infera.Arith (arithOps, evalArithSafe)
import Infera.CLP (globalConstraintArity)
import Infera.Effects (effectKeys, clauseEffectViolations, pureQueryMessage, surfaceEffectIn)
import Infera.Infer (builtinDet)
import Infera.Module (builtinClash, hasOldExtension, loadLocatedFile, loadLocatedWithSources, oldExtensionMessage)
import Infera.Program
import Infera.Stratification (negativeCycles)
import Infera.Purity (clauseViolations, describeViolation, effectfulPredicates)
import Infera.Termination (Verdict (..), CallSite (..), Grounding, Reports (..), callSitesUsing, renderVerdict, verdictStatus, reports)
import qualified Data.Set as Set
import Infera.Syntax
import Infera.Unify (Subst, deepWalk, termVars, unifyPlain, walk)
import Numeric (showHex)

data Severity = Error | Warning | Information deriving (Eq, Show)

data Diagnostic = Diagnostic
  { diagnosticSpan :: SourceSpan,
    diagnosticSeverity :: Severity,
    diagnosticCode :: String,
    diagnosticMessage :: String
  } deriving (Eq, Show)

checkFile :: FilePath -> IO [Diagnostic]
checkFile path = do
  result <- loadLocatedFile path
  pure (diagnoseLoaded result)

checkSource :: FilePath -> String -> [(FilePath, String)] -> IO [Diagnostic]
checkSource path src dependencies =
  diagnoseLoaded <$> loadLocatedWithSources (dependencies ++ [(path, src)]) path

-- | What the compiler knows about one predicate of the checked sources, for
-- editor hovers: where it is defined and its recursion verdict.
data PredicateFact = PredicateFact
  { factSpan :: SourceSpan,
    factKey :: PredKey,
    factUnsafeReason :: String,
    factVerdict :: Verdict,
    -- | Whether calls to the predicate are tabled.
    factTabled :: Bool
  }

checkFileReport :: FilePath -> IO ([Diagnostic], [PredicateFact])
checkFileReport path = reportLoaded <$> loadLocatedFile path

checkSourceReport :: FilePath -> String -> [(FilePath, String)] -> IO ([Diagnostic], [PredicateFact])
checkSourceReport path src dependencies =
  reportLoaded <$> loadLocatedWithSources (dependencies ++ [(path, src)]) path

reportLoaded :: Either (SourceSpan, String) [LocatedTopLevel] -> ([Diagnostic], [PredicateFact])
reportLoaded result = case result of
  Left _ -> (diagnoseLoaded result, [])
  -- Intent: inference and the termination verdicts are the expensive part of
  -- a check (about half its time on examples/breadboard.infera), and the
  -- diagnostics and the per-predicate facts both need them. Computing each
  -- list from its own 'inferProgram' ran the analysis twice for every
  -- @check --json@, which pushed that example past the CLI test's 20 s
  -- limit on slower runners; sharing one analysis halves the cost.
  Right items -> let analysis = analyse items
                  in (diagnoseWith analysis items, predicateFactsWith analysis items)

-- | The inferred program and its termination verdicts, which 'diagnose' and
-- 'predicateFacts' both build on.
data Analysis = Analysis { analysedProgram :: Program, analysedGrounding :: Grounding, analysedVerdicts :: Map.Map PredKey Verdict }

analyse :: [LocatedTopLevel] -> Analysis
analyse items = Analysis (reportProgram found) (reportGrounding found) (reportVerdicts found)
  where found = reports (buildProgram (map locatedItem items))

-- | Facts for the predicates defined outside std, at their first clause.
predicateFacts :: [LocatedTopLevel] -> [PredicateFact]
predicateFacts items = predicateFactsWith (analyse items) items

predicateFactsWith :: Analysis -> [LocatedTopLevel] -> [PredicateFact]
predicateFactsWith (Analysis prog _ found) items =
  [ PredicateFact loc key (unsafeReason key verdict) verdict (maybe False (predIsTabled prog) (lookupPred key prog))
  | (key, loc) <- Map.toList firstClauses,
    take 5 (spanFile loc) /= "<std/",
    Just verdict <- [Map.lookup key found]
  ]
  where
    unsafeReason key verdict = case lookupPred key prog of
      Just p | predIsUnsafe prog p || predIsPartial prog p -> intercalate " and "
        (["effects" | Set.member key (effectfulPredicates prog)] ++ ["recursion not proven total" | Unproven _ <- [verdict]])
      _ -> ""
    firstClauses = Map.fromListWith (\_ first -> first)
      [(key, locatedSpan item) | item <- items, TLClause cl <- [locatedItem item], Just key <- [clauseKey cl]]

diagnoseLoaded :: Either (SourceSpan, String) [LocatedTopLevel] -> [Diagnostic]
diagnoseLoaded result = case result of
  Left (loc, message) -> [Diagnostic loc Error "load-error" message]
  Right items -> diagnose items

diagnose :: [LocatedTopLevel] -> [Diagnostic]
diagnose items = diagnoseWith (analyse items) items

diagnoseWith :: Analysis -> [LocatedTopLevel] -> [Diagnostic]
diagnoseWith (Analysis inferred relations found) items = oldExtensions ++ concatMap inspect [i | i <- items, take 5 (spanFile (locatedSpan i)) /= "<std/"]
  ++ recursionDiagnostics
  ++ wellFoundedDiagnostics
  where
    prog = buildProgram (map locatedItem items)
    -- Once per file, imported files included: each has to be renamed.
    oldExtensions =
      [ Diagnostic (SourceSpan file 1 1 1 2) Warning "old-extension" oldExtensionMessage
      | file <- nub (map (spanFile . locatedSpan) items), hasOldExtension file ]
    -- Report what the well-founded routing decided, which nothing else told
    -- the user. The analysis runs on the inferred program, the one the
    -- loader builds for execution: tabling is on by default only for
    -- recursive predicates, and recursion is known only after inference, so
    -- analysing the raw 'prog' could disagree with the engine that runs.
    -- One note per predicate of a negative cycle that contains a tabled
    -- predicate (located at its first clause, as the other per-predicate
    -- notes are), plus one note that the whole program is routed to the
    -- Core well-founded evaluator. Every member is noted, not only the tabled ones:
    -- an untabled member such as `b : notable.` in `a <- not b. b <- a.`
    -- is still evaluated inside the well-founded table of the cycle.
    cycles = negativeCycles inferred
    cycleMembers = nub (concat cycles)
    cycleText group = intercalate ", " (map (\k -> "`" ++ showPredKey k ++ "`") group)
    wellFoundedDiagnostics =
      [ Diagnostic (recursiveLocation key) Information "well-founded-semantics"
          ( "I evaluate `" ++ showPredKey key ++ "` under the well-founded semantics because it sits in a recursive cycle through negation ("
            ++ intercalate "; " [cycleText group | group <- cycles, key `elem` group]
            ++ "), so its goals can be true, false, or undefined." )
      | key <- cycleMembers, visible (recursiveLocation key)
      ]
      ++ [ Diagnostic location Information "well-founded-core"
             ( "I use Core's well-founded evaluator for this program because these predicates recurse through negation ("
               ++ intercalate "; " (map cycleText cycles)
               ++ ")." )
         | not (null cycles),
           -- At the first such predicate in source order, not in the
           -- analysis's map order, so the note sits where a reader starts.
           let location = case sortOn (\loc -> (spanFile loc, spanLine loc, spanColumn loc))
                                [recursiveLocation key | key <- cycleMembers, visible (recursiveLocation key)] of
                 loc : _ -> loc
                 [] -> SourceSpan "<program>" 1 1 1 2
         ]
    -- Inferred graph facts and modes support both recursion and performance diagnostics.
    -- The grounding is the program's own: the clause added below for the
    -- queries is called by nothing, which is what 'callSitesUsing' asks.
    sites = callSitesUsing relations siteProgram found
    queryKey = ("$termination-query", 0)
    siteProgram = foldl (flip addClause) inferred
      [Clause (Atom (fst queryKey)) (queryGoals q) (queryNVars q) | item <- items, TLQuery q <- [locatedItem item]]
    visible loc = take 5 (spanFile loc) /= "<std/"
    recursiveLocation key = fromMaybe (SourceSpan "<program>" 1 1 1 2) (Map.lookup key firstClauseSpans)
    failureLocation key why = case
      [goalSpan item (siteGoal site) | site <- sites, siteCaller site == key,
        ("call `" ++ show (siteGoal site) ++ "` in clause " ++ show (siteClause site)) `isInfixOf` why,
        let clauses = [i | i <- items, TLClause cl <- [locatedItem i], clauseKey cl == Just key],
        item <- take 1 (drop (siteClause site - 1) clauses)] of
      loc:_ -> loc
      _ -> recursiveLocation key
    -- The analysis prints clause variables by number. Put back the names of
    -- the clause the reason points at; with no such clause, leave it alone.
    userNames key why = case
      [item | site <- sites, siteCaller site == key,
        ("call `" ++ show (siteGoal site) ++ "` in clause " ++ show (siteClause site)) `isInfixOf` why,
        let clauses = [i | i <- items, TLClause cl <- [locatedItem i], clauseKey cl == Just key],
        item <- take 1 (drop (siteClause site - 1) clauses)] of
      item:_ -> renameVars item why
      _ -> why
    renameVars item text = case text of
      '_':'G':rest | (digits@(_:_), more) <- span isDigit rest -> variableName item (read digits) ++ renameVars item more
      c:rest -> c : renameVars item rest
      [] -> []
    recursionDiagnostics =
      [ Diagnostic (failureLocation key why) Warning "partial-recursion"
          -- The reason follows a colon so it reads as one sentence, and it
          -- names variables as the clause wrote them. The closing sentence
          -- keeps the form the editor's quick fix looks for.
          ("I can't prove that `" ++ showPredKey key ++ "` terminates: " ++ userNames key why ++ ". Add `" ++ fst key ++ " : partial.` if you intend partial recursion.")
      | (key, Unproven why) <- Map.toList found,
        Just p <- [lookupPred key inferred], not (predIsPartial inferred p), visible (recursiveLocation key),
        all (\site -> siteCaller site /= key || maybe True (\target -> target `elem` defined || isBuiltin target || target == ("length",2)) (siteCallee site)) sites ]
      ++ [ Diagnostic (goalSpan item (siteGoal site)) Information "nonterminating-mode"
             -- The reason is the callee's own proof, which this call does not
             -- meet: say so, since the proof alone reads as good news.
             ("I can't confirm that this call to `" ++ showPredKey key ++ "` terminates: `" ++ showPredKey key ++ "` is " ++ siteReason site ++ ", and this call doesn't meet that condition.")
         | site <- sites, not (siteCovered site), Just key <- [siteCallee site],
           Just (Total _) <- [Map.lookup key found],
           let clauses = if siteCaller site == queryKey
                 then [i | i <- items, TLQuery _ <- [locatedItem i]]
                 else [i | i <- items, TLClause cl <- [locatedItem i], clauseKey cl == Just (siteCaller site)],
           item <- take 1 (drop (siteClause site - 1) clauses), visible (locatedSpan item) ]
      ++ [ Diagnostic (locatedSpan item) Information "unnecessary-unsafe"
             ("You can remove `" ++ declName d ++ " : unsafe.`: I didn't find any cut, dynamic facts, or unsafe calls in `" ++ declName d ++ "`.")
         | item <- items, visible (locatedSpan item), TLDecl d <- [locatedItem item], FlagUnsafe `elem` declFlags d,
           let keys = [predKey p | p <- programPreds inferred, fst (predKey p) == declName d],
           not (null keys), all (\k -> Set.notMember k (effectfulPredicates inferred)) keys ]
      ++ [ Diagnostic (locatedSpan item) Information "unnecessary-partial"
             ("You can remove `" ++ declName d ++ " : partial.`: I proved that `" ++ declName d ++ "`'s recursion terminates.")
         | item <- items, visible (locatedSpan item), TLDecl d <- [locatedItem item], FlagPartial `elem` declFlags d,
           let keys = [predKey p | p <- programPreds inferred, fst (predKey p) == declName d],
           not (null keys), all (\k -> case Map.lookup k found of
             Just NotRecursive -> True; Just (Total _) -> True; Just TotalByTable -> True; _ -> False) keys ]
    defined = [predKey p | p <- programPreds prog, not (IM.null (predClauses p))]
    firstClauseSpans = Map.fromListWith (\_ first -> first)
      [(key, locatedSpan item) | item <- items, TLClause cl <- [locatedItem item], Just key <- [clauseKey cl]]
    declarations = Map.fromListWith (++)
      [((declName d, length (declArgs d)), [locatedSpan i]) | i <- items, TLDecl d <- [locatedItem i], not (null (declArgs d))]
    emit item severity code message = Diagnostic (locatedSpan item) severity code message
    inspect item = case locatedItem item of
      TLClause cl ->
        shadowedBuiltin item cl ++ dynamicClause item cl ++ calls item (clauseBody cl)
          ++ singletons item (clauseHead cl : clauseBody cl)
          ++ arithFunctorAsData item cl
          ++ headSort item cl ++ ioEffects item cl ++ effects item cl ++ performance item cl
      -- Query variables are answer variables: a variable used once names an
      -- answer to report, so it is never a singleton mistake.
      TLQuery q
        | effect:_ <- filter (surfaceEffectIn inferred) (queryGoals q) ->
            let message = case functorOf effect of
                  Just ("main", 1) -> "I can't run `main` here because queries are pure. To run this program, use `infera run` with the file name."
                  _ -> pureQueryMessage
             in [Diagnostic (goalSpan item effect) Error "effect-in-query" message]
        | otherwise -> calls item (queryGoals q) ++ labelingHints item [] (queryGoals q)
      TLDecl d ->
        let key = (declName d, length (declArgs d))
            flagsOnly = null (declArgs d) && declDet d == Nothing
            flags = declFlags d
         in [emit item Error "declaration-without-clauses" ("I found a declaration for `" ++ showPredKey key ++ "`, but no clauses define it. Add a clause for `" ++ showPredKey key ++ "` or remove the declaration.")
            | not flagsOnly, key `notElem` defined]
              ++ [emit item Warning "conflicting-flags" "This declaration has conflicting flags (for example both `table` and `notable`, or `index` and `noindex`). Keep only one of each pair."
                 | (FlagTable `elem` flags && FlagNoTable `elem` flags)
                    || (FlagIndex `elem` flags && FlagNoIndex `elem` flags)]
      _ -> []
    -- A dynamic name's facts live in the solver state alone, so clauses in
    -- the file would never be seen with asserted ones: reported once, on the
    -- predicate's first clause.
    dynamicClause item cl = case clauseKey cl of
      Just key
        | Map.lookup key firstClauseSpans == Just (locatedSpan item),
          nameHasFlag prog (fst key) FlagDynamic ->
            [Diagnostic (fromMaybe (locatedSpan item) (locatedHeadSpan item)) Error "dynamic-with-clauses" (dynamicWithClausesMessage key)]
      _ -> []
    -- Builtins are matched before user clauses, so a program may not define
    -- one: reported once, on the first such clause head (see 'builtinClash').
    shadowedBuiltin item cl = case clauseKey cl of
      Just key
        | Map.lookup key firstClauseSpans == Just (locatedSpan item),
          Left (sp, message) <- builtinClash [item] ->
            [Diagnostic sp Error "builtin-redefined" message]
      _ -> []
    -- Ground arithmetic is evaluated in the argument positions a predicate
    -- expects a number ('evalArgPositions'), so a head pattern on an
    -- arithmetic functor in such a position never matches a ground
    -- argument. In every other position the functor is ordinary data.
    arithFunctorAsData item cl =
      [ Diagnostic (fromMaybe (locatedSpan item) (locatedHeadSpan item)) Warning "arith-functor-as-data"
          ("This head pattern on arithmetic functor `" ++ f ++ "` in numeric argument " ++ show (i + 1 :: Int)
            ++ " will never match a ground number, because I evaluate ground arithmetic before head matching. Rename the constructor (for example `add`/`sub`) "
            ++ "or give this argument a non-numeric sort.")
      | Compound _ args <- [clauseHead cl],
        Just p <- [clauseKey cl >>= (`lookupPred` prog)],
        (i, True, Compound f as) <- zip3 [0 ..] (predEvalArgs p) args,
        f `elem` arithOps, not (null as) ]
    ioEffects item cl = case clauseKey cl >>= (`lookupPred` prog) of
      Just p -> [Diagnostic (maybe (locatedSpan item) (goalSpan item) mg) Error "io-error" msg | (mg, msg) <- clauseEffectViolations prog p cl]
      Nothing -> []
    effects item cl = case clauseKey cl of
      Just key -> [Diagnostic (goalSpan item g) Error "unsafe-call" (describeViolation prog key g) | g <- clauseViolations prog cl]
      Nothing -> []
    performance item cl = nonTailHint item cl ++ indexingHint item cl ++ counterLoopHint item cl
      ++ labelingHints item (termVars (clauseHead cl)) (clauseBody cl)
    nonTailHint item _ | locatedIsDCG item = []
    nonTailHint item cl = case clauseKey cl of
      Nothing -> []
      Just key ->
        [ atGoal item call "perf-non-tail-recursion"
            "This self-recursive call is followed by more work. Consider an accumulator to put recursion last when the same answers and order can be preserved."
        | call <- take 1 (nonTailCalls key (clauseBody cl)) ]
    indexingHint item cl = case clauseKey cl >>= (`lookupPred` prog) of
      Just p
        | not (locatedIsDCG item), (_, arity) <- predKey p, arity > 0,
          predIsIndexed prog p, not (predIsDynamic prog p),
          IM.size (predClauses p) > 1,
          Map.lookup (predKey p) firstClauseSpans == Just (locatedSpan item),
          all sameHeadKey (transposeArguments p) ->
            [Diagnostic (fromMaybe (locatedSpan item) (locatedHeadSpan item)) Information "perf-unselective-index"
              "These clauses have the same head key in every argument, so the current argument indexes can't select between them. Distinct outer constructors or scalar tags can allow earlier clause selection."]
      _ -> []
    counterLoopHint item cl = case clauseKey cl >>= (`lookupPred` inferred) of
      Just p
        | not (locatedIsDCG item), predCounterLoop p, predIsTabled inferred p,
          FlagTable `notElem` effectiveFlags inferred p,
          Map.lookup (predKey p) firstClauseSpans == Just (locatedSpan item) ->
            [Diagnostic (fromMaybe (locatedSpan item) (locatedHeadSpan item)) Information "perf-tabled-counter-loop"
              ("This counter-driven loop is tabled by default because its determinism is not inferred `det` or `semidet`. Its calls never repeat, so the table can't answer them, yet it keeps a fixpoint frame alive per iteration. Declare `" ++ fst (predKey p) ++ " : notable.` if duplicate answers are acceptable.")]
      _ -> []
    atGoal item goalTerm code message = Diagnostic (goalSpan item goalTerm) Information code message
    labelingHints item headVars goals = go emptyPrefix (concatMap straightConjunction goals)
      where
        go _ [] = []
        go prefix (g : rest) =
          let vars = labeledVariables (prefixSubst prefix) g
              later = [constraint | constraint <- rest, isConstraint constraint,
                any (`elem` vars) (termVars (deepWalk (prefixSubst prefix) constraint))]
              orderHint =
                [atGoal item g "perf-labeling-before-constraints"
                  "A later constraint uses variables already labeled. If it is intended to restrict the search, consider posting it first; check that reordering preserves the intended answers and effects."
                | prefixReachable prefix, not (null vars), not (null later)]
              unbounded = [v | v <- vars, definitelyUnbounded headVars prefix v]
              domainHint =
                [atGoal item g "perf-unbounded-labeling"
                  ("Labeling needs finite integer domains. " ++ intercalate ", " (map (\v -> "`" ++ variableName item v ++ "`") unbounded)
                    ++ " " ++ (if length unbounded == 1 then "is a fresh variable without" else "are fresh variables without")
                    ++ " preceding finite bounds. Add domains before labeling.")
                | not (null unbounded)]
           in orderHint ++ domainHint ++ go (advancePrefix prefix g) rest
    singletons item terms =
      let occurrences = concatMap variables terms
       in [emit item Warning "singleton-variable" ("Variable `" ++ name ++ "` is only used once in this clause. If that's intentional, replace it with `_` or `_" ++ name ++ "`.")
          | (name, v) <- locatedNames item, take 1 name /= "_", length (filter (== v) occurrences) == 1]
    headSort item cl = case clauseKey cl >>= (`lookupPred` prog) of
      Just p | not (null (predDecls p)), all (incompatible (arguments (clauseHead cl))) (predDecls p) ->
        [Diagnostic (fromMaybe (locatedSpan item) (locatedHeadSpan item)) Warning "head-sort-mismatch"
          ("This clause head can't match any declared argument sorts for `" ++ showPredKey (predKey p) ++ "`. Check the head arguments against the declaration.")]
      _ -> []
    -- Associate repeated calls in source order. Fall back to the whole
    -- clause when desugaring or embedded data makes the match ambiguous.
    calls item ts = concat (snd (mapAccumL visit Map.empty goals))
      where
        goals = concatMap callable ts
        counts = Map.fromListWith (+) [(g, 1 :: Int) | g <- goals]
        locations = Map.fromListWith (flip (++)) [(g,[loc]) | (g,loc) <- locatedGoalSpans item]
        visit seen t =
          let n = Map.findWithDefault 0 t seen
              locs = Map.findWithDefault [] t locations
              loc = case drop n locs of
                here:_ | Just (length locs) == Map.lookup t counts -> here
                _ -> locatedSpan item
          in (Map.insert t (n+1) seen, goal item loc t)
    callable t = case t of
      Compound f [a,b] | f `elem` [",",";","->","forall"] -> callable a ++ callable b
      Compound f [g] | f `elem` ["not","once"] -> callable g
      Compound "findall" [_,g,_] -> callable g
      Compound f [_,g,_] | f `elem` ["bagof","setof","std_native_bagof","std_native_setof"] -> callable (stripExists g)
      Compound "minimize" [_,g] -> callable g
      _ -> [t]
    goal item loc t = case t of
      Compound "call" (callee : extra) -> case callee of
        Atom f -> indirect (Compound f extra)
        Compound f as -> indirect (Compound f (as ++ extra))
        Var _ -> [] -- dynamic targets cannot be checked statically
        _ -> [problem "not-callable" ("I can't call " ++ describeArgument callee ++ " as a goal. Pass a predicate name, compound goal, or variable bound to one.")]
      Compound "phrase" [nt, input] -> case nt of
        Atom f -> indirect (Compound f [input, Atom "nil"])
        Compound f as -> indirect (Compound f (as ++ [input, Atom "nil"]))
        _ -> []
      Var _ -> []
      _ -> case functorOf t of
        Nothing -> [problem "not-callable" ("I can't run " ++ describeArgument t ++ " as a goal. I expected a predicate call here.")]
        Just key@(name, arity)
          | isBuiltin key || key == ("length", 2) -> []
          | nameHasFlag prog name FlagDynamic -> []
          | key `elem` defined -> case lookupPred key prog of
              Just p | not (null (predDecls p)), all (incompatible (arguments t)) (predDecls p) ->
                [sortProblem key (arguments t) (map (map argSort . sigArgs) (predDecls p))]
              _ -> []
          | Just _ <- removedName key ->
              [problem "removed-name" (unknownPredicateMessage key)]
          | otherwise ->
              let alternatives = nub ([k | k@(n, _) <- defined, n == name]
                    ++ [("length", 2) | name == "length"]
                    ++ [(name, a) | a <- [0 .. max 6 arity], isBuiltin (name, a)])
               in [reportCall loc (case alternatives of
                    [] -> MissingPredicate key (suggestion key)
                    _ -> WrongArity key (map related alternatives))]
      where
        problem = Diagnostic loc Error
        indirect target = concatMap (goal (item {locatedArguments=[]}) loc) (callable target)
        related key = (key, Map.lookup key firstClauseSpans)
        suggestion (name, arity) = case take 2
            [k | k@(other, a) <- defined, a == arity, nearby name other] of
          [k] | Just p <- lookupPred k prog,
                null (predDecls p) || any (not . incompatible (arguments t)) (predDecls p)
              -> Just (related k)
          _ -> Nothing
        sortProblem key args sorts =
          let conflicts = [(i,s,arg) | (i,arg) <- zip [1..] args,
                             [s] <- [nub [a | sig <- sorts, a:_ <- [drop (i-1) sig]]],
                             all ((>= i) . length) sorts, definitelyWrong s arg]
              argLoc i = case lookup loc (locatedArguments item) of
                Just ranges | sp:_ <- drop (i-1) ranges -> sp
                _ -> loc
          in case conflicts of
            (i,s,arg):_ -> reportCall (argLoc i)
              (WrongLiteral key i s arg (Map.findWithDefault [] key declarations))
            [] -> reportCall loc (NoMatchingSignature key (nub sorts))
    isBuiltin ("call", n) = n >= 1
    isBuiltin (n, a) = isJust (builtinDet n a) || (n,a) `elem` effectKeys
    incompatible args sig = or (zipWith (\arg spec -> definitelyWrong (argSort spec) arg) args (sigArgs sig))

-- Keep the reason, candidate replacement and related sites independent of
-- prose. The 3.x editor protocol carries only the rendered message and range.
type Definition = (PredKey, Maybe SourceSpan)

data CallIssue
  = MissingPredicate PredKey (Maybe Definition)
  | WrongArity PredKey [Definition]
  | WrongLiteral PredKey Int Sort Term [SourceSpan]
  | NoMatchingSignature PredKey [[Sort]]

reportCall :: SourceSpan -> CallIssue -> Diagnostic
reportCall loc issue = case issue of
  MissingPredicate key replacement -> problem "undefined-predicate"
    (unknownPredicateMessage key ++ case replacement of
      Just ((other,_), site) -> " Did you mean `" ++ other ++ "`?" ++
        case place site of "" -> ""; line -> " It's defined" ++ line ++ "."
      Nothing -> "")
  WrongArity key@(name,arity) alternatives -> problem "wrong-arity"
    ("You gave `" ++ name ++ "` " ++ show arity ++
     (if arity == 1 then " argument" else " arguments") ++ " (`" ++ showPredKey key ++ "`). " ++
     case alternatives of
       [(k, site)] -> "The definition" ++ place site ++ " takes " ++ show (snd k) ++ " (`" ++ showPredKey k ++ "`)."
       _ -> "I found " ++ intercalate ", " (map (\(k, _) -> "`" ++ showPredKey k ++ "`") alternatives) ++ ".")
  WrongLiteral key i sort' arg sites -> problem "call-sort-mismatch"
    ("I expected " ++ sortDescription sort' ++ " for argument " ++ show i ++ " of `" ++ showPredKey key ++
      "`. You supplied " ++ describeArgument arg ++ "." ++ case sites of
        [sp] | spanFile sp == spanFile loc -> " See the declaration on line " ++ show (spanLine sp) ++ "."
        _ -> "")
  NoMatchingSignature key sorts -> problem "call-sort-mismatch"
    ("I couldn't match this call to `" ++ showPredKey key ++ "`. The declared argument sorts are " ++
     intercalate " or " ["`(" ++ intercalate ", " (map showSort ss) ++ ")`" | ss <- sorts] ++ ".")
  where
    problem = Diagnostic loc Error
    place (Just sp) | spanFile sp == spanFile loc = " on line " ++ show (spanLine sp)
    place _ = ""

-- One edit in the same namespace. Adjacent transpositions count as one.
nearby :: String -> String -> Bool
nearby x y = ns == ns' && length a >= 3 && length b >= 3 && edit a b
  where
    (a,ns) = break (== '.') (reverse x)
    (b,ns') = break (== '.') (reverse y)
    edit (u:us) (v:vs)
      | u == v = edit us vs
      | otherwise = us == vs || us == v:vs || u:us == vs ||
          case (us,vs) of
            (i:is,j:js) -> i == v && j == u && is == js
            _ -> False
    edit us vs = length us + length vs == 1

sortDescription :: Sort -> String
sortDescription SInt = "an integer"
sortDescription SStr = "a string"
sortDescription SAtom = "an atom"
sortDescription SNum = "a number"
sortDescription SFloat = "a floating-point number"
sortDescription SChar = "a character"
sortDescription s = "a value of sort `" ++ showSort s ++ "`"

describeArgument :: Term -> String
describeArgument arg = case arg of
  StrLit s | length s <= 48, all isPrint s -> "the string `" ++ jsonString s ++ "`"
           | otherwise -> "a string"
  IntLit i -> "the integer `" ++ show i ++ "`"
  Atom a -> "the atom `" ++ a ++ "`"
  _ -> "an incompatible value"

arguments :: Term -> [Term]
arguments (Compound _ args) = args
arguments _ = []

-- Performance advice deliberately stays syntactic. It does not run a query,
-- choose a mode, or assume that a predicate's arguments are ground at entry.
-- In particular an unknown call invalidates the fresh-variable analysis.
goalSpan :: LocatedTopLevel -> Term -> SourceSpan
goalSpan item t = case [loc | (goalTerm, loc) <- locatedGoalSpans item, goalTerm == t] of
  [loc] -> loc
  _ -> locatedSpan item

variableName :: LocatedTopLevel -> VarId -> String
variableName item v = fromMaybe ("_G" ++ show v) (lookup v [(n, name) | (name, n) <- locatedNames item])

nonTailCalls :: PredKey -> [Term] -> [Term]
nonTailCalls key goals = concat (zipWith inspect (replicate (max 0 (length goals - 1)) False ++ [True]) goals)
  where
    inspect tailPosition t = case t of
      Compound "," [a, b] -> inspect False a ++ inspect tailPosition b
      Compound ";" [a, b] -> inspect tailPosition a ++ inspect tailPosition b
      Compound "->" [a, b] -> inspect False a ++ inspect tailPosition b
      Compound f [g] | f `elem` ["not", "once"] -> inspect False g
      Compound "findall" [_, g, _] -> inspect False g
      Compound "minimize" [_, g] -> inspect False g
      Compound "forall" [a, b] -> inspect False a ++ inspect False b
      Compound "call" [g] -> inspect tailPosition g
      Compound "call" (callee : extra) -> case callee of
        Atom f -> direct tailPosition t (f, length extra)
        Compound f as -> direct tailPosition t (f, length as + length extra)
        _ -> []
      Compound "phrase" [nt, _] -> case nt of
        Atom f -> direct tailPosition t (f, 2)
        Compound f as -> direct tailPosition t (f, length as + 2)
        _ -> []
      _ -> maybe [] (direct tailPosition t) (functorOf t)
    direct tailPosition t called = [t | not tailPosition, called == key]

transposeArguments :: Pred -> [[Term]]
transposeArguments p =
  [[arguments (clauseHead cl) !! i | cl <- IM.elems (predClauses p)] | i <- [0 .. snd (predKey p) - 1]]

sameHeadKey :: [Term] -> Bool
sameHeadKey [] = False
sameHeadKey (first : rest) = all ((== indexKey first) . indexKey) rest

straightConjunction :: Term -> [Term]
straightConjunction (Compound "," [a, b]) = straightConjunction a ++ straightConjunction b
straightConjunction t = [t]

labelArgument :: Term -> Maybe Term
labelArgument (Compound "label" [xs]) = Just xs
labelArgument (Compound "minimize" [_, Compound "label" [xs]]) = Just xs
labelArgument _ = Nothing

labeledVariables :: Subst -> Term -> [VarId]
labeledVariables s t = case labelArgument (deepWalk s t) of
  Nothing -> []
  Just list -> case unfoldCons (deepWalk s list) of
    (xs, Nothing) | all scalar xs -> nub (concatMap termVars xs)
    _ -> [] -- Open lists and ill-typed elements need runtime information.
  where
    scalar (Var _) = True
    scalar (IntLit _) = True
    scalar _ = False

isConstraint :: Term -> Bool
isConstraint (Compound f args) =
  globalConstraintArity f == Just (length args)
    || (f, length args) `elem`
         [("in", 2), ("int_eq", 2), ("fd_ne", 2), ("fd_le", 2), ("fd_lt", 2),
          ("fd_ge", 2), ("fd_gt", 2), ("neq", 2), ("reify", 2),
          ("clpz.sum", 2), ("clpz.element", 3), ("clpz.cumulative", 2)]
isConstraint _ = False

data LabelPrefix = LabelPrefix
  { prefixSubst :: Subst,
    prefixBounds :: IM.IntMap (Bool, Bool),
    prefixUncertain :: [VarId],
    prefixOpaque :: Bool,
    prefixReachable :: Bool
  }

emptyPrefix :: LabelPrefix
emptyPrefix = LabelPrefix IM.empty IM.empty [] False True

mergeBounds :: (Bool, Bool) -> (Bool, Bool) -> (Bool, Bool)
mergeBounds (lo, hi) (lo', hi') = (lo || lo', hi || hi')

normalizePrefix :: LabelPrefix -> LabelPrefix
normalizePrefix prefix = prefix
  { prefixBounds = IM.fromListWith mergeBounds
      [(w, bounds) | (v, bounds) <- IM.toList (prefixBounds prefix), Var w <- [walk s (Var v)]],
    prefixUncertain = nub (concatMap (termVars . deepWalk s . Var) (prefixUncertain prefix))
  }
  where s = prefixSubst prefix

definitelyUnbounded :: [VarId] -> LabelPrefix -> VarId -> Bool
definitelyUnbounded headVars prefix v =
  prefixReachable prefix && not (prefixOpaque prefix)
    && v `notElem` prefixUncertain prefix
    && v `notElem` concatMap (termVars . deepWalk (prefixSubst prefix) . Var) headVars
    && IM.findWithDefault (False, False) v (prefixBounds prefix) /= (True, True)

advancePrefix :: LabelPrefix -> Term -> LabelPrefix
advancePrefix prefix original
  | not (prefixReachable prefix) = prefix
  | otherwise = case deepWalk s original of
      Atom "true" -> prefix
      Atom "!" -> prefix
      Atom "fail" -> prefix {prefixReachable = False}
      Compound "unify" [a, b] -> bind a b
      Compound "is" [a, b@(IntLit _)] -> bind a b
      Compound "in" [targets, Compound "range" [lo, hi]]
        | Just lower <- finiteBound lo, Just upper <- finiteBound hi ->
            prefix {prefixBounds = foldr (\v -> IM.insertWith mergeBounds v (lower, upper))
              (prefixBounds prefix) (termVars targets)}
      t | isConstraint t -> prefix {prefixUncertain = nub (termVars t ++ prefixUncertain prefix)}
      _ -> prefix {prefixOpaque = True}
  where
    s = prefixSubst prefix
    bind a b
      | hasArithmetic a || hasArithmetic b = prefix {prefixOpaque = True}
      | otherwise = case unifyPlain s a b of
          Nothing -> prefix {prefixReachable = False}
          Just s' -> normalizePrefix (prefix {prefixSubst = s'})
    hasArithmetic (Compound f as) =
      (f `elem` ["neg", "abs"] && length as == 1)
        || (f `elem` filter (`notElem` ["neg", "abs"]) arithOps && length as == 2)
        || any hasArithmetic as
    hasArithmetic _ = False
    finiteBound (IntLit _) = Just True
    finiteBound (Atom "inf") = Just False
    finiteBound (Atom "sup") = Just False
    finiteBound _ = Nothing

variables :: Term -> [VarId]
variables (Var v) = [v]
variables (Compound _ args) = concatMap variables args
variables _ = []

-- Variables provide no evidence of a sort conflict. Constructor terms are
-- known to be incompatible with scalar sorts even if their fields are open.
definitelyWrong :: Sort -> Term -> Bool
definitelyWrong SAny _ = False
definitelyWrong SNone _ = False
definitelyWrong _ (Var _) = False
definitelyWrong s t@(Compound f _) | f `elem` arithOps =
  case evalArithSafe IM.empty t of
    Right (Just value) -> definitelyWrong s value
    _ -> False
definitelyWrong (SList s) (Compound "cons" [h, t]) = definitelyWrong s h || definitelyWrong (SList s) t
definitelyWrong (SList _) (Atom "nil") = False
definitelyWrong s t = not $ case (s, t) of
  (SInt, IntLit _) -> True
  (SFloat, FloatLit _) -> True
  (SNum, IntLit _) -> True
  (SNum, FloatLit _) -> True
  (SStr, StrLit _) -> True
  (SChar, CharLit _) -> True
  (SAtom, Atom _) -> True
  _ -> False

-- Intent: a file that will not load is reported the same way by every
-- command. `query`, `run` and the REPL print what `check` prints for it: the
-- place, the code, the sentence and the source line. The loader's own
-- sentence is the fallback when the checker has no error to show.
loadFailureReport :: FilePath -> String -> IO String
loadFailureReport path fallback = do
  found <- CE.try (checkFile path) :: IO (Either CE.SomeException [Diagnostic])
  let errors = [d | d <- either (const []) id found, diagnosticSeverity d == Error]
  snapshots <- mapM snapshot (nub (map (spanFile . diagnosticSpan) errors))
  pure $ case errors of
    [] -> fallback ++ "\n"
    _ -> concat [renderDiagnostic d ++ "\n" ++ (if '\n' `elem` diagnosticMessage d then "" else sourceFrame snapshots (diagnosticSpan d)) | d <- errors]
  where
    snapshot file = do
      text <- CE.try (readFile file >>= \src -> length src `seq` pure src) :: IO (Either CE.IOException String)
      pure (file, either (const []) lines text)

-- Editor columns count UTF-16 units. Keep tabs in the caret line and avoid
-- printing arbitrary control characters from the source on the terminal.
sourceFrame :: [(FilePath, [String])] -> SourceSpan -> String
sourceFrame snapshots loc = case lookup (spanFile loc) snapshots of
  Just rows | line:_ <- drop (spanLine loc - 1) rows, length line <= 240 ->
    let label = show (spanLine loc)
        before = takeUnits (spanColumn loc - 1) line
        width = if spanLine loc == spanEndLine loc
          then length (takeUnits (spanEndColumn loc - spanColumn loc) (drop (length before) line))
          else 1
        safe c = if isPrint c || c == '\t' then c else ' '
        indent c = if c == '\t' then c else ' '
     in "  " ++ label ++ " | " ++ map safe line ++ "\n"
        ++ replicate (length label + 2) ' ' ++ " | " ++ map indent before ++ replicate (max 1 width) '^' ++ "\n"
  _ -> ""
  where
    takeUnits n (c:cs) | n > 0 = c : takeUnits (n - if ord c > 0xffff then 2 else 1) cs
    takeUnits _ _ = []

renderDiagnostic :: Diagnostic -> String
renderDiagnostic d =
  let loc = diagnosticSpan d
   in spanFile loc ++ ":" ++ show (spanLine loc) ++ ":" ++ show (spanColumn loc)
        ++ ": " ++ severityText (diagnosticSeverity d) ++ " [" ++ diagnosticCode d ++ "]: " ++ diagnosticMessage d

severityText :: Severity -> String
severityText Error = "error"
severityText Warning = "warning"
severityText Information = "information"

-- | The @check --json@ report: diagnostics, and facts about each predicate.
reportJSON :: [Diagnostic] -> [PredicateFact] -> String
reportJSON ds facts =
  "{\"diagnostics\":" ++ diagnosticsJSON ds ++ ",\"predicates\":[" ++ intercalate "," (map fact facts) ++ "]}"
  where
    fact f =
      let loc = factSpan f
          (name, arity) = factKey f
       in "{\"file\":" ++ jsonString (spanFile loc)
            ++ ",\"name\":" ++ jsonString name
            ++ ",\"arity\":" ++ show arity
            ++ ",\"line\":" ++ show (max 0 (spanLine loc - 1))
            ++ ",\"recursion\":" ++ jsonString (verdictStatus (factVerdict f))
            ++ ",\"unsafeReason\":" ++ jsonString (factUnsafeReason f)
            ++ ",\"tabled\":" ++ (if factTabled f then "true" else "false")
            ++ ",\"verdict\":" ++ jsonString (renderVerdict (factVerdict f)) ++ "}"

diagnosticsJSON :: [Diagnostic] -> String
diagnosticsJSON ds = "[" ++ intercalate "," (map render ds) ++ "]"
  where
    render d =
      let loc = diagnosticSpan d
          pos l c = "{\"line\":" ++ show (max 0 (l - 1)) ++ ",\"character\":" ++ show (max 0 (c - 1)) ++ "}"
       in "{\"file\":" ++ jsonString (spanFile loc)
            ++ ",\"severity\":" ++ jsonString (severityText (diagnosticSeverity d))
            ++ ",\"code\":" ++ jsonString (diagnosticCode d)
            ++ ",\"message\":" ++ jsonString (diagnosticMessage d)
            ++ ",\"range\":{\"start\":" ++ pos (spanLine loc) (spanColumn loc)
            ++ ",\"end\":" ++ pos (spanEndLine loc) (spanEndColumn loc) ++ "}}"

jsonString :: String -> String
jsonString s = "\"" ++ concatMap escape s ++ "\""
  where
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape c | ord c < 32 = let h = showHex (ord c) "" in "\\u" ++ replicate (4 - length h) '0' ++ h
    escape c = [c]

stripExists :: Term -> Term
stripExists (Compound "^" [_,g]) = stripExists g
stripExists g = g
