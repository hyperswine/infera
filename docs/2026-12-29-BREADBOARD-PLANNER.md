# The breadboard planner, rewritten

29 December 2026. `examples/breadboard.infera` was a CLP(Z) placer with two
planners in one file. It is now one planner that searches by placing parts.
The old file is kept as `test/fixtures/breadboard_bnb.infera`, because the
solver's branch-and-bound tests and `test/bench.py` use it as a workload.

## What was wrong

Measured on this Mac with a 60 s limit, before the rewrite:

| Circuit | Plain planner (`report`, run by `main`) | Flexible planner (`report_flex`) |
|---|---|---|
| ring of 3 resistors | 0.14 s, 1 jumpered net | 0.18 s, 1 jumper |
| 2 resistors in parallel, nets reversed | 0.12 s, 1 jumpered net | 0.12 s, 0 jumpers |
| 2 diodes back to back | 0.12 s, 1 jumpered net | 0.12 s, 1 jumper |
| 6 resistors, two on the same nets | 8.5 s, 2 jumpered nets | 0.2 s, 0 jumpers |
| 6 resistors on one hub | 0.6 s, hub on 6 strips (5 wires) | no answer |
| bridge of 5 resistors | 2.3 s, 2 jumpered nets | no answer |
| 4 RC sections (8 parts) | no answer | no answer |
| chain of 8 resistors | 0.8 s, 0 jumpers | 16 s, 0 jumpers |

- The plain planner counted jumpered nets, not wires. A net marked as wired
  was left unconstrained and the score rewarded spreading parts, so the hub
  above landed on six strips.
- The plain planner fixed each part's row by its position in the list, so
  parts 1 and 6 collided.
- The flexible planner minimised over columns and then tried once to fit rows
  and jumper holes. When that one layout did not fit, the window failed. It
  also kept the first way of splitting a net into strips that had any
  solution, not the best one.
- Every part was two pins on neighbouring columns. A resistor does not bend
  that tightly, and there were no chips, no three-leg parts and no rails.
- A polarised part could not be "flipped". Turning a diode round moves its
  legs, not its connections, so that rule forbade a legal layout and cost a
  jumper for two diodes back to back.
- Proving that no layout exists with K jumpers was a full constraint search,
  repeated for four column windows.

A first attempt kept everything in CLP(Z): one model with a reified count of
strips per net and one `minimize Cost (label Vars)`. It was slower than the
old file (the bridge took 79 s). Equalities that hold only "unless a jumper is
used" give bounds propagation nothing to work with, and `label` picks the
smallest domain, which has no notion of which pins share a net.

## What it does now

- **Search.** Parts go in one at a time, chips first, then whichever part has
  the most pins on nets already on the board. A pin lands on a strip of its own
  net or opens a new strip, which costs a jumper if the net already has one.
  The search runs with a budget of jumpers raised from a lower bound, so the
  first placement found has the fewest. The width and then the summed lead
  span are found by halving between a lower bound and the placement in hand.
- **Rows are not searched.** Bodies are intervals of columns and jumper ends
  are single columns, so rows exist exactly when no column of a half is
  crossed more than five times. The search keeps to that count and rows are
  handed out left to right afterwards. The same argument gives the jumper
  wires: a tree over a net's strips exists exactly when each strip has a free
  hole and the free holes add up to at least twice the number of wires.
  This condition applies to a net split across two or more strips.
- **Footprints.** Two-lead parts span a range of columns by kind, three-leg
  parts sit in a row, and `dip8`, `dip14` and `dip16` straddle the gap.
- **Boards.** `mini170`, `half400` and `full830`. On a board with rails, the
  nets named by `rail` facts go on the rails and each of their strips gets a
  wire to its side's rail. Supply leads on other nets take a hole on a strip.
  On `mini170` all supplies use strip holes.
- **Occupied width.** If a rail net uses both sides, its bridge needs
  a free hole on each side. With A occupied rail holes above and B below,
  the window must have at least `1 + max(A, B)` columns. Each rail net
  has its own row, so these bounds combine by maximum. The search uses
  that bound even on the first feasible placement. The final bridge stays
  in the chosen window, using a common column if possible and otherwise
  two different columns.
