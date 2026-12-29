{-# LANGUAGE OverloadedStrings #-}

-- Acceptance for examples/breadboard.infera, the breadboard planner.
--
-- Three independent views of it:
--   * an exhaustive Haskell search over every placement of up to three
--     two-lead parts on a five- or seven-column board, whose best (jumpers, columns,
--     span) the planner must equal;
--   * hand-written layouts with one deliberate fault each, which the
--     planner's own `verify` must name;
--   * the shipped circuits, whose results must pass `verify` and keep the
--     figures recorded here.
-- The reference shares no code with the planner: it does not place parts one
-- at a time, has no jumper budget and decides jumper trees by listing them.
module BreadboardPlanTest (breadboardPlanGroup) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.List (intercalate, nub, subsequences)
import Hedgehog hiding (Var)
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import Infera
import System.Timeout (timeout)

-- The shipped planner plus two small boards for the exhaustive comparison.
loadPlanner :: PropertyT IO Program
loadPlanner = do
  source <- evalIO (readFile "examples/breadboard.infera")
  -- loadProgramText brings in the standard library, which the planner uses.
  evalEither (loadProgramText (source ++ "\nboard tiny5 5 norails.\nboard tiny7 7 norails.\n"))

solve :: Program -> String -> PropertyT IO QuerySummary
solve prog text = do
  annotate text
  query <- evalEither (parseQuery text)
  let result = solveAll prog query
  completed <- evalIO (timeout 60000000 (evaluate (length (show result))))
  case completed of
    Nothing -> annotate "Planner query exceeded 60 seconds" >> failure
    Just _ -> success
  summaryErrors result === []
  summaryExhausted result === False
  pure result

binding :: String -> Answer -> PropertyT IO Term
binding name answer = maybe (annotateShow answer >> failure) pure (lookup name (answerBindings answer))

integer :: Term -> PropertyT IO Integer
integer (IntLit n) = pure n
integer other = annotateShow other >> failure

asList :: Term -> PropertyT IO [Term]
asList term = case unfoldCons term of
  (values, Nothing) -> pure values
  _ -> annotateShow term >> failure

oneAnswer :: QuerySummary -> PropertyT IO Answer
oneAnswer result = case summaryAnswers result of
  [answer] -> pure answer
  other -> annotateShow other >> failure

-- ─── Exhaustive reference ────────────────────────────────────────────────────

-- A two-lead part: its kind and the nets of its two pins.
data Part = Part Char Int Int deriving (Show)

-- A position: half, column of pin 1, column of pin 2.
type Spot = (Int, Int, Int)

spanRange :: Char -> (Int, Int)
spanRange 'c' = (1, 3)
spanRange _ = (3, 5)

spots :: Int -> Part -> [Spot]
spots cols (Part kind _ _) =
  [(h, a, b) | h <- [0, 1], a <- [1 .. cols], b <- [1 .. cols],
               let d = abs (a - b), d >= lo, d <= hi]
  where (lo, hi) = spanRange kind

-- Every tree on the given strips, as edge lists.
trees :: [(Int, Int)] -> [[((Int, Int), (Int, Int))]]
trees strips =
  [es | es <- subsequences pairs, length es == length strips - 1, joined es]
  where
    pairs = [(a, b) | (i, a) <- zip [0 :: Int ..] strips, b <- drop (i + 1) strips]
    joined es = length (grow (take 1 strips) es) == length strips
    grow seen es =
      let next = nub (seen ++ [y | (x, y) <- es, x `elem` seen] ++ [x | (x, y) <- es, y `elem` seen])
       in if length next == length seen then seen else grow next es

-- (jumpers, columns, span) of one complete layout, or Nothing if it is not a
-- layout: two nets on a strip, or no room for the jumper ends.
value :: [(Part, Spot)] -> Maybe (Int, Int, Int)
value placed
  | shorted = Nothing
  | not (all netFits nets) = Nothing
  | otherwise = Just (sum [length (stripsOf n) - 1 | n <- nets], width, spans)
  where
    pins = concat [[(a, (h, ca)), (b, (h, cb))] | (Part _ a b, (h, ca, cb)) <- placed]
    nets = nub (map fst pins)
    shorted = or [n /= m | (n, s) <- pins, (m, t) <- pins, s == t]
    stripsOf n = nub [s | (m, s) <- pins, m == n]
    -- A body takes one hole of every strip it passes over, its own included.
    crossing (h, c) = length [() | (_, (h', a, b)) <- placed, h' == h, min a b <= c, c <= max a b]
    free s = 5 - crossing s
    netFits n = case stripsOf n of
      [_] -> True
      strips -> any (\es -> all (\s -> length [() | (x, y) <- es, x == s || y == s] <= free s) strips)
                    (trees strips)
    columns = concat [[a, b] | (_, (_, a, b)) <- placed]
    width = maximum columns - minimum columns + 1
    spans = sum [abs (a - b) | (_, (_, a, b)) <- placed]

reference :: Int -> [Part] -> Maybe (Int, Int, Int)
reference cols parts = case [v | combo <- mapM (spots cols) parts, Just v <- [value (zip parts combo)]] of
  [] -> Nothing
  values -> Just (minimum values)

renderParts :: [Part] -> String
renderParts parts = "[" ++ intercalate ", " (zipWith one [0 :: Int ..] parts) ++ "]"
  where
    one i (Part kind a b) = unwords
      ["pt", "p" ++ show i, [kind], "\"1k\"", "[n" ++ show a ++ ", n" ++ show b ++ "]"]

prop_matches_exhaustive_search :: Property
prop_matches_exhaustive_search = withTests 120 $ property $ do
  -- Random parts seldom need a jumper, so every third case is a ring of three,
  -- which does whenever its parts are too long to close it.
  let anyPart = do
        kind <- Gen.element ['r', 'c']
        a <- Gen.int (Range.linear 0 2)
        b <- Gen.filter (/= a) (Gen.int (Range.linear 0 2))
        pure (Part kind a b)
      ring = do
        kinds <- Gen.list (Range.singleton 3) (Gen.frequency [(3, pure 'r'), (1, pure 'c')])
        pure (zipWith3 Part kinds [0, 1, 2] [1, 2, 0])
  parts <- forAll $ Gen.frequency [(2, Gen.list (Range.linear 1 3) anyPart), (1, ring)]
  -- Two board widths: on five columns a resistor has few places to go.
  cols <- forAll (Gen.element [5, 7 :: Int])
  prog <- loadPlanner
  result <- solve prog ("planned tiny" ++ show cols ++ " " ++ renderParts parts ++ " [] [] Result Problems?")
  answer <- oneAnswer result
  problems <- binding "Problems" answer >>= asList
  planned <- binding "Result" answer
  case (reference cols parts, planned) of
    (Just (k, w, s), Compound "plan" [_, Compound "stats" [IntLit k', IntLit w', IntLit s'], _, _]) -> do
      classify "needs a jumper" (k > 0)
      (k', w', s') === (fromIntegral k, fromIntegral w, fromIntegral s)
      problems === []
    (Nothing, Compound "noplan" _) -> success
    other -> annotateShow other >> failure

-- ─── The checker names each kind of fault ────────────────────────────────────

faultParts :: String
faultParts = "[pt r1 r \"1k\" [a, b], pt r2 r \"1k\" [b, c]]"

r1Good, r2Good :: String
r1Good = "placed r1 r \"1k\" [pin a (h 0 3 1), pin b (h 0 6 1)]"
r2Good = "placed r2 r \"1k\" [pin b (h 0 6 2), pin c (h 0 9 2)]"

-- (what is wrong, placed parts, wires, the problem expected; "" for none)
faults :: [(String, [String], [String], String)]
faults =
  [ ("a sound layout", [r1Good, r2Good], [], "")
  , ("net c on net a's strip", [r1Good, "placed r2 r \"1k\" [pin b (h 0 6 2), pin c (h 0 3 2)]"], [], "short")
  , ("net b on two strips", [r1Good, "placed r2 r \"1k\" [pin b (h 0 7 2), pin c (h 0 10 2)]"], [], "net_split")
  , ("the same, joined by a wire", [r1Good, "placed r2 r \"1k\" [pin b (h 0 7 2), pin c (h 0 10 2)]"],
     ["wire b (h 0 6 3) (h 0 7 3)"], "")
  , ("a wire in a part's hole", [r1Good, r2Good], ["wire b (h 0 6 1) (h 0 6 3)"], "hole_used_twice")
  , ("a resistor bent to two columns", ["placed r1 r \"1k\" [pin a (h 0 4 1), pin b (h 0 6 1)]", r2Good], [], "bad_footprint")
  , ("a wire end under a body", [r1Good, r2Good], ["wire a (h 0 3 3) (h 0 4 1)"], "under_body")
  , ("a pin beyond the last column", [r1Good, "placed r2 r \"1k\" [pin b (h 0 6 2), pin c (h 0 18 2)]"], [], "off_board")
  , ("a part left out", [r1Good], [], "missing")
  , ("a wire joining two nets", [r1Good, r2Good], ["wire a (h 0 3 3) (h 0 9 3)"], "short")
  ]

prop_checker_names_faults :: Property
prop_checker_names_faults = withTests 1 $ property $ do
  prog <- loadPlanner
  forM_ faults $ \(what, placed, wires, expected) -> do
    annotate what
    let list xs = "[" ++ intercalate ", " xs ++ "]"
    result <- solve prog ("verify mini170 " ++ faultParts ++ " [] [] " ++ list placed ++ " " ++ list wires ++ " Problems?")
    problems <- oneAnswer result >>= binding "Problems" >>= asList
    let names = [name | Compound name _ <- problems]
    if null expected then problems === [] else assert (expected `elem` names)

-- ─── Shipped circuits ────────────────────────────────────────────────────────

shipped :: [(String, String, (Integer, Integer, Integer))]
shipped =
  [ ("rc", "mini170", (0, 4, 4)), ("div", "mini170", (0, 5, 10)), ("tri", "mini170", (1, 5, 10))
  , ("anti_diode", "mini170", (0, 4, 6)), ("star6", "mini170", (1, 6, 24))
  , ("bridge", "mini170", (1, 7, 21)), ("ladder", "mini170", (1, 8, 18))
  , ("amp", "mini170", (0, 7, 16)), ("amp", "half400", (2, 7, 16))
  , ("ne555", "half400", (8, 7, 14)), ("ne555", "mini170", (4, 8, 14)) ]

prop_shipped_circuits :: Property
prop_shipped_circuits = withTests 1 $ property $ do
  prog <- loadPlanner
  forM_ shipped $ \(name, board, figures) -> do
    result <- solve prog ("circuit " ++ name ++ " Parts Sources Rails, planned " ++ board ++
      " Parts Sources Rails (plan _ (stats K W S) _ _) Problems?")
    answer <- oneAnswer result
    k <- binding "K" answer >>= integer
    w <- binding "W" answer >>= integer
    s <- binding "S" answer >>= integer
    problems <- binding "Problems" answer >>= asList
    (k, w, s) === figures
    problems === []
  -- The report is text: it must render for a plan with rails and a chip.
  rendered <- solve prog ("circuit ne555 Ps Ss Rs, planned half400 Ps Ss Rs R Pr, " ++
    "phrase (report ne555 half400 Ps Ss Rs R Pr) Cs, str_chars S Cs?")
  answer <- oneAnswer rendered
  text <- binding "S" answer
  case text of
    StrLit t -> assert (length (lines t) > 30)
    other -> annotateShow other >> failure

breadboardPlanGroup :: Group
breadboardPlanGroup = Group "Breadboard planner"
  [("optimum vs exhaustive placement of small circuits", prop_matches_exhaustive_search),
   ("the checker names deliberate faults", prop_checker_names_faults),
   ("shipped circuits: figures and netlist check", prop_shipped_circuits)]
