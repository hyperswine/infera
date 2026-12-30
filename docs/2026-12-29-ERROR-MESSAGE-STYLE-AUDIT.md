# Error message style audit

**Review · 29 December 2026 · Infera 3.x**

Read-only audit of `hyperswine/infera` at `9da42a32` against `docs/2026-12-20-DIAGNOSTICS-AND-GENERATED-PROGRAMS.md`. No source files were changed.

The style guide asks for: **I** for what the checker or engine knows, **you** for an action the reader can take; a first sentence that is useful on its own in an editor; the user's spelling, variable names and module aliases; where it went wrong, what Infera expected, and what to try next; no suggestion when the evidence is weak; full sentences rather than fragments such as `undefined predicate: prcie/2`.

The implementation record says the first conversion covered name, arity, literal sort and punctuation examples in CLI and LSP tests. Live `infera check` on this revision confirms those four families, plus a later set of checker messages that already use **I**/**you**. Runtime faults, unrepaired parse errors, import/link errors, CLI usage, and most REPL command errors still use the older fragment style.

## 1. Summary

A substantial part of `infera check` already speaks in the new style: unknown names, wrong arity, literal sort conflicts, unique punctuation repairs, IO/purity/unsafe/dynamic/builtin clashes, singleton warnings, and several informational notes. The same causes are often still old-style once the user leaves the checker. Runtime `showSolveError` still prints fragments such as `mode error: argument 1 of fact/2 is declared input (<=) but is not ground: _G0`, and it prints `_G0` instead of the query variable `X`. Unrepaired parse errors still dump Megaparsec's `unexpected` / `expecting` block, including a second copy of the file location. Import and namespace failures are lowercase fragments (`cannot find ./nope`, `unknown namespace str`). `infera query`, the REPL, and `infera run` wrap the same causes differently (`Error:`, `Fault:`, `error [code]`), and load paths prepend machine tags such as `io-error: ("main",3):`. The website still shows the old runtime mode and sort lines. Tests pin many of those old fragments, including `test/ite_parity.py`, `test/InferaTest.hs`, `test/cli.py`, and `test/generated.py`.

## 2. Inconsistencies by area

Messages below were taken from source and, where noted, from a local build of this revision. Proposed rewrites follow the style guide. They are suggestions, not patches.

### 2.1 Runtime faults (`showSolveError`) — users hit these on every failed query

Shared renderer: `src/Infera/Error.hs`. Printed as `Error: …` by `src/Infera/Repl.hs` (query/REPL) and as `Fault: …` by `src/Infera/Runtime.hs` (`infera run`). Terms are rendered with `show`, which names unbound variables `_G0` (`src/Infera/Syntax.hs:122-126`), even when the query used `X`.

| File:line | Current message (exact) | Why it is inconsistent | Proposed rewrite |
| --- | --- | --- | --- |
| `src/Infera/Error.hs:73-74` | `arithmetic expression is not sufficiently instantiated: _G1 + 1` | Fragment; no **I**/**you**; uses `_G1` rather than the user's variable. Live: `X is Y + 1`. | `I can't evaluate this arithmetic expression because Y is still unbound. Give Y a number before `is`.` |
| `src/Infera/Error.hs:75` | `expected an integer expression, but got: 1.5` | Lowercase fragment; `expected` without **I**. Live: `minimize 1.5 (label [])`. | `I expected an integer expression here. You supplied `1.5`.` |
| `src/Infera/Error.hs:76` | `expected a numeric expression, but got: a` | Same fragment pattern. Live: `X is a + 1`. | `I expected a number in this arithmetic expression. You supplied the atom `a`.` |
| `src/Infera/Error.hs:77` | `division by zero` | Two-word fragment; first sentence is not a full explanation. | `I can't divide by zero.` |
| `src/Infera/Error.hs:78-79` | `negative exponent in integer exponentiation: -1` | Fragment. Live: `X is 2 ^ -1`. | `I can't raise an integer to the negative exponent `-1`. Use a non-negative exponent, or write a floating-point base if you want a fraction.` |
| `src/Infera/Error.hs:80` | `arithmetic result is not a number: Infinity - Infinity` | Fragment. Live: `I is 10.0 ^ 400, X is I - I`. | `This arithmetic result is not a number: `Infinity - Infinity`. Check the operands that produced it.` |
| `src/Infera/Error.hs:82-88` | `mode error: argument 1 of fact/2 is declared input (<=) but is not ground: _G0` | Prefixed jargon; `_G0` instead of `X`. Live query `fact X 5`. Website quotes this line. | `Argument 1 of `fact/2` is declared input (`<=`), so I need a ground value. You supplied `X`, which is still unbound.` |
| `src/Infera/Error.hs:89-95` | `mode error: argument 1 of bad_out/1 is declared output (=>) but is not ground after the call: _G0` | Same issues. Live: `bad_out X`. | `Argument 1 of `bad_out/1` is declared output (`=>`), so I expected a ground value after the call. It was still unbound.` |
| `src/Infera/Error.hs:96-104` | `sort error: argument 1 of fact/2 must be int, but got: a` | Prefixed jargon. Checker already says `I expected an integer… You supplied…` for the same class of mistake. Live: `fact a R`. | `I expected an integer for argument 1 of `fact/2`. You supplied the atom `a`.` |
| `src/Infera/Error.hs:105-114` | `determinism error: must_one/1 is declared det but failed` | Prefixed fragment. Live: `must_one b`. | ``must_one/1` is declared `det`, so I expected one answer. This call failed.` |
| `src/Infera/Error.hs:115` | `sort error: CLP(Z) expects an integer, but got: a` | `expects` without **I**. Live: `X in 1..3, X = a`. | `CLP(Z) needs an integer here. You supplied the atom `a`.` |
| `src/Infera/Error.hs:116` | `cannot label a variable with an unbounded domain: _G0` | Fragment; `_G0` not `X`. Live: `label [X]`. Checker already says `Add domains before labeling.` | `I can't label `X` because its integer domain is unbounded. Put a finite domain on `X` before `label`.` |
| `src/Infera/Error.hs:117` | `type error: expected callable, but got: 1` | Prefixed fragment. Checker `not-callable` already uses **I**. Live: `call 1` and `phrase 3 []`. | `I expected a callable goal. You supplied the integer `1`.` |
| `src/Infera/Error.hs:117` with `what` from call sites | `type error: expected integer for ~d, but got: a` | The `what` strings are noun fragments (`string`, `callable fact`, `integer bound`, `positive-arity non-list compound term toolkit request`, `live handle`, …). | Render each `TypeError` as a full sentence naming the expected sort and the supplied value. Keep the internal `what` tag if tests need it, but do not print it raw. |

`UnknownPredicate` is already converted when the name is simply missing (`I can't find a definition of \`nope/1\`.`). Removed names are not; see 2.3.

`UserError` payloads are printed unchanged (`src/Infera/Error.hs:118`). Several are already almost sentences; most IO faults are not. Representative live or source texts:

