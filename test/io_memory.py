"""An io loop must cost the same per turn however long it runs, and however
large the values are that it only hands on.

Each case runs far enough that growth with the number of turns, or with the
size of what the loop carries, breaks a heap limit or a time limit. The JIT is
on and off. What this guards, all in loops that are ordinary to their author:

- the runtime ran on the Haskell stack and kept each binding that it had ever
  made, so memory grew by several KB per turn (8000 turns took over 200 MB);
- with a dynamic predicate or a constraint, each search also began from all of
  that, which made such a loop quadratic (2000 turns took over 25 s);
- each search was given its own copy of the values that its goals reach, and
  its answer was copied out again. A loop over a long list, or one that
  updates a table, took time in proportion to all of it on every turn (20000
  elements took 2 minutes);
- with a constraint or a frozen goal anywhere in the state, that was so again
  for each search, also for one about other variables;
- with values that stay in the engine's store from search to search, the text
  that had ever been part of one was kept, and a note for each variable that
  had ever had one;
- a handle on a string counted its position from the start for each character,
  and built the text again for each write (writing 4000 lines took over 3 GB);
- after a phrase_from, a handle kept each character that was read from it.

A correct runtime passes every case with half the heap, and in at most two
seconds on a laptop, so a slow machine does not fail them.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
SECONDS = 20

PROGRAM = """<- notable.
<- import "std/assoc".
<- import "std/dcg".
<- import "std/coroutine".
main : io.
main [Name, Size] -> { str_num Size N }, run Name N.
line X -> wr X, "\\n".
run : io.

run "count" N -> count N, say (line done).
count : io.
count 0 -> [].
count N -> { N > 0, M is N - 1 }, now _, count M.

run "each" N -> { numlist 1 N Xs }, each Xs 0.
each : io.
each [] S -> say (line S).
each [X | Xs] S -> { T is S + X }, now _, each Xs T.

run "read" _ -> read_all 0.
read_all : io.
read_all K -> read_line stdin R, ({ R = ok _ } -> { L is K + 1 }, read_all L ; say (line K)).

# A text as a file: written line by line, then read line by line.
run "string" N -> open (string Text) write (ok Out), write_all Out N, close Out,
  open (string Text) read (ok In), read_text In 0.
write_all : io.
write_all _ 0 -> [].
write_all H N -> { N > 0, M is N - 1 }, say_to H (line N), write_all H M.
read_text : io.
read_text H K -> read_line H R, ({ R = ok _ } -> { L is K + 1 }, read_text H L ; say (line K)).

run "parse" N -> parse_all N 0.
parse_all : io.
row X -> dcg.integer X, "\\n".
parse_all 0 S -> say (line S).
parse_all N S -> phrase_from stdin (row X), { M is N - 1, T is S + X }, parse_all M T.

# A parser that reads ahead, then plain reads.
run "header" _ -> phrase_from stdin (row _), read_all 0.

run "return" N -> nested N, say (line done).
nested : io.
nested 0 -> [].
nested N -> { N > 0, M is N - 1 }, nested M, now _.

