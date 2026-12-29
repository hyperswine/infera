{-# LANGUAGE OverloadedStrings #-}

-- Acceptance for examples/breadboard.infera, the breadboard planner.
--
-- Three independent views of it:
--   * an exhaustive Haskell search over placements on small boards,
--     including mixed footprints, supply leads and power rails;
--   * hand-written layouts with one deliberate fault each, which the
--     planner's own `verify` must name;
--   * the shipped circuits, whose results must pass `verify` and keep the
--     figures recorded here.
-- The reference shares no code with the planner: it does not place parts one
-- at a time, has no jumper budget and decides jumper trees by listing them.
module BreadboardPlanTest (breadboardPlanGroup) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, nub, subsequences)
import Hedgehog hiding (Var)
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import Infera
import System.Timeout (timeout)

-- Small boards with and without rails for the exhaustive comparison.
loadPlanner :: PropertyT IO Program
loadPlanner = do
  source <- evalIO (readFile "examples/breadboard.infera")
  -- loadProgramText brings in the standard library, which the planner uses.
  let boards = unlines ["board " ++ name ++ show c ++ " " ++ show c ++ " " ++ flag ++ "."
                       | c <- [4..8 :: Int], (name,flag) <- [("tiny","norails"),("powered","rails")]]
  evalEither (loadProgramText (source ++ "\n" ++ boards))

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

-- A compact description shared by the renderer and the exhaustive oracle.
-- Supply ends on a rail are external. Other ends are single-hole parts.
data Part = Part Char Int Int | Inline Int [Int] | Dip [Int] | Lead Int
  deriving (Show)

type Strip = (Int, Int) -- half, column
type Score = (Int, Int, Int)
data Spot = Spot
  { connections :: [(Int, Strip)]
  , body :: [Strip]            -- ordinary rows occupied, including between pins
  , chipColumns :: [Int]      -- reserved gap rows occupied by this DIP
  , leadSpan :: Int
  }

spots :: Int -> Part -> [Spot]
spots cols (Dip ns) =
  [ Spot (zip ns pins) [] cs 0
  | start <- [1 .. cols - half + 1]
  , let cs = [start .. start + half - 1]
        around = [(1,c) | c <- cs] ++ [(0,c) | c <- reverse cs]
  , pins <- [around, drop half around ++ take half around] ]
  where half = length ns `div` 2
spots cols part =
  [ Spot (zip ns [(h,c) | c <- cs]) [(h,c) | c <- [minimum cs .. maximum cs]] [] cost
  | h <- [0,1], (ns,cs,cost) <- rows part ]
  where
    rows (Part kind a b) =
      [ ([a,b],[x,y],d) | x <- [1..cols], y <- [1..cols], let d = abs (x-y)
                        , d `elem` (if kind == 'c' then [1..3] else [3..5]) ]
    rows (Inline pitch ns) =
      [(ns,[x,x+step,x+2*step],0) | x <- [1..cols], step <- [pitch,-pitch]
                                 , x+2*step >= 1, x+2*step <= cols]
    rows (Lead n) = [([n],[x],0) | x <- [1..cols]]
    rows (Dip _) = []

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

-- Enumerate bridge endpoint pairs, including staggered rail holes. The
-- occupied width is measured on the finished layout, independently of how
-- the planner bounds it. The generators keep ordinary net trees small.
scores :: Int -> [Int] -> [Spot] -> [Score]
scores cols rails layout
  | nub chips /= chips || shorted || any ((< 0) . free) bodies = []
  | otherwise =
      [(sum (map fst links), maximum used - minimum used + 1, sum (map leadSpan layout))
      | links <- mapM wiring nets, let used = columns ++ concatMap snd links]
  where
    chips = concatMap chipColumns layout
    bodies = concatMap body layout
    pins = concatMap connections layout
    nets = nub (map fst pins)
    columns = [c | (_,(_,c)) <- pins]
    shorted = or [n /= m | (n, s) <- pins, (m, t) <- pins, s == t]
    free s = (if null chips then 5 else 4) - length (filter (== s) bodies)
    wiring n
      | n `elem` rails =
          let side h = [c | (i,c) <- strips, i == h]
              spare h = [c | c <- [1..cols], c `notElem` side h]
              bridges = if null (side 0) || null (side 1) then [[]]
                        else [[x,y] | x <- spare 0, y <- spare 1]
          in [(length strips + fromEnum (not (null ends)),ends)
             | all ((>= 1) . free) strips, ends <- bridges]
      | any fits (trees strips) = [(length strips - 1,[])]
      | otherwise = []
      where
        strips = nub [s | (m,s) <- pins, m == n]
        fits edges = all (\s -> length [() | (a,b) <- edges, s == a || s == b] <= free s) strips

