# Infera consistency sweep

**Read-only audit · 30 December 2026 · `hyperswine/infera` at `f1551ad` (`main`)**

Error and diagnostic wording is already covered by `docs/2026-12-29-ERROR-MESSAGE-STYLE-AUDIT.md` and is not repeated here, except where a leftover is a behavioural split between commands.

## Summary

Current `main` is Infera 3.0.0, after `v3.0.0-beta.2`, with unreleased work on top. The public library catalog, command-help block, exit statuses, and `scripts/reference.py` agree with the compiler. The mismatches that would most confuse or hurt a user are: CI on `main` is red because `test/generated_composition.py` still expects `query --json` without `errorCodes`; the published language page still teaches 2.x imports, `mod:name`, and `{{ Goal }}`; `SKILL.md` still describes 2.7.0; install docs still pin `v3.0.0-beta.1`; if-then-else can hide a negative cycle so `r <- (r -> fail ; true)` answers `true.` while `r <- not r` answers `undefined.`; the REPL accepts `io` clauses that `check` rejects; and `infera trace` skips the pure-query guard that `infera query` applies.

Each item is marked **confirmed by running**, **confirmed by reading**, or **suspected**. **Solve** means a clear fix. **Clarify** means Jack needs to choose the intended rule.

## Ranked findings

### 1. CI on `main` fails: composition JSON omits `errorCodes`

**Solve · confirmed by running**

`query --json` always emits `errorCodes` (`src/Infera/Repl.hs:456-458`):

```haskell
++ ",\"errorCodes\":[" ++ commaSep (map jsonText (map solveErrorCode (summaryErrors summary) ++ maybe [] (const ["out-of-memory"]) (outcomeFault o))) ++ "]"
```

`test/cli.py:688` requires that field. `test/generated_composition.py:124` still compares the whole object to a dict without it:

```python
if q != dict(goal=goal, answers=expected, errors=[], limited=False, incomplete=False):
```

