# What a turn of an `io` loop costs

30 December 2026. Follows the last note of the measurements in
[PROOF-CACHE](2026-12-30-PROOF-CACHE.md): the simplest `io` loop took about
55,000 instructions a turn.

## What was slow

```
count : io.
count N N -> say "done".
count N Max -> { N < Max, M is N + 1 }, count M Max.
```

- The cost is the same at every length of loop: 54,000 instructions and
  20 KB of allocation a turn, about 7 microseconds.
- The same countdown as one pure search costs about 700 instructions a turn.
  So nearly all of a turn is the price of starting a search for the block
  between two effects, whatever the block holds.
- It is not garbage collection: one collector thread in place of ten saves a
  tenth, and collection is a twentieth of the time.

A profile of 200,000 turns, by share of time:

| part | share |
| --- | ---: |
| running the two goals and handing back the answer | 13% |
| surveying the goals' variables and writing them to the store | 13% |
| compiling the two goals, on every turn | 8% |
| a fresh machine for the search (22% of all allocation) | 6.5% |
| other set-up and bookkeeping of the search | 17% |
| matching the heads of the rule | 12.5% |
| the interpreter's own loop | 11% |
| asking whether each goal is an effect | 7% |
| renaming the clause, passing values on | 6% |

The search is 58 percent, and the goals themselves 13 of that.

## Change

1. **Integer guards and steps need no search.** The runtime already did
   the goals at the front of a block that only pass values along (`passing`
   in [Runtime.hs](../src/Infera/Runtime.hs)). It now also decides `<`, `>`,
   `<=`, `>=` and `is` there when every operand is an integer that is known
   (`wholeNumber`): sums, differences, products, `min`, `max`, `abs`,
   negation, and division and remainder by other than zero. An operand that
   is unbound, a float, not a number, a divisor of zero or a power leaves the
   goal and all after it to the search, so every fault, every float and
   every constraint is still the engine's.
2. **A block's search starts with small stacks.** A machine was made with
   room for 32 choice points and determinism guards; one for a block now has
   room for 4, and the stacks double as before.

Reusing one machine for all searches of a store, which was the plan for the
second item, was not done. The stacks hold references that have to be cleared
between searches, which costs what allocating them does, and a machine kept
from a deep search would keep that search's stack.

## Measurements

M4 Mac mini, the default build (`-O1`), millions of retired instructions.
Counting instructions does not depend on what else the machine is doing.

| loop | before | after | |
| --- | ---: | ---: | ---: |
| 200,000 turns, `{ N < Max, M is N + 1 }` | 11,963 | 5,757 | -52% |
| 200,000 turns, three integer goals, and a call with a condition between | 19,691 | 12,414 | -37% |
| 100,000 turns through two predicates, with a call of a pure predicate in the block | 15,129 | 12,322 | -19% |

Maximum memory is unchanged. The second change by itself is about one
percent where a search remains (12,564 to 12,436 on the third loop); it was
expected to be more, and what it saves is mostly allocation.

## Checks

- [io_arith.py](../test/io_arith.py) runs 415 blocks of comparisons and `is`
  twice, as written and with `once true` first, which sends the whole block
  to the engine. Output, failure and the fault's sentence must be the same.
  The values are small, negative, zero and very large integers, floats,
  atoms, strings and unbound variables. Two deliberate mistakes in the new
  code (`<=` as `<`, remainder that truncates) each fail it.
- [io_state.py](../test/io_state.py), [io_memory.py](../test/io_memory.py)
  and [general_purpose.py](../test/general_purpose.py) pass as before.

## Second change: goals are judged once

The loop asked two things of every goal on every turn: can it change the
world, and what is it (an effect, a call of an `io` predicate, a conditional,
a goal for a search). Both were answered by looking the goal's name up in
tables of strings: two sets for the first question, and the map of clauses for
the second. In the counter loop that was 17% of the time.

A goal written in a clause gives the same answers on every turn. A clause now
keeps each goal with its answers (`Goal` in `Infera.Runtime.Rule`): whether it
never, always or possibly changes the world, and its shape, with the clauses
of the predicate it calls already found. They are worked out when the goal is
first run. "Possibly" is a goal with a variable or a `call` where a goal goes;
that one is still looked up as it runs, as before.

Instructions for the whole run, in millions, before and after (this Mac,
default build):

| Program | Before | After | Change |
| --- | ---: | ---: | ---: |
| counter loop, 200,000 turns | 5,785 | 3,791 | -34% |
| counter loop, 2,000,000 turns | 55,382 | 36,220 | -35% |
| counter that also keeps a total, 200,000 turns | 12,485 | 7,088 | -43% |
| loop that builds a list, 100,000 turns | 12,520 | 10,520 | -16% |

A turn of the counter loop is about 19,000 instructions, down from 29,000.
Memory is unchanged.

Checks: `test/io_goals.py` pins thirteen programs (which arm runs, which
clause a call enters, the faults after an effect); the binary from before the
change gives the same results on all of them, and making a conditional with
an effect in it count as pure fails six. The `io` suites named above pass.

## What remains

A turn of the simplest loop costs about 19,000 instructions, none of it a
search:

- matching the heads of the clauses, where each binding copies a path of the
  one map that holds every binding;
- the interpreter's loop, which rebuilds its record of ten fields per step;
- telling the pure goals of a block apart by name.

And where a block does need a search: compiling its goals once per clause and
not once per turn, and the survey of its variables.