| File:line | Current message (exact) | Why it is inconsistent | Proposed rewrite |
| --- | --- | --- | --- |
| `src/Infera/Engine/TermOps.hs:141` (same text in `src/Infera/Core/Run.hs:1298`, `:1312`, `:1328`) | `other/1 is not declared dynamic (add \`other : dynamic.\`)` | Fragment. Live: `assert (other 1)`. | ``other/1` is not declared `dynamic`, so I can't assert facts for it. Add `other : dynamic.` if you intend runtime facts.` |
| `src/Infera/Engine/Builtins.hs:132` | `fmt: not enough arguments for the format string` | Prefixed fragment. Live. | `This `fmt` string needs more arguments than you supplied.` |
| `src/Infera/Engine/Builtins.hs:133` | `fmt: unknown directive ~q` | Prefixed fragment. Live. | `I don't know the `fmt` directive `~q`. Use `~w`, `~s`, `~d`, `~a`, `~n`, or `~~`.` |
| `src/Infera/Engine/Builtins.hs:136` | `fmt: too many arguments for the format string` | Prefixed fragment. Live. | `This `fmt` string has fewer directives than the argument list you supplied.` |
| `src/Infera/Engine/TermOps.hs:65` | `clpz is a built-in read-only attribute module; use \`in\` and \`#=\` constraints instead of put_attr` | No **I**/**you**; not a full stop sentence in the live print (no period). Live: `put_attr X clpz foo`. | ``clpz` is a built-in read-only attribute module, so I can't `put_attr` on it. Use `in` and `#=` constraints instead.` |
| `src/Infera/Engine/TermOps.hs:73` | `clpz is a built-in read-only attribute module; del_attr is not supported on clpz` | Same. Live: `del_attr X clpz`. | ``clpz` is a built-in read-only attribute module, so I can't `del_attr` on it.` |
| `src/Infera/Runtime.hs:84` | `main must be declared io` | Fragment. Live `infera run` of a file whose `main` is not `io`. | `I can't run this program because `main` is not declared `io`. Add `main : io.` and write its clauses with `->`.` |
| `src/Infera/Runtime.hs:95` | `undefined: main is undefined in the well-founded model` | Prefixed fragment. | ``main` is undefined in the well-founded model, so I can't treat this run as success or as ordinary failure.` |
| `src/Infera/Runtime.hs:86` | `out of memory: the program exhausted the heap limit (three quarters of physical memory, or +RTS -M)` | Names `+RTS -M`, but `infera run` documents `--memory`. Query/REPL say `--memory` (`src/Infera/Repl.hs:294`, `:391`). | `This program exhausted the heap limit (three quarters of physical memory, or `--memory`).` |
| `src/Infera/Runtime.hs:306` | `backtracking across an effect or io return` | Fragment. | `I can't backtrack across an effect or an `io` return. Commit to one path before the effect.` |
| `src/Infera/Runtime.hs:324` | `effect in condition` | Fragment. | `I can't run an effect in this condition. Keep conditions pure, and put effects in the chosen branch.` |
| `src/Infera/Runtime.hs:389` | `an io disjunction can leave a choice point; use if-then-else` | Fragment. | `This `io` disjunction can leave a choice point. Use if-then-else so the world follows one branch.` |
| `src/Infera/Runtime.hs:407` | `io grammar failed after an effect` | Fragment. | `This `io` grammar failed after an effect, so I can't undo that effect.` |
| `src/Infera/Runtime.hs:504`, `:513` | `search depth limit` | Two-word fragment. Query path says `Search depth limit reached; the query is incomplete.` | `I stopped this search because it reached the depth limit.` |
| `src/Infera/Runtime.hs:523` | `world was reused or is not current` | Fragment. | `This effect did not receive the current world. Thread the world through each effect in order.` |
| `src/Infera/Runtime.hs:524` | `effect output world must be fresh` | Fragment. | `I expected a fresh output world from this effect.` |
| `src/Infera/Runtime.hs:530` | `invalid effect arity` | Fragment. | `This effect call has the wrong number of arguments.` |
| `src/Infera/Runtime.hs:554` | `closed or invalid handle` | Fragment. | `This handle is closed or invalid. Open it before you use it, and don't use it after `close`.` |
| `src/Infera/Runtime.hs:692` | `text grammar failed` | Fragment. | `I couldn't render this text grammar.` |
| `src/Infera/Runtime.hs:723` | `process streams remain open` | Fragment. | `I can't close a process stream (`stdin`, `stdout`, or `stderr`).` |
| `src/Infera/Runtime.hs:769` | `unchecked input failure: err enoent; use open to handle environmental errors` | Live `phrase_from_file` of a missing file. Mixes a machine term `err enoent` into a fragment. | `I couldn't read this file (`enoent`). Use `open` if you want to handle the environmental error yourself.` |
| `src/Infera/Runtime.hs:868` | `unchecked output failure: …; use the result-bearing say form` | Same pattern. | `I couldn't write this text. Use the `say` form that returns a result if you want to handle the error.` |
| `src/Infera/Runtime.hs:176` | `effect output does not unify` | Fragment. | `The value this effect produced does not unify with the output you wrote.` |
| `src/Infera/Runtime.hs:282` | `attribute hook left an effect choice point` | Fragment. | `An attribute hook left a choice point at an effect boundary.` |
| `src/Infera/Runtime.hs:815` | `poll failed: errno …` | Fragment. | `Waiting on these handles failed (errno …).` |
| `src/Infera/Runtime.hs:939` | `parser depth limit` | Fragment. | `I stopped this grammar parse because it reached the depth limit.` |
| `src/Infera/Runtime.hs:962` | `effect in text grammar` | Fragment. | `I can't run an effect inside this text grammar.` |
| `src/Infera/Runtime.hs:997` | `invalid stream offset` | Internal-sounding fragment; still user-visible as a fault. | Keep terse only if this is treated as an invariant failure (see §5); otherwise `I lost my place in this input stream.` |

Runtime `TypeError` `what` strings that feed `type error: expected …, but got: …` include, among others: `callable` (`src/Infera/Runtime.hs:355`), `atom` (`:534`), `string` (`:537`), `nonnegative bounded integer` (`:540`), `live handle` (`:549`), `read/write/append/update mode` (`:579`), `port 0..65535` (`:601`), `handle address` (`:625`), `text/byte stream` (`:637`), `byte list` (`:678`), `byte 0..255` (`:680`), `character-list grammar` (`:696`), `listening handle` (`:778`), `socket handle` (`:783`), `handle list` (`:796`), `datagram handle` (`:830`), `udp host port` (`:880`), `grammar stream remainder` (`:917`), `terminal list` (`:957`), `callable fact` (`src/Infera/Engine/TermOps.hs:138`), `range (Lo..Hi)` (`:239`), `integer relation (#=, #!=, #<, #<=, #>, #>=)` (`:257`), `unbound variable and attribute module atom` (`:67`), `proper list of integer variables` / `list of integer variables` (`src/Infera/Core/WFS.hs:459-461`), `integer bound` / `proper list` / `sort field` / `sort order lt/lte/gt/gte` / `sort field in compound` (`src/Infera/TermToolkit.hs:79-124`), `task(Start, Duration, Use)` (`src/Infera/CLP.hs:1162`).

### 2.2 Parser and load errors

Unique punctuation repairs are already in the new style. Everything else still uses Megaparsec or a short load fragment. `parseLocatedFile` falls back to `errorBundlePretty` at `src/Infera/Syntax.hs:920`.

| File:line | Current message (exact) | Why it is inconsistent | Proposed rewrite |
| --- | --- | --- | --- |
| `src/Infera/Syntax.hs:888` | `I expected \`?\` at the end of this query.` | Already new style. Tests still look for the substring `expected \`?\`` (`test/cli.py:74`, `test/generated.py:137`, `lsp/test/server.test.js:676`). | Keep. |
| `src/Infera/Syntax.hs:889`, `:903` | `I expected a period after this clause. Add \`.\` here.` | Already new style. The proposal said “after this fact” / “before the query”; the shipped text says “clause”. | Keep, or align “clause” with the proposal if you want one wording. |
| `src/Infera/Syntax.hs:891` | `I expected a closing \`)\` here.` (same pattern for `]` and `}`) | Already new style. | Keep. |
| `src/Infera/Syntax.hs:920` live `p [1, 2.` | `/tmp/…/unclosed.infera:1:3:` then `unexpected "[1"` / `expecting "!=", …` | Multi-line Megaparsec dump. Check already prints `file:line:col`, so the location is repeated. `check --json` puts the whole dump, including newlines, in `message`, so the editor first line is the path, not the cause. | `I couldn't finish this list. I found `[1` here and expected a comma, `\|`, or `]`.` |
| `src/Infera/Syntax.hs:920` live `p <- <- 2.` | `unexpected '<'` / `expecting '!', '"', …` | Same dump. Live on check, query, run, and REPL (`<input>:1:6:`). | `I expected a goal after `<-`. You wrote another `<-`.` |
| `src/Infera/Syntax.hs:756` live | `multiple determinism categories in one declaration` (after a Megaparsec location frame pointing at the *next* line) | Fragment; location can land on the following item. | `This declaration names more than one determinism category. Keep one of `det`, `semidet`, `multi`, or `nondet`.` |
| `src/Infera/Syntax.hs:954` | `unexpected inline query in program text` | Fragment. Used by `parseProgram` / some loaders. | `This text is program clauses only, so I can't accept an inline query here.` |
| `src/Infera/Module.hs:147` live | `cannot find ./nope: looked for /tmp/…/./nope.infera` | Fragment; `cannot` rather than `I can't`. Tests pin `cannot find` (`test/cli.py:466`, `test/InferaTest.hs:971`). | `I can't find the import `./nope`. I looked for `./nope.infera` next to this file.` |
| `src/Infera/Module.hs:129`, `:137` live | `/tmp/…/secret.infera: openFile: permission denied (Permission denied)` | Raw GHC `IOException`. Check of an unreadable *root* is rewritten to `infera: cannot read …` (`src/Infera/Command.hs:287`); an unreadable *import* still shows the raw exception. | `I can't read the imported file `secret.infera` (permission denied).` |
| `src/Infera/Standard.hs:53` live | `Unknown standard module: std/nope` | Capitalized fragment, unlike nearby lowercase load errors. | `I don't know a standard module named `std/nope`.` |
| `src/Infera/Standard.hs:84` | `cannot import "./x": only a file can import other files` | Fragment. | `I can't import `./x` from source that is not a file.` |
| `src/Infera/Standard.hs:159` live | `two imports are named shapes; give one another name with: <- import "..." as NAME.` | Lowercase fragment. Test pins `two imports are named shapes` (`test/cli.py:459`). | `Two imports are both named `shapes`. Give one another name with `<- import "..." as NAME.`` |
| `src/Infera/Standard.hs:178` live | `an import is written <- import "PATH". or <- import "PATH" as NAME., with NAME starting with a lower-case letter` | Lowercase fragment. Live trigger: `as A`. | `I expected an import of the form `<- import "PATH".` or `<- import "PATH" as NAME.`, with `NAME` starting with a lower-case letter.` |
| `src/Infera/Standard.hs:179` live | `unknown directive: frobnicate` | Fragment. Test pins `unknown directive` (`test/cli.py:469`). | `I don't know the directive `frobnicate`.` |
| `src/Infera/Standard.hs:189` | `the import "./x" needs a name that starts with a lower-case letter: <- import "./x" as NAME.` | Lowercase fragment. | `The import `./x` needs a name that starts with a lower-case letter. Write `<- import "./x" as NAME.`` |
| `src/Infera/Standard.hs:205` live | `module IDs are gone: import the file by its path, relative to this file, without the extension, as <- import "./facts".` | Useful hint, but not **I**/**you**, and not a capitalised first sentence. | `Module IDs are gone. Import the file by its path, relative to this file, without the extension, as `<- import "./facts".`` |
| `src/Infera/Standard.hs:206` live | `an import names a standard module ("std/dcg") or a file relative to this one ("./lib/shapes")` | Lowercase fragment. Test pins `relative to this one` (`test/cli.py:467`). | `An import names a standard module (`"std/dcg"`) or a file relative to this one (`"./lib/shapes"`).` |
| `src/Infera/Standard.hs:245` live | `dcg has no predicate missing` | Fragment. Test pins `shapes has no predicate missing` (`test/cli.py:462`). | `I can't find `missing` in the namespace `dcg`.` |
| `src/Infera/Standard.hs:247` live | `unknown namespace str in str.split; import it first, as <- import "std/str". or <- import "./str".` | Fragment. Query of a command-line goal prints the same text after `Error:`. Test pins `unknown namespace nowhere` (`test/cli.py:448`). The suggested `std/str` may not exist; omit a guessed module when evidence is weak. | `I don't know the namespace `str` in `str.split`. Import it first, as `<- import "./str".`, if that file exists.` |
| `src/Infera/Standard.hs:250` | `; dif was removed in Infera 3.0: use A != B` | Appended fragment; colon form differs from `Error.hs:42` (`Use … instead.`). Test pins `dif was removed in Infera 3.0: use A != B` (`test/cli.py:513`). | ``dif` was removed in Infera 3.0. Use `A != B` instead.` |
| `src/Infera/Standard.hs:258` live | `a qualified name is written dcg.number, not dcg:number` | Fragment. Test pins `written shapes.area, not shapes:area` (`test/cli.py:463`). Uses the user's spelling, which is good. | `A qualified name is written `dcg.number`, not `dcg:number`.` |
| `src/Infera/Standard.hs:285` live | `alias number clashes with this file's own predicate number` | Fragment. Test pins `clashes with this file's own predicate` (`test/cli.py:464`). | `The alias `number` clashes with this file's own predicate `number`. Rename one of them.` |
| `src/Infera/Standard.hs:287` live | `alias number is given twice` | Fragment. | `The alias `number` is given twice. Keep one definition.` |
| `src/Infera/Standard.hs:289` live | `an alias names a qualified predicate, as in number <- alias dcg.number.` | Fragment. Test pins `an alias names a qualified predicate` (`test/cli.py:465`). | `An alias names a qualified predicate, as in `number <- alias dcg.number.`` |
| `src/Infera/Standard.hs:309` live | `gt/1 is a name the language uses for an operator or for lists; rename the predicate` | Fragment. Test pins `rename` (`test/cli.py:40`). Root-file builtin clash is already new style; imported reserved names are not. | `You can't define `gt/1` in an imported file, because the language uses that name for an operator or for lists. Rename the predicate.` |