- **Input.** `infera run examples/breadboard.infera FILE.cir [BOARD]` reads a
  SPICE-style netlist; a circuit name runs a built-in circuit.
- **Check.** `verify` rebuilds the nets from the holes and wires of the result
  and compares them with the netlist. Each component must appear exactly
  once with its declared kind, value and ordered pin nets. Each supply
  contributes one lead per non-rail terminal. Rail endpoints join the
  connectivity graph by physical side and rail identity. A wire label
  alone cannot establish a supply connection. Either endpoint order works.

For a diode such as `D1 a 0 redLED5mm`, a model containing `led` in any case
selects the one-column LED footprint. Component and supply references must
be unique after case folding. Repeated rail declarations for the same net
count once. Declaring more than two distinct rail nets produces
`too_many_rails` on all boards. The CLI exits 1 for these invalid inputs,
failed checks and infeasible placements.

## The same circuits afterwards

"Old footprints" is the new planner with every two-lead part forced onto
neighbouring columns, which is the old model. "Real footprints" is the file as
shipped (a resistor spans 3 to 5 columns).

| Circuit | Old footprints | Real footprints |
|---|---|---|
| ring of 3 resistors | 0.16 s, 1 jumper | 0.17 s, 1 jumper |
| 2 resistors in parallel, nets reversed | 0.16 s, 0 | 0.16 s, 0 |
| 2 diodes back to back | 0.18 s, 0 | 0.16 s, 0 |
| 6 resistors, two on the same nets | 0.17 s, 0 | 0.18 s, 0 |
| 6 resistors on one hub | 0.27 s, 2 | 0.28 s, 1 |
| bridge of 5 resistors | 0.26 s, 2 | 0.25 s, 1 |
| 4 RC sections (8 parts) | 5.5 s, 4 | 0.37 s, 1 |
| chain of 8 resistors | 0.18 s, 0 | 0.20 s, 0 |

Larger circuits, real footprints:

| Circuit | Board | Result | Time |
|---|---|---|---|
| 555 astable with an LED (chip + 6 parts) | `half400`, on rails | 8 wires, 7 columns | 0.35 s |
| the same without rails | `mini170` | 4 wires, 8 columns | 0.3 s |
| 555 driving a transistor and LED (chip + 8 parts) | `half400`, on rails | 8 wires, 9 columns | 1.9 s |
| common-emitter stage (transistor + 5 parts) | `mini170` | 0 wires, 7 columns | 0.15 s |
| 6 RC sections with a supply (12 parts) | `mini170` | 2 wires, 11 columns | 143 s |

Every result above passes `verify`.

## Tests

`test/BreadboardPlanTest.hs` (group `breadboard-plan`):

- 120 randomized circuits of up to three two-lead parts on five or seven
  columns, and 60 mixed circuits on four to six columns with an inline
  transistor or potentiometer, a capacitor or DIP8, and a supply with
  zero, one or both terminals assigned to rails.
- The independent Haskell search enumerates placements, ordinary jumper
  trees and pairs of free rail holes for bridges. Tests compare feasibility
  and the full (jumpers, columns, span) score. They also count the returned
  wires and measure the occupied width from all pin and jumper holes.
- Fixed cases cover DIP14 and DIP16, a staggered bridge, a bridge that
  needs another column, a board too small for it, and a bridge that used
  to land outside the reported width.
- Parser and verifier regressions cover LED detection, duplicate references,
  changed values, missing or extra leads, swapped and disconnected rails,
  wire ownership and rail declaration limits. Shipped circuits retain their
  expected scores and must pass verification.

The earlier groups `breadboard` and `parity-breadboard` now load the fixture.

## Limits

- The minimum is a minimum of this model. Rows next to the gap are kept for
  chips on any board that has one, parts lie along rows only, and a part
  cannot plug straight into a rail.
