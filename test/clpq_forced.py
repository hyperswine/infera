#!/usr/bin/env python3
"""CLP(Q) binds exactly the variables that the constraints fix.

Intent: after every constraint `clpq.lin` binds each variable that can take
only one value. It reads that off its tableau where it can and asks the
simplex only for the rest (std/clpq, `propagate_forced`). A wrong shortcut
would either bind too little, leaving a fixed variable unbound, or accept a
system that has no solution. Random systems of equations and inequalities
over two to four variables are posted in order, some of them fixing
values by pairs of inequalities alone; the test then asks which
variables are bound and to what. The expected answer comes from an
independent model here: Fourier-Motzkin elimination over exact fractions
gives each variable's least and greatest value, and a variable is fixed
when the two meet.

    python3 test/clpq_forced.py "$(cabal list-bin exe:infera)" [--count N] [--seed S]
"""
import argparse
from fractions import Fraction
import os
import random
import re
import subprocess
import sys
import tempfile

NAMES = ["X", "Y", "Z", "W"]
RELATIONS = ["=", "=", "=", "<=", ">=", "<", ">"]


def rows_of(coefs, rel, const):
    """The constraint as rows `sum a_i x_i <= c` (or `<` when strict)."""
    minus = [-a for a in coefs]
    if rel == "=":
        return [(coefs, const, False), (minus, -const, False)]
    if rel in ("<=", "<"):
        return [(coefs, const, rel == "<")]
    return [(minus, -const, rel == ">")]


def eliminate(rows, j):
    keep, above, below = [], [], []
    for row in rows:
        (keep if row[0][j] == 0 else above if row[0][j] > 0 else below).append(row)
    for a, c, s in above:
        for b, d, t in below:
            p, q = -b[j], a[j]
            keep.append(([p * x + q * y for x, y in zip(a, b)], p * c + q * d, s or t))
    return keep


def interval(rows, k, count):
    """Least and greatest value of variable k, or None when nothing fits."""
    for j in range(count):
        if j != k:
            rows = eliminate(rows, j)
    low = high = None
    for a, c, strict in rows:
        if a[k] == 0:
            if c < 0 or (c == 0 and strict):
                return None
        elif a[k] > 0:
            bound = (c / a[k], strict)
            if high is None or bound[0] < high[0] or (bound[0] == high[0] and strict):
                high = bound
        else:
            bound = (c / a[k], strict)
            if low is None or bound[0] > low[0] or (bound[0] == low[0] and strict):
                low = bound
    if low and high and (low[0] > high[0] or (low[0] == high[0] and (low[1] or high[1]))):
        return None
    return low, high


def expected(system, count):
    rows = [row for coefs, rel, const in system for row in rows_of([Fraction(a) for a in coefs], rel, Fraction(const))]
    answer = []
    for k in range(count):
        found = interval(rows, k, count)
        if found is None:
            return None
        low, high = found
        answer.append(low[0] if low and high and low[0] == high[0] else "free")
    return answer


def written(coefs, rel, const):
    parts = []
    for a, name in zip(coefs, NAMES):
        if a:
            term = name if abs(a) == 1 else f"{abs(a)}*{name}"
            parts.append((" - " if a < 0 else " + ") + term)
    left = "0" + "".join(parts)
    right = str(const) if const >= 0 else f"0 - {-const}"
    return f"clpq.lin ({left} {rel} {right})"


def problem(rng):
    count = rng.randint(2, 4)

    def row():
        coefs = [rng.choice([-3, -2, -1, 0, 0, 1, 1, 2, 3]) for _ in range(count)]
        if not any(coefs):
            coefs[rng.randrange(count)] = 1
        return coefs

    system = [(row(), rng.choice(RELATIONS), rng.randint(-6, 6)) for _ in range(rng.randint(1, 6))]
    if rng.random() < 0.4:
        # Values fixed by inequalities alone: pairs that meet at one point.
        # No variable has a bound of its own, and no equation is posted.
        point = [rng.randint(-4, 4) for _ in range(count)]
        system = system[: rng.randint(0, 2)]
        for _ in range(rng.randint(1, count)):
            coefs = row()
            at = sum(a * x for a, x in zip(coefs, point))
            system += [(coefs, "<=", at), (coefs, ">=", at)]
        rng.shuffle(system)
    return count, system


def value(text):
    text = text.strip()
    if text == "free":
        return "free"
    found = re.fullmatch(r"rat (-?\d+) (\d+)", text)
    return Fraction(int(found.group(1)), int(found.group(2))) if found else Fraction(int(text))


def ask(binary, path, count, system):
    names = NAMES[:count]
    seen = ", ".join(f"(var {n} -> R{n} = free ; R{n} = {n})" for n in names)
    goal = ", ".join(written(*c) for c in system) + f", {seen}, Result = [{', '.join('R' + n for n in names)}]?"
    env = dict(os.environ, INFERA_PROOF_CACHE="0")
    done = subprocess.run([binary, "query", path, goal], capture_output=True, text=True, timeout=120, env=env)
    out = done.stdout.strip()
    if done.returncode == 1 and out.startswith("false"):
        return goal, None
    found = re.search(r"Result = \[([^\]]*)\]", out)
    if done.returncode != 0 or not found:
        raise RuntimeError(f"{goal}\n{out}\n{done.stderr}")
    return goal, [value(x) for x in found.group(1).split(",")]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("--count", type=int, default=150)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args()
    rng = random.Random(args.seed)
    failures = 0
    kinds = {"none fits": 0, "some fixed": 0, "none fixed": 0}
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "q.infera")
        with open(path, "w") as f:
            f.write('<- import "std/clpq".\n')
        for _ in range(args.count):
            count, system = problem(rng)
            want = expected(system, count)
            goal, got = ask(args.binary, path, count, system)
            kinds["none fits" if want is None else "some fixed" if any(x != "free" for x in want) else "none fixed"] += 1
            if got != want:
                failures += 1
                print(f"FAIL {goal}\n  expected {want}\n  got      {got}")
    print({"seed": args.seed, "count": args.count, "failures": failures, "kinds": kinds})
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
