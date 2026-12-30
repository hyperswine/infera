# A cache for the proofs that decide tabling

30 December 2026. Follows "What is left" in
[TERMINATION-SPEED](2026-12-23-TERMINATION-SPEED.md): after that change the
analysis was 24 times cheaper, and still about half of the start of a program
that uses a standard module.

## What was slow

Every `run`, `query` and `trace` worked out the termination proofs again. A
run uses one fact per predicate from them: whether its recursion is proven to
end, which decides whether the predicate is tabled. The facts depend only on
the program's text and on the `infera` that reads it.

## Change

[ProofCache.hs](../src/Infera/ProofCache.hs) keeps those facts in
`$XDG_CACHE_HOME/infera/proofs` (`~/.cache/infera/proofs`), one small file per
program path.

- **Valid when:** the fingerprint of every file read to load the program
  (path and text, imports included) and of the running `infera` (version,
  size and modification time, which stand for the standard modules and the
  analysis inside it) is the one stored. Otherwise the analysis runs and the
  file is replaced.
- **Nothing when not needed:** the fingerprint is taken and the file read
  when the facts are first asked for, as the analysis was run then. A program
  with no recursive pure predicate, or with `<- notable.`, stores nothing and
  pays nothing.
- **Never an error:** a folder that cannot be written, or a file that is
  damaged, leaves the run as it was without the cache.
- **Size:** an edit replaces a program's file. When a file is written, those
  whose program no longer exists are deleted, so the folder holds at most one
  file for each program that still exists.
- `INFERA_PROOF_CACHE=0` turns it off.

`check` does not use it. Its reports need the whole proof, not one fact, and
its analysis is the stronger one.

## Measurements

M1 Mac mini, `-O2`, load average 1.4. Millions of retired instructions for
one start to finish; the second number is with a stored answer. `assoc` is a
counter loop of 200 turns over `std/assoc`.

| | cache off | first run | later runs |
| --- | ---: | ---: | ---: |
| `run`, `assoc` | 1,007 | 968 | 545 |
| `run examples/log_report.infera` | 700 | 707 | 458 |
| `query examples/json.infera` | 910 | 913 | 569 |
| `query examples/datalog.infera` | 1,004 | 1,004 | 549 |
| `query examples/meta_tabled.infera` | 1,183 | 1,187 | 711 |
| `run examples/lisp.infera` | 731 | 730 | 731 |
| `query examples/queens.infera` | 1,431 | 1,429 | 1,431 |
| `query examples/breadboard.infera` | 1,245 | 1,253 | 1,250 |
| `run`, a main that prints one line | 172 | 172 | 172 |

The five programs that ask for the facts start with 35 to 46 percent fewer
instructions. In time that is 0.08 s to 0.06 s for the larger ones, so it
matters for programs that are started often and not for one long run. The
last four never ask, and are unchanged. A first run costs under one percent
more.

## A second measurement: names in faults

The same session measured what the variable names in faults (commit
`8279aa5`) cost an `io` loop, on the mini, five runs each of the commit before
and the tip:

| loop | instructions | user time |
| --- | ---: | ---: |
| 2,000,000 turns, a guard and an addition | +0.4% | -1% |
| 300,000 turns through two predicates, with a list | +0.2% | -4% |
| 2,000,000 turns with a call between | +0.4% | +1.5% |

Maximum memory was the same. Nothing to fix.

One thing these loops show that is worth a look of its own: a turn of the
simplest `io` loop costs about 55,000 instructions (111 thousand million for
two million turns).

## Checks

- [proof_cache.py](../test/proof_cache.py): every example prints and exits
  the same with the cache off, on a first run and on a later one, and a later
  run leaves the file untouched; an edit to a program or to a file it imports
  replaces the answer and changes tabling accordingly; a damaged answer and
  one with another fingerprint are replaced; a folder that cannot be written
  is harmless; a program that never asks stores nothing; answers of programs
  that are gone are deleted.

## What remains

- The fingerprint of the binary is its version, size and modification time,
  not its contents. Two builds of one version with the same size and the same
  time would share answers. Hashing 54 MB on every start would cost more than
  the cache saves.
- The rest of a start, about 170 million instructions before a program's
  first goal, and the inference of sorts, modes and determinism, are not
  cached.
