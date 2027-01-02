# Changelog for Infera

Releases before 3.0 are described on
[GitHub](https://github.com/hyperswine/infera/releases).

## Unreleased

- Native code makes a variable at `A = A` when that is where `A` first
  occurs, as the interpreter does. It made `A` at its next occurrence, so
  `compare` on two unbound variables could put them the other way round
  once a predicate had been compiled.
- `examples/breadboard.infera` and `examples/breadboard_dc.infera` refuse a
  netlist file whose read fails part of the way through. They planned or
  simulated the lines before the failure as if the file ended there.
- The breadboard planner's exact search is faster and gives the same
  plans: the magnet circuit takes 6.7 s on mini170 where it took 12.9 s,
  and 1.8 s on half400 where it took 5.1 s.
- New module `std/set`: sets of terms as balanced trees, with `empty_set`,
  `in_set`, `put_set`, `del_set`, `list_to_set`, `set_to_list`,
  `set_size`, `set_union`, `set_intersection`, `set_difference` and
  `set_subset`. `in_set` with an element that is not ground gives each
  matching element, as `member` does on a list.
- New module `std/queue`: first-in, first-out queues, with `empty_queue`,
  `push_queue`, `push_all_queue`, `pop_queue`, `list_to_queue`,
  `queue_to_list` and `queue_size`. A breadth-first search that reaches
  all 20000 nodes of a graph took 6.8 s with a list as its queue and a
  list as its visited set, and takes 0.15 s with the two modules.
- `std/assoc` has `del_assoc K M V N`, which takes a key out, and
  `map_assoc G M N`, which changes every value.
- `std/clpq` keeps its variables, rows, bounds and values in `std/assoc`
  trees where it kept lists ordered by number. Answers are the same. A
  chain of 40 variables with 79 inequalities and a minimum took 6.4 s
  and takes 1.4 s; 20 variables that all occur in 20 inequalities took
  10.1 s and take 5.2 s.
- Removed 33 `unsafe` declarations in `std/clpq` and 9 `partial`
  declarations in four examples that `infera check` reported as
  unnecessary.
- Preserve variable age in unconstrained `minimize` results, including
  when a worker finds the winner. Shared structures stay shared and
  unchanged inputs are no longer copied for every candidate.
- Keep fast counting for `aggregate_all count (between Lo Hi X) N`
  when a goal waits on an unrelated variable. Hooks on X or its aliases
  still see every integer.

## 3.0.0-beta.3

- **Negations, `forall` and `minimize` use the other cores.** A long
  `not`, `forall` or `minimize` without constraints gives parts of its
  search to idle cores, as a `findall` does. The outcome is that of one
  core: the first solution ends a negation in every part, faults count as
  before, and of several cheapest solutions the first wins. A `forall` over
  400 heavy checks ends 3.5 times as fast on a Mac mini M4. See
  [PARALLEL-NEGATION-MINIMIZE](docs/2027-01-01-PARALLEL-NEGATION-MINIMIZE.md).
- A `minimize` whose goal posts a constraint in one branch and builds a
  structure in a later one could end with the internal fault
  `exportTerm: functor word outside a structure`, when memory was collected
  between the two. Fixed.
- `aggregate_all count (between Lo Hi X) N` counted all the integers when
  a goal waited for `X` (`freeze`), without letting it see them. It now
  counts those the waiting goal accepts.
- **Long lists in compiled code.** Compiled code left a list of more than
  about 170,000 elements to the interpreter. It now gets more room when a
  call fills its cells with something that stays: a list of a million
  elements is made and mapped 3 to 5 times as fast. See
  [LONG-LISTS](docs/2027-01-01-LONG-LISTS.md).
- **No more square time for a choice at the end of a list.** A compiled
  predicate such as `last_of [X] X. last_of [_ | T] X <- last_of T X.`,
  called on a list that compiled code had made, went down the whole list for
  each tail: 10 s for 80,000 elements, now 0.15 s.
- **Two threads for the collector.** The Haskell collector used one thread
  for each processor. On a machine with twelve that made many queries up to
  twice as slow. See
  [COLLECTOR-THREADS](docs/2027-01-01-COLLECTOR-THREADS.md).
- **A long `findall` uses the other cores.** When a `findall`, `bagof`,
  `setof` or `aggregate_all` has run for about a millisecond and a processor
  core is free, part of its search goes to that core, and so on until the
  search is done. The compiler and the engine choose where to divide;
  programs stay as they are. The solutions, their order, faults and limits
  are those of a search on one core. On ten cores a search of a second or so
  ends about five times as fast. Short searches take as long as before, and
  `INFERA_PARALLEL=0` keeps every search on one core. See
  [PARALLEL-FINDALL](docs/2026-12-31-PARALLEL-FINDALL.md).
- **A cut inside `once`, `not` or a condition stays inside in compiled
  clauses.** In a clause that had been called often enough to be compiled,
  such a cut also removed the choices made before it: answers were lost, and
  the process could crash. Clauses without a cut were never affected.
- **No answers are lost when compiled code gives a search up part way.** A
  branch that reached `--max-depth` took the clauses still to be tried with
  it, so that `aggregate_all count` over four facts could say 2. A search
  that met its heap limit in compiled code could lose the answers of earlier
  branches of a `findall`, or give an answer twice.
- **A division by zero is no longer skipped in compiled clauses.** With
  `p N low <- N < 1` and `p N high <- V is 6 / N, N > 1`, `p 0 X` gave `low`
  without the error once `p` had been compiled, because the second clause
  cannot hold as well. `%` was right.
- **Long lists are checked in a loop.** Whether a term is ground, and whether
  a variable occurs in it, took a stack as deep as the list. A search whose 24
  branches each build a list of a million numbers and count it takes 0.36 s
  instead of 1.2, and 136 MB instead of 310.
- **Unbound variables are ordered by age, always.** `compare`, the sorts and
  the hooks of attributed variables could take the newer of two variables
  first if the query had used it in a constraint or an earlier answer.
- **Faults that read the same are listed once.** A query that met one fault
  in many branches could list it for each.
- **`infera check` is faster.** It takes a third of the time on the shipped
  examples, and an eighth with a thread for each file. The output is the
  same. See [CHECK-SPEED](docs/2026-12-31-CHECK-SPEED.md).
- **`clpq.lin` no longer accepts some systems that have no solution.** An
  equation solved for a variable without bounds did not recheck the
  inequalities already posted, so an inequality followed by equations that
  contradict it could succeed with values that break it. It now fails.
- **`clpq.lin` is faster on systems of equations.** Variables fixed by the
  constraints are read off the tableau instead of found by two optimisations
  each. `examples/magnet_sim.infera` takes 47% fewer instructions. See
  [CLPQ-FORCED-VALUES](docs/2026-12-30-CLPQ-FORCED-VALUES.md).
- **`io` loops take a third fewer instructions per turn.** Whether a goal of
  an `io` clause is an effect, and which clauses a call enters, is worked out
  once per clause instead of by name on every turn. Answers and faults are the
  same. See [IO-TURN-COST](docs/2026-12-30-IO-TURN-COST.md).
- **`io` loops with integer guards and steps are faster.** A block such as
  `{ N < Max, M is N + 1 }` is decided without starting a search when its
  operands are integers that are known. A counter loop takes half the
  instructions per turn; loops with other work in the block gain less.
  Answers and faults are the same. See
  [IO-TURN-COST](docs/2026-12-30-IO-TURN-COST.md).
- **Programs start faster after their first run.** The proofs that decide
  which recursive predicates are tabled are kept per program in
  `$XDG_CACHE_HOME/infera/proofs` and reused while the program, the files it
  imports and `infera` itself are unchanged. A program that uses a standard
  module starts with 35 to 46 percent fewer instructions. Answers and tabling
  are the same. `INFERA_PROOF_CACHE=0` turns it off. See
  [PROOF-CACHE](docs/2026-12-30-PROOF-CACHE.md).
- **The breadboard example is a planner.** `examples/breadboard.infera` used
  to run a placer that counted jumpered nets instead of wires, fixed each
  part's row by its position in the list, and gave no answer in a minute for
  eight parts. It now places parts one at a time under a budget of jumper
  wires, with real lead spans, chips across the gap, three-leg parts, power
  rails and SPICE-style netlist files, and checks each result against the
  netlist with code the search does not share. Eight parts take 0.4 s. The
  CLP(Z) placer is kept as `test/fixtures/breadboard_bnb.infera` for the
  branch-and-bound tests. See `docs/2026-12-29-BREADBOARD-PLANNER.md`.

- **Load, limit and parse messages read the same on every command.** A file
  that will not load is reported by `query`, `run` and the REPL's `:load` as
  `check` reports it: place, `error [code]`, sentence and source line. The
  `Fault: load-error` line and the `io-error: ("main",3):`, `unsafe-call:`
  and `dynamic-with-clauses:` tags in front of those sentences are gone. A
  parse error is one sentence, such as ``I didn't expect `[1` here.``, in
  place of the parser's list of every token it would accept, so the
  `message` of `check --json` is a single line. The depth limit and the heap
  limit each have one wording (`I reached the search depth limit, so …` and
  `I ran out of memory: …`). The recursion warning names the clause's own
  variables, and a fault frame shows an `io` predicate at the arity the
  source wrote (`main/1`). Codes, ranges and exit statuses are unchanged.
  Scripts that matched `Search depth limit reached`, `Fault: load-error` or
  the tags need the new text. See
  `docs/2026-12-29-ERROR-MESSAGE-STYLE-AUDIT.md`, section 6.

- **Runtime faults are sentences with stable codes.** The faults the engine
  raises (unbound arithmetic, division by zero, declared modes, sorts and
  determinism, CLP(Z) and type expectations) are full sentences in the
  checker's voice, such as ``I expected a value of sort `int` for argument 1
  of `fact/2`, but I found `a`.`` The `mode error:`, `sort error:`,
  `determinism error:` and `type error:` prefixes are gone, and an unbound
  variable is called that in place of `_G0`. `query --json` gains
  `errorCodes`, one stable code for each entry of `errors`
  (`division-by-zero`, `input-not-ground`, `sort-mismatch`, `determinism`
  and so on; `docs/REFERENCE.md` lists them). Match on the codes: the
  sentences in `errors` changed here and may change again. The faults of
  `run` and of the io runtime (closed handles, `fmt` strings, backtracking
  across an effect, facts of a predicate that is not `dynamic`) are full
  sentences too, each with its own code; none is a bare fragment such as
  `closed or invalid handle`.

- **Faults use the program's variable names.** A fault names a variable as
  the query or the clause wrote it: ``I can't evaluate the arithmetic
  expression `Y + 1` because `Y` is still unbound.`` The `Goal:` line under a
  fault of `run` shows the goal as written, `say (fmt "~d" [Acc])`, without
  the world pair and without `_G0`. A variable that only a called clause
  knows is "an unbound variable", or `_` inside a term.

- **Import, namespace, alias and command-line messages are sentences.**
  ``I can't find the import `./nope`.``, ``Two imports are named `shapes`.``,
  ``I can't find `missing` in the namespace `shapes`.``, ``I don't know the
  option `--bogus`.``, ``I can't read `missing.infera`.`` An unknown
  namespace is told to import `std/NAME` only when that standard module
  exists, and the error points at the goal that uses the name, not at the
  start of the clause. An unreadable import gives the operating system's
  reason without the raw exception. Scripts that matched `cannot find`,
  `cannot read`, `unknown option` or `unknown command` on stderr need the new
  text; exit statuses are unchanged.
- **Type expectations have one wording each.** What a built-in expected is
  a named kind with one phrase: `an integer for the `fmt` directive `~d``,
  `a port from 0 to 65535`, `a sort order (`lt`, `lte`, `gt` or `gte`)`. A
  removed name is in backticks: `` `writeln/1` was removed in Infera 3.0.
  Use `say (wr T), say nl` in an io predicate, or `note T` to debug
  instead.`` A search the native engine gives up on has the code
  `search-abandoned`.

- **`trace` names variables.** A trace line shows a variable under the name
  its clause or the query gave it, `Call len [b] M`, and its fault is the
  same sentence the other commands print. A variable nothing names keeps its
  `_G` number, and within one line a name stands for one variable only. The
  port words (`Call`, `Exit`, `Redo`, `Fail`, `Cut`, `Exception`) and the
  layout of a line are unchanged.
- **Checker notes and the recursion reason are tidied.** Predicate keys and
  sorts in arity, sort and well-founded notes are in backticks. The reason
  inside the recursion warning reads as part of the sentence: ``no argument
  of the call `count M` in clause 1 of `count/1` certainly gets smaller; an
  integer that counts down needs a lower/upper guard before the call``. A
  call that does not meet its callee's proof says so. The old-extension
  warning of `query` and `run` has the form `FILE:1:1: warning
  [old-extension]: ...`, as `check` prints it. The editor's own failure
  messages start `I can't run compiler diagnostics`.

## 3.0.0-beta.2

- **Proper-list termination proofs.** `check` previously warned that ordinary
  list code might not terminate unless both the list and every element were
  ground, forcing 36 redundant `partial` annotations across `std` and examples.
  Descent by list length only needs a closed list spine, so `check` now proves
  termination for proper lists (and flags newly redundant `partial` markers as
  `unnecessary-partial`; tabling is unchanged):
  ```prolog
  # Before: warned as potentially non-terminating without `partial`.
  # Now: proved to terminate because the list spine is closed.
  findall X G Xs, sum_list Xs S
  maplist p Xs Ys, sum_list Ys S
  ```
- **Constant-memory recursion and tail calls.** A tail-recursive loop in the
  Lisp example exhausted a 768 MiB heap at 8,192 turns and slowed down
  quadratically because ending an if-then-else branch, disjunct, called goal,
  or grammar body still suspended an empty continuation frame, and GC copied
  shared continuations once per choice point (killing 4,000-level recursions).
  `pendingGoals` now skips empty frames, shared continuations are collected
  once, and branch-ending calls count as tail calls for `--max-depth`
  ([details](docs/2026-12-22-RECURSION-MEMORY.md)):
  ```prolog
  # Before: left one empty frame per turn (quadratic time, OOM at 8,192 turns).
  # Now: constant memory, linear time, and not stopped by --max-depth.
  count N <- (N = 0 -> true ; M is N - 1, count M).
  ```
- **Constraint variables and frozen goals across `io` boundaries.** Exporting
  engine state read the next free variable ID *before* naming newly created
  variables and omitted the list of attributed variables. As a result, binding
  a frozen variable in an `io` clause head or effect result silently dropped
  its woken goal, and an `io` call after a constraint goal that created fresh
  variables could fail or bind the wrong variable:
  ```prolog
  # Bug fixed: fresh variables made inside `{ ... }` no longer collide with
  # subsequent `io` calls, and frozen goals wake when bound by `io`.
  { X in 1..9, length L 3 }
  ```
- **`phrase_from` unbound variable hang.** When a grammar matched a variable
  without binding it, `phrase_from` wrote the variable back into the caller's
  substitution bound to itself, creating a dereference cycle that hung the next
  goal reading it. Unbound grammar variables now stay unbound.
- **Constant-memory `io` loops and zero-copy large values.** The old recursive
  `io` interpreter kept every prior state and substitution alive, and each pure
  goal set aside an 8 MB store and deep-copied every reachable value—making
  servers, filters, and loops passing large tables or lists grow slower and
  heavier on every turn. The new stack-based `io` runtime drops dead bindings,
  runs tail-recursive `io` loops in constant memory, keeps large values in the
  engine store across pure goals, and invalidates answer tables after each pure
  goal when dynamic facts exist ([details](docs/2026-12-23-IO-MEMORY.md)).
- **Linear-time string handles and parsed-handle reads.** String handles stored
  the full text plus an offset, re-counting from the start on every read and
  rebuilding the whole string on every write (writing 4,000 lines allocated
  3.4 GB). Plain reads after `phrase_from` also retained 44 bytes per character
  in the parser read-ahead. Handles now hold only the remaining text/chunks,
  and post-`phrase_from` reads leave nothing behind.
- **Faster startup and `check` on `std/assoc`.** Programs whose recursive
  predicates used `std/assoc` took ~1 s to start and ~2 s in `infera check`—slow
  enough to drag down everyday development. Profiling showed 96% of the time
  went into recomputing the same transitive closure in `compareNorm` once per
  candidate pair. Computing closed `Bounds` once per clause path cut startup to
  ~0.1 s and halved `check` time with identical proofs and tabling
  ([details](docs/2026-12-23-TERMINATION-SPEED.md)).
- **Work beside constraints.** One pending constraint or frozen goal made
  unrelated work grow quadratically: an `io` loop copied its whole state every
  turn, and each `str_num`, `str_concat` or similar builtin rewrote the
  constraint store. 5,000 turns of a loop that updates a table took over 15 s
  and now take 0.2 s; 20,000 calls of `str_num` took over a minute and now take
  0.14 s. Goals that reach no constrained variable now leave the constraints
  alone ([details](docs/2026-12-25-CONSTRAINTS-ASIDE.md)):
  ```prolog
  # Before: every later turn paid for X. Now: only goals about X do.
  main _ -> { X in 1..9, X #> 3 }, long_loop 5000, { label [X] }, say (wr X).
  ```
- **Variables named in a condition.** A loop that named a variable in a
  condition and dropped it again searched all named variables on every turn.
  80,000 turns took 61 s and now take 0.16 s.
- **Compilation on demand.** A predicate is compiled to native code at its
  64th call, so short programs no longer wait for the compiler.
  `INFERA_JIT_THRESHOLD` sets another number.
- **Library reference.** [docs/LIBRARY.md](docs/LIBRARY.md) and the
  [website](https://hyperswine.github.io/infera/builtins.html) list every
  builtin, effect and standard predicate with checked examples. The VS Code
  extension shows the same text, also for `dcg.integer` and other names of
  standard modules, and completes them after the dot.

## 3.0.0-beta.1

The beta freezes the 3.0 language and CLI. The executable reports the
package version 3.0.0. Install the matching VS Code extension 3.0.0 from
the release assets. The [reference](docs/REFERENCE.md) lists the commands,
their options and JSON fields.

Since alpha.1, Core owns well-founded evaluation and query-local boxed
values. The compiler specializes named callbacks through simple fold
wrappers. Diagnostics pinpoint calls and offer repairs. Generated tests
compare answers across the reference interpreter, Core and JIT.

Inferred clause selection preserves errors from later alternatives. For
example, a successful first answer no longer hides an invalid comparison
that runs before a failing test in the next clause.

Operator implementation names such as gt, plus and unify remain reserved in
imported modules. Rename conflicting predicates before importing the file.
The converter is bundled with the standard modules. Preview lexical changes
with --dry-run and run the conversion on a copy to get compiler diagnostics.


3.0 freezes the language and the command line. The whole plan is in
[docs/2026-12-17-V3-PLAN.md](docs/2026-12-17-V3-PLAN.md).

### Migrating from 2.x

| 2.x | 3.0 |
| --- | --- |
| `foo.nprolog` | `foo.infera`; 3.x still reads the old name, with a warning |
| `infera FILE` (queries, then the prompt) | `infera query FILE` for the queries, `infera repl FILE` for the prompt |
| `infera` (the prompt) | `infera repl` |
| `infera --trace FILE "goal?"` | `infera trace FILE "goal"` |
| `infera FILE +RTS -M4g -RTS` | `infera query --memory 4G FILE`; `GHCRTS=-M4g` still works |
| `INFERA_MAX_DEPTH=N infera ...` | `infera query --max-depth N ...` |
| `run FILE a +RTS -s` gave `-s` to the runtime | the program receives `+RTS` and `-s` like any other argument |
| a query that failed or faulted in a file exited 0 | exit 1 (no answer) or 2 (no result) when a goal is given; see the table below |
| errors, `false.` and depth messages mixed on stdout | answers and `false.` on stdout, everything else on stderr |
| `.infera_history` in the current folder | `$XDG_STATE_HOME/infera/history` (`~/.local/state/infera/history`) |
| `infera reg mymod.infera`, `neoprolog.conf`, `infera.conf` | nothing: delete the configuration files |
| `<- import "mymod#3f2a...".` | `<- import "./mymod".`, the path relative to the importing file without the extension |
| `mymod:greet X` | `mymod.greet X` (a full stop, no spaces) |
| `<- import "std/str".` then `split S "," P` | `str.split S "," P`, or `split <- alias str.split.` once in the file |
| `freeze`, `when` after importing `std/coroutine` | `coroutine.freeze`, or an alias |
| `false` | `fail` |
| `all_distinct Vs` | `all_different Vs` |
| `labeling Vs` | `label Vs` |
| `labeling [min Cost] Vs` | `minimize Cost (label Vs)`: the same branch and bound |
| `memberchk X L` | `once (member X L)` |
| `dif A B` | `A != B`; with `std/coroutine` loaded it suspends as `dif` did |
| `p : unsafe.` for recursion not proved total | `p : partial.`; `unsafe` is for cut, dynamic facts and output |
| `findall Z G L` gave `L = [Z, Z]` (the caller's variable in every answer) | each answer is a copy: `L = [_0, _1]` |
| `X #= rat 5 2`, `X #= 2.5` stayed as a constraint that could never hold | a fault: `CLP(Z) needs an integer here` |
| a float result of NaN (`I - I` for an infinite `I`) | an arithmetic error, like division by zero |
| `write T`, `print T`, `writeln T`, `nl` in a predicate | `say (wr T)`, `say nl` in an `io` predicate; `note T` writes to stderr for debugging |
| `> emit (report X)?` | `main` with `say (report X)`, run by `infera run`; or `> text (report X) S?` |
| `read_file "p" S`, `phrase_from_file G "p"` in a query or pure predicate | `open` and `phrase_from`, or `phrase_from_file`, in an `io` predicate |
| a query calling an `io` predicate ran its effects | `effect-in-query` error; `:do GOAL` in the REPL runs it |
| converting by hand | `python3 scripts/convert-to-3.py PATH...` does the mechanical parts |
| `boolean:attr_unify_hook` | `boolean.attr_unify_hook` |
| a module's names reached through another import | import the module where it is used: imports are not transitive |
| `<- noprelude.` in the main file disabled the prelude everywhere | it applies to its own file |
| defining `append/3` replaced the library's `append` everywhere | it replaces the name in your file only; `list.append` reaches the library's |
| clauses for a builtin warned (`shadowed-builtin`) and never ran | an error, `builtin-redefined`: rename the predicate |

### Changed

- **The command line** is `run`, `query`, `check`, `trace`, `repl` and `help`,
  with one option parser: options may follow the file (except for `run`), and
  an unknown option or command is an error with status 2. `query` takes
  `--json` and `--limit N`; every command takes `--memory SIZE` and
  `--max-depth N`. `--version` prints the version.
- **Exit statuses** are the same for every command: 0 success, 1 a negative
  result (no answer, only undefined answers, `main` failed, `check` found
  errors), 2 no result (wrong usage, an unreadable file, a load error, a fault,
  or a search stopped by the depth or memory limit), N for `halt N`. Running
  out of memory now exits 2 with one `Error:` line, where the runtime used to
  exit 251 and suggest `+RTS -M`.
- **The banner** appears only in `repl`.
- **`findall` copies each answer.** Variables still unbound in an answer are
  fresh, including the caller's own; `bagof`, `setof` and `aggregate_all`
  already did, and now all four agree.
- **A CLP(Z) constraint on something that can never be an integer** (an atom,
  a float, a string, a compound that is not arithmetic) is a sort error, as
  binding a constrained variable to one already was.
- **NaN is an arithmetic error.** Infinities stay numbers.
- **One way to do IO.** Queries are pure; output and file reads are effects
  of `io` predicates, started by `infera run` or `:do` in the REPL. `text G
  S` gives a grammar's text as a string, and `note T` writes to stderr for
  debugging. The 20 examples that printed from queries have a `main`, which
  prints what the queries printed.
- **`partial`** acknowledges recursion that is not proved total, which `unsafe`
  used to cover. `unsafe` keeps cut, dynamic facts and output. Unnecessary
  markers are reported as `unnecessary-unsafe` and `unnecessary-partial`.
- **Every file is a namespace.** `<- import "std/dcg".` and
  `<- import "./lib/shapes".` make `dcg.number` and `shapes.area` callable;
  `as NAME` renames, and two imports with one name are an error. Everything a
  file defines is public, and imports are not transitive.
- **Aliases**: `number <- alias dcg.number.` lets one file write `number`. It
  is resolved when the file loads and covers every arity.
- **A goal on the command line or at the prompt is read as the file reads its
  own queries.** The file's aliases and the names it gave its imports
  (`<- import "std/dcg" as d.`) apply to `infera query FILE GOAL`, `infera
  trace` and the prompt, where an alias used to be an unknown predicate.
- **Clauses for a `dynamic` predicate are an error** (`dynamic-with-clauses`),
  in `check` and when the file loads. A dynamic name's facts come only from
  `assert`; before, such clauses hid every asserted fact without a message.
- **The standard library stands on its own.** A bare name means the file's own
  predicate, then an alias, then the prelude, then a builtin, wherever it is
  written (also as data, as in `maplist double Xs`). A library therefore always
  calls its own definitions, and its helpers never meet a program's names.
- **Defining a builtin is an error** (`builtin-redefined`), where it was a
  warning and the clauses never ran.
- **Unknown directives are errors** again, as in 2.x before the standard
  library was embedded.

- **The repository is `hyperswine/infera`**, was `hyperswine/NeoProlog`. GitHub
  redirects links, clones and downloads. The documentation site does not
  redirect: it is now at <https://hyperswine.github.io/infera/>.
- **Licence: MIT**, was GPL-3.0-only.
- **Source files end in `.infera`.** `infera check` reports `old-extension` once
  for each `.nprolog` file, and commands that run a file warn on stderr.

### Fixed

- `label` and `minimize` run the attribute hooks of each value before
  choosing the next variable, on both engines. They ran them only once at the
  end, so `coroutine.freeze X (X > 1), X in 1..3, label [X]` gave `X = 1`.
- `std/clpq` prints its residuals as `lin` goals again; since attribute goals
  became grammars they printed the solver's internal state.
- `X > -1` and `X < -1` parse; a space before a negative number made `<` and
  `>` a syntax error.
- A CLP(Z) domain with neighbouring holes printed empty ranges such as
  `12..11`.
- `get_attr V clpz D` gives `D = inf .. sup` for a variable that CLP(Z)
  constraints mention but no domain narrows; it failed.
- With attributed variables in the program, which importing `std/coroutine` is
  enough for:
  - `call true` and `call fail` work; they reported an unknown predicate.
  - `!` as data stays `!`; it became an internal term such as `$cut -1`.
  - A goal held in a variable keeps its own cuts and conditions, as it already
    did in other programs.

### Added

- `check --json` reports `tabled` for each predicate. The tabling rule is
  written down in the README and frozen for 3.x.

- Attributed variables run on the fast Core engine, and CLP(Z) is an
  attribute module: `get_attr V clpz D` reads a domain, and a library may
  define `domain_hook` to hear when CLP(Z) narrows one of its variables.
- `std/clpz`: the global constraints `sum`, `element` and `cumulative`, on
  the same table of native propagators as the builtin `all_different`.
- `std/bdd`: reduced ordered binary decision diagrams as plain values,
  with model counts and weights.
- `std/clpb`: Boolean constraints (`sat`, `taut`, `sat_count`, `bool_label`).
- `std/clpq`: exact linear constraints over the rationals (`lin`,
  `lin_entailed`, `lin_min`, `lin_max`, `rat_float`), with answers projected
  onto the query's variables. A variable with a CLP(Z) domain brings its
  bounds into `lin`, and they follow as CLP(Z) narrows it.
- `std/delimited`: `reset`, `shift`, `resume` and `run` for pure code.
- Examples `mortgage`, `blending` and `circuit_equiv`; `job_shop`,
  `timetable` and `probabilistic` use the new libraries.

- `scripts/convert-to-3.py` converts 2.x programs: extensions, imports and
  qualified names, aliases for imported standard names, removed names, and
  `unsafe` split into `partial` and `unsafe` as `infera check` reports them.

### Removed

- The public Haskell library. Its modules are now the private sublibrary
  `infera:internal`, which only this package's executable, tests and
  benchmarks use.

- `write`, `print`, `writeln`, `nl` as a goal, `emit`, `read_file` and
  `phrase_from_file` outside `io`: each is an error naming its replacement.
- `false`, `all_distinct`, `labeling`, `memberchk` and `dif`, which repeated
  `fail`, `all_different`, `label`, `once (member ..)` and `!=`. Each is an
  error naming its replacement (`removed-name` in `check`), and the names are
  free for a program to define.
- `infera reg`, `neoprolog.conf`, `infera.conf` and module IDs (`"name#hash"`).
  Both forms are reported with the new spelling.
- The older of the two fast engines, which only tracing still used. Traces now
  come from the reference engine. No program changes meaning.

- The Homebrew formula in this repository. The maintained one is in
  [hyperswine/homebrew-tap](https://github.com/hyperswine/homebrew-tap).
