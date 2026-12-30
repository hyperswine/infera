"""Integer guards and steps decided without a search must agree with the engine.

A block of an `io` predicate that only compares integers and computes them,
such as `{ N < Max, M is N + 1 }`, is decided by the runtime itself
(`passing` and `wholeNumber` in src/Infera/Runtime.hs), because starting a
search costs far more than the goals. Everything else is left to the engine.

Each case here is run twice: as written, and with `once true` put first in
the block, which the runtime does not decide and which therefore sends the
whole block to the engine. Both must print the same, fail the same, and
report the same fault. The cases are every operator over small, negative,
zero and very large integers, and over what the shortcut must leave alone:
floats, unbound variables, atoms, divisors of zero, powers, and a left side
of `is` that already has a value.

Usage: io_arith.py BIN [--seed N] [--count K]
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import random
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("binary")
parser.add_argument("--seed", type=int, default=0)
parser.add_argument("--count", type=int, default=400)
options = parser.parse_args()
binary = str(Path(options.binary).resolve())
rng = random.Random(options.seed)

VALUES = ["0", "1", "2", "7", "-1", "-3", "-8", "100", "1267650600228229401496703205376",
          "-1267650600228229401496703205376", "9223372036854775807", "1.5", "0.0", "-2.5", "foo", '"text"', "_"]
BINARY = ["+", "-", "*", "/", "%", "^"]
CALLS = ["max", "min"]
COMPARE = ["<", ">", "<=", ">=", "!="]


def expression(depth):
    if depth == 0 or rng.random() < 0.35:
        return rng.choice(["A", "B", "C", "A", "B", str(rng.randint(-4, 9))])
    kind = rng.random()
    if kind < 0.7:
        op = rng.choice(BINARY)
        # A power of a very large number never ends; keep exponents small.
        right = str(rng.randint(0, 3)) if op == "^" else expression(depth - 1)
        return "(%s %s %s)" % (expression(depth - 1), op, right)
    if kind < 0.85:
        return "(%s %s %s)" % (rng.choice(CALLS), expression(depth - 1), expression(depth - 1))
    return "(abs %s)" % expression(depth - 1)


def case():
    values = [rng.choice(VALUES) for _ in "ABC"]
    goals = []
    for _ in range(rng.randint(1, 3)):
        kind = rng.random()
        if kind < 0.45:
            goals.append("%s %s %s" % (expression(2), rng.choice(COMPARE), expression(2)))
        elif kind < 0.85:
            goals.append("%s is %s" % (rng.choice(["X", "Y", "X", "A", "3", "B"]), expression(3)))
        else:
            goals.append("X = %s" % rng.choice(VALUES[:8]))
    return values, ", ".join(goals)


def program(values, goals, searched):
    given = ", ".join("%s = %s" % pair for pair in zip("ABC", values) if pair[1] != "_")
    block = ("once true, " if searched else "") + goals
    return ("main : io.\nmain _ -> { %s }, step A B C.\nstep : io.\n"
            "step A B C -> { %s }, say (wr [A, B, C, X, Y]), say nl.\n"
            "step _ _ _ -> say \"no\", say nl.\n" % (given or "true", block))


def outcome(path):
    env = dict(os.environ, INFERA_PROOF_CACHE="0", GHCRTS="-M1g")
    result = subprocess.run([binary, "run", str(path)], capture_output=True, text=True, timeout=60, env=env)
    faults = [line for line in result.stderr.splitlines() if line.startswith("Fault:")]
    return result.returncode, result.stdout, faults


with tempfile.TemporaryDirectory(prefix="infera-arith-") as tmp:
    root = Path(tmp)
    cases = [case() for _ in range(options.count)]
    # Fixed cases for what the comments in the runtime promise.
    cases += [(["7", "0", "2"], g) for g in ["X is A / B", "X is A % B", "A % B < 1", "X is A ^ C", "5 is A - C", "6 is A - C",
                                              "X is A + B, Y is X * C, Y > A", "A < B", "A >= C, X is max A C"]]
    cases += [(["7", "_", "2"], g) for g in ["X is A + B", "A < B", "B is A + C, X is B * 2"]]
    cases += [(["1.5", "2", "3"], g) for g in ["X is A + B", "A < B", "X is B + C, X < A"]]

    def check(numbered):
        index, (values, goals) = numbered
        direct, searched = root / ("d%d.infera" % index), root / ("s%d.infera" % index)
        direct.write_text(program(values, goals, False))
        searched.write_text(program(values, goals, True))
        return values, goals, outcome(direct), outcome(searched)

    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(check, enumerate(cases)))

failures = [(v, g, a, b) for v, g, a, b in results if a != b]
for values, goals, direct, searched in failures[:5]:
    print("A B C = %s: { %s }\n  as written: %r\n  searched:   %r" % (values, goals, direct, searched))
kinds = {"answer": 0, "fails": 0, "fault": 0}
for _, _, (status, out, faults), _ in results:
    kinds["fault" if faults else "fails" if out == "no\n" else "answer"] += 1
print({"seed": options.seed, "count": len(results), "failures": len(failures), "kinds": kinds})
# A run that never reached one of the three outcomes tests less than it claims.
assert not failures and all(n >= len(results) // 20 for n in kinds.values()), kinds
