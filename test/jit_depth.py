"""JIT and interpreter must agree on the resolution depth limit.

There is no limit by default (memory bounds a search); --max-depth sets
one, and this check sets it to 100000 so both modes cross it at one point.

Depth is continuation depth: a last call does not deepen it, so tail loops
run unbounded in the interpreter and must also run unbounded in native
kernels. A call that ends an if-then-else branch or a disjunct is a last call
too. Non-tail recursion still exhausts at the same point in both.

The limit ends a branch of a search, not the search: the alternatives that
were left when a branch got there are still tried, in both.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())

PROGRAM = """<- notable.
loop 0.
loop N <- N > 0, N1 is N - 1, loop N1.
branch N <- (N = 0 -> true ; N1 is N - 1, branch N1).
disjunct N <- (N = 0 ; N > 0, N1 is N - 1, disjunct N1).
app [] L L.
app [H | T] L [H | R] <- app T L R.
range N N [N].
range I N [I | T] <- I < N, I1 is I + 1, range I1 N T.
nrev [] [].
nrev [H | T] R <- nrev T RT, app RT [H] R.
len [] 0.
len [_ | T] N <- len T M, N is M + 1.
deepnrev 0 L R <- nrev L R.
deepnrev N L R <- N > 0, N1 is N - 1, deepnrev N1 L R, true.
tapp K <- range 1 150000 L, app L [x] M, len [a, b] K.
tnrev N K <- range 1 N L, nrev L R, len R K.
tlen N K <- range 1 N L, len L K.
tdeep D K <- range 1 400 L, deepnrev D L R, len R K.
"""

QUERIES = [
    ("loop 99999?", "true."),
    ("loop 100000?", "true."),
    ("loop 150000?", "true."),
    ("loop 1000000?", "true."),
    ("branch 150000?", "true."),
    ("once (disjunct 150000)?", "true."),
    ("tapp K?", "K = 2"),
    ("tnrev 300 K?", "K = 300"),
    # Non-tail recursion is bounded by the same limit in both modes, including
    # the native nrev kernel entered close to the limit.
    ("tlen 99990 K?", None),
    ("tlen 100001 K?", None),
] + [("tdeep %d K?" % n, None) for n in range(99560, 99640, 8)]


# One branch of each of these searches reaches the limit, the one that begins
# with g 100000, and others come after it. "warm" makes the JIT compile them.
BRANCHES = """<- notable.
nat X <- nat Y, X is Y + 1.
nat 0.
g 5. g 100000. g 7.
d 0 done.
d N X <- N > 0, M is N - 1, d M Y, X = Y.
clause X <- g X, d X _.
clause last.
condition X Y <- (g X, d X Y -> true ; Y = none).
negation X <- g X, not (d X other).
first X Y <- once (g X, X > 5, d X Y).
warm 0.
warm N <- N > 0, findall X (clause X) _, findall X (condition X _) _,
  findall X (negation X) _, findall X (first X _) _, M is N - 1, warm M.
"""

BRANCH_QUERIES = [
    ("aggregate_all count (nat _) N?", "N = 1999"),
    ("findall X (clause X) L?", "L = [5, 7, last]"),
    ("warm 40, findall X (clause X) L?", "L = [5, 7, last]"),
    ("warm 40, aggregate_all count (clause _) N?", "N = 3"),
    ("warm 40, clause X?", "X = 5\nX = 7\nX = last"),
    ("warm 40, findall X (condition X _) L?", "L = [5]"),
    ("warm 40, findall X (negation X) L?", "L = [5, 7]"),
    ("warm 40, findall X (first X _) L?", "L = [7]"),
]


def branches(jit):
    env = dict(os.environ, INFERA_JIT=jit)
    with tempfile.TemporaryDirectory(prefix="infera-jit-depth-") as tmp:
        target = Path(tmp) / "main.infera"
        target.write_text(BRANCHES)
        out = []
        for query, _ in BRANCH_QUERIES:
            result = subprocess.run([binary, "query", "--max-depth", "2000", str(target), query.rstrip("?")], cwd=tmp, env=env,
                                    stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=600)
            assert "depth limit" in result.stderr, (query, result.stderr)
            out.append(result.stdout.strip())
        return out


def answers(jit):
    env = dict(os.environ, INFERA_JIT=jit)
    with tempfile.TemporaryDirectory(prefix="infera-jit-depth-") as tmp:
        out = []
        for query, _ in QUERIES:
            target = Path(tmp) / "main.infera"
            target.write_text(PROGRAM + "> " + query + "\n")
            result = subprocess.run([binary, "query", "--max-depth", "100000", str(target)], cwd=tmp, env=env, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=600)
            lines = result.stdout.splitlines()
            index = next(i for i, line in enumerate(lines) if line.startswith("> "))
            # A query stopped by the depth limit answers nothing on stdout.
            rest = lines[index + 1:] or result.stderr.splitlines()
            out.append(rest[0].strip())
        return out


on, off = answers("1"), answers("0")
for (query, expected), a, b in zip(QUERIES, on, off):
    assert a == b, (query, "jit", a, "interpreter", b)
    assert expected is None or a == expected, (query, a, expected)
    print(query, "->", a)
assert len(set(on[-10:])) == 2, on[-10:]  # the deepnrev sweep crosses the limit
on, off = branches("1"), branches("0")
for (query, expected), a, b in zip(BRANCH_QUERIES, on, off):
    assert a == b == expected, (query, "jit", a, "interpreter", b, "expected", expected)
    print(query, "->", a.replace("\n", "; "))
print("jit depth: %d queries agree" % len(QUERIES + BRANCH_QUERIES))
