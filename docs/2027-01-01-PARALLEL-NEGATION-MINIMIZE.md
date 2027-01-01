# Negations and minimizes use the other cores

1 January 2027. Branch `divide-negation`.

[PARALLEL-FINDALL](2026-12-31-PARALLEL-FINDALL.md) gave parts of a long
`findall` or count to idle cores. A negation, a `forall` and a `minimize`
ran on one core, and so did every choice inside them unless a `findall`
came in between. They are divided now, by the same machinery and with the
same rule: the outcome is that of a search on one core.

## Negation and `forall`

`not G` asks whether `G` has a solution, and `forall C A` is
`not (C, not A)`. A negation now owns the parts that are given away of its
search, as a count does. Three things are different.

**The first solution ends it.** A part that finds a solution stops, and
stops everything that it gave away itself. The search that fetches results
takes them in order, as before, and stops fetching at the first part that
has a solution: the later parts are told that nobody wants them. Without
this a later part that never ends would be waited for, which one core never
gets to. A solution that the negation's own search finds ends the parts it
gave away in the same way.

**Faults count only if there is no solution.** On one core a fault inside a
negation is kept until the negation ends, and dropped if a solution was
found. So it does not matter which part a fault or a solution comes from:
with any solution the negation fails, and without one the faults of all
parts are raised in order.

**Not while a table is completed.** A negation that succeeds inside a table
says which unfinished tables it read up to its first solution. That is only
known in order, so such a negation stays on one core, as do all negations
in a share that was given away above a table.

## `minimize`

`minimize Cost Goal` without constraints tries every solution of `Goal`
and keeps the first of the cheapest ones. Each part of the search can find
its own best solution, and the first of the cheapest of those, in order, is
the answer.

At entry the engine collects the unbound variables reachable from
`Cost` and `Goal`, including those inside structures. It visits each
structure once. An entry variable has the same position in the list in
every share, even if collection has moved the cells.

For an unconstrained solution, both the owner and the workers save only
changed bindings and the dynamic facts. A local winner also retains its
table snapshot. Repeated edges to the same structure refer to one saved
node. The owner recreates fresh variables in order of their original
addresses before rebuilding the structures. Otherwise the order in which
the variables occur in the output or on the trail could change what
`compare` and `msort` see. The addresses are ordering keys within the
snapshot and are never dereferenced after backtracking. Constrained
winners still use the local trail and constraint-store restoration path.

The first of equals wins because results are fetched in order, as for a
`findall`: when the owner fetches a share's result, its own best is of
solutions that come earlier, so the share's replaces it only if it is
strictly cheaper, and later solutions of its own replace that only if they
are strictly cheaper again.

**What is not divided.**

- A minimize when there are constraints or attributes (`in`, `#=`, `!=`,
  `freeze`) as it begins, or at the moment a part could be given away. The
  best solution's constraint store is not passed between stores, and its
  values would have to wake the owner's constraints.
- If constraints or attributes appear later, inside a share, the share
  hands its work back when it meets a solution that would be its best, and
  the search that gave it away does that part itself.
- `minimize Cost (label Vars)` and `labeling [min Cost] Vars`. They do
  branch and bound over the constraint store, where each part would need
  the best cost of the others to cut as much as one core does. The faults
  that a part meets beyond that bound would differ from those on one core.
- A minimize while a table is completed, as for negation.

## Measured

Mac mini M4 (4 fast and 6 slow cores), best of 5, milliseconds. Each query
goes through a list of 400 numbers and runs a loop of 300,000 steps for
each.

| query | one core | divided |
|---|---|---|
| `forall (member X L) (heavy X)`, true | 318 | 91 |
| `not (member X L, heavy X, X > 400)`, true | 322 | 93 |
| the same with a solution at element 200 | 157 | 65 |
| `forall` with a counterexample at element 3 | 41 | 41 |
| `minimize C (pick X L, price X C)` | 312 | 94 |

A program that does nothing but small negations (a million of them, each
over a list of three) takes 3 % longer than before when sharing is on, and
the same with `INFERA_PARALLEL=0`. The instruction counts of the 21
benchmark programs are within 0.1 %.

### Follow-up on variable age, sharing and counted ranges

The following are medians of five fresh CLI processes on the same M4,
before at `a7f5543` and after the fixes. Elapsed times include startup.
Peak resident memory comes from macOS `/usr/bin/time -l` in decimal MB
and includes the runtime and workers. Automatic splitting depends on
scheduling, so absolute memory measurements vary.

