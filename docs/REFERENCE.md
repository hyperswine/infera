# Infera 3.0 reference

A file contains clauses, declarations, directives and queries. Save this example as `route.infera` and run `infera query route.infera`.

```infera
edge a b.
edge b c.
path : table.
path X Y <- edge X Y.
path X Y <- path X Z, edge Z Y.
> path a Place?
```

The answers bind `Place` to `b` and `c`. Run `infera query route.infera "path b Place"` to supply a goal instead. Check a program without executing it with `infera check route.infera`.

## Terms and search

Lowercase names are atoms. Uppercase names and names starting with an underscore are variables. Each bare `_` is fresh. Space separates arguments. Parentheses group a compound argument, as in `visit (station a) Time`. Lists use `[]`, `[a,b]` or `[Head | Tail]`. Double quotes delimit strings and single quotes delimit characters. A hash starts a line comment except in constraint operators.

A fact ends in a period. A rule joins its head and body with `<-`. A query starts with `>` and ends with `?`. A comma sequences goals. A semicolon offers alternatives. `(C -> T ; E)` selects a branch using the first solution of C. `once G` keeps the first solution. `!` commits within the current predicate. `call F X Y` appends arguments to a callable atom or compound.

`=` unifies terms with an occurs check. `==` tests identity without binding. `!=` expresses disequality. `Y is Expr` evaluates arithmetic. Division by zero and results that would produce NaN raise arithmetic errors. Collectors such as `findall Pattern Goal List` copy each solution with fresh unbound variables. A collector that takes long gives parts of its search to other processor cores. Its solutions, their order and its faults are those of a search on one core.

## Declarations and recursion

`double : det (int: <=) (int: =>).` declares a ground integer input and a ground integer output. Use `<=>` when neither end requires groundness. Sorts include `any`, `int`, `float`, `num`, `str`, `atom`, `char` and `list SORT`. The first alternative whose inputs are ground applies. `det` and `semidet` commit to the first solution. `det` and `multi` require a solution. `nondet` permits zero or more.

The declaration flags are `table`, `notable`, `index`, `noindex`, `unsafe`, `partial`, `dynamic` and `io`. Use `partial` to acknowledge unproved termination and `unsafe` for cut, dynamic updates and diagnostic output. Use `dynamic` for runtime facts, `io` for predicates that perform effects, and `index` or `noindex` to control indexing.

Untabled search follows clause order and preserves duplicate proofs. Tabling computes distinct answers to a fixpoint. Their order is unspecified. With the global default enabled, recursive pure predicates are tabled unless the 3.0 analysis proves termination by a decreasing measure. Finite-domain proofs retain tables. Explicit `notable` takes precedence over `table`, followed by the global default. Inspect `tabled` with `check --json`. Request `table` explicitly for memoization even when descent is provable. Negation through a recursive table may return an undefined answer.

## Modules and effects

Import files with `<- import "./lib/routes".` and call `routes.path a X`. Paths are relative to the importer. Use `as NAME` to rename an import or `path <- alias routes.path.` to introduce a local alias. Imports apply only in their own file. Local definitions take priority over aliases and the prelude of `std/list`, `std/order` and `std/aggregate`. Disable the prelude with `<- noprelude.`. Builtin name and arity pairs are reserved. Imported files must also avoid operator implementation names such as `gt`, `plus` and `unify`.

Queries are pure. `infera query`, `infera trace`, REPL `?`, and REPL `:trace` reject effectful goals and `io` predicates with `effect-in-query`. A grammar uses `->`, with pure subgoals in braces. Use `phrase G Input` to parse and `text G S` to render. For effects, declare `main : io.` and define a grammar such as `main Args -> say (wr Args), say nl.`. Start it with `infera run FILE ...`. The REPL accepts `:do GOAL` for effects.

## Constraints

`[X,Y] in 1..9, X + Y #= 10, all_different [X,Y], label [X,Y]` enumerates integer solutions. Use `minimize Cost (label Vars)` to optimize. CLP(Z) rejects noninteger expressions. Import `std/clpz` for global constraints, `std/clpq` for exact rational linear constraints, `std/clpb` for Boolean constraints and `std/coroutine` for delayed goals. The shipped examples include job scheduling, blending, circuit equivalence and coroutines.

## Process and JSON contracts

Answers go to stdout. Diagnostics and trace events go to stderr unless requested as JSON. Status 0 means success, 1 a negative result and 2 a usage, loading, resource or execution error. An explicit `halt N` sets the status to N. With no explicit goal, a completed query file succeeds even if a goal has no answers. A goal with only undefined answers returns 1. A requested answer limit truncates enumeration normally.