`src/Infera/Diagnostic.hs:106` stores load messages unchanged under code `load-error`. `src/Infera/Module.hs:47-52` prefixes load-time failures with `io-error: ("main",3):`, `unsafe-call:`, or `dynamic-with-clauses:` when the same already-rewritten sentences are shown by `query`/`run`. Live `infera query` of a bad `io` file: `Error: io-error: ("main",1): I expected \`main/1\` to thread…`. Live `infera run`: `Fault: load-error` then `io-error: ("main",3): I found an IO effect…`. The Haskell tuple `("main",3)` is the desugared arity, not the source `main/1`.

### 2.3 Checker messages that are new-style, or only partly so

These already use **I**/**you** or full sentences, but several still leak old fragments, omit trailing periods, or drop user variable names.

| File:line | Current message (exact, live or source) | Why it is inconsistent | Proposed rewrite |
| --- | --- | --- | --- |
| `src/Infera/Error.hs:43` | `I can't find a definition of \`prcie/2\`. Did you mean \`price\`? It's defined on line 1.` | Converted. Proposal asked for “a predicate named `prcie` that takes 2 arguments”; shipped text uses `prcie/2`. | Keep, or align with the proposal's “takes 2 arguments” wording. |
| `src/Infera/Error.hs:42` live | `writeln/1 was removed in Infera 3.0. Use say (wr T), say nl in an io predicate, or note T to debug instead.` | Full sentence and a next step, but no **I**/**you**, and `writeln/1` is not in backticks while unknown names are. Shared by check, query, and REPL. | ``writeln/1` was removed in Infera 3.0. Use `say (wr T), say nl` in an `io` predicate, or `note T` to debug.` |
| `src/Infera/Diagnostic.hs:409-414` live | `You gave \`price\` 1 argument (price/1). The definition on line 1 takes 2 (price/2).` | New style, but `price/1` is unquoted while other messages backtick `p/1`. Proposal said “one argument” / “takes two”. | `You gave `price` 1 argument (`price/1`). The definition on line 1 takes 2 (`price/2`).` |
| `src/Infera/Diagnostic.hs:414` live | `You gave \`say\` 1 argument (say/1). I found say/3, say/4.` | Second sentence does not say what those arities mean, and keys are unquoted. Live because surface `say/1` is checked against hidden world arities. | `You gave `say` 1 argument (`say/1`). I found `say/3` and `say/4`.` |
| `src/Infera/Diagnostic.hs:416-418` live | `I expected an integer for argument 1 of p/1. You supplied the string \`"bad"\`. See the declaration on line 1.` | Converted. `p/1` is not backticked here, unlike `showPredKey` uses elsewhere. | `I expected an integer for argument 1 of `p/1`. You supplied the string `"bad"`. See the declaration on line 1.` |
| `src/Infera/Diagnostic.hs:421-422` live | `I couldn't match this call to p/1. The declared argument sorts are (int) or (str).` | New-style enough; `p/1` unquoted. Test requires `"I expected" not in` this message (`test/cli.py:68`). | ``I couldn't match this call to `p/1`. The declared argument sorts are `(int)` or `(str)`.` |
| `src/Infera/Diagnostic.hs:343` live | `I can't call the integer \`1\` as a goal. Pass a predicate name, compound goal, or variable bound to one.` | New style. Runtime still says `type error: expected callable, but got: 1`. | Keep checker text; reuse it at runtime. |
| `src/Infera/Diagnostic.hs:350` live | `I can't run the integer \`1\` as a goal. Expected a predicate call here.` | Second sentence drops **I** (`Expected` rather than `I expected`). | `I can't run the integer `1` as a goal. I expected a predicate call here.` |
| `src/Infera/Diagnostic.hs:211` live | `I can't run \`main\` here because queries are pure. To run this program, use \`infera run\` with the file name.` | New style. Proposal asked for `infera run shop.infera`. Query/REPL of the same call use the generic effect sentence instead (see 2.4). | `I can't run `main` in a pure query. To run this program, use `infera run` with the file name.` |
| `src/Infera/Effects.hs:28` | `I can't run this effect here because queries are pure. Use \`infera run\` with an io predicate or \`:do\` in the REPL.` | New style. Live on `query`/`REPL` even for `main []`. | Keep for non-`main` effects; use the `main`-specific sentence when the callee is `main/1`. |
| `src/Infera/Diagnostic.hs:171` live | `I can't prove that walk/1 terminates. recursion not proven total: call walk _G0 in clause 1 of walk/1: no well-founded argument norm certainly decreases; integer descent needs a preceding lower/upper guard. Add \`walk : partial.\` to acknowledge partial recursion` | First sentence is new style. Then `renderVerdict` inserts a lowercase fragment, `_G0` instead of `X`, and the last sentence has no period. Proposal asked for `I can't show that this call to \`walk/2\` gets closer to stopping. Check how \`Rest\` changes here.` | `I can't prove that `walk/1` terminates. This call `walk X` does not get closer to stopping. Check how `X` changes here. Add `walk : partial.` if you intend partial recursion.` |
| `src/Infera/Termination/Analysis.hs:89` | `recursion not proven total: …` | Fragment spliced into the warning above. Reasons include `dynamic: its clauses change at run time`, `unknown closure`, `unknown predicate name/arity`, `labeling needs a verified finite CLP domain`, `call … in clause N of pred/arity: …`. | Fold the reason into a full sentence after the **I** sentence. |
| `src/Infera/Diagnostic.hs:176` live | `I can't confirm that this call to \`p/1\` terminates: total when argument 1 is ground; integer arguments 1 (structural/integer/guard-difference size-change descent).` | Starts in the new style, then appends `renderVerdict` of a *successful* proof, which does not say what is wrong with this call. | `I can't confirm that this call to `p/1` terminates: argument 1 is not ground here.` |
| `src/Infera/Diagnostic.hs:219` | `I found a declaration for \`p/1\`, but no clauses define it. Add a clause for \`p/1\` or remove the declaration.` | New style. | Keep. |
| `src/Infera/Diagnostic.hs:221` live | `This declaration has conflicting flags (for example both \`table\` and \`notable\`, or \`index\` and \`noindex\`). Keep only one of each pair.` | Full sentences and a next step, but no **I**/**you**. | `You gave this declaration conflicting flags (for example both `table` and `notable`, or `index` and `noindex`). Keep only one of each pair.` |
| `src/Infera/Diagnostic.hs:310` live | `Variable \`X\` is only used once in this clause. If that's intentional, replace it with \`_\` or \`_X\`.` | Full sentences; uses the user's name. No **I**/**you**. | `You used variable `X` only once in this clause. If that's intentional, replace it with `_` or `_X`.` |
| `src/Infera/Diagnostic.hs:315` live | `This clause head can't match any declared argument sorts for \`p/1\`. Check the head arguments against the declaration.` | Full sentences; no **I**/**you**. | `This clause head can't match any declared argument sorts for `p/1`. Check the head arguments against the declaration.` |
| `src/Infera/Diagnostic.hs:248-250` live | `This head pattern on arithmetic functor \`plus\` in numeric argument 1 will never match a ground number, because I evaluate ground arithmetic before head matching. Rename the constructor (for example \`add\`/\`sub\`) or give this argument a non-numeric sort.` | Mostly new style. | Keep. |
| `src/Infera/Module.hs:173-176` live | `You can't define \`is/2\` because it's a builtin. Rename the predicate (for example \`my_is\`).` | New style. | Keep. |
| `src/Infera/Program.hs:369-371` | `I found clauses for \`f/1\`, but \`f\` is declared \`dynamic\`…` | New style. Live check also emits a partial-recursion warning whose reason is `dynamic: its clauses change at run time`. | Keep the dynamic error; don't also describe the same predicate as unproven recursion without saying the clauses are refused. |
| `src/Infera/Purity.hs:85-93` | `You used a cut (\`!\`) in \`p/0\`…` and the other `describeViolation` sentences | New style. REPL still prefixes `unsafe-call:` (`src/Infera/Repl.hs:245`). | Keep the sentence; drop the code prefix in the REPL, or print it the way `check` does. |
| `src/Infera/Effects.hs:50-84` | IO sentences beginning `I found…`, `I can't run…`, `I couldn't verify…`, `I expected…` | New style. Load paths still prefix `io-error: ("main",3):`. Live run of `main _ <- say …` reports desugared `main/3`. | Keep the sentences; print source arity `main/1` on load paths. |
| `src/Infera/Module.hs:39` | `The \`.nprolog\` extension is deprecated and Infera 4.0 won't read it. Rename this file to \`.infera\`.` | Full sentences and a next step. Check prints `warning [old-extension]`; query/run print `file: warning: …` (`src/Infera/Command.hs:299`). | Keep the sentence; use one wrapper. |
| `src/Infera/Diagnostic.hs:268` live | `This self-recursive call is followed by more work. Consider an accumulator…` | Performance hint; impersonal. LSP mock still uses an older sentence (see §4). | `This self-recursive call is followed by more work. You can try an accumulator so the recursive call comes last, if that preserves the same answers and order.` |
| `src/Infera/Diagnostic.hs:278` | `These clauses have the same head key in every argument…` | Impersonal performance hint. | `These clauses have the same head key in every argument, so I can't select among them with the current indexes. Distinct outer constructors or scalar tags can allow earlier clause selection.` |
| `src/Infera/Diagnostic.hs:286` live | `This counter-driven loop is tabled by default… declare \`loop : notable.\` if duplicate answers are acceptable.` | Long sentence; `cannot` rather than `I can't`. | `I table this counter-driven loop by default because its determinism is not inferred `det` or `semidet`. Its calls never repeat, so the table can't answer them. Declare `loop : notable.` if duplicate answers are acceptable.` |
| `src/Infera/Diagnostic.hs:298` live | `A later constraint uses variables already labeled. If it is intended to restrict the search, consider posting it first; …` | Impersonal. | `A later constraint uses variables you already labeled. If you meant it to restrict the search, post it first, and check that reordering preserves the intended answers and effects.` |
| `src/Infera/Diagnostic.hs:303-305` live | `Labeling requires finite integer domains; X is a fresh variable without preceding finite bounds. Add domains before labeling.` | Uses the user's name `X` (good). `requires` rather than **I**. Runtime still says `cannot label a variable with an unbounded domain: _G0`. | `Labeling needs finite integer domains. `X` is a fresh variable without preceding finite bounds. Add domains before labeling.` |
| `src/Infera/Diagnostic.hs:138-140` live | `I evaluate \`p/0\` under the well-founded semantics because it sits in a recursive cycle through negation (p/0), so its goals can be true, false, or undefined.` | New style. Cycle keys are unquoted. Uses a curly apostrophe in the sibling Core note (`Core's`). | Keep; backtick the cycle keys for consistency. |
| `src/Infera/Diagnostic.hs:184` live | `You can remove \`p : unsafe.\`: I didn't find any cut, dynamic facts, or unsafe calls in \`p\`.` | New style. | Keep. |
| `src/Infera/Diagnostic.hs:189` live | `You can remove \`p : partial.\`: I proved that \`p\`'s recursion terminates.` | New style. | Keep. |
| `src/Infera/Diagnostic.hs:350` / phrase | Check of `p <- phrase 3 []` does **not** emit `not-callable`; it only warns about recursion. Query then faults with `type error: expected callable, but got: 3`. | Checker skips a non-atom `phrase` target (`src/Infera/Diagnostic.hs:344-346`). | `I can't use the integer `3` as a grammar goal. Pass a predicate name or compound goal.` |

`describeArgument` (`src/Infera/Diagnostic.hs:451-457`) falls back to `an incompatible value` for compounds and other terms. Sort errors currently fire only for definitely wrong literals, so this is rare, but it is weaker than naming the user's term.

### 2.4 REPL, CLI, wrappers

| File:line | Current message (exact) | Why it is inconsistent | Proposed rewrite |
| --- | --- | --- | --- |
| `src/Infera/Repl.hs:59` | `Error: ` prefix | Fine as a label, but it is applied to already complete sentences and to old fragments alike. | Keep a label if wanted; don't also prefix codes such as `unsafe-call:`. |
| `src/Infera/Repl.hs:174` live | `No file loaded yet. Use :load <file> first.` | Full sentence; acceptable. | Keep, or `You haven't loaded a file yet. Use `:load <file>` first.` |
| `src/Infera/Repl.hs:198` live | `no such predicate: nosuch` | Fragment; lowercase. | `I can't find a predicate named `nosuch`.` |
| `src/Infera/Repl.hs:216` live | `Usage: :trace query?` | Usage fragment. | ``:trace` needs a query, as in `:trace path a X?`.` |
| `src/Infera/Repl.hs:226` live | `Usage: :do goal (it may have effects, as in an io predicate)` | Usage fragment. | ``:do` needs a goal, as in `:do say "hi"`. The goal may have effects.` |
| `src/Infera/Repl.hs:245-246` live | `unsafe-call: You used a cut…` / would be `dynamic-with-clauses: I found clauses…` | Code tag plus an already complete sentence. Check prints `error [unsafe-call]: …` without repeating the code in the sentence. | Print the sentence alone, or the same `error [code]:` form as `check`. |
| `src/Infera/Repl.hs:294` | `out of memory: the query exhausted the heap limit (three quarters of physical memory, or --memory)` | Prefixed fragment. | `This query exhausted the heap limit (three quarters of physical memory, or `--memory`).` |
| `src/Infera/Repl.hs:308` | `Search depth limit reached; the query was not proven false.` | Semicolon fragment. CLI query uses a different sentence (`:409`). | `I reached the search depth limit, so I can't prove this query false.` |
| `src/Infera/Repl.hs:315` live | `Some branches raised an error: division by zero` | Prefix plus old runtime fragment. CLI query prints `Error: division by zero` and the successful answer, with no “some branches” sentence. | `Some branches raised an error: I can't divide by zero.` after the runtime sentence is rewritten. |
| `src/Infera/Repl.hs:317` | `Search depth limit reached; more solutions may exist.` | Different from the no-answer REPL sentence and from CLI `:409`. | `I reached the search depth limit; more solutions may exist.` |
| `src/Infera/Repl.hs:359` | `Error: ` ++ raw `IOException` | Query of a missing file is stopped earlier by `cannot read`; a later IO failure can still show the raw exception. | `I can't read this file.` plus the path. |
| `src/Infera/Repl.hs:372` | `Error: ` ++ load message | Query load errors have no diagnostic code and no source frame. Check of the same file uses `error [load-error]`. Live parse failure on `query` reprints the Megaparsec dump. | Use the same rendered diagnostic as `check`. |
| `src/Infera/Repl.hs:409` live | `Search depth limit reached; the query is incomplete.` | Third depth-limit wording. | Pick one sentence and use it in REPL and CLI. |
| `src/Infera/Command.hs:160-194` | `unknown option --bogus`; `--limit needs a positive whole number, not 0`; `--memory: not a size: lots (use a number with K, M, G or T)`; `--buffer needs SOURCE and SNAPSHOT` | CLI usage fragments. Tests pin several of these (`test/cli.py:565-568`). | `I don't know the option `--bogus`.` / ``--limit` needs a positive whole number. You supplied `0`.` |
| `src/Infera/Command.hs:216` live | `no command given` | Lowercase fragment. Test pins `no command` (`test/cli.py:563`). | `You didn't give a command. Run `infera help` for the commands.` |
| `src/Infera/Command.hs:220-221` | `--trace is now a command: infera trace FILE [GOAL]`; `reg is gone: import a file by its path, as <- import "./mymod".` | Migration hints, still fragments. | ``--trace` is now a command: `infera trace FILE [GOAL]`.` |
| `src/Infera/Command.hs:229` live | `'p.infera' is not a command. To run its queries: infera query p.infera; for the prompt: infera repl p.infera` | Useful, but semicolon-joined. Test pins `infera query`. | ``p.infera` is not a command. To run its queries, use `infera query p.infera`. For the prompt, use `infera repl p.infera`.` |
| `src/Infera/Command.hs:230` live | `unknown command 'frobnicate'` | Fragment. | `I don't know the command `frobnicate`.` |
| `src/Infera/Command.hs:239` live | `no command named 'nothing'` | Fragment. | `I don't know a command named `nothing`.` |
| `src/Infera/Command.hs:256-266` | `run needs a FILE`; `query needs a FILE`; `one GOAL at most; quote it, as in 'path a X'`; `repl takes one FILE at most`; `unexpected arguments`; `check needs a FILE`; `--stdin checks one buffer; give no other FILE`; `--buffer only goes with --stdin` | Usage fragments. | Full sentences: ``run` needs a file.` |
| `src/Infera/Command.hs:287` live | `infera: cannot read missing.infera` | Fragment. Tests pin `cannot read` (`test/cli.py:569-571`). | `I can't read `missing.infera`.` |
| `src/Infera/Command.hs:339` | `infera: ` ++ raw `IOException` | Raw exception on `check --stdin` failure. | `I couldn't read the source on stdin.` |
| `src/Infera/Runtime.hs:79` live | `Fault: load-error` then the raw load text | Machine tag plus old load text. Query uses `Error:`. | `I couldn't load this file.` then the rewritten load diagnostic. |
| `src/Infera/Runtime.hs:102` live | `Fault: division by zero` / `Goal: _G2 is 1 / 0` / `main/3 at file:2:1` | Fault wrapper plus `_G2` and desugared `main/3`. | Keep a fault label if scripts need it; render the goal with source names and `main/1`. |
| `src/Infera/Engine.hs:58` | `Error: ` ++ `showSolveError` | Test helper / `runInfera` path. Same runtime fragments. | Same rewrite as `showSolveError`. |
| `src/Infera/Trace.hs:94-97` live | `Exception _G1 is 1 / 0 at file:4:3: division by zero […]` | Trace port is the word `Exception`; goal uses `_G1`; error text is the old fragment. `test/cli.py:234` asserts `Exception`. | Keep the port token if tools parse it; render the error with the rewritten sentence. |

### 2.5 LSP, VS Code, docs, website

The language server does not rewrite compiler messages. `lsp/server/checker.js:36` copies `d.message`. User-visible LSP text is therefore whatever `check --json` emits, including Megaparsec dumps.

| File:line | Current message (exact) | Why it is inconsistent | Proposed rewrite |
| --- | --- | --- | --- |
| `lsp/server/server.js:240` | `Compiler diagnostics unavailable. Check infera.executable and use a compiler supporting check --json --stdin. Executable not found.` (suffix varies: `Check timed out.` / `Check failed.`) | Tooling error, not a program diagnostic. Full sentences, but not **I**/**you**. | `I can't run compiler diagnostics. Check `infera.executable` and use a compiler that supports `check --json --stdin`. The executable was not found.` |
| `lsp/server/server.js:250` | `Compiler diagnostics unavailable: ` ++ `failure.message` | May append a raw Node error. | `I can't run compiler diagnostics: …` |
| `lsp/server/analysis.js:51-53` | `Failure is a determinism error` | Hover copy names the old runtime label. | `Failure is reported as a determinism fault.` after runtime text changes. |
| `docs/website/declarations.html:80` | `Error: mode error: argument 1 of fact/2 is declared input (<=) but is not ground: X` | Documents the old runtime line. The live engine prints `_G0`, not `X`, so the page is also inaccurate. | After the runtime rewrite, quote the new sentence and the user's `X`. |
| `docs/website/declarations.html:82` | `Error: sort error: argument 1 of fact/2 must be int, but got: a` | Same. | Quote the new sort sentence. |
| `docs/website/declarations.html:70-72` | `mode error` / `sort error` / `determinism error` | Names the old labels. | Describe the new sentences, or keep the labels only as index terms. |
| `docs/website/engine.html:76` | `"Some branches raised an error"` | Documents the REPL sentence; CLI query does not print it. | Say what each surface prints, or make the surfaces agree first. |
| `SKILL.md:79-80` | `Unground input gives \`mode error\`, wrong sort gives \`sort error\`, a failing \`det\` gives \`determinism error\`.` | Agent-facing docs still teach the old labels. | Point at the new runtime sentences once they exist. |
| `CHANGELOG.md:156` | `a sort error: CLP(Z) expects an integer` | Migration table uses the old runtime phrase. | Update if runtime text changes. |
| `README.md:83-91` | Describes codes (`undefined-predicate` is not quoted; `builtin-redefined`, `singleton-variable`, …) without sample sentences. | Not wrong, but it never shows the new style. | Optional: add one converted example. |
| `docs/2026-12-20-DIAGNOSTICS-AND-GENERATED-PROGRAMS.md:19` | Quotes the old `undefined predicate: prcie/2` as the *before* example. | Historical; keep. | Keep. |
| `lsp/README.md:23-24` | `undefined predicates, call arities, …` | Describes coverage, not wording. | No change required. |