| Workload | Before | After |
|---|---:|---:|
| `ordered O`, forced threads at every call | gt | lt |
| `slow O`, automatic | gt | lt |
| `tree 12 C`, automatic | 214 MB | 201 MB |
| `tree 15 C`, automatic | 561 MB, 300 ms | 201 MB, 40 ms |
| `tree 15 C`, serial | 85 MB, 30 ms | 85 MB, 30 ms |
| Count ten million integers, serial | 30 ms | 30 ms |
| Same count with a hook on another variable | 640 ms | 30 ms |
| 400 heavy checks with `forall`, automatic | 89 ms | 92 ms |
| 400 heavy checks with `not`, automatic | 93 ms | 97 ms |
| 400 prices with `minimize`, automatic | 95 ms | 89 ms |
| 400 prices with `minimize`, serial | 330 ms | 323 ms |

Run individual queries from `test/fixtures/minimum-sharing.infera` with
`infera query FILE GOAL`. Leave `INFERA_PARALLEL` unset for automatic mode,
set it to `0` for serial or `threads:1` for forced splitting. For the last
four rows start with `range 1 400 L,` followed by the respective goal
below. Small differences in these controls are within the variation of
individual runs.

```infera
forall (pick X L) (heavy X)
not (pick X L, heavy X, X > 400)
minimize C (pick X L, price X C)
```

The 11 CLI benchmark cases in `python3 test/bench.py BINARY --runs 3`
validated their outputs on both builds. This includes Minesweeper,
breadboard optimization and graph closure.

## Checked

- `test/core/parity-split-negation.infera` (28 queries) and
  `test/core/parity-split-minimize.infera` (32 queries) run in the
  `core-split` group in seven forced modes, where a part is given away at
  every call or every few calls, in the same store or another, with parts
  taken back at random moments. Each mode must give what one core gives,
  and each must really give away more than 100 parts of these two files.
  They are also compared with the reference engine.
- One query has a part after the first solution that never ends
  (`ends_early`). With the early end of fetching switched off the test
  does not finish.
- The random programs of that group now have `minimize`, `forall` and
  negations as goals and as the outermost search.

## Found on the way

- A fault of the collector, older than this work and found by the random
  programs once in about 300 runs. A `minimize` kept, with its best
  solution, the addresses of the constraint variables that were watched at
  that moment. Those of the solution's own branch mean nothing once the
  branch is undone. When a later branch built a structure at such an address
  and a collection came before the structure was used, the collector took
  the address for a root, marked the head of the structure as a plain cell
  and dropped its arguments. The program then ended with the internal fault
  `exportTerm: functor word outside a structure`. The addresses were never
  read back, so they are no longer kept. `reused` in
  `test/core/parity-split-minimize.infera` shows it when every call collects.
- After a `minimize` that leaves a constraint, the two engines can name the
  constraint's variables in another order (`0 - _0 - _1 #= 0` and
  `0 - _1 - _0 #= 0`). This is on one core and older than this work. The
  random tests now compare minima against the reference unless the
  reference leaves residuals or the generated program contains a freeze
  call with potentially multiple answers. Importing the coroutine module
  alone no longer excludes a case. All split runs still compare against
  one core. Another 100 generated cases compare minima and single-answer
  hooks together against the reference, including forced collection.
- A wrong count on one core, older than this work. `aggregate_all count
  (between Lo Hi X) N` adds Hi - Lo + 1 without going through the integers
  when X is free and there are no constraints. It did so also when a goal
  waited for X (`freeze X Goal`), which then never saw the integers; after
  any constraint had been posted the same count went the long way, so one
  query could give two results. A divided run and one core then disagreed
  in a random program. The shortcut now checks the dereferenced
  target for attributes and still requires the absence of CLP state.
  A hook on an unrelated variable can stay installed while the range
  is counted in constant time. See `test/core/parity-split-attributes.infera`.
- A test of this group could count a part that a given-up search of the run
  before gave away on its way to its end. Each measured run now begins when
  no search is running.
- The `core-split` group could stop for good, using no processor time and
  without a word from its watchdog: once in about 400 runs on a Mac, and
  once before on the macOS runner of CI. A debugger showed the main thread
  inside GHC 9.8.2's `setNumCapabilities`, waiting for the Haskell code that
  tells the I/O manager of the new number, and every other thread waiting
  for work. The tests changed the number around every divided run, about
  1500 times a run. Infera itself never changes it. `sharing` in
  `test/SplitTest.hs` now changes it only where a test needs another number
  (a few times a run), and `test/Spec.hs` puts it back once after a group.
  That makes the stop that much rarer; it does not remove the cause, which
  is in the runtime.
- In another case the watchdog did not end a test: with the early end of a
  negation switched off on purpose, the test ran for ten minutes on one core
  until it was stopped by hand. Why the watchdog did not fire there was not
  found out.