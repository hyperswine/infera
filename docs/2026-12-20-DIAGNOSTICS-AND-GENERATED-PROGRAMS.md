# Friendly diagnostics and generated program tests

**Proposal and implementation record · 20 December 2026 · Infera 3.x**

Originally reviewed against `59246ad`. See the [implementation record](#7-implementation-record) for the scope of the local changes and the commands to reproduce the checks.

Give the person writing a program a precise answer to three questions. Where
did I go wrong? What did Infera expect? What can I try next?

Use the same examples to test the checker and the engine. Start with 128
small, valid programs. For each one, generate a broken sibling with one
known defect, then prove the proposed correction works. For the valid
program, check what it actually does, including what happens on a failed
branch or after the last expected answer.

## 1. What the user should see

With the local Infera 3.0.0 executable, this file produced
`undefined predicate: prcie/2` and highlighted the entire query.

```infera
price tea 3.
> prcie tea X?
```

Here is how `infera check shop.infera` could present the same error.

```text
shop.infera:2:3: error [undefined-predicate]
  2 | > prcie tea X?
    |   ^^^^^
I can't find a predicate named `prcie` that takes 2 arguments.
Did you mean `price`? It's defined on line 1.
```

Keep the first sentence useful on its own in the editor. Use the user's
spelling, variable names and module aliases. Use “I” for what the checker
knows and “you” for an action the reader can take. Omit a suggestion when
the evidence is weak. No generated prose or network service is required.

| Case | Proposed wording | Evidence needed |
| --- | --- | --- |
| `> price tea?` | “You gave `price` one argument. The definition on line 1 takes two.” | Exactly one visible arity. List alternatives when several exist. |
| `> p "bad"?` for `p : det (int: <=).` | “I expected an integer for argument 1 of `p/1`. You supplied the string `"bad"`.” | All applicable declarations agree on this conflict. Point to the literal and the declaration. |
| Missing `.` before the next query | “I expected a period after this fact. Add `.` here before the query.” | A unique insertion at the previous fact's end repairs the parse. |
| Unfinished inline query | “I expected `?` at the end of this query.” | The file contains an inline query. The separate CLI goal allows the question mark to be omitted. |
| `main : io.` called by `> main []?` | “I can't run `main` in a pure query. To run this program, use `infera run shop.infera`.” | Resolved IO entry point. Never run it as part of checking or a quick fix. |
| Recursion warning | “I can't show that this call to `walk/2` gets closer to stopping. Check how `Rest` changes here.” | An identified recursive call and variable. An unproved bound alone says nothing about whether a particular call loops. |

For unknown names, rank only visible predicates of the requested arity
in the relevant namespace. Start with one edit, including transposition,
on names at least three characters long. Suppress ties. Prefer a known
removed-name migration or an exact name with a different arity over a
spelling guess. Respect dynamic declarations and distinguish a call
through an unbound variable from a misspelling.

For overloads, never synthesize one expected signature from incompatible
ones. Explain which candidates remain and why each failed. Keep a normal
failed unification, an empty answer set and an undefined truth value out
of the error list.

## 2. One diagnostic from parser to editor

- **Capture the cause.** [Syntax.hs](../src/Infera/Syntax.hs) already tracks
  heads, goal sites and UTF-16 positions. Preserve parser expectations
  before `parseLocatedFile` turns a bundle into text. Record the callee
  token and argument spans by occurrence, so two identical calls on one
  line can be distinguished. Retain a goal or clause span when a narrower
  one cannot be justified. Never guess an offset by searching the message.
- **Carry facts.** Extend the internal report in
  [Diagnostic.hs](../src/Infera/Diagnostic.hs) with a reason, primary span,
  related sites and optional edit. Reasons include the requested predicate
  key, visible alternatives, argument index and conflicting sorts. Preserve
  the existing shared analysis for diagnostics and predicate facts.
  [Error.hs](../src/Infera/Error.hs) and the REPL should reuse wording for
  equivalent runtime causes without inventing source locations.
- **Check repairs.** For punctuation, try at most two local insertions on
  a copy of the same source snapshot. Reparse once per candidate with
  suggestions disabled. Require a unique repair that preserves the intended
  top-level boundary. Fall back to the original error on ambiguity. For
  spelling, recheck the proposed replacement before offering an editor
  edit. A valid alternate program can still mean something different.
  Never apply a change automatically.
- **Preserve 3.x contracts.** Keep codes, severities, exit statuses,
  `check --json` fields and predicate facts. Keep `load-error` for existing
  parser failures, with finer reasons internally. Send human diagnostics
  to stderr and a single JSON report to stdout in JSON mode. Initially
  use the existing message and range in [the LSP](../lsp/server/checker.js).
  Introduce structured edits and related spans only through a separately
  negotiated format with a legacy fallback. Reject stale edits after a
  buffer or dependency changes.

Narrowing a range changes observable behavior. Update the whole-clause
assertions in [test/cli.py](../test/cli.py) deliberately. Test repeated
tokens, tabs, CRLF, emoji, imports and unsaved `--stdin` / `--buffer`
overlays. Preserve imported-file ownership. Check code, severity, exact
range and repair success in bulk. Keep a few exact text examples for tone.
Audit wording consumers such as [recursion_census.py](../test/recursion_census.py)
before changing them. Compare the old and new messages with readers on
unseen cases, measuring correct first edits and misleading suggestions.

## 3. What counts as a correct program?

Infera has several observable outcomes. A single pass/fail bit would hide
important bugs. Use these separate expectations for each generated case.

| Case | Expected evidence |
| --- | --- |
| Valid, supported by Core | Check succeeds, Core compiles and completes the query, answers agree with the independent model, and only allowed effects occur. |
| Valid, no solutions | Check succeeds. An explicit `query FILE GOAL` returns no answers and exits 1. |
| Invalid source | `check` exits 1 with the intended error at the mutated site. Never execute the rejected file. A crash, timeout or unrelated error fails the test. |
| Valid with warning | Check succeeds with the expected warning. A warning alone cannot establish rejection. |
| Valid with a specified runtime fault | Check succeeds where permitted. A separate execution test expects the precise fault and any preceding answers. |
| Unsupported, limited or incomplete | Record the reason separately. Never count it as successful parity or as proof of no solutions. |

Use an explicit goal for CLI comparisons. Running all inline queries has
different exit semantics. For tabled well-founded cases, represent
`undefined` explicitly, even when the process status matches an empty result.
See the [3.x contract](2026-12-17-V3-PLAN.md).

### A seed with an independent answer

```infera
price : notable.
price tea 3.
price tea 3.
price cake 5.
> price tea X?
```

I checked these cases locally with Infera 3.0.0. The explicit goal
`price tea X` returned `X = 3` twice. Changing `notable` to `table`
returned it once. The absent key `price pie X` returned no answer and
exit 1. Changing the inline call to `prcie tea X` should produce
`undefined-predicate` precisely on `prcie`. Restoring that token must
recover the original answers. These are proposed permanent regression
cases, separate from the future random sweep.

## 4. Generate the example, its defect and its expected behavior together

Build on [Hedgehog and the existing replay helper](../test/Spec.hs).
Add a generated-program group to `infera-test` and a small process runner
beside `test/cli.py`. Keep generators and independent models in tests.

1. **Construct valid trees.** Choose a bounded domain of atoms and integers,
   predicate arities, visible names, variables and a query. Start with
   ordered fact lists and acyclic rules using equality, conjunction and
   small joins. Include duplicates, failed branches, shared variables and
   fresh anonymous variables. Bound depth, clauses and answer count by
   construction. Generate each coverage class deliberately.
2. **Compute expectations independently.** For facts, scan the generated
   rows. For joins, enumerate tuples over the finite domain and enforce
   variable equalities. Retain proof multiplicity and order where specified.
   The model must not call Infera's parser, unifier, compiler or solver.
   Render source separately while recording token offsets. A generator bug
   gets its own failure category, never a silent discard.
3. **Mutate once.** Pick an undefined name absent from all visible keys,
   an unavailable arity, a literal rejected by every applicable declaration,
   a missing delimiter or an IO call in a pure query. Require the mutation's
   preconditions. Deleting a period can legally merge two facts, so use
   grammar contexts known to be invalid. Never define invalidity by asking
   the checker under test whether it rejected the file.
4. **Compare execution paths.** Check the rendered source through the real
   loader and compiler. Compare model, Core, reference and a sample of real
   CLI runs. Add paired transformations such as consistent variable renaming,
   whitespace changes and insertion of an unreachable pure predicate. Do
   not reorder goals in general. Order can affect results and termination.

### Prevent false agreement

[Core.solveQuery](../src/Infera/Core.hs) now owns both ordinary and
well-founded execution. The test interpreter runs separately. `coreSupports`
checks available operations and `coreOutcome` counts items. Comparing answers
also requires observing actual yields, termination and abandonment. Keep
the [import boundary](../test/CoreTest.hs) and test the two evaluators
independently as described in the [reference interpreter plan](2026-12-17-REFERENCE-INTERPRETER-INTENT.md).

Reuse the observations in [ParityAnswersTest.hs](../test/ParityAnswersTest.hs).
Compare projected bindings up to fresh-variable renaming while preserving
aliasing. Compare the complete ordered stream, including duplicates, for
untabled facts. For tabled predicates compare distinct answers and check
repeat-run stability separately. Preserve residual constraints, truth
status, output, faults after answers and final exhaustion. A matching
prefix alone cannot pass.

## 5. Catch behavior outside the answer

| Property | How to falsify it |
| --- | --- |
| Checking runs nothing | Put an otherwise legal IO entry point in a checked file. Fail on any attempted user effect, even one that fails or is later rolled back. |
| Pure queries stay pure | Allow only a closed, reviewed set of generated calls. Deny and record host operations at dispatch, including indirect calls. Distinguish compiler source reads and runner reporting from program effects. |
| Failure restores state | Try `pick X <- X = 7, X = 8.` followed by `pick X <- X = 3.` under `pick : notable.`. Require exactly `X = 3`. Repeat in a reused worker and a fresh one. Compare bindings, pending constraints and output. |
| IO occurs only as declared | In a later group, run against an in-memory host with a scripted input and exact ordered effect log. Check handle lifetimes and output exactly once. Apply the documented semantics of committed IO across backtracking. |
| Search respects bounds | Require completion for finite cases. Exercise explicit limits in separate cases. Detect excess answers, runaway work before the first answer, growth across repeated queries and crashes. |

Use a disposable worker with a temporary workspace, minimal environment,
no real services and a process deadline. Bound work, memory, output and
answers independently. Start with 2 seconds and 256 MiB per small isolated
case, then calibrate on CI. Keep resource failures visible. A timeout is
inconclusive for semantics and fails a required finite case. Kill the worker
and its children on overrun. An empty directory alone cannot enforce IO
isolation. Keep effectful and dynamically resolved cases out of execution
until the deny-by-default host is in place. Include a deliberate forbidden
attempt in the test host to prove the monitor can catch it.

Extend next to bounded CLP(Z) by exhaustive integer enumeration, CLP(B)
by truth tables and CLP(Q) by exact rational witnesses. Check residual
domains by trying later bindings. For example, a Boolean variable still
cannot become 2 after a tautology simplifies away. With `X >= 0` and
`X != 0`, zero is an infimum and cannot be returned as an attained minimum.
Include an alternate feasible optimum to catch over-rejection. Generalize
the existing [constraint regressions](../test/InferaTest.hs) into generated
families, retaining the hand-written cases as anchors.

## 6. Reproduction and rollout

Record generator version, seed, size, shrink path, compiler revision and
binary identity, target, flags, actual engine route, limits and source
snapshots. Save the valid and broken files, mutation location, expected
and observed results, diagnostics and the first differing event. Shrink
both siblings together. Remove unused clauses, shorten terms and reduce
domains while preserving the same failure category and witness. Recheck
the reduced case before promoting it to a fixture. Retain original bytes
so a changed generator cannot invalidate a report.

The proposed test-only workflow would look like this. These options are
new work for the test runner. The installed `infera` CLI stays unchanged.

```sh
cabal test infera-test --test-options="--generated --seed 0 --count 128"
cabal test infera-test --test-options="--replay-case failures/seed-37/case.json"
```

Keep each seed independent of scheduling and previous seeds. For the
first run, rotate evenly through four families of 32 cases each. Use
fact lookups, joins with shared variables, failed branches and duplicate
proofs with explicit tabling policies. Cross these with the four initial
error families from stage 1. Ensure each combination occurs eight times.
Run at least one matching and one absent-key query per program. Check
all 256 source files, including cases that return no solutions.

| Stage | Deliverable and exit criterion |
| --- | --- |
| 1. Diagnostics | Ship the name, arity, literal sort and punctuation examples in CLI and LSP tests. Old JSON readers still work. Ambiguous cases receive no speculative fix. |
| 2. First 128 pairs | Run 128 reproducible valid programs and 128 single-defect siblings. Every valid program passes checking and matches the model. Every sibling fails for the right reason. Repairs restore acceptance. |
| 3. Execution guarantees | Require complete Core-only traces, zero unexpected effects and successful rollback checks. Demonstrate detection of injected lost duplicates, wrong bindings, accidental fallback and forbidden output. |
| 4. Volume and breadth | After measuring runtime, keep 128 fixed pairs per PR, try 10,000 rotating pairs nightly and replay the same seeds across revisions. Batch in-process work and sample isolated CLI runs. Publish minimized failures and coverage. |

Report counts by feature and outcome, including skips, limits, fallback,
duplicate cases and generator failures. Track checks and queries per
second separately. Keep performance trends advisory until repeated runs
establish a baseline. Gate correctness on zero unexpected acceptances,
rejections, wrong answers, effects or crashes in the supported corpus.
Passing the corpus is evidence for that subset, never a proof for all programs.

## 7. Implementation record

The four rollout stages are implemented locally. The proposal above records
the original design. The installed CLI keeps its existing options and JSON
schema. For the initial example, the human-facing check now prints

```text
shop.infera:2:3: error [undefined-predicate]: I can't find a definition of `prcie/2`. Did you mean `price`? It's defined on line 1.
  2 | > prcie tea X?
    |   ^^^^^
```

The parser records argument sites by occurrence. The checker uses the
callee span for name and arity errors, the conflicting argument when all
declarations agree, and a wider site when the syntax is ambiguous.
A spelling hint needs a unique nearby definition of the right arity that
can accept the supplied literals. No automatic spelling edit is offered.
Punctuation suggestions must reparse the whole buffer after one insertion.
Source excerpts use the checked file or buffer snapshot. Imported files
without a supplied snapshot retain their source location. The editor still
receives UTF-16 ranges and diagnostics through `check --json`.

### Run the checks

From the repository root, with Python 3 on a POSIX host, run

```sh
cabal build exe:infera test:infera-test
runner="$(cabal list-bin test:infera-test)"
compiler="$(cabal list-bin exe:infera)"
"$runner" --generated --seed 0 --count 128 --compiler "$compiler" --output dist-newstyle/fixed
"$runner" --generated --seed 202612200000 --count 10000 --compiler "$compiler" --output dist-newstyle/volume
```

`--compiler` adds independent process checks for up to 32 pairs. Omit it
for just the in-process corpus. Rerun a seed with `--seed N --count 1`.
For a revision comparison, retain the first `summary.json`, use the same
seed range on the next build, pass `--compare PATH/summary.json` and
select a different output folder. The digest covers both source snapshots
and ordered observed answers. Every run separately checks diagnostic codes,
severity, message hints and exact ranges. Timings are advisory.

On failure the default output directory is `dist-newstyle/generated/seed-N/`.
Keep both source files and `case.json`. The latter contains the original
text, expected results, mutation and reproduction settings. Use

```sh
"$runner" --replay-case dist-newstyle/generated/seed-37/case.json --compiler "$compiler"
```

For reproducible ordinary case failures the reducer tries up to 40
simplifications and confirms the result in a new process. The `minimal/`
directory holds a local reduction, without a guarantee of global minimality.
The worker can replay saved text without regenerating it. CLI replays
also validate the seed and reduction path before launching an executable.
Timeouts and failures specific to a transformed pair retain the original
case without shrinking.

### What the tests exercise

[The generator](../test/generated.py) models rows and joins independently
of Infera. It reverses the one edit and requires byte equality before
using that repaired source as the positive case. The sibling only goes
through checking. A known informational indexing hint is permitted.
The programs declare `noprelude` to keep the finite model self-contained.
The CLI and LSP suites exercise normal imports and overlays.

[The worker](../test/Generated.hs) parses and links both siblings with
the compiler. It limits executable syntax to the generated relations,
scalar terms, equality and reviewed declarations. For each query, it
drains restricted Core through `Stop` and compares the events with
the reference interpreter using the existing parity observer. Unexpected
residuals, dynamic facts, faults, delegation and incomplete tails fail.
Untabled proofs preserve order and multiplicity. Tabled answers must be
distinct and stable when repeated. The second pass reuses the program.
Four sampled pairs also run in new processes. Up to 32 variants rename a
variable, change whitespace and add an unused fact.

Each worker has a 256 MiB Haskell heap limit, a 256-call depth setting,
a 64-event cap per query, a 64 KiB response cap and a two-second response
deadline. A checked IO entry point must produce no output. Startup probes
attempt a forbidden `note` and a delegated string operation. Independent
oracle checks inject a dropped duplicate and a wrong binding. This
evidence is limited to the closed, pure subset. There is no general host
for executing arbitrary IO or dynamic calls. Broader generated constraint
families and a scripted IO host remain extensions.

### Local measurements

Mac mini M4, GHC 9.8.2, working tree based on `59246ad`. The wall times
include process sampling and additional checks. Other tests ran concurrently.

| Measurement | Fixed | Volume |
| --- | ---: | ---: |
| First seed | 0 | 202612200000 |
| Unique valid programs accepted | 128 | 10,000 |
| Invalid siblings rejected at the intended site | 128 | 10,000 |
| Cases per program family and error combination | 8 | 625 |
| Core queries compared with the reference and model, including repeats | 512 | 40,000 |
| Programs returning duplicate values | 82 | 6,116 |
| Explicitly tabled programs | 16 | 1,248 |
| Isolated CLI samples | 32 | 32 |
| Unexpected effects, fallback, limits or skips | 0 | 0 |
| Elapsed seconds | 3.10 | 14.67 |

Both runs matched the source and answer digests of earlier local builds.
An injected dropped proof on seed 3 reduced eight price facts to two
identical facts and passed on replay with the injection removed.

[CI](../.github/workflows/ci.yml) runs the fixed seeds on Linux and macOS
for pull requests and main. Scheduled Linux runs use 10,000 seeds starting
at the workflow run number times 10,000. Manual dispatch includes both
jobs. Artifacts retain summaries or failure cases.

### Running the expanded correctness checks

The generated constraint tests check complete answers and termination flags.
For Boolean answers they post the returned residual and enumerate assignments
including values outside the Boolean domain. For integer optimization they
compare the returned variables with the complete set of optimal assignments.

Build the compiler, the tests and the parity benchmark before running these
commands from the repository root.

```sh
cabal build exe:infera test:infera-test bench:core-engine --enable-tests --enable-benchmarks --enable-optimization=2
compiler=$(cabal list-bin exe:infera --enable-optimization=2)
parity=$(cabal list-bin bench:core-engine --enable-optimization=2)
python3 test/mutation.py
python3 test/generated_composition.py --compiler "$compiler" --parity "$parity" --seed 1000000 --count 256
```

The mutation campaign compiles isolated copies of the unifier and arithmetic
evaluator. Each unchanged module must pass its finite-model property. Each
mutation must compile and trigger a property failure. The report lists the
detected and surviving mutations.

The composition generator nests conjunction, alternatives, constraints,
cut, negation, indirect calls and decreasing recursion. A Python list model
predicts ordered answers including duplicates. Each source goes through three
Core configurations and the reference interpreter. The native check requires an
execution record for the accumulator predicate. Fixed CI jobs run 32 seeds
and the checked-in fixtures on Linux and macOS. Nightly CI runs 256 rotating
seeds and the mutation campaign.

Failures are saved under `dist-newstyle/generated/composition/` with the
original and reduced programs, their JSON trees and the failing mode.
Use `--replay path/to/minimal.json` with the same compiler and parity flags.
Copy a confirmed regression's minimal JSON into `test/fixtures/composition/`
to include it in every subsequent run.
