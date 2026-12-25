# Memory in recursive evaluation

22 December 2026. Kind: three engine changes, one example rewrite, and
measurements. Follows "Where to investigate next", item 1, in
[CLI-EXAMPLES](2026-12-22-CLI-EXAMPLES.md).

A loop in the Lisp example ran out of a 768 MiB heap at 8,192 turns. The loop
is a tail call in Lisp, and nothing in it grows. Four separate causes added
up. Three of them were in the Core and affected ordinary programs.

## What was wrong

**An empty frame per turn.** When a call ends the goals of an if-then-else
branch, a disjunct, a called goal or a grammar body, the Core still suspended
the empty rest of that list. So a loop written this way kept one frame per
turn:

```prolog
count N <- (N = 0 -> true ; M is N - 1, count M).
```

The frames are small, but every turn walked all of them to see whether the
activation could be reused, so the time was quadratic. `pendingGoals` now
returns the continuation itself when nothing is left to do.

**A copy of the stack per choice point.** Choice points share the
continuation frames below the point where they were made. The collector marked
and rebuilt each choice point's continuation in full, so after a collection
every one had its own copy. A recursion that leaves a choice point per level
then needed memory quadratic in its depth.

The collector now visits continuations from the oldest choice point to the
current one, and each only as far as it differs from the one before.
`divergence` finds the frame where two of them meet by walking both down
together. Its work is proportional to the frames that are not shared, and a
long continuation is walked once.

**A walk over all named variables per retry.** A builtin that is given an
unbound variable gives it a name, which the machine's table keeps until the
next collection. Every backtrack filtered the whole table, though most retries
discard no named cell. An upper bound on the named addresses now tells when
there is something to remove.

**Choice points in the Lisp evaluator.** The clause for applications also
matched `quote`, `if`, `lambda` and `let`, and the clause for integer
primitives also matched `cons`, `car` and the others. Each evaluated form left
a choice point that could only fail. `eval_special` and `primop` now select by
name, and evaluating an expression leaves none. This is the only one of the
four that is about how the program is written.

## Measurements

M4 Mac mini, GHC 9.8.2, `-O2`, `GHCRTS="-N1 -M768m"`, whole process with
startup, best of two runs. "Before" is `cbc9f3d`. Memory is maximum
residency, of which 8 MB is the query's initial store.

Loops of 40,000 turns, in seconds. With the JIT on, the first two run as
native kernels and took 0.03 s before as well.

| The recursive call ends | before | now |
| --- | ---: | ---: |
| an if-then-else branch, JIT off | 4.31 | 0.03 |
| a nested if-then-else branch, JIT off | 5.14 | 0.04 |
| a disjunct | 2.19 | 0.03 |
| `call (true, G)` | 1.76 | 0.08 |
| a grammar body run by `phrase` | 3.47 | 0.07 |
| a clause that names one variable per turn | 9.38 | 0.06 |

A recursion that leaves one choice point per level, with work left after the
recursive call:

| Levels | before | now |
| ---: | ---: | ---: |
| 2,000 | 0.03 s, 10 MB | 0.04 s, 10 MB |
| 4,000 | out of memory | 0.05 s, 10 MB |
| 16,000 | out of memory | 0.11 s, 70 MB |
| 64,000 | out of memory | 0.32 s, 276 MB |

The Lisp loop, with the engine and the example both changed:

| Turns | before | now |
| ---: | ---: | ---: |
| 1,024 | 0.18 s, 14 MB | 0.07 s, 13 MB |
| 4,096 | 1.14 s, 189 MB | 0.09 s, 13 MB |
| 8,192 | out of memory | 0.14 s, 13 MB |
| 32,768 | out of memory | 0.39 s, 18 MB |

## What it costs

Retired instructions on 25 programs (benchmarks, deep recursion and shipped
examples), with the JIT on and off, are 0.9997 of what they were in the
geometric mean. The largest increase is 1.1%, a tail loop without the JIT.

Looking for the shared frames costs a deep recursion one more walk over its
continuation per collection. With no choice point below there is nothing to
share, and the walk is skipped. Without the JIT, a sum over 400,000 levels
takes 0.3% more instructions, and 1.6% more above a choice point. Over
1,600,000 levels it takes 0.9% and 2.2% more.

## The depth limit

`--max-depth N` counts suspended calls. The loops in the first table no longer
suspend anything, so they no longer reach the limit, as a direct tail call
never did. An endless loop of this kind now runs until it is stopped, where
`--max-depth` used to end it. The interpreter and the JIT disagreed about the
if-then-else form before, and [jit_depth.py](../test/jit_depth.py) now checks
it. There is no limit by default.

## What remains

- A loop that names a variable in a condition and discards it again on every
  turn still walks the table of names each time, so its time is quadratic:
  1.9 s for 20,000 turns, as before. A table ordered by address would fix it.
  **Resolved on 25 December,** see
  [CONSTRAINTS-ASIDE](2026-12-25-CONSTRAINTS-ASIDE.md).
- I/O loops are a separate problem and are not changed here. An `io` predicate
  that loops still retains memory per turn, as item 2 of
  [CLI-EXAMPLES](2026-12-22-CLI-EXAMPLES.md) describes. **Resolved on 23
  December,** see [IO-MEMORY](2026-12-23-IO-MEMORY.md).

## Checks

- [recursion_memory.py](../test/recursion_memory.py) runs eight recursions
  under a heap and a time limit, with the JIT on and off. The engine before
  this change fails 14 of the 16 cases.
- [parity-continuations.infera](../test/core/parity-continuations.infera)
  leaves choice points inside and around every kind of scope. Its answers
  match the reference interpreter when collecting at nearly every call. Two
  deliberate faults, one that leaves a frame unmarked and one that drops a
  rebuilt frame, both fail it.
- `continuation sharing` in
  [CoreLivenessTest.hs](../test/CoreLivenessTest.hs) checks `divergence` on
  all 9,261 combinations of up to 20 unshared frames on each side and 20
  shared ones, and on longer ones.
- `INFERA_CORE_TRACE=1` now also verifies the bound on named addresses at
  every collection.