reference :: Int -> [Part] -> [(Int,Int)] -> [Int] -> Maybe Score
reference cols parts sources rails =
  case concatMap (scores cols rails) (mapM (spots cols) (parts ++ leads)) of
    [] -> Nothing
    values -> Just (minimum values)
  where leads = [Lead n | (a,b) <- sources, n <- [a,b], n `notElem` rails]

listOf :: [String] -> String
listOf xs = "[" ++ intercalate ", " xs ++ "]"

net :: Int -> String
net n = "n" ++ show n

renderParts :: [Part] -> String
renderParts = listOf . zipWith one [0 :: Int ..]
  where
    one i part = unwords ["pt", "p" ++ show i, kind, "\"1k\"", listOf (map net ns)]
      where
        (kind,ns) = case part of
          Part k a b -> ([k], [a,b])
          Inline pitch pins -> (if pitch == 1 then "q" else "pot", pins)
          Dip pins -> ("dip" ++ show (length pins), pins)
          Lead n -> ("lead",[n])

compareLayout :: Program -> Int -> [Part] -> [(Int,Int)] -> [Int] -> PropertyT IO ()
compareLayout prog cols parts supplies rails = do
  let board = (if null rails then "tiny" else "powered") ++ show cols
      sources = listOf [unwords ["src", "v" ++ show i, "v", "\"5\"", net a, net b]
                       | (i,(a,b)) <- zip [1::Int ..] supplies]
  result <- solve prog (unwords ["planned",board,renderParts parts,sources,listOf (map net rails),"Result Problems?"])
  answer <- oneAnswer result
  problems <- binding "Problems" answer >>= asList
  planned <- binding "Result" answer
  case (reference cols parts supplies rails, planned) of
    (Just (k,w,s), Compound "plan" [_, Compound "stats" [IntLit k',IntLit w',IntLit s'], ps, ws]) -> do
      (k',w',s') === (fromIntegral k,fromIntegral w,fromIntegral s)
      problems === []
      -- Check the returned holes too. A correct score can hide an outlying wire.
      wires <- asList ws
      length wires === k
      placed <- asList ps
      let holes = [hole | Compound "placed" [_,_,_,pins] <- placed
                        , Compound "pin" [_,hole] <- fst (unfoldCons pins)]
               ++ [hole | Compound "wire" [_,a,b] <- wires, hole <- [a,b]]
          column (Compound "h" [_,IntLit c,_]) = pure c
          column (Compound "rl" [_,_,IntLit c]) = pure c
          column other = annotateShow other >> failure
      used <- mapM column holes
      assert (not (null used))
      maximum used - minimum used + 1 === w'
    (Nothing, Compound "noplan" _) -> success
    other -> annotateShow other >> failure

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
  compareLayout prog cols parts [] []

-- Exhaust both rotations, all translations, the supply holes and the
-- available bridge holes for each generated netlist.
prop_mixed :: Property
prop_mixed = withTests 60 $ property $ do
  prog <- loadPlanner
  cols <- forAll (Gen.element [4,5,6])
  pitch <- forAll (Gen.element [1,2])
  ns <- forAll (Gen.shuffle [0,1,2,3])
  let inline = Inline pitch (take 3 ns)
  chip <- forAll (Gen.element [True,False])
  pins <- forAll (Gen.shuffle [0,1,2,3,0,1,4,5])
  rails <- forAll (Gen.element [[],[0],[0,1]])
  let parts = if chip then [Dip pins, inline] else [inline,Part 'c' 0 1]
  cover 20 "DIP" chip
  cover 20 "pot" (pitch == 2)
  cover 10 "rail and strip supply" (rails == [0])
  compareLayout prog cols parts [(0,1)] rails

prop_bridge_limits :: Property
prop_bridge_limits = withTests 1 $ property $ do
  prog <- loadPlanner
  -- Staggered bridge only, no room for a bridge, and one spare column.
  compareLayout prog 4 [Dip [0,0,1,2,0,0,3,4]] [(0,1)] [0]
  forM_ [4,5] $ \cols -> compareLayout prog cols [Dip [0,0,0,0,0,1,2,3]] [] [0]
  forM_ [7,8] $ \cols ->
    compareLayout prog cols [Dip ([0..2*cols-2] ++ [0])] [(0,1)] [0,1]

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

-- File-reader regressions exercise netlist through planning. A pattern in
-- the goal checks both the selected footprint and the resulting cost.
prop_review :: Property
prop_review = withTests 1 $ property $ do
  prog <- loadPlanner
  let expect goal = do
        _ <- solve prog (goal ++ "?") >>= oneAnswer
        success
      checkLayout parts sources rails placed wires expected = do
        let goal = unwords ["verify half400",parts,sources,rails,listOf placed,listOf wires,"Problems?"]
        problems <- solve prog goal >>= oneAnswer >>= binding "Problems" >>= asList
        if null expected then problems === [] else
          forM_ expected $ \name -> assert (name `elem` [n | Compound n _ <- problems])
      part = "[pt r1 r \"1k\" [a,b]]"
      supply = "[src v1 v \"5\" a b]"
      top = "wire a (h 0 3 2) (rl 0 a 3)"
      bottom = "wire b (h 0 6 2) (rl 0 b 6)"
      lead = "placed v1 lead \"5\" [pin a (h 0 3 2)]"
      sourceB = "placed v1 lead \"5\" [pin b (h 0 6 2)]"
  checkLayout part supply "[a,b]" [r1Good] [top,bottom] []
  checkLayout part supply "[a,b]" [r1Good]
    ["wire a (h 0 6 2) (rl 0 a 6)", "wire b (h 0 3 2) (rl 0 b 3)"]
    ["short","source_unconnected","wrong_wire"]
  checkLayout part supply "[a,b]" [r1Good] ["wire a (rl 0 a 3) (h 0 3 2)",bottom] []
  checkLayout part supply "[a,b]" [r1Good] [top,"wire b (h 1 6 2) (rl 1 b 6)"]
    ["net_split","source_unconnected"]
  checkLayout part "[]" "[a]" [r1Good] [] ["rail_unconnected"]
  checkLayout part "[]" "[]" [r1Good,"placed r1 r \"1k\" [pin a (h 0 3 2),pin b (h 0 6 2)]"] [] ["duplicate_part"]
  checkLayout part "[]" "[]" ["placed r1 r \"2k\" [pin a (h 0 3 1),pin b (h 0 6 1)]"] [] ["missing"]
  checkLayout part "[]" "[]" [r1Good,lead] [] ["bad_lead"]
  checkLayout part supply "[]" [r1Good,lead,sourceB] [] []
  checkLayout part supply "[]" [r1Good,lead,sourceB,"placed v1 lead \"5\" [pin a (h 0 3 3)]"] [] ["lead_count"]
  checkLayout part supply "[]" [r1Good,lead] [] ["lead_count","source_unconnected"]
  expect "netlist [\"R1 a b 1k\",\"r1 a b 2k\"] P S R, planned mini170 P S R (invalid (duplicate_reference r1)) [duplicate_reference r1]"
  expect "netlist [\"D1 a 0 RedLED5mm\"] [pt d1 led V [a,gnd]] [] [], planned mini170 [pt d1 led V [a,gnd]] [] [] (plan _ (stats 0 2 1) _ _) []"
  expect "netlist [\"D1 a b 1N4148\"] [pt d1 d _ [a,b]] [] []"
  expect "netlist [\"R1 a b 1k\",\".rail a b\",\".rail c\"] P S R, planned half400 P S R (invalid too_many_rails) [too_many_rails]"
  expect "planned mini170 [pt r1 r \"1k\" [a,b]] [] [a,b,c] (invalid too_many_rails) [too_many_rails]"
  expect "planned half400 [pt r1 r \"1k\" [a,b]] [] [a,b,a] (plan _ (stats 2 4 3) _ _) []"
  -- Pin 4 and pin 5 share the rightmost column. The former bridge at
  -- column 18 extended a 14..17 placement by one column.
  compareLayout prog 5 [Dip [1,2,3,0,0,4,5,6]] [] [0]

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

prop_physical :: Property
prop_physical = withTests 1 $ property $ do
  prog <- loadPlanner
  let expect goal = do
        _ <- solve prog ("once (" ++ goal ++ ")?") >>= oneAnswer
        success
      cans row col end = "verify full60 [pt c1 bigcap v [p,g],pt c2 bigcap v [p,g]] [] [] " ++
        "[placed c1 bigcap v [pin p (h 0 25 2),pin g (h 0 27 2)]," ++
        "placed c2 bigcap v [pin p (h 0 " ++ col ++ " " ++ row ++ "),pin g (h 0 " ++ end ++ " " ++ row ++ ")]] [] Issues"
      rail boardName link = "verify " ++ boardName ++ " [pt a term x [g],pt b term x [g]] [] [g] " ++
        "[placed a term x [pin g (h 0 29 5)],placed b term x [pin g (h 0 32 5)]] " ++
        "[wire g (h 0 29 1) (rl 0 g 29),wire g (h 0 32 1) (rl 0 g 32)" ++ link ++ "] "
  -- The screenshot's two cans passed the strip-only checker.
  expect (cans "3" "25" "27" ++ ", member (body_collision c1 c2) Issues")
  expect "verify full60 [pt c bigcap v [p,g]] [] [] [placed c bigcap v [pin p (h 0 3 5),pin g (h 0 1 5)]] [] [body_overhang c]"
  expect ("verify full60 [pt c bigcap v [p,g]] [] [] [placed c bigcap v [pin p (h 0 12 5),pin g (h 0 10 5)]] " ++
          "[wire p (h 0 12 4) (h 0 12 1)] [jumper_clearance c (h 0 12 4)]")
  expect "clash (box a 0 0 650 650) (box b 1349 0 650 650), not (clash (box a 0 0 650 650) (box b 1350 0 650 650))"
  expect (rail "full60" "" ++ "[net_split g]")
  expect (rail "full60" ",wire g (rl 0 g 30) (rl 0 g 31)" ++ "[]")
  expect (rail "full60solid" "" ++ "[]")
  expect ("circuit magnet P S R, planned full60 P S R (plan full60 (stats 22 38 32) _ W) [], " ++
          "member (wire gnd (rl 1 gnd L) (rl 1 gnd H)) W, L <= 30, H > 30")
  expect "circuit magnet P S R, planned full60solid P S R (plan full60solid (stats 21 38 32) _ _) []"
  expect "circuit ne555 P S R, planned full60 P S R (plan full60 _ _ _) []"

prop_svg :: Property
prop_svg = withTests 1 $ property $ do
  prog <- loadPlanner
  forM_ [("a_top","260"), ("f_top","590")] $ \(view,y) -> do
    result <- solve prog ("circuit magnet P S R, planned full60 P S R Plan [], " ++
      "phrase (svg_view " ++ view ++ " \"A&B<1>\" full60 R Plan) Cs, str_chars Image Cs?")
    answer <- oneAnswer result
    output <- binding "Image" answer
    case output of
      StrLit svg -> do
        assert ("<svg " `isPrefixOf` svg && "</svg>\n" `isSuffixOf` svg)
        assert ("A&amp;B&lt;1&gt;" `isInfixOf` svg)
        assert ("split after 30" `isInfixOf` svg)
        assert ("w18  GND  GND rail (j-side) 29 to GND rail (j-side) 31" `isInfixOf` svg)
        assert (("cx='120' cy='" ++ y ++ "'") `isInfixOf` svg)
        length (filter (isInfixOf "<g class='wire' ") (lines svg)) === 22
        length (filter (isInfixOf "<g class='part'>") (lines svg)) === 15
      other -> annotateShow other >> failure

breadboardPlanGroup :: Group
breadboardPlanGroup = Group "Breadboard planner"
  [("SVG orientations, escaping, wires and components", prop_svg),
   ("physical packages, clearance and split rails", prop_physical),
   ("optimum vs exhaustive placement of small circuits", prop_matches_exhaustive_search),
   ("mixed boards vs exhaustive placement", prop_mixed),
   ("bridge capacity and larger chips", prop_bridge_limits),
   ("parser, identity, supply connectivity and bridge regressions", prop_review),
   ("the checker names deliberate faults", prop_checker_names_faults),
   ("shipped circuits: figures and netlist check", prop_shipped_circuits)]
