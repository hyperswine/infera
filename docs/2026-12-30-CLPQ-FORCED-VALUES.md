# CLP(Q): which variables are fixed, read off the tableau

30 December 2026.

`examples/magnet_sim.infera` took 14 seconds for 593 time steps. A trace of
one step showed where: of 60,500 calls, 96% were inside `std/clpq`, and 68%
were under one check that runs after every constraint.

## What was slow

After each `clpq.lin`, the solver binds every variable that can now take only
one value. It found them by asking the simplex for the least and the greatest
value of each unbound variable: two optimisations a variable, after every
constraint. A circuit step posts 22 equations, which made 177 such checks and
230 simplex runs to solve a plain set of linear equations.

## Change

Most variables can be judged from the tableau, without the simplex:

- a basic variable whose row is a constant has that value;
- a non-basic variable with no bounds that occurs in no row of a bounded
  variable can take any value (call it loose), so it is not fixed;
- a basic variable with a loose variable in its row is not fixed either.

Only a variable that none of these settles goes to the simplex, as before
(`propagate_forced` in `std/clpq.infera`). In a system of equations alone
every variable is settled by the first or the third rule.

## A fault found on the way

The test written for this change found systems with no solution that the
solver accepted, before and after the change. For example

    clpq.lin (X - 3*Y + 2*Z > -1), clpq.lin (Z - 2*Y = -5),
    clpq.lin (X - 3*Y + Z = -4), clpq.lin (Z - 3*X = 3)

answered `X = -10, Y = -11, Z = -27`, which breaks the first constraint. An
equation with a variable that has no bounds is solved for that variable
directly, and that path did not look at the rows with bounds afterwards. It
now does (`simplex_fix` at the end of that path), which either moves the
other variables to fit or fails.

## Measurements

`infera run examples/magnet_sim.infera`, this Mac, default build, the output
identical byte for byte:

| | Before | After |
| --- | ---: | ---: |
| Instructions | 267.2 billion | 141.5 billion |
| Calls in one step (trace) | 61,900 | 31,400 |
| Peak memory | 261 MB | 302 MB |

47% fewer instructions. The check for rows with bounds costs 7 of those
points: without it the run took 131.7 billion. Wall time in the same pair of
runs was 23.5 and 12.1 seconds, on a busy machine where the run otherwise
takes about 14. Peak memory was measured once each and may be noise.

## Checks

- `test/clpq_forced.py`: random systems of equations and inequalities over
  two to four variables, some fixed by pairs of inequalities alone. Which
  variables end up bound, and to what, must match Fourier-Motzkin elimination
  over exact fractions in Python. 900 systems over three seeds pass.
- The binary from before fails one of 300 (seed 5): the fault above.
- Treating a variable in a bounded row as loose fails 3 of 300.

## What remains

One step is still 31,400 calls, nearly all in the solver: its maps are lists
of key-value pairs walked one clause call at a time (4,200 lookups a step),
and a time step is solved again whenever a diode or the transistor changes
state.