GitHub CI run [52659066389](https://github.com/hyperswine/infera/actions/runs/52659066389) on `f1551ad` failed in “Compare composed programs on all engines” on ubuntu-latest, ubuntu-24.04-arm, and macos-26. Local rerun of the same script failed with the live object containing `'errorCodes': []`. Later CI steps, including `cabal test` and `test/cli.py`, were skipped.

**Resolution:** add `"errorCodes": []` to the expected dict (and keep matching on codes, as the changelog asks). Then re-run the rest of CI.

### 2. Published language page still teaches 2.x syntax

**Solve · confirmed by running** (and the live site)

`docs/website/language.html` is not rewritten by `scripts/reference.py` (that script only restamps versions, command help, and `builtins.html`). The page still shows:

- `docs/website/language.html:43`: ``<- import "mymod#3f2a...".``
- `docs/website/language.html:50`: ``mod:name` is a module-qualified atom``
- `docs/website/language.html:89`: ``digits [D | Ds] -> [D], {{ D >= '0', D <= '9' }}, digits Ds.``

Live `https://hyperswine.github.io/infera/language.html` still contains `mymod#3f2a` and `mod:name`.

The compiler rejects those forms:

- hash import: `Module IDs are gone. Import the file by its path...`
- colon name: `A qualified name is written `shapes.area`, not `shapes:area`.`
- the `{{ }}` example: `error [undefined-predicate]: I can't find a definition of `{}/1`.`

`CHANGELOG.md:230-231` already records the replacements: ``<- import "./mymod".`` and `mymod.greet X`. `docs/website/tools.html:166` already says names are joined by a full stop.

**Resolution:** rewrite the language page examples to 3.0 syntax, and have `scripts/reference.py` (or CI) fail if those 2.x snippets remain.

### 3. `SKILL.md` still orients agents to 2.7.0

**Solve · confirmed by reading**

`SKILL.md:16-17`:

```
Infera (repo `hyperswine/infera`, formerly `NeoProlog`; release 2.7.0) is a logic language with declared or inferred sorts, modes and determinism, indexing
and tabling by default, CLP(Z), DCGs, effect grammars for IO, and hash-addressed modules.
```

`SKILL.md:26-27` still describes the 2.7 command line as the thing to check first. `SKILL.md:102` still says ``(`infera FILE </dev/null`)``. Later sections of the same file describe 3.0 commands, `errorCodes`, and `.` namespaces, so an agent can follow either generation.

**Resolution:** make the skill’s opening match 3.0: file-relative modules, `infera query` / `infera run`, and the current beta.

### 4. Install docs pin `v3.0.0-beta.1`; the shipped beta is `beta.2`

**Solve · confirmed by reading**

- `README.md:19`: `The [3.0 beta](https://github.com/hyperswine/infera/releases/tag/v3.0.0-beta.1)`
- `docs/website/install.html:45`: `git switch --detach v3.0.0-beta.1` (live install page still contains `beta.1`)
- `docs/dash/Infera.xml:3`: `https://github.com/hyperswine/infera/releases/download/v3.0.0-beta.1/Infera.tgz`
- GitHub latest 3.x pre-release: `v3.0.0-beta.2` (25 December 2026)
- Homebrew `hyperswine/tap` `Formula/infera-beta.rb`: `version "3.0.0-beta.2"`

`infera.cabal:3`, `lsp/package.json:5`, and `--version` all say `3.0.0`. Website chrome says `v3.0.0` and does not say beta. README title is `# Infera 3.0` (`README.md:1`); the install section does say “3.0 beta”.

The stable Homebrew formula is still 2.7.0, GPL, and `NeoProlog` URLs. That matches “3.0 is still beta”, but a reader who follows README’s “stable formula is hyperswine/tap/infera” gets 2.7.

**Resolution:** point README, install.html, and the Dash feed at `v3.0.0-beta.2` (or whatever the current beta is). Say beta in the website chrome until 3.0.0 is tagged. Keep the stable formula on 2.7 until the 3.0 release, and say that explicitly.

### 5. If-then-else can hide a negative cycle

**Solve · confirmed by running**

`src/Infera/Stratification.hs:86` treats `->` like `,` and `;`:

```haskell
Compound f [a, b] | f `elem` [",", ";", "->"] -> edges neg a ++ edges neg b
```

Failing the condition of `(Cond -> Then ; Else)` runs `Else`, so `Else` depends negatively on `Cond`. The 27 December correctness audit already recorded this (`docs/2026-12-27-CORRECTNESS-AUDIT.md:20-35`). It is still present.

Live comparison:

| program | `infera check` | `infera query` |
| --- | --- | --- |
| `r <- not r.` | `well-founded-semantics` / `well-founded-core` | `undefined.` |
| `r <- (r -> fail ; true).` | only `partial-recursion` and `perf-non-tail-recursion`; exit 0 | `true.` |

`infera trace` of the if-then-else form also printed `true.`

This is the class of bug well-founded evaluation was added to fix (`docs/2026-12-08-WELL-FOUNDED.md:12-20`). Check and query agree with each other, and both miss the cycle.

**Resolution:** treat the condition of `(Cond -> Then ; Else)` as negative for the `Else` branch, as the correctness audit proposed, and add a regression that `r <- (r -> fail ; true)` is undefined.

**Review correction (30 December).** Routing the recursive conditional to WFS is only half the fix. With `u <- not u.`, `p <- (u -> fail ; true).` also needs to propagate uncertainty when evaluating the else arm. Exercise both forms, and repeat the recursive query with an unrelated negative cycle present so the engine choice cannot change its answer or termination.

### 6. The REPL accepts `io` clauses that `check` and file load reject

**Solve · confirmed by running**

File load uses `effectViolations` (`src/Infera/Module.hs:54-55`). A REPL addition only runs `programViolations` and `dynamicWithClauses` (`src/Infera/Repl.hs:246-250`).

Live:

- File `bad -> say "hi".` without `bad : io.`: `error [io-error]: I found an IO effect in `bad/2`, which isn't declared `io`.`
- Same clause typed after `:load`: `Added 1 item(s).` and `:preds` then lists `bad/2`.

**Resolution:** run the same `effectViolations` / `clauseEffectViolations` on REPL additions that file load uses.

### 7. `infera trace` and `:trace` skip the pure-query guard

**Solve · confirmed by running**

`src/Infera/Repl.hs:396-399` checks `queryEffects` only on the non-trace branch. REPL `?` uses the guard (`src/Infera/Repl.hs:288`); `:trace` calls `traceQuery` directly (`src/Infera/Repl.hs:209-214`).

Live file:

```
main : io.
main _ -> say "hi".
```

- `infera query effect.infera 'main []'` → `Error: I can't run this effect here because queries are pure...` exit 2
- `infera trace effect.infera 'main []'` → `Exception main []: I can't find a definition of `main/1`.` exit 2
- REPL `:trace main []?` → the same `main/1` error

Trace does not run the effect, but it reports a missing predicate instead of the purity error. `docs/REFERENCE.md:36` says “Queries are pure.”

**Resolution:** apply `queryEffects` on the trace path too, so query, trace, and REPL `?` refuse the same goals.

### 8. Flag catalogs omit `io` and/or `partial`

**Solve · confirmed by reading**

The parser accepts eight flags (`src/Infera/Syntax.hs:230`, `:775-782`): `table`, `notable`, `index`, `noindex`, `unsafe`, `partial`, `dynamic`, `io`.

| surface | flags listed |
| --- | --- |
| `README.md:203` | `table notable index noindex unsafe dynamic` |
| `SKILL.md:77` | `table notable index noindex unsafe dynamic io` |
| `docs/website/declarations.html:46` | `table notable index noindex unsafe partial dynamic` |
| `docs/REFERENCE.md:28` | `partial`, `unsafe`, `dynamic`, `index`, `noindex` (no `io` in that sentence) |

A user copying the README table never sees `io` or `partial`. The website declarations table never sees `io`. `docs/REFERENCE.md:36` does mention `main : io.` later.

**Resolution:** one flag list everywhere: `table notable index noindex unsafe partial dynamic io`.

### 9. The living engine page still describes the removed Machine fallback

**Solve · confirmed by reading**

`docs/README.md:47` lists `2026-10-17-ENGINE.md` as a living page: “the current default engine”. That page still says:

- `docs/2026-10-17-ENGINE.md:29-30`: “Automatic tabling applies to eligible pure recursive predicates that are not classified as structural recursion”
- `docs/2026-10-17-ENGINE.md:37-38`: “Some other leaf builtins still use Reference adapters.”
- `docs/2026-10-17-ENGINE.md:48-52`: “Tracing and library `solveGoal`/`solveGoals` entry points still use `Infera.Machine.Control`. If a core run reaches an unsupported construct, the facade restarts the query on that machine”

Current code: Core owns query, WFS, and tracing (`src/Infera/Core.hs:10-11`, `src/Infera/Engine.hs:36-41`). There is no `src/Infera/Machine/` tree. Tabling is the 3.0 termination rule (`README.md:259-266`, `src/Infera/Program.hs:395-400`). `docs/2026-12-17-REFERENCE-INTERPRETER-INTENT.md:7-8` already says Core owns execution and tracing.

**Resolution:** update the living engine page to the current Core/WFS/trace story and the frozen tabling rule.

### 10. Dual `.infera` / `.nprolog` import prefers `.infera`; the V3 plan said that is an error

**Clarify · confirmed by running**

`docs/2026-12-17-V3-PLAN.md:273`: “If both `foo.infera` and `foo.nprolog` exist, importing `./foo` is an error.”

`src/Infera/Module.hs:170-176` tries `.infera` then `.nprolog`. Live: `foo.infera` with `v new.`, `foo.nprolog` with `v old.`, import `./foo` answered `X = new`, and `check` succeeded.

**Resolution:** either implement the planned collision error, or change the plan and the migration notes to “`.infera` wins”.

### 11. `check` accepts `main` that is not `io`; `run` refuses it

**Clarify · confirmed by running**

`src/Infera/Runtime.hs:109` faults at run time: `I can't run this program because `main` is not declared `io`.` There is no checker diagnostic for that. Live: `main _ <- true.` → `check` prints `ok`; `run` exits 2 with that fault.

V3 release criteria say shipped examples pass `check` without warnings (`docs/2026-12-17-V3-PLAN.md:425-426`). A user can still write a `main` that checks clean and cannot run.

**Resolution:** decide whether `check` should require `main : io.` when `main` is present. If yes, add a diagnostic. If no, say in the reference that `check` does not prove a file is runnable.

### 12. `text/2` is documented as a builtin and lives in the prelude

**Clarify · confirmed by running**

`docs/LIBRARY.md:5-6`: “All other names need no import.” `text NT S` is listed under “Strings and characters” next to builtin `phrase` (`docs/LIBRARY.md:98-99`). The definition is in prelude `std/list` (`std/list.infera:110`). `<- noprelude.` drops `std/list`, `std/order`, and `std/aggregate` (`docs/LIBRARY.md:236`).

Live: with the prelude, `text (wr 1) S` answered `S = "1"`. With `<- noprelude.`, `check` reported `I can't find a definition of `text/2`.` `phrase` remained available.

**Resolution:** either keep `text` as a builtin, or document that `noprelude` removes `text`. Put `text` in the lists section if it stays in `std/list`.

### 13. `--max-depth` does not stop a tail loop

**Clarify · confirmed by running**

Help text (`src/Infera/Command.hs:98`): ``--max-depth N    stop searches deeper than N calls``.

Live, both files declared `<- notable.`:

- tail: `down N <- N > 0, M is N - 1, down M.` with `--max-depth 5` and query `down 100` answered `true.`
- non-tail: `down M, true` with the same limit printed `I reached the search depth limit...` and exit 2

`test/cli.py:704-708` only tests the non-tail form under `infera run`.

**Resolution:** decide whether a tail call counts as depth. Then either count it, or change the help to say the limit follows the engine’s call-depth counter, which tail calls reuse.

**Review correction (30 December).** The comment on `prop_engine_depth_limit` records the intended tail-call behavior. Clarify the help and cover tail and non-tail recursion at the CLI. The existing test exercises explicit fuel through Reference.

### 14. Proof-cache help names the parent directory

**Solve · confirmed by running**

Code writes under `infera/proofs` (`src/Infera/ProofCache.hs:69`):

```haskell
folder <- getXdgDirectory XdgCache ("infera" </> "proofs")
```

After a query, this VM had files such as `/home/ubuntu/.cache/infera/proofs/*.proofs`.

CLI help, which `scripts/reference.py` copies into `docs/REFERENCE.md:81-82` and `docs/website/tools.html:91`, says:

```
$XDG_CACHE_HOME/infera (~/.cache/infera), also by query and trace.
```

`CHANGELOG.md:16` and `docs/2026-12-30-PROOF-CACHE.md:18` correctly say `$XDG_CACHE_HOME/infera/proofs`.

**Resolution:** put `/proofs` in the command help so the synced reference and website follow.

### 15. Editor and REPL pages omit or mis-state current commands

**Solve · confirmed by reading** (REPL `:trace` confirmed by running)

- `docs/website/editor.html:34`: “for `.infera` and `.infera` files.” `lsp/README.md:4` correctly says `.infera` and `.nprolog`.
- `docs/website/editor.html:47`: “module aliases (`mod:` completes…)”. The server inserts `alias + '.'` (`lsp/server/server.js:721`); `lsp/README.md:20-21` says `shapes.`.
- `docs/website/editor.html:53-58` settings table omits `infera.performanceHints`, which `lsp/package.json` and `lsp/README.md:122` document.
- `docs/website/tools.html:152-158` REPL table has `:load`, `:reload`, `:sig`, `:do`, `:preds`, `:quit` and no `:trace`. `:help` printed `:trace <query?> runs one query...`. README documents `:trace` (`README.md:122-124`).

**Resolution:** fix the website copy. `:trace` belongs in the REPL table.

### 16. Website declarations page still describes NaN comparison

**Solve · confirmed by running**

`docs/website/declarations.html:96`: “Numeric ordering places NaN after other numbers and compares numeric NaNs equally”.

3.0 makes a NaN result an arithmetic error (`README.md:246-249`, V3 plan §2). Live: `X is 10.0 ^ 400, Y is X - X` faulted with `This arithmetic result is not a number: `Infinity - Infinity`.`

**Resolution:** replace that sentence with the arithmetic-error rule.

### 17. Feature pages for 3.0 libraries still say “proposal”

**Clarify · confirmed by reading**

V3 plan marks attributes, CLP(Q), CLP(B), and delimited control as built (`docs/2026-12-17-V3-PLAN.md:307-334`, steps 5–9 Done). The pages still open with `Status: proposal`:

- `docs/2026-12-17-ATTRIBUTES-FAST.md:3`
- `docs/2026-12-17-CLPQ.md:3`
- `docs/2026-12-17-CLPB.md:3`
- `docs/2026-12-17-DELIMITED-CONTROL.md:3`

`docs/README.md:109-112` still calls them proposals. The libraries exist under `std/`.

**Resolution:** mark those pages as built, with a pointer to what remains (for example engine `shift`, which the plan says is not in 3.0).

### 18. The V3 plan’s “as built” engine notes are stale, and the freeze is already moving

**Clarify · confirmed by reading**

`docs/2026-12-17-V3-PLAN.md:318-319`: “Only programs that need the well-founded semantics still start on the reference engine.” `:378-380`: “Tracing moved to the reference engine.” Current production query and trace are Core (`src/Infera/Engine.hs:36-41`).

`:383-384` still says the website “says v2.0.0 today.”

`:405` says `v3.0.0-beta.1` is “no more changes to the surface”. `beta.2` shipped, and unreleased `main` added `errorCodes` to `query --json` (`CHANGELOG.md:54-56`). The plan freezes JSON fields (`:37`).

**Resolution:** add a dated “as of now” note: Core owns WFS and tracing; website version is 3.0.0; decide whether `errorCodes` is an allowed beta addition or a freeze break.

### 19. `docs/README.md` index is incomplete and one pair is out of date order

**Solve · confirmed by reading**

The index says “oldest first” (`docs/README.md:50`). `CLOSED-LISTS` (2026-12-22) is listed before `GENERATED-BREADTH` (2026-12-21) (`docs/README.md:116-117`).

Dated files with no index row:

- `docs/2026-11-01-AUTO-TABLING-COST.md`
- `docs/2026-11-01-INFERA-PERF-RESULTS.md`
- `docs/2026-11-15-TERM-TOOLKIT.md`
- `docs/2026-12-27-CORRECTNESS-AUDIT.md`

`2026-11-15-GENERAL-PURPOSE-IMPLEMENTATION.md` is linked only through the 2026-11-17 `STD-OVERHEAD` row (`docs/README.md:105`).

**Resolution:** add the missing rows and put 2026-12-21 before 2026-12-22.

### 20. Changelog says every command takes `--memory` and `--max-depth`

**Solve · confirmed by running**

`CHANGELOG.md:260-261`: “every command takes `--memory SIZE` and `--max-depth N`.”

`check` options are only `json`, `stdin`, `buffer` (`src/Infera/Command.hs:72`). Live: `infera check --memory 1G` → `I don't know the option `--memory`.` README correctly limits those flags to run/query/trace/repl (`README.md:68-70`).

**Resolution:** change the changelog sentence to match the command table.

### 21. Checker accepts `phrase 3 []`; runtime faults

**Solve · confirmed by running**

The error-message audit already noted that `check` of `p <- phrase 3 []` does not emit `not-callable`. That is still true, and it is behavioural: live `check` of that file exited 0 with only a `partial-recursion` warning; `query` faulted with `I expected a callable goal, but I found `3`.` (`src/Infera/Diagnostic.hs:364-367` skips a non-atom, non-compound `phrase` target).

**Resolution:** emit `not-callable` for a `phrase` target that cannot be a grammar.

### 22. Mixed integer/float comparison breaks trichotomy

**Solve · confirmed by running**

`docs/2026-12-27-CORRECTNESS-AUDIT.md:39-52` recorded precision loss in `src/Infera/Arith.hs:33-35`. Live queries:

- `9007199254740993 = 9007199254740992.0` → `false.`
- `9007199254740993 < 9007199254740992.0` → `false.`
- `9007199254740993 > 9007199254740992.0` → `false.`

Python agrees the integer is not equal to that float (`9007199254740993 == 9007199254740992.0` is `False`). Infera also reports neither less nor greater.

**Resolution:** compare an integer and a finite float exactly, as the correctness audit proposed.

**Review correction (30 December).** Use the ordering operation itself as the regression: `9007199254740993 <= 9007199254740992.0` incorrectly succeeds. Check both operand orders. The `=` example above tests term unification, which distinguishes `1` from `1.0` as well.

### 23. `test/cli.py` times out on a shipped example on this VM; two new tests are not in PR CI

**Solve / clarify · confirmed by running** (timeout on this VM); CI coverage **confirmed by reading**

`test/cli.py:369-371` checks every `examples/*.infera` with `timeout=20`. On this VM, `infera check --json examples/magnet_sim.infera` took 33.31s and succeeded with no warnings or errors. `cli.py` then raised `TimeoutExpired`. CI on `main` never reached this step because finding 1 failed first. Whether GitHub’s runners finish `magnet_sim` inside 20s is **suspected**.

`test/proof_cache.py` and `test/io_arith.py` are cited by the 30 December notes and are not in `.github/workflows/ci.yml`. `test/installed.py` runs on the release workflow only (`release.yml:80`), which matches V3 criterion 3 for the archive, not for every PR.

**Resolution:** raise or drop the 20s cap, or make `magnet_sim` check faster. Add the new acceptance scripts to CI if those unreleased claims should stay green on every PR.

### 24. List argument order is mixed; docs match the code

**Clarify · confirmed by reading**

Code and `docs/LIBRARY.md` agree, so this is an API-shape question rather than a docs bug:

- `member X Xs`, `select X Xs Rest` — element, then list (`std/list.infera:35`, `docs/LIBRARY.md:244`)
- `nth0 N Xs X`, `nth1 N Xs X`, `clpz.element I Xs V` — index, list, element
- `take Xs N Ys`, `drop Xs N Ys` — list, count, result (`std/list.infera:78-83`)
- `str.split S Sep Parts` vs `str.join Parts Sep S` (`std/str.infera:17-21`)

The 2.x fixture used `nth List Index Elem` (`test/fixtures/legacy-stdlib.infera:16-18`).

**Resolution:** keep the current orders if they are intentional, and add a short “argument orders that surprise” note to `LIBRARY.md` (SKILL.md already has one). Changing orders would be a 4.0 break.

### 25. Query vs `run` for a multi-answer goal

**Clarify · confirmed by running**

`p a. p b.` then `infera query` printed `X = a` and `X = b`. `infera run` of `main _ -> { p X }, say (wr X)` faulted: `I can't backtrack across an effect or an `io` return.` That matches the linear-world rule. It is easy to miss if a user expects `run` to print every query answer.

**Resolution:** keep the rule, and say in the `run` help that a `{ Goal }` between effects keeps one answer.

**Review correction (30 December).** A pure goal must leave at most one answer before the next effect or IO return. A second answer raises `effect-backtrack` before the effect runs. Replace the proposed “keeps one answer” wording with this rule.

## Lower-priority leftovers

These are real, and less likely to send a user down the wrong path.

- **`phrase/3` in compiler tables.** `src/Infera/Core/Compile.hs:1892` still lists `("phrase", 3)`. Live `phrase g [a] []` is a check error `wrong-arity` (`phrase/2`). The correctness audit called this latent. **Solve:** drop `phrase/3` from the builtin table until it exists. Confirmed by running.
- **`predIsDetCounterLoop` comment.** `src/Infera/Program.hs:404-408` says such loops are “Not tabled by default”, but `predIsTabled` never calls it (`:395-400`). Live `count/3` was `tabled: no` because the prover marked it `total`. The comment is stale; current tabling follows the 3.0 measure rule. **Solve:** update or remove the unused predicate. Confirmed by running.
- **`std/list.infera:34`:** “The loader supplies conservative relational declarations.” No such loader declarations exist. **Solve.** Confirmed by reading.
- **`examples/regex.infera:21`:** comment still says `memberchk/2`; the code uses `once (member Accept Set).` **Solve.** Confirmed by reading.
- **`std/clpq` and `std/delimited` helpers** are unprefixed and omitted from `LIBRARY.md` via `scripts/library.py:23` `UNLISTED`. Other modules use `std_*` helpers. **Clarify** whether those internals should stay callable as `clpq.r_add`. Confirmed by reading.
- **`note/1` builtin vs `dcg.note/3`.** Same local name, different jobs; docs distinguish them. **Clarify** only if the shared name is unwanted. Confirmed by reading.
- **Cross-declaration `table` and `notable`.** `p : table.` plus `p : notable.` checked `ok`; `notable` wins (`src/Infera/Program.hs:397-398`). The `conflicting-flags` warning fires only when both flags sit on one declaration (`src/Infera/Diagnostic.hs:241-243`). **Clarify.** Confirmed by running.
- **`:sig main` shows `main/3`.** Hidden world arguments. Easy to misread. **Clarify** in the REPL docs. Confirmed by running.
- **V3 plan §3.2** still says `shapes:area` (`docs/2026-12-17-V3-PLAN.md:149`); the as-built note on `:159` records the full stop. Dated plan text. **Clarify** only if the plan is still used as a spec.

## What was checked and found consistent

- Package version `3.0.0` in `infera.cabal`, `lsp/package.json`, Dash `<version>`, and `infera --version`.
- Release workflow requires a `v3.0.0`, `-beta`, or `-beta.N` tag to match cabal `3.0.0`.
- Commands `run`, `query`, `check`, `trace`, `repl`, `help`; exit statuses 0 / 1 / 2 / `halt N`; `--json`, `--limit`, `--stdin`, `--buffer`. `scripts/reference.py` passed against the local binary.
- `query --json` fields `goal`, `answers`, `errors`, `errorCodes`, `limited`, `incomplete`; `check --json` predicate field `tabled`.
- `.infera` is canonical; `.nprolog` still loads with `old-extension`.
- Prelude is `std/list`, `std/order`, `std/aggregate`. `scripts/library.py` comparison of `LIBRARY.md` to the compiler passed as part of `reference.py`.
- Public std names are snake_case. `ok` / `err` is the IO result convention.
- LSP diagnostics come from `infera check --json --stdin`. `infera.performanceHints` only hides `perf-*` notes.
- Production query and trace are Core. JIT is a Core fast path. Reference is the test oracle.
- `r <- not r.` is undefined on both `query` and `trace`. Statically routed WFS programs agreed on those two commands in the cases run here.
- Un tabled `findall` kept duplicate `p a` answers on both `query` and `run`.
- MIT license; cabal license MIT.
- `docs/LIBRARY.md` examples are executed by `reference.py`.
- Error-message wording work after the 29 December audit is visible in live faults; this sweep did not re-audit style.

## What could not be checked

- Full `cabal test`, the rest of PR CI, nightly generated suites, LSP `npm test`, and the release/install archive tests. CI currently stops at finding 1.
- macOS and Linux arm64 execution. Findings that were run used a local GHC 9.8.2 `-O2` build on Linux x86-64.
- Homebrew install of `infera-beta` on this VM.
- Whether GitHub CI’s 20s `cli.py` check of `magnet_sim` passes on the hosted runners.
- A query-vs-trace answer split on a WFS program that static routing misses, other than the if-then-else case, where both commands answered `true.`
- JIT-on vs JIT-off answer parity beyond the failed composition script and the existing parity corpus, which CI did not reach.
- VS Code UI. Editor findings are from the website, `lsp/README.md`, and `lsp/server/server.js`.

## Method

Read-only. No source files were changed. `main` was fast-forwarded to `f1551ad`. The compiler, test binary, and `core-engine` parity tool were built with Cabal `-j2` and GHC 9.8.2. Live commands used that binary. GitHub releases, CI logs, and the Homebrew tap were read through the GitHub API.