run "constraint" N -> { X in 1..9, X #> 3 }, held N X, { X = 5 }, say (line X).
held : io.
held 0 _ -> [].
held N X -> { N > 0, M is N - 1 }, now _, held M X.

# Values that no constraint is about stay where they are, whatever else the
# program holds.
run "beside" N -> { X in 1..9, X #> 3, coroutine.freeze Y (Z is Y + 1), assoc.empty_assoc E },
  fill_held N X E T, { assoc.get_assoc 7 T V, X = 5, Y = V }, say (line (X, Z)).
fill_held : io.
fill_held 0 _ T T -> [].
fill_held N X T Out -> { N > 0, M is N - 1, V is N * N, assoc.put_assoc N T V T1 }, now _, fill_held M X T1 Out.

run "table" N -> { assoc.empty_assoc E }, fill N E T, { assoc.get_assoc 7 T V }, say (line V).
fill : io.
fill 0 T T -> [].
fill N T Out -> { N > 0, M is N - 1, V is N * N, assoc.put_assoc N T V T1 }, now _, fill M T1 Out.

run "list" N -> push N [] Xs, pop Xs 0.
push : io.
push 0 Xs Xs -> [].
push N Xs Out -> { N > 0, M is N - 1, Ys = [N | Xs] }, now _, push M Ys Out.
pop : io.
pop [] S -> say (line S).
pop Xs S -> { Xs = [X | Rest], T is S + X }, now _, pop Rest T.

# The list is part of a record that has an unbound field between two effects.
run "record" N -> { numlist 1 10000 Xs }, change N (state 0 Xs).
change : io.
change 0 (state K _) -> say (line K).
change N S -> { N > 0, M is N - 1 }, enter N S S1, change M S1.
enter : io.
enter X (state K Xs) (state L [X | Xs]) -> now _, { L is K + 1 }.

# Every turn gives the same value a new name.
run "same" N -> { numlist 1 30 Xs }, same N (one Xs), say (line done).
same : io.
same 0 _ -> [].
same N P -> { N > 0, M is N - 1, P = one Xs, Xs = [_ | _] }, now _, same M P.

run "text" _ -> { numlist 1 100 Xs }, latest (seen 0 "" Xs).
latest : io.
latest S -> read_chars stdin 4096 R,
  ({ R = ok Text } -> { S = seen K _ Xs, L is K + 1, S1 = seen L Text Xs }, latest S1
  ; { S = seen K _ _ }, say (line K)).
"""

FACTS = """<- notable.
seen : dynamic.
main : io.
main [_, Size] -> { str_num Size N, assert (seen 0) }, count N, { seen X }, say (line X).
line X -> wr X, "\\n".
count : io.
count 0 -> [].
count N -> { N > 0, next, M is N - 1 }, now _, count M.
next : unsafe.
next <- once (retract (seen X)), Y is X + 1, assert (seen Y).
"""

numbers = "".join("%d\n" % n for n in range(1, 40001))
lines = "1\n" + "".join("a line of text with number %d\n" % n for n in range(40000))
# Name, program, size, heap limit in MiB, input and output.
CASES = [
    ("count", PROGRAM, 100000, 32, "", "done"),
    ("each", PROGRAM, 40000, 128, "", str(40000 * 40001 // 2)),
    ("read", PROGRAM, 0, 32, numbers, "40000"),
    ("string", PROGRAM, 20000, 64, "", "20000"),
    ("parse", PROGRAM, 8000, 64, numbers, str(8000 * 8001 // 2)),
    ("header", PROGRAM, 0, 32, lines, "40000"),
    ("return", PROGRAM, 50000, 128, "", "done"),
    ("constraint", PROGRAM, 20000, 32, "", "5"),
    ("table", PROGRAM, 5000, 64, "", "49"),
    ("beside", PROGRAM, 5000, 64, "", "5 , 50"),
    ("list", PROGRAM, 20000, 64, "", str(20000 * 20001 // 2)),
    ("record", PROGRAM, 5000, 64, "", "5000"),
    ("same", PROGRAM, 200000, 32, "", "done"),
    ("text", PROGRAM, 0, 64, "x" * 4096 * 4000, "4000"),
    ("facts", FACTS, 20000, 32, "", "20000"),
]


def run(case, jit):
    name, program, size, heap, text, expected = case
    env = dict(os.environ, INFERA_JIT=jit, GHCRTS="-N1 -M%dm" % heap)
    start = time.perf_counter()
    try:
        result = subprocess.run([binary, "run", files[program], name, str(size)], env=env, input=text,
                                capture_output=True, text=True, timeout=SECONDS)
    except subprocess.TimeoutExpired:
        return "still running after %d s" % SECONDS, SECONDS
    seconds = time.perf_counter() - start
    if result.returncode:
        return "exit %d: %s" % (result.returncode, result.stderr.strip()[-300:]), seconds
    if result.stdout != expected + "\n":
        return "wrote %r, expected %r" % (result.stdout[-100:], expected), seconds
    return None, seconds


failures = []
with tempfile.TemporaryDirectory(prefix="infera-io-memory-") as tmp:
    files = {}
    for name, program in (("loops", PROGRAM), ("facts", FACTS)):
        files[program] = str(Path(tmp) / (name + ".infera"))
        Path(files[program]).write_text(program)
    jobs = [(case, jit) for case in CASES for jit in ("1", "0")]
    # Two at a time: a loop that has become quadratic takes its whole limit.
    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(lambda job: run(*job), jobs))
    for (case, jit), (problem, seconds) in zip(jobs, results):
        label = "%s (JIT=%s, %d MiB)" % (case[0], jit, case[3])
        print("%s: %s" % (label, problem or "%.2fs" % seconds))
        if problem:
            failures.append("%s: %s" % (label, problem))

if failures:
    print("\n".join(["", "%d failures:" % len(failures)] + failures))
    sys.exit(1)
print("io memory: ok")