No separate VS Code diagnostic strings live in `lsp/client/extension.js`; the client starts the language server only.

`examples/*.infera` do not embed diagnostic sentences. `docs/REFERENCE.md` and `docs/website/tools.html` describe exit statuses and JSON fields, not sample error sentences.

## 3. Inconsistencies among the new-style messages themselves

These are already in, or partly in, the new style, but they do not agree with each other.

- **`I can't` / `I couldn't` / `cannot` / `can't` without I.** Converted checker text prefers `I can't` / `I couldn't` / `I expected`. Performance hints still say `cannot`. CLI says `cannot read` / `cannot find`. Runtime says `cannot label`.
- **`I expected` vs `Expected`.** `src/Infera/Diagnostic.hs:350` ends with `Expected a predicate call here.` Other converted lines use `I expected`.
- **Backticks.** Unknown predicates print `` `prcie/2` ``. Sort mismatch prints `p/1` without backticks (`src/Infera/Diagnostic.hs:416`). Arity errors print unquoted `price/1` in parentheses (`:411-414`). Well-founded notes print unquoted cycle keys (`:139`).
- **Where the definition lives.** Unknown-name hints say `It's defined on line 1.` Arity hints say `The definition on line 1 takes 2`. Sort hints say `See the declaration on line 1.`
- **Trailing periods.** Most converted diagnostics end with `.`. Live `partial-recursion` ends with `acknowledge partial recursion` and no period (`src/Infera/Diagnostic.hs:171`).
- **Capitalisation after a period.** `I can't prove that walk/1 terminates. recursion not proven total:` starts the next clause in lowercase because `renderVerdict` is spliced in.
- **`main` in a pure query.** Check: `I can't run \`main\` here because queries are pure. To run this program, use \`infera run\` with the file name.` Query and REPL: `I can't run this effect here because queries are pure. Use \`infera run\` with an io predicate or \`:do\` in the REPL.` Same cause, two sentences (`src/Infera/Diagnostic.hs:211` vs `src/Infera/Effects.hs:28`).
- **Removed names.** Check uses code `removed-name` and `writeln/1 was removed in Infera 3.0. Use … instead.` Qualified lookup appends `; dif was removed in Infera 3.0: use A != B` with a colon (`src/Infera/Standard.hs:250`).
- **Codes and tags.** Check human output is `error [code]: sentence`. Query load of the same IO problem is `Error: io-error: ("main",1): sentence`. REPL typing of a cut is `Error: unsafe-call: sentence`. Run load is `Fault: load-error` then `io-error: ("main",3): sentence`.
- **`check` vs `query` vs `run` vs REPL for parse errors.** Check adds `error [load-error]:` and a caret frame, then still prints the Megaparsec dump. Query prints `Error:` and the dump. Run prints `Fault: load-error` and the dump. REPL prints `Error:` and the dump with `<input>`.
- **Depth limits.** REPL no-answer: `Search depth limit reached; the query was not proven false.` REPL with answers: `Search depth limit reached; more solutions may exist.` CLI query: `Search depth limit reached; the query is incomplete.` Run: `search depth limit`.
- **Out of memory.** Query/REPL mention `--memory`. Run mentions `+RTS -M`.
- **Old extension.** Check: `warning [old-extension]`. Query/run: `file: warning:`.
- **User variable names.** Checker singleton and labeling hints keep `X`. Runtime and recursion reasons print `_G0`. Answers already print `X` via query names (`src/Infera/Repl.hs:297`); faults do not.
- **Arity of `io` predicates.** Source `main/1` is reported as `main/3` on load/run paths because the world pair is already added (`src/Infera/Module.hs:47` uses `show key`).
- **Proposal vs shipped converted text.** The proposal's unknown-name sentence was `I can't find a predicate named \`prcie\` that takes 2 arguments.` The implementation record and the live compiler use `I can't find a definition of \`prcie/2\`.` Arity and punctuation examples likewise shipped slightly different sentences from the proposal table. That is recorded, but later messages should pick one pattern and stick to it.
- **Apostrophes.** Well-founded Core note uses a curly apostrophe in `Core's` (`src/Infera/Diagnostic.hs:144`). Other messages use ASCII `'`.

