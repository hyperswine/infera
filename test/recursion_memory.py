"""Recursive evaluation must not retain memory, or repeat work, per turn.

Each case runs far enough that growth with the number of turns shows, under
a heap limit and a time limit, with the JIT on and off. Four regressions
this guards, all in programs that are ordinary recursion to their author:

- a recursive call that ends an if-then-else branch, a disjunct, a called
  goal or a grammar body left an empty continuation frame per turn. Every
  turn walked all of them (80000 turns took 7 s to over 15 s);
- a collection gave each choice point its own copy of the continuation
  frames that choice points share, so a recursion that leaves one per level
  needed memory quadratic in its depth (4000 levels exhausted 768 MiB);
- every backtrack filtered the table of variables ever named by a builtin,
  making a loop that names one per turn quadratic (40000 turns took 11 s);
- with a table that names most variables below the choice point, a turn that
  drops the one it has named still filtered all others (80000 turns took 60 s);
- a builtin on text or terms wrote all constraints anew for its result, and
  left the result among them (20000 calls took over a minute);
- the Lisp example left choice points in each evaluated form, so a loop in
  the interpreted program was no loop in the interpreter.

A correct engine passes every case with half the heap, and in about a second
on a laptop, so a slow machine does not fail them.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
binary = str(Path(sys.argv[1]).resolve())
SECONDS = 15

PROGRAM = """<- notable.
branch N <- (N = 0 -> true ; M is N - 1, branch M).
nested N <- (N = 0 -> true ; (N > 5 -> M is N - 1, nested M ; M is N - 1, nested M)).
disjunct N <- (N = 0 ; N > 0, M is N - 1, disjunct M).
called 0.
called N <- N > 0, M is N - 1, call (true, called M).
phrased 0.
phrased N <- N > 0, M is N - 1, phrase (hop M) [].
hop N S S <- phrased N.

pick 1.
pick 2.
levels 0 0.
levels N V <- N > 0, pick X, M is N - 1, numlist 1 20 Ys, levels M W, use Ys, V is W + X.
use _.

named 0.
named N <- N > 0, str_atom _ a, (miss N, true -> true ; true), M is N - 1, named M.
miss N <- N < 0.

dropped 0.
dropped N <- N > 0, str_atom _ a, (other N, true -> true ; true), M is N - 1, dropped M.
other N <- str_atom _ a, N < 0.

# Text and term builtins next to a constraint that is not about them.
beside N X <- X in 1..9, X #> 3, spelled N, X = 5.
spelled 0.
spelled N <- N > 0, str_num S N, str_length S L, L > 0, M is N - 1, spelled M.
"""

COUNTDOWN = "(define loop (lambda (n) (if (= 0 n) 0 (loop (- n 1))))) (loop %d)"


def goal(text, answer="true."):
    return lambda main: (["query", main, "once (%s)?" % text], answer)


def countdown(n):
    return lambda main: (["run", str(ROOT / "examples/lisp.infera"), "-e", COUNTDOWN % n], "0")


# Name, heap limit in MiB, and what to run and expect.
CASES = [(name, 64, goal("%s 200000" % name)) for name in ("branch", "nested", "disjunct", "called", "phrased")]
CASES += [
    ("choice point per level", 128, goal("levels 8000 V", "V = 8000")),
    ("named variable per turn", 128, goal("named 100000")),
    ("variable named and dropped per turn", 128, goal("dropped 60000")),
    ("text beside a constraint", 128, goal("beside 20000 X", "X = 5")),
    ("Lisp loop", 128, countdown(65536)),
]


def run(args, heap, jit):
    env = dict(os.environ, INFERA_JIT=jit, GHCRTS="-N1 -M%dm" % heap)
    start = time.perf_counter()
    try:
        result = subprocess.run([binary, *args], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                timeout=SECONDS)
    except subprocess.TimeoutExpired:
        return None, "still running after %d s" % SECONDS, SECONDS
    lines = result.stdout.splitlines()
    problem = result.stderr.strip()[-300:] if result.returncode else None
    return lines[-1] if lines else "", problem, time.perf_counter() - start


failures = []
with tempfile.TemporaryDirectory(prefix="infera-recursion-memory-") as tmp:
    main = Path(tmp) / "main.infera"
    main.write_text(PROGRAM)
    for name, heap, case in CASES:
        for jit in ("1", "0"):
            args, expected = case(str(main))
            answer, problem, seconds = run(args, heap, jit)
            if problem is None and answer != expected:
                problem = "answered %r, expected %r" % (answer, expected)
            print("%s JIT=%s: %s" % (name, jit, "%.2fs within %d MiB" % (seconds, heap) if problem is None else problem))
            if problem is not None:
                failures.append("%s (JIT=%s, %d MiB): %s" % (name, jit, heap, problem))

if failures:
    print("\n".join(["", "%d failures:" % len(failures)] + failures))
    sys.exit(1)
print("recursion memory: ok")
