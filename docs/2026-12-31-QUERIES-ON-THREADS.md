# Queries on several threads over one loaded program

31 December 2026. Branch `jit-per-query-scratch`.

Two searches could not run one loaded program at the same time with the JIT
on. They gave different answers from run to run, crashed, or ran several
times slower. With `INFERA_JIT=0` they were always right. This page says
why, what changed, and what it costs.

## The cause

A compiled predicate (`JitKernel`) is part of the loaded program, so every
search of that program calls the same one. Each kernel also owned the memory
its code works in:

- a buffer for the words of a call: the machine state (heap and trail
  pointers and tops, limits), two budgets, the argument slots, and two or
  three words it has learned about when to leave a call to the interpreter;
- for a clause unit, the native stack. A unit that returns with choice
  points keeps their frames on this stack until the search comes back for
  the next answer (`resumeClauseUnit`).

Two searches on two threads wrote their arguments into the same buffer and
their frames onto the same stack. Nothing in the generated code holds the
address of either: the code gets the buffer in a register at each call.

## The change

That memory now belongs to the store, which is to say to the search
(`NativeRoom` in `Core/Store.hs`, `roomOf` in `Core/Jit.hs`). A kernel has a
number, and a store keeps a room for each kernel it has called, made at the
first call. A kernel keeps only what does not change (its code, its arity,
the size of its room) and one number, the largest stack any search has
needed, which is the size a new room's stack starts at.

What a kernel has learned about leaving calls to the interpreter is now
learned by each search for itself. Before, a query inherited it from the
queries before it on the same program. It only ever decided which engine
runs a call, never an answer, so the answers are the same; a query's speed
no longer depends on what ran before it.

Still shared, and safe: the count of calls before a predicate is compiled
(two threads may both compile it; either result is valid and one is kept)
and the count of reruns that turns a kernel off.

## Measured

This Mac (4 fast cores, 6 slow), one loaded program, JIT on, each query on
its own thread against the same queries one after another. Before the
change these runs gave wrong answers or crashed, so there is no "before"
column.

| workload | 4 threads | 8 threads |
| --- | ---: | ---: |
| long det goals (fib 36 each) | 3.6x | 3.8x |
| a findall cut into slices | 3.8x | 5.3x |
| queens 13, split on the first column | 3.5x | 4.9x |
| CLP(Z) queens 12, split on the first column | 3.6x | 5.1x |
| naive reverse | 4.0x | 3.4x |

The answers were the same as alone in every run. (`+RTS -N4 -A64m` and
`-N8 -A64m`; the last four of eight threads are on the slow cores.)

Cost on one thread: a call from the interpreter into compiled code now
finds its room first. A query that does nothing else (6 million calls of
three small compiled predicates) takes 3 to 4% longer (1.17 s to 1.22 s).
Long compiled calls, the engine benchmarks in `bench/`, and an `io` loop of
200 000 turns with compiled predicates in each turn measured the same as
before.

## Checked

`threads_share_compiled_code` in `test/CoreTest.hs` runs 54 searches on four
threads over one program: a findall that leaves a unit with choice points,
a search that backtracks into one, and long det calls. On the code before
this change the test crashes the test program (signal 11).

## What was looked at next, and what it showed

Nothing in the language starts a second thread yet. These are measurements
for deciding what should, all on this Mac with four searches at a time.

**How small a search is worth a thread.** One search costs 16 to 34
microseconds to start on one thread, the same as before this change. On
four threads with the default collector settings it costs 150 to 450 more,
because every collection stops all four threads and a new search allocates
enough to cause one.

| each search takes | 4 at a time against one after another |
| ---: | ---: |
| 0.03 ms | 0.3x (slower) |
| 0.3 ms | 1.0x |
| 1.8 ms | 1.6x |
| 5 ms | 2.8x to 3.6x |
| 200 ms and more | 3.4x to 4.0x |

So a split has to be coarse: a few pieces for each core, each of some
milliseconds, and never a thread for each solution. An allocation area of
64 MB (`+RTS -A64m`) moves the break-even from 0.3 ms to about 0.03 ms, but
as the default it costs every run 600 MB of memory on ten cores and makes a
10 ms run take 40, so it is not the answer.

**The collector settings as they are do not hold long searches back.** With
`-N4` alone the five workloads above run 3.4x to 3.8x; `-A16m`, `-A64m`,
`-qg` and `-n1m` change that by less than the noise.

**The test suite on threads.** With eight groups at a time on eight
capabilities the Haskell suite takes 110 s against 150 s, because a few
long groups set the time. One test then fails, `forwarded_fold`, and not
for a wrong answer: it compares compiled predicates between two queries of
one program, and the compiled image of a program is kept for the last
program only (`scopeCache` in `Core/Compile.hs`), so another group's
program pushes it out in between. The suite stays on `-N1`.

That one-place cache matters beyond the tests: searches of two different
programs at the same time each compile their program again at every query.
Searches of one program, which is what a split inside a query is, do not.

**How a split inside a query could be built.** `Core.solveGoals program
state goals` already starts a search from a saved state, with constraints,
tables and dynamic facts, in its own small store, and returns a lazy list
that does not depend on what else runs. A parallel `findall` is then: save
the state at the call, give each piece of the goal to `solveGoals` on a
thread, and join the answers in the order of the pieces, which is the order
`findall` gives now. What is left to decide is how a program says where
the pieces are: a predicate that takes them (`findall` over each solution
of a first goal, or a map over a list), or the compiler choosing where a
goal is pure and large enough. The first is a small addition to the
library and the engine; the second needs a cost estimate the analyses do
not have. Labelling splits the same way, on the values of the first
variable it picks, and keeps its order.

Built since, the second way: [PARALLEL-FINDALL](2026-12-31-PARALLEL-FINDALL.md).

## What this does not do

It adds no way to start a thread from a program. It removes the reason one
could not be added: `findall` and the aggregates over independent pieces, a
labelling split on its first variable, and independent queries of one
program (a server) can now run on threads without a copy of the program
each.