## 4. Tests and docs that pin old wording

If messages change, these consumers need a deliberate update. Codes, ranges, and exit statuses can stay.

**Runtime / REPL / query fragments**

- `test/InferaTest.hs:262-268` — `not sufficiently instantiated`, `division by zero`, `not a number`
- `test/InferaTest.hs:329` — `term toolkit request`
- `test/InferaTest.hs:489-504`, `:518` — `mode error: argument 1 of fact/2`, `sort error: … must be int`, `declared output (=>) but is not ground`, `must be str`, `declared det but failed`, `declared multi but failed`, `mode error`
- `test/InferaTest.hs:685` — `integer for ~d`
- `test/InferaTest.hs:701` — `not declared dynamic`
- `test/InferaTest.hs:812-813`, `:847-865` — `unbounded domain`, `CLP(Z) expects an integer`, `expected an integer`, `proper list`, `integer variables`
- `test/ite_parity.py:22` — exact `Error: arithmetic expression is not sufficiently instantiated: _G1` and `Error: expected a numeric expression, but got: a`
- `test/cli.py:235`, `:531`, `:604` — `division by zero`
- `test/cli.py:234` — `Exception` in trace output
- `test/cli.py:544` — `depth limit`
- `test/cli.py:549` — `out of memory`
- `test/cli.py:619` — `limit`
- `test/general_purpose.py:117` — `Fault:` and `division by zero`
- `test/general_purpose.py:229` — `Fault: sort error: argument 1 of total/2 must be list int, but got: [a, 1, 2`
- `docs/website/declarations.html:80-82` — exact old mode/sort lines
- `SKILL.md:79-80` — `mode error` / `sort error` / `determinism error`
- `CHANGELOG.md:156` — `CLP(Z) expects an integer`

