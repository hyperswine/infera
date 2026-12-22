# Four small command-line tools in Infera

2026-12-22

Run these from the repository root with Infera 3.0.0. The tools are written in
Infera. Python is only needed for the independent tests and timing harness.
Each program accepts `--help`. A filename can contain spaces.

## Filter logs with a regular expression

```sh
infera run examples/rgrep.infera --ast 'a(b|c)*'
printf 'ok\nwarn: 404\nerror: 5 failed\n' |
  infera run examples/rgrep.infera '^(warn|error): [0-9]+'
printf 'a1\nab\nab2\n' | infera run examples/rgrep.infera --full '[a-z]+[0-9]'
```

[The parser](../examples/rgrep.infera) builds terms for the
[existing matchers](../examples/regex.infera). `--ast` prints the term.
The filter compiles a Thompson NFA once and keeps a set of active states.
Search adds a wildcard prefix. `--full` requires the whole line to match.
Use `-e` before a pattern that looks like an option.

- Alternation `|` binds more loosely than concatenation. Postfix `?`, `*` and
  `+` apply to a single atom or parenthesised expression.
- `.` matches one character. Brackets support literals, inclusive character
  ranges and negation. Escape punctuation with a backslash, e.g. `\.`.
- Outer `^` and `$` apply to the **whole expression**. Write `^(a|b)$` for
  clarity. An empty pattern matches every line. Empty branches, counted
  repetition, shorthand classes like `\d` and backreferences are unsupported.
- An optional file follows the pattern. Omit it or pass `-` for standard
  input. Matched lines are printed once, each with a newline. Exit 0 means
  at least one match, 1 means none and 2 means an input or usage error.

The original compiler expanded `A+` into `AA*`, recursively compiling two
copies of `A`. Three nested pluses around one literal needed 22 edges.
A private loop now emits three edges per plus and one copy of the body,
so `((a+)+)+` needs 10. This is a change to the example compiler.

## Run a small Lisp program

```sh
infera run examples/lisp.infera examples/readings.lisp
infera run examples/lisp.infera -e '(define sq (lambda (n) (* n n))) (sq 12)'
printf "(define xs '(3 5))\n(+ (car xs) (car (cdr xs)))\n" | infera run examples/lisp.infera -
```

[The readings script](../examples/readings.lisp) uses a closure to calibrate
a list and passes a predicate to a recursive counter. It prints
`(15 27 21 29 24)` and `2`. The other commands print `144` and `8`.

[The interpreter](../examples/lisp.infera) keeps the line REPL with no
arguments. For a file, `-e` or `-` it reads the complete script before
evaluation. Definitions are silent. A syntax error produces no output and
exits 2. An evaluation error reports the failing form and exits 1. Earlier
results are retained. The language has integers, symbols, proper lists,
quote, `if`, `let`, `lambda` and top-level `define`. Zero is false. Closures
capture locals and resolve globals at call time. Use `;` for line comments.
There is no string type, mutation or guaranteed constant-space tail recursion.

## Extract a field from JSON Lines

```sh
printf '%s\n' '{"items":[{"name":"Ada"}]}' '{"items":[{"name":"Lin"}]}' |
  infera run examples/jsonpick.infera --raw /items/0/name
printf '%s\n' '{"a/b":{"~key":[1,2]}}' | infera run examples/jsonpick.infera /a~1b/~0key
```

[jsonpick](../examples/jsonpick.infera) accepts a pointer and optional file.
It parses each line using [the existing JSON relation](../examples/json_relation.infera).
Use the empty pointer `''` for the entire document, `~1` for a slash and `~0`
for a tilde. Arrays use zero-based decimal indices without leading zeros.
The first matching duplicate object key wins. Output is compact JSON unless
`--raw` selects a string, in which case embedded newlines are printed literally.
The first missing path exits 1. A bad pointer or malformed input, including
a blank row, exits 2. Completed rows remain on stdout. Each record is fully
parsed even if the requested field is near the start. Decimal and exponent
values inherit the JSON relation's floating-point limits.

## Order dependencies or explain a cycle

```sh
printf 'parse check\ncheck build\nbuild publish\n' | infera run examples/tsort.infera
printf 'a b\nb c\nc a\n' | infera run examples/tsort.infera
```

