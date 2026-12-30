# What a check paid for more than once

2026-12-31. `infera check` on the 68 examples took 26.7 s; it now takes
8.8 s, and prints the same. The slowest files gain most:

| file | before | after |
| --- | ---: | ---: |
| `examples/breadboard.infera` | 3.11 s | 1.51 s |
| `examples/magnet_sim.infera` | 5.15 s | 1.44 s |
| `examples/mortgage.infera` | 0.77 s | 0.27 s |
| `examples/nonogram.infera` | 0.75 s | 0.34 s |
| all 68, one command | 26.7 s | 8.8 s |

Measured on the Mac mini M4 with the proof cache off, one run each, the
machine otherwise lightly loaded.

## Where the time was

Loading and parsing a file with its imports takes 0.03 s for the largest
example. The inference of sorts, modes and determinism takes about 0.15 s.
The rest was the termination analysis, and within it not the proofs but the
relations they rest on: what a succeeding call leaves ground
(`modeDependencies`), which lists it leaves closed (`spineRelations`) and how
the sizes of its arguments compare (`sizeRelations`). A profile of a check of
`breadboard.infera` gave them 84% of the time.

Four things made them cost more than they had to.

1. **A check ran them twice, and inference three times.** The verdicts and
   the call-site report each built their own relations, and `verdicts`
   inferred a program that the caller had already inferred. Inference reads
   nothing that inference writes, so one run serves: `Infera.Termination.reports`
   returns the inferred program, the relations and the verdicts together.
2. **Every round verified every predicate.** Each relation is a greatest
   fixpoint: start from every candidate and delete the ones a clause does not
   justify, until a round deletes nothing. A round recomputed all predicates
   of the program, although a predicate's value can only change when one it
   names changed in the round before. `changedRounds` computes the same
   rounds and skips the predicates with nothing new to look at.
3. **A path was walked once for each output.** To test whether output `j`
   follows from inputs `ins`, the analysis walks every successful path of
   every clause. What the walk finds depends on the inputs only, and it is
   now done once for the inputs and not once for each output.
4. **Two smaller ones.** A size candidate and its strict twin asked for the
   same comparisons; `nameHasFlag` walked every predicate of the program for
   each question.

None of these changes what is computed. That matters more than usual here:
what the analysis proves decides tabling, and 3.x freezes that
([V3-PLAN](2026-12-17-V3-PLAN.md), §2). In particular the rounds of point 2
are the old rounds, value for value, not another order of iteration that
reaches the same fixpoint. One of the relations is not monotone (the closure
of size bounds stops growing at 512 pairs), so another order could in
principle end somewhere else.

## Checks

- `check` and `check --json` print the same, with the same exit status, for
  the binary before and after, on all 118 Infera files of the repository
  (examples, standard modules, test programs). The JSON carries every
  predicate's verdict and whether it is tabled.
- [TerminationTest](../test/TerminationTest.hs), "one grounding for verdicts
  and call sites": the shared relations give the verdicts and the call sites
  that the separate entry points give.

## Several files: one thread each

`check` given several files now checks them at the same time, as many at
once as the machine has processors, and prints the reports in the order of
the files, as before. No file's check shares anything with another's.

| `check examples/*.infera` (68 files) | time | most memory |
| --- | ---: | ---: |
| one at a time | 9.9 s | 123 MB |
| 4 at once | 4.2 s | 205 MB |
| 10 at once (this machine: 4 fast cores, 6 slow) | 3.3 s | 340 MB |

Three times faster, not ten: the four largest files take over a second each,
and the collector's work grows with the threads (15 s of processor time
against 10). A larger allocation area, or a collector on one thread or on
four, made no difference to the time (3.3 to 3.5 s for all of them).

A report used to be worked out while it was printed, so an internal error
in the analysis of the third file came after the first two reports. Each
file's report is now complete before anything is printed.

Checked: the output and the exit status of the command over the 68 examples
are the same, byte for byte, as with the files checked one at a time.

## What was not done: reuse between files

`check a.infera b.infera`, where `a` imports `b`, still analyses `b`'s
predicates twice, and every file analyses the standard modules it uses. This
was the plan at the start; the measurements changed it. Most of the repeated
work was inside one check (the table above), and what is left between files
is smaller and harder to take:

- It would help one command that is given several files. The language
  server starts a new `infera check` for each change, so it would need the
  results on disk.
- The results of a predicate are a function of its clauses and of the
  predicates it reaches, but also of a number of things beside them: flags
  given by name for any arity, whether a name it mentions is defined at all,
  the program's defaults, whether the program has attribute hooks. A stored
  result is valid only when all of these agree, and a key that misses one
  gives a wrong diagnostic, silently.
- Inference of modes is a fixpoint inside a fixpoint and has a round limit
  for sorts. Reusing it exactly means replaying the stored rounds.

An estimate of the gain: of a check of `magnet_sim.infera`, about three
quarters is spent on predicates of the files it imports, and the relations
and proofs, which are the part that could be replayed, are about two thirds
of that. So about half of the check, for files that import large files, and
little for the others.

## What remains in one check

Of a check of `breadboard.infera` now: the closed-list relations 26%, the
size relations 22%, inference 19% (most of it the mode fixpoint), the
groundness relations 9%, the proofs themselves about 10%.
