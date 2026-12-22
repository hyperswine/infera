# Recursion proofs for closed lists

22 December 2026. Kind: how it works, and measurements. Extends
[TOTAL-RECURSION](2026-11-16-TOTAL-RECURSION.md).

`infera check` warned about this program, with or without declared types:

```prolog
sq X Y <- Y is X * X.
squares Xs T <- maplist sq Xs Ys, sum_list Ys T.
```

`sum_list` recurses down its list, so it ends for every proper list. The
analysis asked for more: that the list be ground, elements included. It could
not show that of `Ys`, nor of what `findall` returns.

## The condition

A term is **closed** when its list spine does not end in an unbound variable.
`[X, Y]` is closed and `[X | T]` is not. Binding variables cannot change the
length of a closed list, so descent by list length needs only this. Descent by
term size still needs a ground argument, because binding an element makes the
term larger.

- A proof now has list alternatives (`proofLists`) beside the ground and
  integer ones: "total when argument 1 is a list".
- Closed lists come from `findall`, `bagof`, `setof`, sorting, `str_chars` and
  similar builtins, from unification, and from user predicates. For those, each
  claim "arguments I closed at the call give argument J closed on success" is
  verified for every clause path, from inputs of at most two positions.
- Groundness is also followed through a conjunction inside `findall`.

## Tabling is unchanged

The termination analysis decides which recursive predicates are tabled, and
[the 3.0 plan](2026-12-17-V3-PLAN.md) freezes that choice, because it changes
how often answers repeat. So the analysis has two strengths. `ForTabling`
proves what 3.0.0-beta.1 proved. `ForReports` includes closed lists and feeds
`check`, the editor and nothing else. A predicate can therefore be reported as
total and still be tabled.

## Checks

Compared with 3.0.0-beta.1 on 109 files (examples, standard modules, test
fixtures and a few new programs), 1,473 predicate verdicts:

| | before | now |
| --- | ---: | ---: |
| tabling decisions that differ | | 0 |
| verdicts that became total or non-recursive | | 36 |
| `nonterminating-mode` notes that went away, net | | 170 |

The 36 declarations of `partial` this made redundant in `std/` and `examples/`
are gone.

A generator wrote random list programs from recursion, unification,
disjunction, `append`, `reverse`, `length` and `findall`. Every predicate
reported as total for lists was run to exhaustion on closed lists with unbound
elements: 5,457 runs over 7,933 predicates, none of which failed to end. Runs
that stopped on a sort error count as ended. As a control, 246 runs of
predicates it refused gave 64 that ran out of time or memory.

## Not covered

- One condition is all lists, all ground, or all integers. A predicate that
  needs a list and a ground term together is reported for the ground case.
- A claim about a user predicate considers at most two closed inputs.
- `minimize` and goals in only one branch of a disjunction contribute nothing.