[tsort](../examples/tsort.infera) accepts an optional file. Write `before after`
or a single isolated task on each line. Whitespace separates names and `#`
starts a comment. Duplicate edges are allowed. The tool prints each task
once, after all prerequisites. Unrelated tasks can appear in any order.
A cycle prints a closed path to stderr and exits 1 without printing a partial
plan. A self-edge also counts as a cycle. Invalid rows exit 2.

## Reproduce the checks and timings

```sh
cabal build exe:infera --enable-optimization=2
bin=$(cabal list-bin exe:infera --enable-optimization=2)
python3 test/cli_examples.py "$bin"
INFERA_JIT=0 python3 test/cli_examples.py "$bin"
python3 test/cli_examples.py "$bin" --bench --runs 3
```

The [test](../test/cli_examples.py) runs from a temporary working directory,
checks exit codes and output, compares 13 patterns across 38 lines in two modes
with Python `re`, cross-checks both Infera matchers, exercises multi-chunk
Lisp input and closures, decodes selected values with Python `json` and checks
every edge of a seeded DAG. CI runs the correctness checks. Timing is opt-in.

Local medians in seconds over three fresh processes per cell on an M4 Mac mini,
GHC 9.8.2, Infera `f702aec` with these examples, `-O2`, default JIT,
`GHCRTS="-N1 -M768m"`. Each sample includes startup, source loading, I/O and
execution. The harness verifies the result outside the timed interval.

| Workload and unit of N | 1 | 128 | 512 | 1,024 |
| --- | ---: | ---: | ---: | ---: |
| `(a|aa)+b$` on N copies of `a`, no match | 0.055 | 0.047 | 0.060 | 0.062 |
| Lisp recursive countdown from N | 0.062 | 0.062 | 0.093 | 0.187 |
| `jsonpick /v` on N rows of `{"v":1}` | 0.067 | 0.205 | 0.653 | 1.262 |
| Dependency chain, N edges | 0.058 | 0.181 | 0.524 | 1.059 |
| One prerequisite for N tasks | 0.063 | 0.190 | 0.535 | 1.081 |

### Where to investigate next

1. **Memory in the Lisp evaluator.** A separate countdown reached 4,096 in
   1.13 seconds with about 180 MiB maximum residency. At 8,192 it exhausted
   the 768 MiB heap. Adding `once` around the condition, function and argument
   evaluation did not resolve it. Profile retained bindings and continuations
   before attributing this to the runtime. The input is a tail call in Lisp,
   evaluated through several Infera relations. **Resolved later the same
   day:** three causes were in the engine and one in the example, see
   [RECURSION-MEMORY](2026-12-22-RECURSION-MEMORY.md).
2. **Growing values in I/O loops.** An early sorter updated the persistent
   AVL map on each read. A 768-edge chain took 4.38 seconds with 341 MiB
   maximum residency. Skipping the traversal and output still took 3.96
   seconds. The current version reads rows into a list and builds the map
   in one pure fold. The same chain took 0.78 seconds and 25 MiB. These
   single-run diagnostics used `+RTS -s`. Investigate how much intermediate
   state survives across effect calls. The current sorter stores all rows.
   **Resolved on 23 December:** all of it survived, and every turn copied the
   map. Both are fixed, and the sorter updates its map in the read loop again,
   see [IO-MEMORY](2026-12-23-IO-MEMORY.md).
3. **Small-record throughput.** Even a one-key JSON line costs roughly a
   millisecond at this scale. Compare reading alone, parsing, selection and
   rendering separately before choosing a runtime or grammar optimisation.
   The short regex measurements are dominated by fixed costs. **On 23
   December** the same change to the runtime brought a row to about 0.2 ms.

To reproduce the Lisp limit on the revision measured here, change `8192` to
`4096` for the smaller case. This deliberately sets a heap cap and exited with
a fault at 8,192. Since the fix it prints `0`.

```sh
GHCRTS="-N1 -M768m -s" "$bin" run examples/lisp.infera - <<'LISP'
(define loop (lambda (n) (if (= 0 n) 0 (loop (- n 1)))))
(loop 8192)
LISP
```