**Already converted, but tests pin a substring that a rewrite could break**

- `test/cli.py:55` — `Did you mean \`price\`?`
- `test/cli.py:70-74` — `You gave \`price\` 1 argument`, `an integer for argument 1`, `Add \`.\` here`, `expected \`?\``
- `test/cli.py:68` — `(int) or (str)` and `"I expected" not in` the multi-signature message
- `test/generated.py:137` — `Did you mean \`price\`?`, `1 argument`, `an integer`, `expected \`?\``
- `lsp/test/server.test.js:672-676` — same four hints, including `expected \`?\``
- `test/InferaTest.hs:400` — `I can't find a definition of \`nope/1\`.`
- `test/InferaTest.hs:433`, `:708` — `writeln/1 was removed`, `read_file/2 was removed`
- `test/cli.py:508-513` — `was removed in Infera 3.0. Use` and the qualified `dif was removed in Infera 3.0: use A != B`
- `test/generated_io.py:296` — `Error: ` prefix and `queries are pure`
- `test/cli.py:270`, `:282`, `:287` — `` `f/1` `` / `f : dynamic.`; `say : unsafe.` / `retractall/1`; `Write its clauses with \`->\``

**Load / import / CLI fragments**

- `test/cli.py:40` — imported reserved name plus `rename`
- `test/cli.py:402`, `:404` — `<- import "./facts"` and `import a file by its path`
- `test/cli.py:448`, `:459-469` — `unknown namespace nowhere`, `two imports are named shapes`, `unknown namespace str`, `shapes has no predicate missing`, `written shapes.area, not shapes:area`, `clashes with this file's own predicate`, `an alias names a qualified predicate`, `cannot find ./lib/nothing`, `relative to this one`, `<- import "PATH" as NAME`, `unknown directive`
- `test/cli.py:466` area and `test/InferaTest.hs:971` — `cannot find`
- `test/cli.py:563-574`, `:627-630` — `no command`, `unknown command`, `infera query`, `infera trace`, `unknown option --bogus`, `positive`, `not a size`, `one GOAL`, `cannot read`, `one FILE`
- `test/cli.py:153` — `Rename this file to \`.infera\``
- `lsp/test/server.test.js:626` — `/import "\.\/facts"/`

