"""Generated CLP(Z), CLP(B), and CLP(Q) verification against independent models.

Runs bounded, reproducible constraint programs through the built Infera CLI and
verifies answers, residual domains, and optima against exhaustive Python models
that never call Infera's parser, compiler, or solver.
"""
import argparse
from collections import Counter
from contextlib import contextmanager
from fractions import Fraction
import hashlib
import itertools
import json
import os
from pathlib import Path
import random
import select
import signal
import subprocess
import tempfile
import time

FAMILIES = ("clpz-fd", "clpz-opt", "clpb-residual", "clpq-witness")
SECONDS = 15
MAX_OUTPUT = 65536
ENV = {"LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "INFERA_MAX_DEPTH": "256"}


class Failure(Exception):
    def __init__(self, kind, detail):
        self.kind, self.detail = kind, detail
        super().__init__(f"{kind}: {detail}")


def require(test, kind, detail):
    if not test:
        raise Failure(kind, detail)


@contextmanager
def process(command, root):
    with subprocess.Popen(
        command,
        cwd=root,
        env=ENV,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        bufsize=0,
    ) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def run_cli(binary, root, expected_status, *args):
    with process([binary, *args], root) as proc:
        proc.stdin.close()
        deadline = time.monotonic() + SECONDS
        buf = bytearray()
        while True:
            wait = deadline - time.monotonic()
            require(wait > 0 and select.select([proc.stdout], [], [], wait)[0], "timeout", str(buf[:300]))
            chunk = os.read(proc.stdout.fileno(), 8192)
            if not chunk:
                break
            buf.extend(chunk)
            require(len(buf) <= MAX_OUTPUT, "output-limit", len(buf))
        code = proc.wait(timeout=SECONDS)
        raw = bytes(buf)
        require(code == expected_status, "cli-status", [args, code, raw[:400].decode(errors="replace")])
        try:
            return json.loads(raw)
        except ValueError:
            raise Failure("cli-output", repr(raw[:400]))


def gen_clpz_fd(seed):
    rng = random.Random(seed)
    x_lo, x_hi = rng.randint(-2, 1), rng.randint(2, 4)
    y_lo, y_hi = rng.randint(-2, 1), rng.randint(2, 4)
    op, rhs = rng.choice([("#=", 0), ("#!=", 0), ("#<", 1), ("#<=", 1), ("#>", -1), ("#>=", -1)])
    rhs += rng.randint(-1, 2)
    a, b = rng.choice([(1, 1), (1, -1), (2, 1), (1, 2)])
    src = f"solve X Y <- X in {x_lo} .. {x_hi}, Y in {y_lo} .. {y_hi}, {a} * X + {b} * Y {op} {rhs}, label [X, Y].\n"
    pred = {
        "#=": lambda lhs, r: lhs == r,
        "#!=": lambda lhs, r: lhs != r,
        "#<": lambda lhs, r: lhs < r,
        "#<=": lambda lhs, r: lhs <= r,
        "#>": lambda lhs, r: lhs > r,
        "#>=": lambda lhs, r: lhs >= r,
    }[op]
    expected = [
        (x, y)
        for x in range(x_lo, x_hi + 1)
        for y in range(y_lo, y_hi + 1)
        if pred(a * x + b * y, rhs)
    ]
    return dict(seed=seed, family="clpz-fd", source=src, goal="solve X Y", expected=expected)


def gen_clpz_opt(seed):
    rng = random.Random(seed)
    x_lo, x_hi = rng.randint(0, 1), rng.randint(2, 4)
    y_lo, y_hi = rng.randint(0, 1), rng.randint(2, 4)
    bound = rng.randint(x_lo + y_lo, x_hi + y_hi)
    wx, wy = rng.randint(1, 3), rng.randint(1, 3)
    src = f"opt C X Y <- X in {x_lo} .. {x_hi}, Y in {y_lo} .. {y_hi}, X + Y #>= {bound}, label [X, Y], C is {wx} * X + {wy} * Y.\n"
    feasible = [
        (wx * x + wy * y, x, y)
        for x in range(x_lo, x_hi + 1)
        for y in range(y_lo, y_hi + 1)
        if x + y >= bound
    ]
    best = min(c for c, _, _ in feasible)
    tie_count = sum(1 for c, _, _ in feasible if c == best)
    return dict(
        seed=seed,
        family="clpz-opt",
        source=src,
        goal="minimize C (opt C X Y)",
        best=best,
        tie_count=tie_count,
    )


def gen_clpb_residual(seed):
    rng = random.Random(seed)
    kind = rng.choice(["taut", "sat_or", "sat_and_neg", "unsat"])
    if kind == "taut":
        expr = "(or (or X (not X)) Y)"
        fn = lambda x, y: ((x or (not x)) or y)
        must_reject_2 = True
    elif kind == "sat_or":
        expr = "(or (and X 0) (or X Y))"
        fn = lambda x, y: ((x and False) or (x or y))
        must_reject_2 = True
    elif kind == "sat_and_neg":
        expr = "(and (or X Y) (not (and X Y)))"
        fn = lambda x, y: ((x or y) and not (x and y))
        must_reject_2 = True
    else:
        expr = "(and X (not X))"
        fn = lambda x, y: (x and (not x))
        must_reject_2 = False
    is_sat = any(fn(x, y) for x, y in itertools.product((False, True), repeat=2))
    src = '<- import "std/clpb".\n'
    return dict(
        seed=seed,
        family="clpb-residual",
        source=src,
        goal=f"clpb.sat {expr}",
        residual_goal=f"clpb.sat {expr}, Y = 2",
        is_sat=is_sat,
        must_reject_2=must_reject_2,
    )


def gen_clpq_witness(seed):
    rng = random.Random(seed)
    mode = rng.choice(["strict_infimum", "attained_face", "excluded_point"])
    src = '<- import "std/clpq".\n'
    if mode == "strict_infimum":
        lo = rng.randint(0, 4)
        return dict(
            seed=seed,
            family="clpq-witness",
            source=src,
            goal=f"clpq.lin (X >= {lo}), clpq.lin (X != {lo}), clpq.lin_min X M",
            expect_answer=False,
        )
    if mode == "attained_face":
        lo = rng.randint(1, 5)
        return dict(
            seed=seed,
            family="clpq-witness",
            source=src,
            goal=f"clpq.lin (X >= 0), clpq.lin (Y >= 0), clpq.lin (X + Y >= {lo}), clpq.lin (X != 0), clpq.lin_min (X + Y) M, X = {lo}, Y = 0",
            expect_answer=True,
            expected_m=str(Fraction(lo, 1)),
        )
    k = rng.randint(1, 5)
    return dict(
        seed=seed,
        family="clpq-witness",
        source=src,
        goal=f"clpq.lin (X + Y >= {k}), clpq.lin (X + Y != {k}), clpq.lin_min (X + Y) M",
        expect_answer=False,
    )


def generate(seed):
    family = FAMILIES[seed % len(FAMILIES)]
    if family == "clpz-fd":
        return gen_clpz_fd(seed)
    if family == "clpz-opt":
        return gen_clpz_opt(seed)
    if family == "clpb-residual":
        return gen_clpb_residual(seed)
    return gen_clpq_witness(seed)


def verify_case(binary, case):
    with tempfile.TemporaryDirectory() as root:
        path = Path(root, "case.infera")
        path.write_text(case["source"])
        check = run_cli(binary, root, 0, "check", "--json", "case.infera")
        errors = [d for d in check["diagnostics"] if d["severity"] == "error"]
        require(not errors, "check-error", errors)

        family = case["family"]
        if family == "clpz-fd":
            expected = case["expected"]
            report = run_cli(binary, root, 0 if expected else 1, "query", "--json", "--memory", "256M", "--limit", "100", "case.infera", case["goal"])
            q, = report["queries"]
            require(not q["errors"] and not q["incomplete"], "clpz-incomplete", report)
            got = [(int(a["bindings"]["X"]), int(a["bindings"]["Y"])) for a in q["answers"]]
            require(len(got) == len(set(got)), "clpz-fd-duplicate", dict(seed=case["seed"], actual=got))
            require(sorted(got) == sorted(expected), "clpz-fd-mismatch", dict(seed=case["seed"], expected=expected, actual=got))
            return sorted(got)

        if family == "clpz-opt":
            report = run_cli(binary, root, 0, "query", "--json", "--memory", "256M", "--limit", "100", "case.infera", case["goal"])
            q, = report["queries"]
            require(not q["errors"] and not q["incomplete"] and len(q["answers"]) == 1, "clpz-opt-incomplete", report)
            got_c = int(q["answers"][0]["bindings"]["C"])
            require(got_c == case["best"], "clpz-opt-mismatch", dict(seed=case["seed"], expected=case["best"], actual=got_c))
            return got_c

        if family == "clpb-residual":
            report = run_cli(binary, root, 0 if case["is_sat"] else 1, "query", "--json", "--memory", "256M", "--limit", "10", "case.infera", case["goal"])
            q, = report["queries"]
            require(not q["errors"] and not q["incomplete"], "clpb-incomplete", report)
            if case["must_reject_2"]:
                res = run_cli(binary, root, 1, "query", "--json", "--memory", "256M", "--limit", "10", "case.infera", case["residual_goal"])
                rq, = res["queries"]
                require(not rq["answers"] and not rq["errors"], "clpb-residual-accepted-2", res)
            return case["is_sat"]

        report = run_cli(binary, root, 0 if case["expect_answer"] else 1, "query", "--json", "--memory", "256M", "--limit", "10", "case.infera", case["goal"])
        q, = report["queries"]
        require(not q["errors"] and not q["incomplete"], "clpq-incomplete", report)
        if case["expect_answer"]:
            require(len(q["answers"]) == 1, "clpq-missing-answer", report)
            got_m = q["answers"][0]["bindings"]["M"]
            require(got_m == case["expected_m"], "clpq-mismatch", dict(expected=case["expected_m"], actual=got_m))
            return got_m
        require(not q["answers"], "clpq-attained-infimum", report)
        return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", required=True, type=Path)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--count", type=int, default=64)
    args = parser.parse_args()
    binary = str(args.compiler.resolve())
    coverage = Counter()
    digest = hashlib.sha256()
    start = time.monotonic()
    for offset in range(args.count):
        seed = args.seed + offset
        case = generate(seed)
        out = verify_case(binary, case)
        coverage[case["family"]] += 1
        digest.update(json.dumps([seed, case["family"], out], sort_keys=True).encode())
    elapsed = round(time.monotonic() - start, 3)
    print(json.dumps({
        "seed": args.seed,
        "count": args.count,
        "coverage": dict(coverage),
        "digest": digest.hexdigest(),
        "elapsed": elapsed,
    }, indent=2))


if __name__ == "__main__":
    main()
