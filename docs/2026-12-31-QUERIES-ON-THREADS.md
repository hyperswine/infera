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

## What this does not do

Nothing in the language starts a second thread yet. This removes the reason
it could not: `findall` and the aggregates over independent slices, a
labelling split on its first variable, and independent queries of one
program (a server, the tests) can now run on threads without a copy of the
program each.