**Fixtures that are not live compiler text, but would confuse a wording sweep**

- `lsp/test/checker.test.js:10` — fixture message `undefined predicate: missing/1` (parser unit test, not a live check)
- `lsp/test/server.test.js:409-412` — mock compiler messages `Move remaining work before this call when possible.`, `Post constraints before labeling.`, `Singleton X`, `Missing predicate`
- `lsp/test/recursionActions.test.js:8` — mock `integer descent needs a preceding lower/upper guard; add \`p : partial.\``. The quick-fix regex is `/[Aa]dd \`([^\`]+) : partial\.\`/` (`lsp/server/recursionActions.js:17`), which still matches the live `Add \`walk : partial.\`` sentence. A rewrite that drops that `Add \`name : partial.\`` pattern would break the action.

`test/recursion_census.py:24` keys off diagnostic code `partial-recursion`, not the sentence.

`docs/2026-12-20-DIAGNOSTICS-AND-GENERATED-PROGRAMS.md` quotes both the old and the converted unknown-name example; keep it as history.

## 5. Messages that should stay as they are, or change only with care

- **`check --json` / `query --json` schema.** Field names, codes, severities, ranges, exit statuses, and predicate facts are 3.x contracts (`docs/2026-12-20-…` §2; `docs/website/tools.html`). Rewording `message` is allowed; renaming `load-error` or dropping fields is not. `query --json` currently puts `showSolveError` strings in `errors` (`src/Infera/Repl.hs:448`). Tests pin `"division by zero"` inside that array (`test/cli.py:604`). Treat those strings as both human and machine-consumed.
- **Diagnostic codes and the `load-error` bucket.** Keep `load-error` for parser and import failures even after the prose changes.
- **Answers, not errors.** `false.`, `undefined.`, `true.`, binding lines, and residual constraints are results. Do not turn a normal failed unification or an empty answer set into an error (`docs/2026-12-20-…` §1).
- **Environmental IO results as values.** Successful `open`/`read_*` paths return `ok(...)` / `err(enoent)` terms to the program (`src/Infera/Runtime.hs:561-570`). Those atoms are the IO API, not diagnostics.
- **Internal invariant failures.** `error` / `fail` in Core, JIT, store, and runtime state (`src/Infera/Core/Store.hs:964`, `:1220`, `:1228`; `src/Infera/Core/Run.hs:3119-3129`; `src/Infera/Runtime/Kept.hs:320`, `:517`; `src/Infera/Runtime/State.hs:321`; `src/Infera/CLP/Mutable.hs:123`; `src/Infera/Engine/Reference.hs:519`) are compiler bugs. Do not rewrite them into friendly user prose.
- **JIT / Core decline reasons.** Strings such as `has declared contracts` or `goal outside the fragment` (`src/Infera/Core/Jit/Clause.hs:444-472`) are engine-internal unless a user-facing flag prints them.
- **Trace port tokens.** `Call`, `Exit`, `Redo`, `Fail`, `Cut`, `Exception` are a small protocol. `test/cli.py:234` looks for `Exception`. The sentence after the port can change; the port word should not, unless trace consumers change with it.
- **Help and `--version`.** Usage text is reference documentation. CLI *errors* can become full sentences; the help pages can stay in their current reference style.
- **Weak evidence.** Do not add spelling suggestions, guessed module names (`std/str` in the unknown-namespace hint), or punctuation repairs unless the existing uniqueness checks still hold.
- **`query --json` `errors` and scripts.** Any rewrite of `division by zero` needs a pass over tests and any external scripts that match those strings. The 3.x plan freezes answers and exit statuses more tightly than diagnostic wording, but JSON error strings are still observed.
- **Well-founded `undefined` note.** `undefined: main is undefined in the well-founded model` is load-bearing for `test/cli.py:650`. Reword it, but keep a stable way for tests to recognise the undefined-`main` case, preferably by exit status plus a documented sentence.

## 6. Review of this audit (30 December 2026)

The findings above were read against the style page again and a sample was run. The main ones hold. Six points change how the rows should be used.

1. **A missing "I" or "you" is not a defect by itself.** The style page asks for "I" for what the checker knows and "you" for an action the reader can take. A sentence that already states the fact and the next step is fine without either. Rows in 2.3 whose only complaint is "no **I**/**you**" are withdrawn: the conflicting-flags, singleton-variable and head-sort sentences, and the performance hints. Their backtick and full-stop fixes still apply.
2. **A rewrite must not add advice the engine has not checked.** Several proposals do: "Commit to one path before the effect", "Check the operands that produced it", "Thread the world through each effect in order", "Rename one of them", "Open it before you use it". State the fact and stop, as the style page says for weak evidence.
3. **The unknown-namespace example is wrong, the defect is real.** `std/str` exists. The loader offers `std/NAME` for any unknown namespace, so `foo.bar` is told to import `std/foo`. Offer the standard path only when that module exists.
4. **User variable names in faults are engine work.** A fault carries a term with internal variable numbers, and `infera run` has no query variables to map back to. The dozen rows that show `X` where `_G0` is printed today are one change to how faults carry names, not twelve rewrites.
5. **Decide the `query --json` `errors` contract before rewording runtime faults.** Tests and scripts match on those strings. Either each error gets a stable code beside its sentence, or the sentences are frozen for 3.x.
6. **The `TypeError` expectations** should become a small set of named kinds, each with one sentence, not a sentence per call site.

Three things the audit did not cover:

- **Where the caret points.** The unknown-namespace error marks column 1 of the clause, not the qualified name.
- **An order of work**, given below.
- **A guard against drift.** A test should fail when an old fragment or a parser dump comes back.

### Order of work

1. One report for a file that will not load, on `check`, `query`, `run` and the REPL. One depth-limit wording and one out-of-memory wording. No tags in front of complete sentences. `io` predicates at their written arity.
2. The recursion warning: one sentence, the clause's variable names, a full stop.
3. Parse errors: one sentence, no parser dump in the message.
4. Runtime fault sentences, matched to the checker's wording, after point 5 above is decided.
5. User variable names in faults.
6. Imports, namespaces and aliases, with the checked `std` suggestion.
7. CLI usage and REPL commands, then the website, `SKILL.md` and the changelog.

### Done on 30 December 2026

Steps 1 to 3.

- **Load failures.** `query`, `run` and the REPL's `:load` print what `check` prints: place, `error [code]`, sentence and source line. The `Fault: load-error` line and the `io-error: ("main",3):`, `unsafe-call:` and `dynamic-with-clauses:` tags are gone. Exit statuses are unchanged.
- **Limits.** `I reached the search depth limit, so more answers may exist.` when answers were found, `…so I can't say this query is false.` when none were, and `…so this run stopped early.` under `infera run`. Out of memory reads `I ran out of memory: this query exhausted the heap limit (three quarters of physical memory, or `--memory`).` on every surface. Both keep the words scripts look for.
- **`io` arity.** Fault frames print `main/1`, not `main/3`.
- **Recursion warning.** ``I can't prove that `count/1` terminates: call count M in clause 1 of count/1: … Add `count : partial.` if you intend partial recursion.`` The reason names the clause's own variables. The editor quick fix still matches.
- **Parse errors.** One sentence: ``I didn't expect `[1` here.`` When three or fewer things could come next, it says them: `I expected A or B here, but I found C.` A goal typed on the command line or in the REPL gets a column in place of "here". `check --json` no longer carries a multi-line message for these.

Left from these steps: the `Fault:` and `Error:` labels on runtime faults, the goal line under a fault (still `_G2`), the reason text inside the recursion warning, and parse sentences for specific mistakes such as a second `<-`.

### Step 4, first part (30 December 2026)

Decision on point 5: each fault has a stable code beside its sentence.

