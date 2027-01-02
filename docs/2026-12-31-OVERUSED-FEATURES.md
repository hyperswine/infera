# Infera: overused features, 31 December 2026

Static review of Infera at [`8efe4ece`](https://github.com/hyperswine/infera/tree/8efe4ece) and the other hyperswine repositories containing `.infera` or `.nprolog` files. The rules drawn from this review are in [SKILL.md](../SKILL.md#dont--write-instead) and [README.md](../README.md#writing-infera-programs).

## Short answer

The most costly overuse is **lists used as maps and sets**, above all in `std/clpq` and in the breadboard and transient-simulation searches. Next are **copies of standard list predicates and hand-written list recursion**, which are mainly a maintenance problem because some copies behave differently from std. The many **partial and unsafe declarations** mostly propagate through callers or remain after the checker no longer needs them. Unlike the FP-RISC apps, Infera programs rarely use strings or integers as enums, and dynamic state is rare.

## Corpus

All 48 repositories returned by `gh repo list` were checked. Besides Infera, only Playground, playground2 and qos have matching files on their default branches.

| Location | Files | Lines | Revision |
| --- | ---: | ---: | --- |
| examples | 68 | 7383 | infera 8efe4ece |
| std | 16 | 2498 | infera 8efe4ece |
| tests | 30 | 2601 | infera 8efe4ece |
| other in infera | 4 | 243 | infera 8efe4ece |
| Playground | 6 | 132 | Playground 7233c90b |
| playground2 | 1 | 102 | playground2 944cd46e |
| qos | 1 | 255 | qos c46b9fe0 |
| **Total** | **126** | **13214** | |

Tests are mostly fixtures for particular language features and are counted separately. "Other in infera" is one benchmark and three documentation prototypes. The qos file and the other repos still use .nprolog.

## Ranked findings

Counts are per pattern; exact regexes and a complete count table are below. Unprefixed paths refer to Infera main. Categories absent from a count in this table have zero matches.

| # | Pattern | Stood in for | Better feature today | Locations and counts | Examples | Verdict |
|---|---|---|---|---|---|---|
| 1 | Lists searched and updated by key | Maps | assoc.get_assoc, assoc.put_assoc, assoc.list_to_assoc ([`std/assoc.infera:17-19`](https://github.com/hyperswine/infera/blob/8efe4ece/std/assoc.infera#L17), `:32`; [`docs/LIBRARY.md:315-327`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L315)). For fixed facts, query indexed clauses directly ([`README.md:256`](https://github.com/hyperswine/infera/blob/8efe4ece/README.md#L256)) | **172** `compound_lookup` — examples 151, std 1, tests 13, qos 7<br>**68** `imap` — std 68<br>**5** `select_update` — examples 5 | [`std/clpq.infera:177-205`](https://github.com/hyperswine/infera/blob/8efe4ece/std/clpq.infera#L177): rows, bounds and values are sorted association lists; [`examples/transient.infera:18-20`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/transient.infera#L18), `:46-49`: each simulation step looks up previous readings; [`examples/breadboard.infera:621-628`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L621), `:1111-1140` | **Performance problem** in solver state and repeated simulation or placement. The CLP(Q) lists are sorted by integer id, and its linear forms are merged in sorted order, so changing them would require preserving order; short linear forms are fine as lists. Use ground, unique keys with assoc, because a member pattern can also enumerate. |
| 2 | Lists used as visited sets; quadratic deduplication | Sets | Store each element as a key in std/assoc ([`docs/LIBRARY.md:315-327`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L315)), as [`examples/tsort.infera:30-34`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/tsort.infera#L30) does; deduplicate with sort ([`std/order.infera:22`](https://github.com/hyperswine/infera/blob/8efe4ece/std/order.infera#L22)) or aggregate_all (set X) ([`std/aggregate.infera:22`](https://github.com/hyperswine/infera/blob/8efe4ece/std/aggregate.infera#L22)) | **7** `visited` — examples 7<br>**4** `dedup` — examples 2, tests 1, qos 1 | [`examples/blocks.infera:83-85`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/blocks.infera#L83); [`examples/breadboard.infera:884-885`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L884), `:612`; [`examples/timetable.infera:438-439`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/timetable.infera#L438) | **Performance problem** as the search grows. Fixed literal sets and small puzzles such as the sixteen states in [`examples/river_crossing.infera:18-32`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/river_crossing.infera#L18) are fine. sort changes order, and the custom dedup keeps the last occurrence in its original position. |
| 3 | Appending to the end of a queue | Queues | Difference lists, as in [`examples/regex.infera:38-56`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/regex.infera#L38); no separate queue module exists in std | **5** `queue_append` — examples 4, Playground 1 | [`examples/blocks.infera:73-78`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/blocks.infera#L73); [`examples/database_access.infera:210-214`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/database_access.infera#L210); `Playground/infera-playground/04_bfs.nprolog:25-28` | **Performance problem only at scale.** Each append copies the queue. Fine for the small examples. The Playground BFS stores no visited set. That is tolerable for its small acyclic graph, but it would not terminate on a cyclic graph. |
| 4 | Local copies of standard list predicates | Prelude | Use the implicitly loaded std/list, std/order and std/aggregate ([`SKILL.md:189`](https://github.com/hyperswine/infera/blob/8efe4ece/SKILL.md#L189)), or the qualified list.name | **78** `duplicates` — examples 41, tests 27, other in infera 1, Playground 2, qos 7 | [`examples/blocks.infera:152-167`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/blocks.infera#L152); [`examples/timetable.infera:426-435`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/timetable.infera#L426); `qos/hal/spectre/actors/motor/motor76.nprolog:49-60` | **Maintenance and correctness problem.** [`examples/jumpman.infera:170`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/jumpman.infera#L170) uses list-first nth, while [`examples/blocks.infera:166`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/blocks.infera#L166) uses index-first nth. [`examples/minesweeper.infera:83-85`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/minesweeper.infera#L83) replaces take with the count first and requires an exact length; std take puts the list first ([`std/list.infera:78`](https://github.com/hyperswine/infera/blob/8efe4ece/std/list.infera#L78)). Delete plain copies, but rename or test differing ones before changing them. |
| 5 | Hand-written list recursion | Standard list combinators | maplist, foldl, include, exclude, partition ([`std/list.infera:86-105`](https://github.com/hyperswine/infera/blob/8efe4ece/std/list.infera#L86)), zip (`:84-85`), sum_list (`:65-66`), length (`:39-46`) | **612** `rec_list` — examples 304, std 123, tests 140, other in infera 23, Playground 3, playground2 3, qos 16<br>**187** `non_tail` — examples 75, std 31, tests 59, other in infera 13, Playground 3, qos 6 | [`examples/breadboard_dc.infera:84`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard_dc.infera#L84); [`examples/sudoku4.infera:25-26`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/sudoku4.infera#L25); [`examples/river_crossing.infera:35-37`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/river_crossing.infera#L35) | **Readability and consistency problem** for plain mapping, projection and counting. Grammar output loops, parallel traversals and unusual parsers are reasonably recursive. The checker also reports non-tail recursion; building an output list with recursion before cons is often natural and does not by itself need rewriting. |
| 6 | partial declarations | Termination proofs or better-supported modes | Structural descent and bounded counters ([`docs/2026-11-16-TOTAL-RECURSION.md:57-123`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/2026-11-16-TOTAL-RECURSION.md#L57)); remove markers reported as unnecessary-partial ([`README.md:304-310`](https://github.com/hyperswine/infera/blob/8efe4ece/README.md#L304)) | **431** `partial` — examples 274, std 149, tests 8<br>**282** `partial_nonrec` — examples 183, std 91, tests 8<br>**146** `proof_gap` — examples 126, std 12, tests 8<br>**9** `unneeded_partial` — examples 9 | [`examples/magnet_sim.infera:9-18`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/magnet_sim.infera#L9), where check says choose, peak and report can lose partial; [`examples/json.infera:1-13`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/json.infera#L1): repeated proof gaps naming whites/2 and value/3; [`examples/theorem_prover.infera:13-15`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/theorem_prover.infera#L13) | **Weakens verification, but usually marks a compiler proof gap.** Most partial declarations are on predicates with no direct self-call; many inherit the warning from a callee. Start by removing the markers the checker reports as unnecessary, then investigate repeated gaps in shared helpers. Unbounded interpreters and searches legitimately need partial. |
| 7 | unsafe declarations and cuts | Pure committed choice | Prefer exclusive clauses or if-then-else ([`docs/REFERENCE.md:20`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/REFERENCE.md#L20), `:26-30`); use once at the caller when only the first answer is wanted ([`docs/LIBRARY.md:16`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L16)). Remove markers reported as unnecessary-unsafe | **209** `unsafe` — examples 28, std 124, tests 22, other in infera 30, qos 5<br>**146** `unsafe_no_local` — examples 21, std 93, tests 2, other in infera 26, qos 4<br>**117** `cut` — examples 15, std 71, tests 18, other in infera 13<br>**48** `unneeded_unsafe` — std 37, tests 1, other in infera 6, qos 4 | [`std/clpq.infera:58`](https://github.com/hyperswine/infera/blob/8efe4ece/std/clpq.infera#L58), `:168`, `:179`: flagged by the checker as removable; [`std/clpq.infera:24-35`](https://github.com/hyperswine/infera/blob/8efe4ece/std/clpq.infera#L24); [`examples/magnet_sim.infera:56-64`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/magnet_sim.infera#L56): callers carry unsafe because they call CLP(Q) | **Weakens verification and spreads to callers.** Many marked predicates contain no cut or dynamic update themselves. CLP(Q) concentrates both cuts and unsafe markers. Remove the reported redundant markers bottom-up and recheck, since callers may then become removable too. |
| 8 | File-wide disabling of tabling | Memoization of selected overlapping subproblems | Disable only the search predicates with name : notable. and explicitly table the memoized ones ([`docs/LIBRARY.md:234`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L234); [`docs/REFERENCE.md:30`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/REFERENCE.md#L30)) | **75** `file_notable` — examples 41, std 5, tests 24, other in infera 4, qos 1<br>**15** `table` — examples 4, tests 10, Playground 1 | [`examples/queens.infera:24-27`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/queens.infera#L24) explains the choice; [`examples/blocks.infera:70-72`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/blocks.infera#L70) disables tabling on one search instead; [`examples/route_planning.infera:12`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/route_planning.infera#L12), `:25-29` enables a selected predicate again | **Mostly justified; worth reviewing selectively.** Tables preserve neither duplicate answers nor answer order, and they compute every answer before yielding the first ([`docs/REFERENCE.md:30`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/REFERENCE.md#L30)). A whole-file directive is less precise, but turning default tabling back on everywhere could change answers. |
| 9 | Formatting text through character lists or repeated concatenation | Text grammars and string joins | text G S ([`std/list.infera:107-110`](https://github.com/hyperswine/infera/blob/8efe4ece/std/list.infera#L107)), phrase G Text on a string ([`docs/LIBRARY.md:98`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L98)), str.join ([`docs/LIBRARY.md:338-345`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L338)) | **27** `str_concat` — examples 8, tests 15, qos 4 | [`examples/transient.infera:161-165`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/transient.infera#L161): phrase into characters, then str_chars back into a string; [`examples/dcg_log_agg.infera:37-38`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/dcg_log_agg.infera#L37); [`examples/breadboard.infera:1020-1024`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L1020): custom join_strs | **Minor readability problem.** Most output already uses fmt and text grammars. Joining two strings is fine. str.join itself also works through character lists ([`std/str.infera:21-24`](https://github.com/hyperswine/infera/blob/8efe4ece/std/str.infera#L21)), so no performance gain is claimed. |
| 10 | Manual parsing and whole-input reads | DCGs and streaming phrase_from | dcg.integer, dcg.digit, dcg.string_without ([`std/dcg.infera:37`](https://github.com/hyperswine/infera/blob/8efe4ece/std/dcg.infera#L37), `:21`, `:26`); phrase_from and phrase_from_file ([`docs/LIBRARY.md:196`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L196)) | **61** `str_chars` — examples 42, std 17, playground2 2<br>**3** `digit_range` — examples 2, playground2 1<br>**6** `reads` — examples 6 | [`examples/breadboard_dc.infera:42-58`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard_dc.infera#L42): reads decimal values from character lists; [`examples/io.infera:51-52`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/io.infera#L51) repeats digit parsing; [`examples/breadboard.infera:1444-1450`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L1444) reads every line before converting the netlist | **Minor.** Many str_chars calls are necessary conversions between captured characters and strings, and most parsers are already DCGs. The decimal parser needs to preserve exact fractions; dcg.number can produce floats, so it is not a drop-in replacement. Lisp deliberately reads the whole script so that malformed input produces no output ([`examples/lisp.infera:64`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/lisp.infera#L64)). |
| 11 | Fallback that discards an IO error | Explicit ok, eof and err results | Match eof and err separately, or use phrase_from_file ([`docs/LIBRARY.md:191-196`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L191)) | **6** `reads` — examples 6 | [`examples/breadboard.infera:1270-1273`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L1270): every result other than ok ends the line list, so a read error is treated like end of file; compare [`examples/lisp.infera:66-69`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/lisp.infera#L66), which halts on a read error | **Correctness problem, localized.** The breadboard reader is also used by [`examples/breadboard_dc.infera:154`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard_dc.infera#L154). In general, failure is the right result for a pure search that finds no answer. |
| 12 | Collecting answers only to aggregate them | aggregate_all | aggregate_all count, sum X, max X, min X and set X ([`std/aggregate.infera:17-22`](https://github.com/hyperswine/infera/blob/8efe4ece/std/aggregate.infera#L17)) | **218** `findall` — examples 110, std 12, tests 85, Playground 5, qos 6<br>**27** `collect_aggregate` — examples 20, std 4, tests 2, qos 1 | [`examples/blocks.infera:100`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/blocks.infera#L100); [`examples/timetable.infera:304-308`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/timetable.infera#L304); [`examples/magnet_sim.infera:83-85`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/magnet_sim.infera#L83) | **Minor readability problem.** aggregate_all is itself implemented with findall, so this does not remove the collection. Keep the collected list when it is reused, as in [`examples/jumpman.infera:75`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/jumpman.infera#L75). Tabling is not a substitute when every answer or its order matters. |
| 13 | Counter loops | Range generators and folds | between, numlist ([`std/list.infera:74-77`](https://github.com/hyperswine/infera/blob/8efe4ece/std/list.infera#L74)), foldl (`:94-99`) | **86** `rec_num` — examples 36, std 1, tests 33, other in infera 9, Playground 1, qos 6<br>**134** `rec_index` — examples 74, std 15, tests 37, other in infera 5, playground2 1, qos 2<br>**307** `step` — examples 163, std 25, tests 91, other in infera 15, Playground 2, playground2 1, qos 10 | [`examples/river_crossing.infera:31-32`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/river_crossing.infera#L31); [`examples/breadboard.infera:364`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L364); [`examples/timetable.infera:243-245`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/timetable.infera#L243) | **Minor.** Pure range checks can become between or forall. Stateful simulations, bounded searches and sequential grammar output are clearer as counter loops. CLP(Z) is not a better replacement for a loop over known integers. |
| 14 | Numeric flags and sentinel values | Named atoms and option terms | Named atoms, some X or none as in [`std/clpq.infera:203`](https://github.com/hyperswine/infera/blob/8efe4ece/std/clpq.infera#L203); reify for 0/1 constraint booleans ([`docs/LIBRARY.md:136`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/LIBRARY.md#L136)) | **272** `numeric_compare` — examples 111, std 64, tests 85, other in infera 7, Playground 1, qos 4<br>**36** `negative` — examples 8, std 10, tests 14, other in infera 4 | [`examples/breadboard.infera:467-469`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L467): -1 and 100 rank supply leads; [`examples/breadboard.infera:604-611`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L604): board halves are 0 and 1; `qos/hal/spectre/actors/motor/motor76.nprolog:226` | **Minor readability problem.** This numeric pattern is broad and mostly matches ordinary arithmetic, counters and termination tests. Hardware bits, CLP boolean variables and Lisp's own numeric semantics are justified. Most internal enums in Infera are already atoms or compound terms. |

``EXTRA``

The published Infera 3.0.0-beta.2 Linux x86-64 binary was used, because no build of current main was present and no Cabal dependency cache was found. Current main was not built.

A synthetic lookup benchmark built either a list of pairs or an assoc tree and looked up every key. Times below are medians of three whole-process runs, including construction and startup. Both versions returned the same result.

| Keys | Passes over all keys | List | std/assoc |
| ---: | ---: | ---: | ---: |
| 100 | 20 | 0.049 s | 0.049 s |
| 400 | 10 | 0.061 s | 0.051 s |
| 1,600 | 3 | 0.116 s | 0.061 s |
| 4,000 | 3 | 0.468 s | 0.083 s |

This supports changing large repeated lookups, while leaving small constant lists alone. It does not measure the effect of changing CLP(Q) or the breadboard planner themselves. Other performance verdicts come from reading the code.

## Acted on, 2 January 2027

- **Finding 1 in `std/clpq`.** Its four maps are `std/assoc` trees. The `imap_get`, `imap_set` and `imap_del` predicates are gone, and `std/assoc` gained `del_assoc` and `map_assoc` for it. Every place that visits all entries takes them in the order of their numbers as before, so the pivots and the answers are the same. Measured on an Apple M4 with whole-process times: a chain of 40 variables with 79 inequalities and a minimum took 6.4 s and takes 1.4 s; 20 variables that all occur in each of 20 inequalities took 10.1 s and take 5.2 s. The five examples that use `std/clpq` have small systems and take as long as they did.
- **Findings 6 and 7, the markers the checker names.** The 33 `unsafe` declarations in `std/clpq` and the 9 `partial` declarations in `examples/breadboard.infera`, `kakuro.infera`, `magnet_sim.infera` and `rgrep.infera` that `infera check` reported as unnecessary are removed. The ones in test fixtures and in `docs/prototypes` stay: the first are inputs of tests and the second a record.

The other findings are as they were.

## Acted on, 3 January 2027

- **Findings 2 and 3, the two modules that std lacked.** `std/set` keeps elements as the keys of a `std/assoc` tree; `set.in_set` with an element that is not ground matches each element in turn, which was the one thing a list searched with `member` could do and a tree could not. `std/queue` is a pair of lists, the back one in reverse. The guidance in [SKILL.md](../SKILL.md#dont--write-instead) and [README.md](../README.md#writing-infera-programs) now names them where it named `std/assoc` as a set and difference lists. Measured on an Apple M4 with whole-process times, a breadth-first search over the nodes 0 to N-1 with edges to X+1 and 2X, which reaches every node: with a list as the queue and a list as the visited set, 0.46 s for 5000 nodes, 6.8 s for 20000 and 26.4 s for 40000; with the two modules, 0.07 s, 0.15 s and 0.24 s, and 2.3 s for 400000. The breadth-first searches in `examples/blocks.infera` and `examples/database_access.infera` use the two modules; their output is the same and they are no faster, 1.52 s before and 1.56 s after for `database_access`, because they meet a few hundred states. The other examples named under these two findings still use lists.

- **Finding 11, the breadboard reader.** `read_lines` gives `ok Lines` or the error of the read that failed, and both callers stop with exit code 2 on an error. A file with a line that is not UTF-8 was planned from the lines before it.
- **Finding 1 in the breadboard planner and the transient simulation: measured, and not acted on.** Their lists are not what costs time. In the planner, running each list scan twice added 5 to 14% a scan, a tree lookup at the 25 entries the strip list has is about 1.5 times faster than the scan, and adding an entry to a tree costs about 7.7 µs where a list costs almost nothing. In the transient simulation, doubling every lookup of a previous reading changed no measured time; the time is in `std/clpq`.
- **The planner's search instead.** The magnet circuit took 12.9 s on mini170 and 5.1 s on half400, nearly all of it in searches that must fail to show that a width or a span is too small. Three changes, each leaving every plan as it was: the jumper budget of a part put anywhere is tested once before its positions are tried, where nine in ten candidates at some steps were refused one by one afterwards; two parts of one kind on the same nets are searched one way round; and the narrowing of width and span takes what each placement really uses, keeps that placement, and splits the range three quarters of the way up. It now takes 6.7 s and 1.8 s. What is left is the one failing search just below each minimum, 3.1 s for the width on mini170.

## Uses that look suspicious but are justified

- **CLP(Z).** **225** `clp` — examples 68, tests 131, Playground 10, qos 16. The examined uses post constraints on unknown variables, as in [`examples/queens.infera:81-101`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/queens.infera#L81) and [`examples/timetable.infera:234-248`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/timetable.infera#L234). [`examples/jumpman.infera:45-49`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/jumpman.infera#L45) uses constraints both to check and to generate jumps. The deliberate generate-and-test version queens_naive exists to compare strategies ([`examples/queens.infera:1-22`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/queens.infera#L1)).
- **is/2 for forward arithmetic.** **818** `is` — examples 459, std 53, tests 240, other in infera 33, Playground 9, playground2 3, qos 21. A probe confirmed that Y is X + 1 faults when only Y is known, while Y #= X + 1 solves for X; [`examples/v2_decls.infera:31-34`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/v2_decls.infera#L31) declares separate directions. Most is calls evaluate values already known. Blanket conversion would add constraints, and constrained calls are never tabled ([`SKILL.md:218`](https://github.com/hyperswine/infera/blob/8efe4ece/SKILL.md#L218)).
- **Cuts that commit to one clause but leave another clause nondeterministic.** [`examples/theorem_prover.infera:18-27`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/theorem_prover.infera#L18) commits on connectives but backtracks over literals. Declaring the whole predicate semidet would commit the entire predicate to its first solution ([`docs/REFERENCE.md:26`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/REFERENCE.md#L26)).
- **Lexical environments as lists.** [`examples/lisp.infera:110-112`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/lisp.infera#L110), `:152-156` and [`examples/prolog_in_infera.infera:97`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/prolog_in_infera.infera#L97) use the first binding for shadowing. Prepending one binding is cheap; a tree rewrite is less straightforward when bindings are relational.
- **Tests and demonstrations of a feature.** Most dynamic declarations are test fixtures. [`examples/io.infera:58-66`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/io.infera#L58) demonstrates dynamic state. `examples/win_game.infera` and `examples/three_valued.infera` demonstrate well-founded negation.
- **Small searches and exact queues.** The blocks world, river crossing and playground graphs are teaching examples.

## Features that are not overused

- **Strings as enums.** **17** `string_enum` — examples 10, tests 7. The examined example matches are mostly command-line input, external syntax or display text, such as [`examples/breadboard.infera:1410`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/breadboard.infera#L1410) and `:1466`. Atoms and named compound terms are already the usual representation.
- **Dynamic facts.** **14** `dynamic` — examples 1, tests 13<br>**36** `assert` — examples 3, tests 33. Outside tests, only the demonstration in `examples/io.infera` uses them.
- **Negation.** **175** `not` — examples 102, std 35, tests 36, other in infera 2. Most uses are negative membership tests or comparisons. The release checker identified well-founded negation only in `examples/win_game.infera` and `examples/three_valued.infera`. The documented difference between if-then-else and recursive negation ([`docs/2026-12-30-CONSISTENCY-SWEEP.md:88-113`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/2026-12-30-CONSISTENCY-SWEEP.md#L88)) remains a reason to be careful with new recursive conditions, but no matching misuse was identified in the examined programs.
- **{ Goal } braces.** **338** `brace` — examples 276, std 11, tests 30, playground2 5, qos 16<br>**24** `brace_disjunction` — examples 22, std 1, qos 1. Braces are required for pure goals inside grammars and IO ([`docs/REFERENCE.md:36`](https://github.com/hyperswine/infera/blob/8efe4ece/docs/REFERENCE.md#L36)). The inspected disjunctions inside braces test pure alternatives before choosing one IO branch, as in [`examples/tsort.infera:55-59`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/tsort.infera#L55), which is consistent with the linear-world rules ([`SKILL.md:170`](https://github.com/hyperswine/infera/blob/8efe4ece/SKILL.md#L170)).
- **Missing declarations.** **55** `contract` — examples 17, std 3, tests 34, Playground 1. std itself writes very few determinism contracts: the common std list predicates are declared mainly with notable flags. Inference already removes choice points for exclusive clauses, and declared contracts are enforced at runtime ([`README.md:210-239`](https://github.com/hyperswine/infera/blob/8efe4ece/README.md#L210)). Undeclared relational predicates also preserve multiple modes ([`examples/sudoku4.infera:4-7`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/sudoku4.infera#L4)). Add contracts at public entry points where an invalid input should be a fault, rather than everywhere.
- **ok/err results in pure code.** **23** `ok` — examples 20, tests 3<br>**1** `err` — examples 1<br>**42** `fail` — examples 2, std 15, tests 22, other in infera 3. Results are mainly used for IO, and [`examples/tsort.infera:33-42`](https://github.com/hyperswine/infera/blob/8efe4ece/examples/tsort.infera#L33) uses one to return a cycle. Failure remains appropriate for ordinary searches.

## Guidance added with this review

[SKILL.md](../SKILL.md#dont--write-instead) now lists what not to write, what to write instead and the exceptions, and [README.md](../README.md#writing-infera-programs) has a shorter matching table. Three passages in SKILL.md were adjusted to agree with these rules:

- The description of strings mentioned only `str_chars`; it now also mentions parsing and generating strings directly with `phrase` and `text`.
- The description of `partial` and `unsafe` now points to the new rules before adding either marker.
- The tabling advice now says to use file-wide `<- notable.` when the whole file needs it.

The three Infera code blocks added to SKILL.md pass `infera check`, and their inline queries return the stated results, with the published 3.0.0-beta.2 binary. One informational `nonterminating-mode` diagnostic remains on a call to `assoc.assoc_to_keys` in the first block.

Citations in this review link to the analysed revision, so later edits to those files do not change what they point to.

## Counting method and exact patterns

Scope: all git-tracked .infera and .nprolog files in the four repos. Inline programs embedded in Python or Haskell tests were not counted, nor were Prolog .pl files. The other repos were found with gh repo list hyperswine --limit 200 and gh api repos/hyperswine/<repo>/git/trees/HEAD?recursive=1.

A temporary Python script counted the patterns with `re`, line by line, and counts every occurrence. It removes # comments while preserving CLP(Z) operators, and masks the contents of strings and character literals except for literal-sensitive patterns: `string_enum`, `digit_range`. proof_gap reads the original lines because it counts comments. Qualified calls such as list.member are not included by patterns that exclude a preceding dot.

| Pattern | Total | examples | std | tests | other in infera | Playground | playground2 | qos |
|---|---|---|---|---|---|---|---|---|
| `compound_lookup` | 172 | 151 | 1 | 13 | 0 | 0 | 0 | 7 |
| `imap` | 68 | 0 | 68 | 0 | 0 | 0 | 0 | 0 |
| `visited` | 7 | 7 | 0 | 0 | 0 | 0 | 0 | 0 |
| `select_update` | 5 | 5 | 0 | 0 | 0 | 0 | 0 | 0 |
| `dedup` | 4 | 2 | 0 | 1 | 0 | 0 | 0 | 1 |
| `file_notable` | 75 | 41 | 5 | 24 | 4 | 0 | 0 | 1 |
| `table` | 15 | 4 | 0 | 10 | 0 | 1 | 0 | 0 |
| `proof_gap` | 146 | 126 | 12 | 8 | 0 | 0 | 0 | 0 |
| `partial` | 431 | 274 | 149 | 8 | 0 | 0 | 0 | 0 |
| `unsafe` | 209 | 28 | 124 | 22 | 30 | 0 | 0 | 5 |
| `dynamic` | 14 | 1 | 0 | 13 | 0 | 0 | 0 | 0 |
| `cut` | 117 | 15 | 71 | 18 | 13 | 0 | 0 | 0 |
| `contract` | 55 | 17 | 3 | 34 | 0 | 1 | 0 | 0 |
| `findall` | 218 | 110 | 12 | 85 | 0 | 5 | 0 | 6 |
| `str_concat` | 27 | 8 | 0 | 15 | 0 | 0 | 0 | 4 |
| `string_enum` | 17 | 10 | 0 | 7 | 0 | 0 | 0 | 0 |
| `numeric_compare` | 272 | 111 | 64 | 85 | 7 | 1 | 0 | 4 |
| `negative` | 36 | 8 | 10 | 14 | 4 | 0 | 0 | 0 |
| `str_chars` | 61 | 42 | 17 | 0 | 0 | 0 | 2 | 0 |
| `reads` | 6 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| `digit_range` | 3 | 2 | 0 | 0 | 0 | 0 | 1 | 0 |
| `is` | 818 | 459 | 53 | 240 | 33 | 9 | 3 | 21 |
| `clp` | 225 | 68 | 0 | 131 | 0 | 10 | 0 | 16 |
| `not` | 175 | 102 | 35 | 36 | 2 | 0 | 0 | 0 |
| `assert` | 36 | 3 | 0 | 33 | 0 | 0 | 0 | 0 |
| `brace` | 338 | 276 | 11 | 30 | 0 | 0 | 5 | 16 |
| `fail` | 42 | 2 | 15 | 22 | 3 | 0 | 0 | 0 |
| `ok` | 23 | 20 | 0 | 3 | 0 | 0 | 0 | 0 |
| `err` | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| `queue_append` | 5 | 4 | 0 | 0 | 0 | 1 | 0 | 0 |
| `step` | 307 | 163 | 25 | 91 | 15 | 2 | 1 | 10 |
| `rec_list` | 612 | 304 | 123 | 140 | 23 | 3 | 3 | 16 |
| `rec_num` | 86 | 36 | 1 | 33 | 9 | 1 | 0 | 6 |
| `rec_index` | 134 | 74 | 15 | 37 | 5 | 0 | 1 | 2 |
| `unsafe_no_local` | 146 | 21 | 93 | 2 | 26 | 0 | 0 | 4 |
| `partial_nonrec` | 282 | 183 | 91 | 8 | 0 | 0 | 0 | 0 |
| `collect_aggregate` | 27 | 20 | 4 | 2 | 0 | 0 | 0 | 1 |
| `brace_disjunction` | 24 | 22 | 1 | 0 | 0 | 0 | 0 | 1 |
| `duplicates` | 78 | 41 | 0 | 27 | 1 | 2 | 0 | 7 |
| `unneeded_partial` | 9 | 9 | 0 | 0 | 0 | 0 | 0 | 0 |
| `unneeded_unsafe` | 48 | 0 | 37 | 1 | 6 | 0 | 0 | 4 |
| `non_tail` | 187 | 75 | 31 | 59 | 13 | 3 | 0 | 6 |

Exact patterns:

```text
compound_lookup = (?<![\w.'])(?:member)(?![\w'])\s+\(\s*[a-z][\w]*\s+
imap = (?<![\w.'])(?:imap_get|imap_set|imap_del)(?![\w'])
visited = (?<![\w.'])(?:member)(?![\w'])\s+[^\n,;()]*?\s+(?:Seen|Visited|Path|Used|Explored|Closed|Todo)\w*(?![\w'])
select_update = (?<![\w.'])(?:select)(?![\w'])\s+\(\s*[a-z]\w*\s+
dedup = ^(?:dedup|distinct|unique)\s+\[\s*[A-Z]\w*\s*\|\s*[A-Z]\w*\s*\][^\n]*\bmember\b
file_notable = ^\s*<-\s*notable\s*\.
table = ^\s*[\w.]+\s+:[^\n(]*?\btable\b
proof_gap = ^\s*#.*\bProof gap:
partial = ^\s*[\w.]+\s+:[^\n(]*?\bpartial\b
unsafe = ^\s*[\w.]+\s+:[^\n(]*?\bunsafe\b
dynamic = ^\s*[\w.]+\s+:[^\n(]*?\bdynamic\b
cut = (?<![#\w!=])!(?!=)
contract = ^\s*[\w.]+\s+:[^\n]*?\b(?:det|semidet|multi|nondet)\b
findall = (?<![\w.'])(?:findall)(?![\w'])
str_concat = (?<![\w.'])(?:str_concat)(?![\w'])
string_enum = (?<![#<>=!\w])(?:==|!=|=)\s*\"[A-Za-z_][A-Za-z_ -]*\"
numeric_compare = (?<![\w'])[A-Z]\w*\s*(?:==|!=|<=|>=|#=|#!=|=)\s*[01](?![\w.])
negative = (?<![\w.])-1(?![\w.])|\b0\s*-\s*1(?![\w.])
str_chars = (?<![\w.'])(?:str_chars)(?![\w'])
reads = (?<![\w.'])(?:read_line|read_chars|read_bytes)(?![\w'])
digit_range = (?<![\w'])[A-Z]\w*\s*>=\s*'0'[^\n]*?<=\s*'9'
is = (?<![\w.'])(?:is)(?![\w'])
clp = #(?:<=|>=|!=|=|<|>)
not = (?<![\w.'])(?:not)(?![\w'])
assert = (?<![\w.'])(?:assert|retract|retractall)(?![\w'])
brace = \{[^{}\n]*\}
fail = (?<![\w.'])(?:fail)(?![\w'])
ok = (?<![\w.'])(?:ok)(?![\w'])
err = (?<![\w.'])(?:err)(?![\w'])
queue_append = (?<![\w.'])(?:append)(?![\w'])\s+(?:Queue|Rest|Todo|Clients|Next)\s+(?:Fresh|Expanded|Todo|More|Children|\[\s*[A-Z]\w*\s*\])
step = \b[A-Z_]\w*\s+is\s+[A-Z_]\w*\s*[+-]\s*1\b
```

Structural and diagnostic counts:

- rec_list: one count per predicate with a direct self-call in a clause whose head contains the cons pattern `\[[^\[\]]*\|`.
- rec_num: one count per self-recursive predicate with the step pattern in a recursive clause, when none of its recursive clauses has a cons pattern in the head. rec_index: the same, when at least one recursive clause does have a cons pattern.
- duplicates: predicates outside std/ whose name is defined by std/list, std/order or std/aggregate (excluding std_ helpers), or whose name becomes one after removing my_, own_, local_ or std_; also nth, nth0, nth1, reverse_onto, rev, rev_onto and memberchk. Counted once per file and predicate name.
- unsafe_no_local: unsafe declarations whose predicate has definitions but no cut, assert, retract or retractall in its own bodies.
- partial_nonrec: partial declarations whose predicate has definitions and none of them directly calls itself. This includes mutual recursion.
- collect_aggregate: a findall whose result variable is immediately passed, as the next goal, to length, sum_list, max_list or min_list across the same clause.
- brace_disjunction: a brace group containing ; within one clause.
- unneeded_partial, unneeded_unsafe, non_tail and unselective: respectively unnecessary-partial, unnecessary-unsafe, perf-non-tail-recursion and perf-unselective-index from infera check --json on every file. Repeated diagnostics for the same file, starting position and diagnostic code, which occur when modules are imported, are counted once.

## Caveats

- These are **candidate counts**, not a list of changes that should all be made. Rows overlap, so totals should not be added together. Counts include definitions as well as calls.
- Line patterns miss constructs split across lines. The clause scanner is heuristic and groups clauses by predicate name, combining different arities of the same name.
- Tests and documentation prototypes remain in the full count table so they can be separated from examples and std.
- Checker counts come from 3.0.0-beta.2. Current main has changed the engine, termination analysis and diagnostics since that release, so recheck before removing markers.
- With the 3.0 release binary, the checker reported `qos/hal/spectre/actors/motor/motor76.nprolog` using removed labeling/2 and emit/1, and `playground2/infera1.nprolog` using an undefined bare eos/2. Migrate those files before applying broader rewrites.
- A separate std set module does not exist on main. assoc is a map keyed by terms; on the release binary, get_assoc with an unbound key did not enumerate entries, whereas member can enumerate matching compound terms.
