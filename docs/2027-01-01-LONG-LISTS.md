# Long lists in compiled code

1 January 2027. Branch `long-lists`.

Compiled code was three to five times slower than it had to be on lists of
more than about 170,000 elements, and one kind of predicate took time that
grew with the square of the list. This page says why and what changed.

## Room above the top of the heap

Compiled code does not collect and does not grow the heap. It gets a number
of cells above the top when it is called. A loop made for the shape of a
predicate (`range`, a map over a list) got 393,216 at first, a compiled
clause 524,288. With those full the call gave up: everything it had done was
undone and the interpreter made the call from its start, ten times slower.
The interpreter grows the heap as it goes, so the next call found more room,
but a compiled clause that had given up once stayed with the interpreter for
the rest of the search.

Now a call that fills its cells is asked what it was doing with them. The
engine follows the arguments of the call into the cells that the call has
filled (`mostlyReached` in `Core/Store.hs`). If a quarter or more of them can
be reached, the call is making something that stays, such as a list. It is
then made again with four times the cells, and the predicate remembers that
number for its next calls in this search. What was done in vain is at most a
third of what the last call does.

If less than a quarter can be reached, the call is leaving most of what it
makes behind, and it goes to the interpreter as before, where collections
take place. The quarter is the rule of the collector itself: after a
collection the heap may grow to four times what was kept.

The first version did not ask. It gave more cells to every call that filled
them, and a sieve of primes, which builds a shorter list from each list, then
ran in a heap that was never collected: 4 times slower for the primes below
60,000. The benchmarks in `bench/` caught it.

What is not counted is what only the code itself still knew of when it
stopped: a list in an accumulator, or one that is put together on the way
back. Such a call goes to the interpreter as before.

The cells are only made if the heap stays below a quarter of its limit
(`infera_heap_has_room`). Otherwise the call is left to the interpreter,
which can collect first. A call is made again only if it will get more cells
than it had.

A search that is divided stops its compiled code now and then and lets it go
on. A call that fills its cells after such a stop is made again in the same
way, after the search has taken back what the call had given away.

## A choice at the end of a list

```
last_of [X] X.
last_of [_ | T] X <- last_of T X.
```

Both clauses fit a list of one element, so a call leaves a choice at the end
of the list. Compiled code may leave choices only if its arguments are simple
or known to be ground, and a list that other compiled code has just made is
not known to be. In that case the code ran without leave to keep a choice, in
the hope that only one clause would hold. At the end of the list one more
did, and all that the call had done was undone. The interpreter then took one
step and called the compiled code for the tail, which went down the whole
tail again.

For a list of n elements that is n²/2 steps: 0.2 s for 10,000 elements, 10 s
for 80,000, and minutes for 300,000, where the interpreter alone takes 0.5 s.

After one call has ended that way, the predicate is called with a mark, and a
call whose arguments do not allow choices is declined before it does
anything (`no_choices` in `Core/Jit/Clause.hs`). Calls with arguments that
do allow them run compiled as before.

This was found by the new test, which seemed to hang in one of its modes.

## Measured

Mac mini M4, one core (`INFERA_PARALLEL=0`), best of 5, ms with about 35 ms
of start-up. `one` makes a list of N numbers and takes its length, `mapped`
also squares each element into a second list, `upped` makes a list of terms
in clauses that are compiled one by one, `many 24` does `one` 24 times, and
`all24` does that inside a `findall`.

| query | before | now |
| --- | ---: | ---: |
| `one 1000000` | 138 | 68 |
| `mapped 1000000` | 320 | 82 |
| `upped 1000000` | 380 | 87 |
| `one 3000000` | 465 | 170 |
| `mapped 3000000` | 1019 | 198 |
| `upped 3000000` | 999 | 236 |
| `many 24 1000000` | 1765 | 462 |
| `all24 1000000` | 199 | 129 |
| `all24 1000000`, divided over 10 cores | 377 | 138 |
| `pairs 1 80000 L, last_of L X` | 9983 | 146 |

On x86-64 (Ryzen 5 3600 under Linux, median of 7, with the collector change
of [COLLECTOR-THREADS](2027-01-01-COLLECTOR-THREADS.md)): `one 3000000` 1643
to 392, `mapped 3000000` 3255 to 489, `upped 3000000` 3391 to 626, `many 24
1000000` 5614 to 1084, `all24 1000000` divided 1603 to 304.

The smallest `--memory` with which each query ends is the same as before
(250M for `one 3000000`, 400M for `upped 3000000`, 600M for `many 24
1000000`). The instruction counts of the programs in `bench/` and of three
CLP programs are within 1% of before, apart from the 3% that the collector
change takes off the start.

## Checked

`test/LongListTest.hs` (group `core-long-lists`) makes lists of 300,000
elements with both kinds of compiled code, alone, with alternatives around,
inside `findall` and `aggregate_all`, with the end of the list given and with
a list that does not fit; and `last_of` called by the interpreter. It runs
everything on one core, divided as the engine sees fit, and divided at every
50,000th call here and on other threads. It counts the calls that compiled
code gave up for a full heap (`leftForRoom`) and expects none. With the
quarter rule turned off the test fails on that count. It also passes on
x86-64.

A parity file with the same queries was written first and dropped: the
reference engine needs ten minutes for it.