`query --json` returns an object containing `queries`. Each entry has `goal`, `answers`, `errors`, `errorCodes`, `limited` and `incomplete`. `errorCodes` holds one stable code for each sentence in `errors`, in the same order: `unbound-arithmetic`, `integer-expected`, `number-expected`, `division-by-zero`, `negative-exponent`, `not-a-number`, `undefined-predicate`, `input-not-ground`, `output-not-ground`, `sort-mismatch`, `determinism`, `clp-not-integer`, `unbounded-domain`, `type-mismatch`, `not-dynamic`, `read-only-attribute`, `fmt-arguments`, `fmt-directive`, `effect-in-query`, `search-abandoned`, `depth-limit` and `out-of-memory`. A program that `run` stops prints the same sentences after `Fault:`; the kinds only `run` raises are `main-not-io`, `io-failure`, `effect-output-mismatch`, `effect-choice-point`, `effect-backtrack`, `effect-in-condition`, `effect-in-text`, `effect-arity`, `io-disjunction`, `io-grammar-failed`, `text-grammar-failed`, `world-not-current`, `world-not-fresh`, `invalid-handle`, `process-stream`, `stream-offset`, `input-failure`, `output-failure` and `poll-failed`. Match on the codes; the sentences may be reworded. Answers contain `bindings` as rendered terms by variable name, `constraints` and `undefined`.

`check --json` returns `diagnostics` and `predicates`. Diagnostics contain `file`, `severity`, `code`, `message` and `range`. Start and exclusive end positions use zero-based lines and UTF-16 character offsets. Predicate entries contain `file`, `name`, `arity`, `line`, `recursion`, `unsafeReason`, `tabled` and `verdict`.

The 3.x compatibility promise covers accepted programs, their answers, the tabling decision, the command line and JSON fields. Diagnostic wording, performance, editor features and Haskell internals can evolve. See the [migration guide](../CHANGELOG.md) for 2.x replacements.

## Command help

```text
Usage: infera COMMAND [OPTIONS] ...

Commands:
  run [OPTIONS] FILE [ARGS...]  run main; everything after FILE goes to the program
  query [OPTIONS] FILE [GOAL]   run the file's queries, or GOAL
  check [OPTIONS] FILE...       report diagnostics; runs nothing
  trace [OPTIONS] FILE [GOAL]   like query, with events on stderr
  repl [OPTIONS] [FILE]         the interactive prompt
  help [COMMAND]                this summary, or one command's options

Options:
  --version                     print the version
  --help, -h                    show help for Infera or a specific command

Exit status: 0 success, 1 a negative result, 2 no result (wrong usage,
a file that cannot be read or loaded, a fault, a limit), N after halt N.
Run 'infera help COMMAND' for a command's options.

Usage: infera run [OPTIONS] FILE [ARGS...]

Run main; everything after FILE goes to the program.

Calls main with ARGS as a list of strings. Options go before FILE.
Exit status: 0 when main finishes, 1 when it fails, 2 on a fault,
N after halt N.

The proofs that decide tabling are kept for each program in
$XDG_CACHE_HOME/infera (~/.cache/infera), also by query and trace.
Set INFERA_PROOF_CACHE=0 to work them out on every start.

A findall, negation or minimize that takes long uses the other cores,
also under query and repl. Set INFERA_PARALLEL=0 to keep to one.

  --memory SIZE    heap limit, such as 512M or 4G (default: 3/4 of memory)
  --max-depth N    stop searches deeper than N calls; reported as a limit

Usage: infera query [OPTIONS] FILE [GOAL]

Run the file's queries, or GOAL.

GOAL is one query, such as 'path a X'; the closing ? may be left out.
Answers go to stdout, errors and warnings to stderr.

  --json       print the results as one JSON object
  --limit N    stop each query after N answers

Exit status with GOAL: 0 when it has an answer, 1 when it has none or
only undefined ones, 2 on a fault or a limit. Without GOAL: 0 when
every query ran, whatever it answered, 2 otherwise.

  --memory SIZE    heap limit, such as 512M or 4G (default: 3/4 of memory)
  --max-depth N    stop searches deeper than N calls; reported as a limit

Usage: infera check [OPTIONS] FILE...

Report diagnostics; runs nothing.

Exit status: 0 when there are no errors, 1 when there are, 2 when a
file cannot be read.

  --json                       print diagnostics and predicates as JSON
  --stdin PATH                 check the source on stdin as PATH
  --buffer SOURCE SNAPSHOT     with --stdin: read SOURCE from SNAPSHOT

Usage: infera trace [OPTIONS] FILE [GOAL]

Like query, with events on stderr.

Every Call, Exit, Redo, Fail and Cut goes to stderr with its source
location and the calls around it. Answers and exit status as in query.
  --limit N    stop each query after N answers

  --memory SIZE    heap limit, such as 512M or 4G (default: 3/4 of memory)
  --max-depth N    stop searches deeper than N calls; reported as a limit

Usage: infera repl [OPTIONS] [FILE]

The interactive prompt.

Loads FILE and runs its queries first. Type :help at the prompt.
History is kept in $XDG_STATE_HOME/infera (~/.local/state/infera).

  --memory SIZE    heap limit, such as 512M or 4G (default: 3/4 of memory)
  --max-depth N    stop searches deeper than N calls; reported as a limit

Usage: infera help [COMMAND]

This summary, or one command's options.
```
