# A long findall uses the other cores

31 December 2026. Branch `parallel-findall`.

A `findall` or `aggregate_all` that has run for a millisecond or two gives
parts of its search to processor cores that have nothing to do. `bagof` and
`setof` are built on `findall` and gain with it. Programs stay as they are.
Nothing in them says where to divide, and nothing in the answers tells
whether it happened: the solutions, their order, the faults and the limits
are those of the same search on one core. On ten cores a search of a second
or so ends about five times as fast, and one of 50 ms about four times.

[QUERIES-ON-THREADS](2026-12-31-QUERIES-ON-THREADS.md) left open whether a
program should say where the pieces are or the compiler should choose. The
compiler chooses, as far as a program shows it, and the engine decides the
rest while the search runs, because only then is it known what takes long.

## How a search is divided

A search keeps a stack of choice points, the places where something is left
to try. When a core is free, the search takes the *oldest* choice point of
which something can be given away. It keeps a part, and gives the rest to a
thread on the free core with a copy of the state at that point. That is a
*share*. It runs the same engine in a store of its own, and can give away
parts of itself in the same way. When the `findall` ends, the parts are
joined in the order in which one core would have found them.

The oldest comes first because the most hangs on it. Nothing is done on a
guess: a share is work that the search would have had to do itself.

A search that comes to a part it has given away waits for it, and its core
does something else meanwhile. A share that has nothing left to do but such
parts ends at once and says which shares follow on it. Whoever fetches its
solutions then fetches theirs. This matters for a long search that is divided
by the number of its solutions (see below): each share keeps some of them and
gives the rest to the next one, which makes a thousand shares in ten seconds.
At first each of them waited for the next, with its store, until after a
second there was no memory for more and the rest was done by one core.

### What the compiler knows beforehand

- **Whether searches of the program may be divided.** Not if the program or
  the query names `note`, whose output shows how a search went. Programs
  that need well-founded negation run on another solver, which does not
  divide anything.
- **Which clauses have a cut.** A cut removes the clauses after its own, so
  those are not given away before the cut has been decided.
- **Which predicates give their solutions along a line**, like `member` or a
  count upwards (`cheapGenerator` in `Core/Compile.hs`): every clause only
  tests, unifies and calculates, and only the last may end with a call of the
  predicate itself or of another such predicate.

The third is about searches such as `member X Items, heavy X Y`. At each
choice point of `member` only one alternative is left, "all other items", so
there is nothing to halve. Such a call is divided by the *number* of its
solutions. The search counts them, measures how long one takes, keeps the
next few and gives away "all from number n on". Whoever gets those lets the
call run and passes over the first n, at 0.1 to 0.2 µs each. How many are
kept: enough for sixteen times the cost of giving the rest away, and in a
long search so many that each core comes back for more a few times, which
makes them end at about the same time.

In all other cases half of what is left is given away: of the clauses, of
the facts, of a range (`between`), of a table's answers, or of the values
that `label` has to try.

### What is decided while the search runs

- **When.** Once a millisecond a clock thread asks each running search to
  look up at its next call. A search that ends before that is never asked.
- **Whether a core is free.**
- **Whether it is worth it.** The cost is mostly that of copying, so it can
  be worked out beforehand. Everything spent on giving work away may take a
  sixteenth of the time that all cores have worked for the query, and
  together with passing over solutions a quarter.
- **Whether there is memory.** See below.

### Where nothing is divided

The first solution ends a condition and `once`, so the choices inside are
not given away. Those of a table that is being completed depend on its
answers, and those of branch and bound over constraints on the best cost
found so far. A `findall` inside any of these can still be divided.
Negations, `forall` and `minimize` without constraints were in this list
and are divided since 1 January 2027: see
[PARALLEL-NEGATION-MINIMIZE](2027-01-01-PARALLEL-NEGATION-MINIMIZE.md). So can one inside
another `findall`. Runs that are measured or traced go step by step, and so
does everything if there is only one core.

## Compiled code

A long search often runs as a single call of compiled clauses, with its
choice points in frames on a native stack of its own. Two things were
needed.

*It can be stopped.* Compiled clauses check for room on the native stack
anyway. The clock thread sets the limit to 0, the check fails, and the code
leaves by a stub that notes where it was. The engine looks up and lets the
code go on. The code that runs is no longer than before.

*It can be divided.* The engine finds the oldest frame with something left,
copies the stack up to there and the heap, and the share goes on from the
copy in the same compiled code. All that is left at that frame goes to the
share, as compiled code always has a branch of its own to go on with. A call
whose solutions are counted gets a frame between it and its caller. Where
compiled code cannot do something (a larger stack, more heap, the depth
limit), the interpreter continues from a list of the places that each unit
keeps.

*There is one version of it.* A predicate is compiled when it has been called
64 times, and several threads can get there at the same moment. The version
that is ready first is the one that all of them use. Each version has a stack
of its own in every store that it runs in, which a deep recursion can make
hundreds of megabytes large.

## Constraints

