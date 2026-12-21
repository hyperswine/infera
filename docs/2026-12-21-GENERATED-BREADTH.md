# Generated programs across the wider language

**Implementation record · 21 December 2026 · Infera 3.0.0 (working tree on `250ecd9`)**

The generated suites of [20 December](2026-12-20-DIAGNOSTICS-AND-GENERATED-PROGRAMS.md)
go deep on a small surface: facts, joins, composed control and four constraint
shapes. [test/generated_breadth.py](../test/generated_breadth.py) goes the other
way. It has sixteen small families, one per area the others do not reach, and
each predicts its answers with a Python model that never calls Infera.

| family | what the program uses | the independent model |
| --- | --- | --- |
| `graph` | tabled transitive closure on a cyclic graph, left, right and doubly recursive; stratified negation | fixpoint over the edge set |
| `dag` | an untabled walk: every proof in clause order, `findall`, `once`, counting | depth-first enumeration |
| `wfs` | propositional rules with negation through recursion | alternating fixpoint, three truth values |
| `game` | `win X <- move X Y, not (win Y)` on a random board | the same fixpoint over the grounded rules |
| `lists` | 33 goals over `std/list`, `std/order`, `std/aggregate`, negation and if-then-else | Python lists, `sorted`, `itertools` |
| `arith` | random integer expressions in a clause and in a query; values around 2^63; division by zero | Python integers with floored division |
| `loops` | accumulator loops (factorial, Fibonacci, gcd, digit sum, Collatz, power) past 64 bits | `math`, plain loops |
| `terms` | unification with the occurs check, `functor`, `arg`, `univ`, `msort`, `compare` | a unifier and the standard order |
| `modules` | two imported files, an alias, a name passed to `maplist`, a program that defines `append` | name resolution written out by hand |
| `delay` | `!=` and `coroutine.freeze` posted before, between and after the choices | filter over the product of the domains |
| `grammar` | a grammar for nested lists, read with `phrase` and written with `text`; an ambiguous grammar counted | a recursive printer, Fibonacci |
| `csp` | linear constraints, `all_different`, `clpz.sum`, `clpz.element`, labeled and bound by `member` | enumeration of the whole domain |
| `dynamic` | `assert`, `retract`, a branch that fails after changing facts | a list |
| `strings` | `str.split`, `str.join`, `str.trim`, `str_chars` | Python's string methods |
| `assoc` | `std/assoc` built up key by key | a dictionary |
| `format` | `padl`, `padr`, `wr`, `fmt` through `text` | `rjust`, `ljust`, f-strings |

## What a case checks

Each goal runs through `infera query --json FILE GOAL` three times: the Core
tree walker, the streaming Core, and the streaming Core with the native
compiler. The whole answer list must match the model, in order and with
repeats unless the family says the order is unspecified (tabled answers and
labeling). The truth flag of each answer, the exit status (0, 1 for no answer
or only undefined ones, 2 for an expected fault), the absence of residual
constraints and the `limited` and `incomplete` flags are part of the
comparison. The file must also pass `infera check`. For seven families the
goals are written into the file as queries as well, and the parity tool
compares Core with the reference interpreter on them.

[test/generated_breadth_harness_test.py](../test/generated_breadth_harness_test.py)
needs no compiler. It feeds the comparison a correct result for every goal of
six seeds per family, then eight kinds of wrong result (a dropped answer, a
repeated one, a changed binding, a flipped truth value, a wrong exit status,
a residual constraint, a limited search, a fault), and requires each to be
refused. It also tests the well-founded model, the unifier and the arithmetic
model on cases worked out by hand.

## Run it

```sh
cabal build exe:infera bench:core-engine --enable-benchmarks
python3 test/generated_breadth_harness_test.py
python3 test/generated_breadth.py --count 4 \
  --compiler "$(cabal list-bin exe:infera)" --parity "$(cabal list-bin bench:core-engine)"
python3 test/generated_breadth.py --family wfs --seed 37 --count 1 --compiler "$(cabal list-bin exe:infera)"
```

`--count` is seeds per family. A failure does not stop the run: each one is
saved as `dist-newstyle/generated/breadth/FAMILY-SEED/` with the sources and a
`case.json` holding the goal, the expectation and what was observed, and the
run exits 1 at the end. CI runs 4 seeds per family on pull requests (64 cases,
294 goals, 51 s here) and 40 rotating seeds per family nightly.

## Results on 21 December 2026

Mac mini M4, the working-tree build, under other load.

| run | cases | goals | failures |
| --- | ---: | ---: | ---: |
| seeds 0 to 3, all families | 64 | 294 | 0 |
| seeds 100 to 139, fifteen families (before `format`) | 600 | 2,809 | 0 |
| seeds 500 to 511, `wfs game terms csp format delay` | 72 | 264 | 0 |

Of the 2,809 goals, 2,261 had answers, 456 had none, 81 had undefined answers
and 11 were expected faults.

## Found while writing the models

Two behaviours disagreed with the first version of a model. Both were repaired
on 22 December 2026; what was done is under each.

1. **A dynamic predicate that also has clauses in the file loses asserted
   facts.** With `f : dynamic.` and `f 4.` in the file, `assert (f 3), findall
   X (f X) L` gives `L = [4]`, and `retract (f 4)` fails. Without the clause
   in the file both work. `check` reports nothing. The README describes
   `dynamic` as declaring a predicate with no clauses, so the likely repair is
   an error in `check`; the alternative is to make the two kinds of fact one
   store. The `dynamic` family starts from an empty predicate.

   *Repaired:* such clauses are now the error `dynamic-with-clauses`, reported
   once at the predicate's first clause by `check`, and the file does not load
   (exit 2). Every engine (reference, well-founded, Core, native) reads a
   dynamic name's facts from the solver state alone, so the error states the
   rule they already follow. `test/cli.py` checks it.
2. **An alias is not visible to a goal given on the command line or typed at
   the prompt.** With `v <- alias m2.val.` in `main.infera`, the inline query
   `> v X?` answers, and `infera query main.infera 'v X'` and the REPL say
   they cannot find `v/1`. The README says an alias applies only to the file
   that declares it; whether a goal run against that file counts as written in
   it should be stated before the freeze. The `modules` family reaches the
   alias through a predicate of the file.

   *Repaired:* the linker now returns the root file's reading of a name with
   the linked program (`linkProgramScoped`, kept as `progScope`), and a goal
   from the command line (`query`, `trace`) or the prompt goes through it. An
   alias and the name given to an import (`<- import "std/dcg" as d.`, which
   had the same fault) mean there what they mean in the file. The `modules`
   family now also asks `v X` directly, and `test/cli.py` checks both.

## Not covered

Delimited control, user attribute modules (`put_attr` with hooks), CLP(B) and
CLP(Q) beyond the constraint suite, `bagof` and `setof` with free variables,
floats, effects (the scripted IO suite has those), and diagnostics. The
families are shallow by design: a pass is evidence for these shapes, not for
the library as a whole.
