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
- Output is text. There is no drawing file and no build order.
