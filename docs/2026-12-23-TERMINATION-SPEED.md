# The termination analysis closes size relations once

A program in which a recursive predicate uses `std/assoc` took about a second
to start, and `infera check` took two. 3.0.0-alpha.1 did too. With
`<- notable.` it started at once, so the time went into deciding what to table.

## Cause

Tabling rests on the termination analysis, which first finds how the arguments
of each predicate relate in size after success (`sizeRelations` in
`src/Infera/Termination/Analysis.hs`). It starts from every candidate: each
pair of arguments, by term size and by list length, strict or not. It deletes
those that some path through a clause does not justify, until nothing changes.

To test one candidate on one path, `compareNorm` built the transitive closure
of all size relations known on that path. The closure does not depend on the
candidate, yet it was built again for each one. It was also built by comparing
every relation with every other. A profile gave this 96% of the time.
`std_assoc_balance` is the worst case in the library: five arguments, and
branches that make many long paths.

## Change

- `Bounds` now holds closed relations. A path has one for each norm, and all
  candidates share it, as do all argument pairs of a call.
- `closeBounds` numbers the expressions and joins only relations that meet.

A closure of more than 512 relations is still given up, and the relations of
the step before are used. Which proofs are found depends on that, and tabling
on the proofs, so `closeBounds` goes through the same steps as before.

## Measurements

M4 Mac mini, `-O2`, one capability, millions of retired instructions. The
example is a counter loop that calls `assoc.get_assoc`.

| | before | after |
| --- | ---: | ---: |
| `run`, the example | 22,728 | 929 |
| `run`, the example with `<- notable.` | 414 | 414 |
| `check`, the example | 46,113 | 2,615 |
| `check`, a counter loop with `std/list` | 2,369 | 1,238 |
| `check`, a counter loop with `std/str` | 4,826 | 1,666 |

What is left between 929 and 414 has no single large part: groundness
inference, norms and the size-change proofs themselves.

## Checks

- `infera check --json` printed the same, byte for byte, before and after for
  634 programs with 6,432 verdicts: the 113 in the repository, the standard
  modules among them, 221 small ones from earlier tests, and 300 random
  recursive programs.
- The old and the new closure agreed on 1,500 random sets of relations, of
  which the limit stopped 86.
- `test/autotable.py` fails if checking the example takes 8 times the CPU time
  of a small program. It is about 2 times now and was about 20.