- **Codes.** `solveErrorCode` in `src/Infera/Error.hs` names every kind of fault. `query --json` gains `errorCodes`, one code for each entry of `errors`, in the same order. `errors` keeps its shape, so the change is additive. `docs/REFERENCE.md` lists the codes.
- **Sentences.** Every fault the engine raises through `showSolveError` is a full sentence, expected before found, with predicate keys and terms in backticks. The `mode error:`, `sort error:`, `determinism error:` and `type error:` prefixes are gone.
- **Unbound variables.** A fault that would have printed `_G0` says "an unbound variable". An arithmetic expression with unbound parts is not printed at all. Both are stopgaps until step 5 gives faults the program's names.
- **Type expectations.** The call sites still pass a noun phrase; the sentence adds "a" or "an". Point 6 (named kinds) is not done.

Still old: the `UserError` fragments raised directly in `src/Infera/Runtime.hs`, `src/Infera/Engine/TermOps.hs` and `src/Infera/Engine/Builtins.hs` (the second table of 2.1), which all carry the code `fault`; the `Fault:` and `Error:` labels; the goal line under a fault.

### Step 4, second part (30 December 2026)

- **No plain-string faults.** `UserError` is replaced by `CodedError code sentence`, so a fault cannot be raised without a code. The 30 call sites in `src/Infera/Runtime.hs`, `src/Infera/Core/Run.hs`, `src/Infera/Engine/TermOps.hs`, `src/Infera/Engine/Builtins.hs` and `src/Infera/Repl.hs` each carry a full sentence and a code; `docs/REFERENCE.md` lists the codes.
- **One wording for both engines.** The not-dynamic and read-only `clpz` faults were written out in both engines; they are now `notDynamicError` and `clpzReadOnlyError` in `src/Infera/Error.hs`.
- **Advice.** A sentence names a fix only where the fix is certain from the fault itself (`Add `p : dynamic.``, "Use if-then-else", "Use `open`").

Not checked by a test: most io runtime sentences, since they need a failing handle, process or socket to raise. `test/generated_io.py` covers the closed handle and the backtrack across an effect.

Still old: the `Fault:` and `Error:` labels, the goal line under a fault (it shows `($world 1 0)` and `_G0`), `io-failure` (the operating system's own text), and the `TypeError` noun phrases of point 6.

### Step 5 (30 December 2026)

Faults carry the program's variable names.

- **Renderer.** `showSolveErrorWith` in `src/Infera/Error.hs` takes the names the caller knows. A named variable is "the unbound variable `X`"; an arithmetic expression is printed when every variable in it has a name. With no name the step 4 stopgap wording stays, and a term shows `_`. No `_G` number reaches a fault.
- **Queries.** `query`, `query --json` and the REPL name the query's own variables.
- **`run`.** The source map keeps each clause's variable names (`sourceNames`). The runtime records which clause owns the variables from each base (`Scope` in `src/Infera/Runtime.hs`, saved in frames and in the second arm of a disjunction), and builds the names only when a fault is printed. An unbound variable shared with a caller takes the name in the innermost clause, the one the fault points at.
- **Goal line.** It is printed with those names and without the world pair of an effect or io call.
- **Pure goals in `run`.** The kernel numbers a goal's variables afresh, so its faults came back in numbers the runtime could not name. `seek` in `src/Infera/Runtime/Kept.hs` now renumbers them to the caller's (`renameErrorVars`).

Limits, all on the safe side (no name, never a wrong one):

- A variable that only a called pure clause knows has no name: the query engines do not record which clause made a variable. Naming it needs the engines to carry a clause with each fault, as the trace already does.
- After a tail call the caller's clause is gone, so a variable only the caller named has no name unless an inner clause shares it.
- After backtracking to another clause the scope is cleared until that clause is entered, because variable numbers are given out again.
- `trace` output still prints `_G` numbers; it does not go through this renderer.

### Point 6, the drift guard, and steps 6 and 7 (30 December 2026)

**Named kinds (point 6).** `TypeError` takes an `Expected` kind in place of free text. `expectedPhrase` in `src/Infera/Error.hs` holds the one phrase of each of the 38 kinds, so two call sites cannot word one expectation differently. The `core:` abandon fault is `searchAbandoned`, code `search-abandoned`.

**Drift guard.** Two tests in `test/InferaTest.hs`, run by `cabal test all`:

- `fault sentences keep the diagnostic style` renders every kind of fault, every `Expected` kind included, with and without names. Each must start with a capital or a backtick, end with a full stop, carry no `_G` number and none of the retired wordings, and have a lower-case code.
- `fault sources keep the diagnostic style` reads `src/`. Every `CodedError` must have a code that `docs/REFERENCE.md` lists and a sentence that starts as one, and no source file may contain a retired wording.

On its first run the guard found two defects, both fixed: the removed-name sentence began with a bare `writeln/1` and quoted no code, and `search-abandoned` was missing from the reference.

**Step 6: imports, namespaces and aliases.** Every message in `src/Infera/Standard.hs` and the import messages in `src/Infera/Module.hs` are sentences with the program's names in backticks. The unknown-namespace error offers `std/NAME` only when that module exists (point 3) and otherwise states that no import has the name. A name error points at the goal that holds the name, not at column 1 of the clause. An unreadable import or root gives the operating system's reason, not the raw exception. Advice the loader cannot check ("Rename one of them", "Keep one definition") was not added (point 2).

**Step 7: command line and REPL.** The usage errors of `src/Infera/Command.hs` and the REPL's `:trace`, `:do` and `:list` messages are sentences. A mistyped `--option` in the command position is called an option. The `infera:` prefix, the `Usage:` line and the exit statuses are unchanged.

What is left of the audit:

- The `Fault:` and `Error:` labels (section 5 says to keep them unless scripts are checked first).
- Names for variables that only a called pure clause knows, and `trace` output (see step 5).
- The reason text inside the recursion warning, and parse sentences for specific mistakes such as a second `<-`.
- Section 2.3 rows that only add backticks or a full stop to checker messages, and section 2.5 (the editor's own strings).
- The guard covers faults. Checker, loader and command-line sentences have no guard beyond the cases in `test/cli.py`.

### Checker rows, editor strings, recursion reasons, a wider guard, and trace (30 December 2026)

- **Section 2.3.** Backticks on predicate keys and sorts in the arity, sort, no-matching-signature and well-founded notes; `I expected a predicate call here.`; `Labeling needs finite integer domains.` with the variables in backticks; the counter-loop note split into sentences. Rows withdrawn by point 1 are unchanged.
- **Recursion reasons.** Every reason in `src/Infera/Termination/Analysis.hs` reads as the end of "I can't prove that `p/1` terminates:". The words `lower/upper guard` stay, since the editor's quick fix looks for them. The `verdict` field of `check --json` keeps its `recursion not proven total:` prefix. The note for a call that misses its callee's proof now says that the call doesn't meet the condition.
- **Old-extension warning.** `query` and `run` print it as `FILE:1:1: warning [old-extension]: …`.
- **Section 2.5.** The language server's two failure messages; the website line on per-branch errors; the changelog's migration row.
- **Guard.** `styled` in `test/cli.py` is applied to every diagnostic the shared `check` helper sees, every note of every shipped example, the import and namespace cases and the usage errors. On its first run it caught the counter-loop note (`cannot`, and two sentences joined by a semicolon).
- **Trace.** A trace frame carries its clause's variable names (`traceFrameNames`), filled by both engines when a clause is entered. `renderTraceEventWith` names a variable by the innermost activation that owns it, then by the query. Within one line a name goes to one variable only; any other keeps its `_G` number. The fault on an `Exception` line is rendered with the same names.

Limits of the trace change: a variable is named by the activation that made it, so a clause's variable that was bound to its caller's shows under the caller's name. A variable nothing names still prints as `_G` and a number, because a trace has to tell such variables apart.

Left: the `Fault:` and `Error:` labels; names for variables that only a called pure clause knows, outside `trace`; parse sentences for specific mistakes.

## Method

I read the style guide and implementation record, then the checker, loader, parser, REPL, CLI, runtime, LSP, tests, README, website, and `SKILL.md`. I built `exe:infera` from this revision with GHC 9.8.2 and ran `check`, `query`, `run`, `trace`, and `repl` on small files to quote live text. Temporary files lived outside the repository. I did not change, commit, or push anything.