The constraint store is changed in place, with a log for undoing it. Each
entry of the log says what a cell held before. So the state at a choice
point is what the cells hold now, corrected by the oldest entry for each
cell since then (`frozenAt` in `CLP/Mutable.hs`). Nothing has to be undone.
The share builds a store of its own from that. Going back over all of the
writes for one board of 10 queens takes 0.16 ms, for 80 queens 44 ms, and
that counts as cost beforehand. If no variable is constrained at the choice
point, it takes nothing.

Goals can wait for a variable (`coroutine.freeze`). They run inside the call
that binds it, and can have several solutions of their own, so the solutions
of that call no longer lie on a line. If some variable had an attribute when
a call was divided by number, the part that the search kept, which ends at a
certain number, is not divided again.

## The same outcome

- **Order.** Each part has its place, and they are joined in that order.
- **Faults.** A `findall` reports the first fault in order, whichever part
  met it first.
- **Depth.** A share starts at the depth of its choice point, so
  `--max-depth` ends the same branches.
- **Tables and dynamic facts** belong to the choice point's state. Tables
  completed in a share are handed on.
- **Numbers of variables.** Outside the heap a variable goes by a number,
  which it gets when one is first needed. A share does not tell which numbers
  it gave, so nothing visible may depend on them. Four things did. The order
  of unbound variables in `compare` and the sorts, and the order in which the
  hooks of attributed variables run, now go by the variables' age. Faults
  that differ only in such a number are listed once. The terms of a leftover
  constraint are shown in the order of the numbers, so a `findall` takes back
  those that it gave to older variables.

## Interruption

An answer is worked out inside a lazy list. If a time limit or Ctrl-C
interrupts that, the runtime keeps the unfinished work, and whoever looks at
the list again goes on *after the point of the interruption*, which can be
in the middle of a share. So an interruption stops all shares but marks them
only as interrupted, and coming back takes the mark away. What was left
unfinished is then done by the search itself when it comes to it.

## Threads and collections

Most of the work to get from two to five times as fast on ten cores was
here (`Core/Share.hs`). GHC's collector stops all threads and waits until the
last one has stopped.

- A thread that has lost its core to another program keeps all others
  waiting, for up to 25 ms. With more than four cores one is therefore left
  free. The clock thread lives there, as it would come late beside a busy one.
- A thread in compiled code cannot stop for a collection. After its first
  millisecond such a call goes on in a mode in which nobody waits for it.
- A core that becomes free asks the running searches for work at once,
  without waiting for the clock.
- The stores of finished shares are used again. One for compiled code has
  8 MB, and allocating that brings the next collection closer.
- The account of costs counts processor time. It used to count the time until
  a thread had begun or a collection was over, and then refused most of what
  would have been worth it.

## Memory

Every part can need as much memory as the whole search would alone, so
together they could reach the heap limit where one core does not. A divided
search must not need a higher limit than the same one undivided. Three rules
see to that.

- **Work is given away only while the heap is small**, that is, while a
  quarter of the limit is not taken yet.
- **The stores of all shares together may take half of what can be in use.**
  That includes the stacks of compiled code, and what shares keep that have
  ended and left something to others. A share that needs more is *handed
  back*: what it has done is dropped, and the search that gave it away does
  that part itself when it comes to it.
- **If the heap is full all the same**, because the solutions or the query's
  own search take so much, everything is taken back while the search goes
  on. A query is out of memory only if nothing is left to take back.

The last rule needs a thread of its own. GHC tells one thread that the heap
is full, by an exception. If that is the one that works on the query, it is
interrupted wherever it is, and to keep a deep computation and take it up
again needs twice the memory of its stack. Near the limit such a search was
interrupted again and again and got nowhere. Before the program reports that
memory has run out, it waits until this thread has finished with the matter. A
second notice would interrupt the report, and end the process.

Handing back costs the time that has gone into the share, so close to its
smallest limit a divided search can be slower than an undivided one. In the
worst case measured it took half as long again.

## Measured

A Mac mini M4 (4 fast cores and 6 slow ones, which take 2 to 5 times as
long). The best of nine runs of a loaded program, with a browser and other
programs open, which moves the times by up to 6%.

| search | one core | 4 cores | 8 cores | 10 cores |
|---|---:|---:|---:|---:|
| 1,000 elements by `member`, a recursive Fibonacci for each | 1,189 ms | 314 ms, 3.8x | 242 ms, 4.9x | 211 ms, 5.6x |
| SEND + MORE = MONEY by trying digits | 1,242 ms | 336 ms, 3.7x | 256 ms, 4.8x | 223 ms, 5.6x |
| all walks through a layered graph | 702 ms | 200 ms, 3.5x | 158 ms, 4.5x | 140 ms, 5.0x |
| ten queens by selection | 50 ms | 16 ms, 3.1x | 13 ms, 3.8x | 13 ms, 3.9x |
| colourings of a map, from facts | 76 ms | 22 ms, 3.4x | 19 ms, 3.9x | 18 ms, 4.3x |
| a light test for each of 200,000 list elements | 312 ms | 204 ms, 1.5x | 222 ms, 1.4x | 241 ms, 1.3x |
| count of the walks of 24 steps, compiled | 1,353 ms | 363 ms, 3.7x | 306 ms, 4.4x | 269 ms, 5.0x |
| count of the strings of 24 bits, compiled | 1,087 ms | 307 ms, 3.5x | 252 ms, 4.3x | 229 ms, 4.8x |
| permutations of nine, compiled | 423 ms | 120 ms, 3.5x | 99 ms, 4.3x | 88 ms, 4.8x |
| subsets with a given sum as lists, compiled | 126 ms | 58 ms, 2.2x | 52 ms, 2.4x | 48 ms, 2.6x |
| Pythagorean triples, constraints | 2,224 ms | 623 ms, 3.6x | 512 ms, 4.3x | 463 ms, 4.8x |
| ways to make change, constraints | 816 ms | 222 ms, 3.7x | 190 ms, 4.3x | 178 ms, 4.6x |
| ten queens, constraints | 265 ms | 82 ms, 3.2x | 67 ms, 4.0x | 62 ms, 4.2x |
| magic squares of order 3, constraints | 4.4 ms | 3.8 ms, 1.1x | 4.1 ms, 1.1x | 4.1 ms, 1.1x |

