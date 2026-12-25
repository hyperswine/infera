# Work beside constraints

25 December 2026. A program that has posted a constraint, or frozen a goal,
paid for it in work that had nothing to do with it. Three such costs grew with
the square of a loop's length. They are gone, and so is a mistake that could
give a constraint to the wrong variable.

## What was wrong

1. **`io` loops.** The runtime keeps large values in the engine's store from
   one pure goal to the next ([IO-MEMORY](2026-12-23-IO-MEMORY.md)). It did not
   when the program's state had any constraint or attribute. Each goal then got
   a store of its own, and a copy of all it reached.
2. **Builtins on text and terms.** `str_num`, `str_concat` and others that Core
   leaves to the interpreter gave their result to the constraint store, which
   was written anew each time and kept the result.
3. **Names of variables.** The engine finds the cell of a named variable, and
   the name of a cell, in a table. A turn that named a variable and dropped it
   again looked through all of the table. This is what
   [RECURSION-MEMORY](2026-12-22-RECURSION-MEMORY.md) left open, and needs no
   constraint.
4. **Constraints on other variables.** A search numbers its variables as its
   goals mention them. `renameStore`, which carries constraints from one search
   to the next, assumed that the new numbers are in the same order as the old.
   Where they were not, a domain could be lost: 2 of 60 random `io` programs
   that mention their variables in mixed order showed it. This came with
   IO-MEMORY and is not in 3.0.0-beta.1.

## What was done

- Goals that reach no variable with a constraint or an attribute run in the
  kept store, without the constraints. These are put back next to the result.
  What the goals post themselves is joined to them (`alone` and `beside` in
  `Runtime/State.hs`, `joinStores` in `CLP.hs`).
- A clause head or a unification that binds no such variable skips the
  constraint store.
- A builtin's result goes to the heap alone if it only binds variables that no
  constraint is about (`onlyBinds`), as the result of a unification always did.
- `Core/Named.hs` has the names in both directions, so that dropping the cells
  above an address costs what is dropped.
- `renameStore` makes no assumption about the order.

## Measurements

On an M4, one run each. "Before" is `main` of 23 December.

| loop | turns | before | now |
| --- | ---: | ---: | ---: |
| `io` loop that updates a table, next to a constraint and a frozen goal | 1,000 | 0.45 s | 0.09 s |
| | 2,000 | 2.3 s | 0.11 s |
| | 5,000 | over 15 s | 0.20 s |
| `str_num` and `str_length`, next to a constraint | 5,000 | 5.0 s | |
| | 10,000 | 21 s | |
| | 20,000 | over 60 s | 0.14 s |
| a variable named in a condition and dropped | 20,000 | 2.3 s | 0.06 s |
| | 80,000 | 61 s | 0.16 s |

## What remains

- A goal in an `io` program that does reach a constrained variable still gets a
  store of its own, with a copy of all that it reaches.
- A value that shares parts with itself is still written out in full when a
  search hands it out. No program has needed better yet.

## A test that did not test

The nightly run failed because its composed programs are meant to reach native
code, and none did. Since 22 December a predicate is compiled at its 64th call,
and these programs make fewer. The compiler was not at fault: with compilation
at the first call, 1,024 programs agree with the interpreter. Tests that claim
to run native code now ask for that (`test/native_mode.py`), and the composed
programs check for each one that native code ran.

## Checks

- [io_state.py](../test/io_state.py) has two new kinds of value: domains whose
  variables the goals mention in changing order, and frozen goals.
- [io_memory.py](../test/io_memory.py) and
  [recursion_memory.py](../test/recursion_memory.py) have the loops above.
- [parity-leaf-beside-constraints.infera](../test/core/parity-leaf-beside-constraints.infera)
  has builtins that bind constrained variables, ones that do not, and ones that
  give a constrained variable another name.