- The second and third goals are proved by searches that fail, and those are
  the slow ones: the 12-part ladder spends most of its 143 s proving that ten
  columns are not enough.
- Jumper length is not searched. Each strip is wired to the nearest strip
  with a free hole, after the placement is fixed.
- The reference is exhaustive over placements of the sampled small
  circuits. Larger circuits and arbitrary netlists are outside this check.
- Text is the default output. The SVG view below is experimental. There is no build order.

## Physical placement and split rails

Run `infera run examples/breadboard.infera magnet full60 f_top`. The single
argument `magnet` also selects full60, with the default a_top view. The
earlier optimality claims apply to the strip model on mini170, half400 and
full830. Those boards do not check package clearance.

- `full60` has two independent rail segments per net on each long side,
  columns 1–30 and 31–60. The drawing marks the break with `|`. The a-side
  is next to row a in either view. The j-side is next to row j.
- `full60solid` has a continuous rail per net on each side. Check continuity
  on the actual board before selecting a profile. Both profiles assume one
  rail socket per column. Grouped or missing sockets need a different model.
- The router taps each used strip and links the occupied rail segments
  with a tree of jumpers. A supply connects to a spare socket on a tapped
  segment. The planner does not allocate the supply's exact rail socket.
  Verification rebuilds the graph using the side, rail name and segment of
  each endpoint. A missing bridge can therefore split a net.

The physical planner uses first fit in rows e and f, then tries to share
existing strips with external leads. It routes through the remaining clear
holes. A failed search is inconclusive. A successful layout can use more
jumpers than a hand layout. The width statistic counts the occupied socket
range. The checker also tests the outer edges of the bodies.

The package table gives half dimensions in hundredths of a millimetre.
The board pitch is 2.54 mm with three pitches between e and f. Boxes are
centred on the pin extremes, include the lead run and must fit within half
a pitch of the end columns and one pitch beyond rows a and j. Allow 0.5 mm
between boxes and around 1.2 mm jumper ends. Wire paths above the board,
height, heat, current capacity and actual device pinouts are outside the
model.

| Magnet part | Assumed body in mm | Lead spacing in the plan |
| --- | --- | --- |
| C1 and C2 | 13 × 13 | 5.08 mm |
| C3 | 16 × 16 | 5.08 mm |
| Q1 | 10.6 × 5.2 | 2.54 mm |
| U1 | 5.2 × 4.5 | 2.54 mm |
| R1, value string 100R 2W | 16 × 6 | 20.32 mm |
| R4, value string 150R | 11 × 4.5 | 15.24 mm |

These are estimates. Check the actual parts and adjust `package` or the
kind and value overrides in `profile` before building. The two resistor
overrides apply to any matching value string.

The original layout placed C1 and C2 one pitch apart. With the assumptions
above the new centres are 15.24 mm apart. The 15 parts use columns 1–38
and 22 jumpers on full60, including a j-side GND link from 29 to 31.
The solid version needs 21 jumpers. Both pass geometry and connectivity.

## Experimental SVG view

Append `--svg` to a circuit or netlist invocation and redirect standard output
to a file. The short form selects full60 and a_top. A board without an
explicit view also uses a_top.

```sh
infera run examples/breadboard.infera magnet full60 f_top --svg > magnet.svg
infera run examples/breadboard.infera ne555 --svg > timer.svg
```

Open the SVG in a browser. Hover over a part for its value, pin numbers,
nets and holes. Hover over a jumper for its number and endpoints. The
jumper numbers agree with the text report for the same board and view.
The breaks in the coloured rail lines indicate separate segments.

The renderer uses the checked placement and draws one pitch as 30 SVG units.
Package silhouettes, resistor decoration and wire curves are illustrative.
Use the pin list to establish orientation. Wire crossings do not imply a
connection. Some wires pass behind bodies in the drawing. A strip-model
board can show overlapping packages because it only checks hole usage and
connectivity. On a failed plan the command sends diagnostics to standard
error and exits without emitting an SVG.