Searches whose answers are large lists gain least, because they spend their
time in the collector. Searches of less than a few milliseconds gain
nothing. On one core, with `INFERA_PARALLEL=0`, and for programs without a
long `findall`, hardly anything is lost: the seven programs of `bench/run.py`
and six with constraints take between 13% fewer and 0.8% more instructions
than before.

A search in which every solution makes very long lists gained little as well,
because compiled code left the first list of more than about 170,000 elements
to the interpreter in every share. That is no longer so: see
[LONG-LISTS](2027-01-01-LONG-LISTS.md). Of 24 lists with a million elements
each, ten cores made 290 ms then and make 140 ms now.

On x86-64 (a Ryzen 5 3600 under Linux, 6 cores with 2 threads each) twelve of
the same searches that take 0.1 s or longer ran 2.4 to 3.5 times as fast on 4
threads and 2.4 to 5.4 times on 12. The light test did not gain: 1.2 times on
4 threads, and on 12 it took 1.1 s instead of 0.8. Most of that has nothing to
do with dividing. The collector uses as many threads as there are, and with a
long list in memory 12 of them take longer than one. The same query takes 0.9 s
with one thread there and 1.8 s with 12, undivided. It was so before.

## Checked

`INFERA_PARALLEL=here:N` gives something away at every Nth place where a
search can stop, whatever it costs, and does all shares on one thread, so
that a run can be repeated. `threads:N` does the same on real threads. With
these:

- `test/SplitTest.hs` runs 11 programs, searches that end at the depth
  limit or are given up part way, and 150 random programs, in several ways,
  and compares each with the undivided search, and the random ones also with
  the reference interpreter. It interrupts six searches about a hundred times
  each. It also requires that much was given away in each of the ways.
- Outside the suite, the 1,565 queries of the examples and tests were
  compared, with 133,000 shares, and 7,000 queries of random programs, with
  20 million shares. Divided and undivided runs did not differ.

`test/cli.py` runs divided searches near the heap limit, four at a time. A
query has to say once that memory has run out, and a session has to go on.

Several faults of this work showed only on repetition. The random test had to
run forty times to find the waiting goals described above and a search that
was interrupted in the middle of a share. A predicate that was compiled twice
and the second notice of a full heap came up when the same program ran three
times at once near its limit.

## Bugs found on the way

These were in the engine before, and had nothing to do with threads.

- A compiled predicate skips a clause that an earlier one rules out. If that
  clause divided by a variable with `/` before the comparison that rules it
  out, the error of a division by zero was skipped as well. `%` was right.
- A cut inside `once`, `not` or a condition of a compiled clause removed all
  choices since the call. Answers were lost, and
  `test/core/parity-local-cut.infera` crashes the version before.
- A cut in one branch of a compiled conditional made the clause's last call
  overwrite a structure that was still in use.
- A branch that reached the depth limit in compiled code took the clauses
  still to be tried with it.
- Compiled code that gave a search up at its heap limit after some solutions
  made a `findall` lose the answers of earlier branches, and a plain call
  repeat its first answers.
- The order of unbound variables, and of hooks, depended on what the search
  had done with the variables before.

## Tried and left

- *Going on in the interpreter* when a compiled search is divided. It is
  several times slower than compiled code, which costs more than a second
  core brings.
- *Cloning the cells of the constraint store* for a share. The state as a
  value is quicker to work out, and the cells can wait until the share begins,
  on the other core.
- *Taking back variable numbers at every backtrack.* All searches would pay
  for it, and only the end of a `findall` matters.
- *A growing native stack or heap inside compiled code.* It was not needed
  once a stopped call could go on elsewhere.
- *Letting a share wait until there is memory for it.* It holds a store while
  it waits, and so did those that waited for it. Under a limit of 1000 MB a
  search that needed 280 MB alone ran out of memory in five of eight runs.

## What this does not do

`forall`, `minimize` and the answers of a query itself are not divided. A
query's answers are wanted one at a time, and it is not known how many.
`minimize` would have to share the best cost found so far. A predicate that
needs well-founded negation, and a program that prints with `note`, run on
one core.
