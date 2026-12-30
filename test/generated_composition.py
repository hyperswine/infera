"""Bounded relational programs, with a Python list model and backend comparisons."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from native_mode import jit_env

LEAVES = ("sum", "domain", "guard", "shift")
NODES = ("choice", "then", "cut", "absent", "call", "twice")
FIXTURES = Path(__file__).parent / "fixtures" / "composition"


def generate(rng, depth):
    if depth == 0 or rng.randrange(5) == 0:
        return [rng.choice(LEAVES), rng.randint(1, 4)]
    op = rng.choice(NODES)
    return [op, *(generate(rng, depth - 1) for _ in range(2 if op in ("choice", "then") else 1))]


def model(node, x):
    op, *args = node
    if op == "sum":
        k = args[0]
        return [x + k * (k + 1) // 2]
    if op == "domain":
        return list(range(x, x + args[0] + 1))
    if op == "guard":
        return [x] if x < args[0] else []
    if op == "shift":
        return [x + args[0]]
    left = model(args[0], x)
    if op == "choice":
        return left + model(args[1], x)
    if op == "then":
        return [z for y in left for z in model(args[1], y)]
    if op == "cut":
        return left[:1]
    if op == "absent":
        return [] if left else [x]
    if op == "twice":
        return [z for y in left for z in model(args[0], y)]
    if op == "call":
        return left
    raise ValueError(op)


def render(node, start):
    lines = ["<- notable.", "acc 0 A A.", "acc N A Z <- N > 0, M is N - 1, B is A + N, acc M B Z."]
    def predicate(tree):
        op, *args = tree
        children = [predicate(a) for a in args if isinstance(a, list)]
        name = f"p{len(lines)}"
        if op in NODES:
            lines.append(f"{name} : unsafe.")
        k = args[0]
        if op == "sum":
            body = f"acc {k} X Y"
        elif op == "shift":
            body = f"Y is X + {k}"
        elif op == "guard":
            body = f"X < {k}, Y = X"
        elif op == "domain":
            body = f"H is X + {k}, Y in X .. H, label [Y]"
        elif op == "then":
            body = f"{children[0]} X M, {children[1]} M Y"
        elif op == "choice":
            body = f"({children[0]} X Y ; {children[1]} X Y)"
        elif op == "twice":
            loop = name + "loop"
            lines.extend([f"{loop} : unsafe.", f"{loop} 0 X X.",
                          f"{loop} N X Y <- N > 0, M is N - 1, {children[0]} X Z, {loop} M Z Y."])
            body = f"{loop} 2 X Y"
        elif op == "cut":
            body = f"{children[0]} X Y, !"
        elif op == "call":
            body = f"G = {children[0]}, call G X Y"
        elif op == "absent":
            body = f"not ({children[0]} X _), Y = X"
        else:
            raise ValueError(op)
        lines.append(f"{name} X Y <- {body}.")
        return name
    root = predicate(node)
    goal = f"{root} {start} Y"
    # Exercise a native-eligible call on every deal, even when its tree fails.
    return "\n".join(lines + [f"> {goal}?", f"> acc 4 {start} Y?", ""]), goal


class Mismatch(Exception):
    def __init__(self, mode, kind, detail):
        self.signature = (mode, kind)
        super().__init__(mode, kind, detail)


def invoke(cmd, env, mode):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=12)
    except subprocess.TimeoutExpired as exc:
        raise Mismatch(mode, "timeout", cmd[0]) from exc


def check(case, args, work):
    node, start = case["tree"], case["start"]
    source, goal = render(node, start)
    path = work / "case.infera"
    path.write_text(source)
    expected = [{"bindings": {"Y": str(y)}, "constraints": [], "undefined": False} for y in model(node, start)]
    for mode, stream, jit in [("tree", "0", "0"), ("stream", "1", "0"), ("native", "1", "1")]:
        env = jit_env(jit, INFERA_CORE_STREAM=stream, INFERA_MAX_DEPTH="256")
        if mode == "native":
            env.update(INFERA_JIT_THRESHOLD="1", INFERA_JIT_XCHECK=str(work))
        result = invoke([args.compiler, "query", "--json", str(path), goal], env, mode)
        if result.returncode != (0 if expected else 1):
            raise Mismatch(mode, "status", (result.returncode, result.stdout, result.stderr))
        try:
            q, = json.loads(result.stdout)["queries"]
        except (KeyError, ValueError) as exc:
            raise Mismatch(mode, "json", result.stdout) from exc
        if q != dict(goal=goal, answers=expected, errors=[], errorCodes=[], limited=False, incomplete=False):
            raise Mismatch(mode, "answer", (q, expected))
        parity = invoke([args.parity, "parity", str(path)], env, mode)
        if parity.returncode or parity.stdout.count("  ok  ") != 2:
            raise Mismatch(mode, "reference", (parity.stdout, parity.stderr))
    # Every program ends with a call of acc/3, so every one must have run native
    # code. The engine writes one trace per native call; without any, the last
    # mode tested the interpreter again.
    traces = list(work.glob("*.case"))
    if not any(trace.name.startswith("acc_3.") for trace in traces):
        raise Mismatch("native", "evidence", "no trace of a native call of acc/3")
    for trace in traces:
        trace.unlink()


def reductions(tree):
    if tree[0] in LEAVES:
        if tree[1] > 1:
            yield [tree[0], 1]
        return
    for index, child in enumerate(tree[1:], 1):
        yield child
        for smaller in reductions(child):
            yield tree[:index] + [smaller] + tree[index + 1:]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--compiler", required=True)
    p.add_argument("--parity", required=True)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--count", type=int, default=16)
    p.add_argument("--replay", type=Path)
    p.add_argument("--output", type=Path, default=Path("dist-newstyle/generated/composition"))
    args = p.parse_args()
    cases = [json.loads(f.read_text()) for f in sorted(FIXTURES.glob("*.json"))]
    if args.count < 0:
        p.error("--count must be nonnegative")
    for seed in range(args.seed, args.seed + args.count):
        rng = random.Random(seed)
        start = rng.randrange(4)
        while True:
            tree = generate(rng, 3)
            # At depth three the largest tree computes at most 5**8 rows.
            if len(model(tree, start)) <= 64:
                cases.append(dict(seed=seed, tree=tree, start=start))
                break
    if args.replay:
        cases = [json.loads(args.replay.read_text())]
    coverage = Counter()
    def tally(tree):
        coverage[tree[0]] += 1
        for child in tree[1:]:
            if isinstance(child, list):
                tally(child)
    with tempfile.TemporaryDirectory() as root:
        work = Path(root)
        for case in cases:
            tally(case["tree"])
            try:
                check(case, args, work)
            except Mismatch as failure:
                args.output.mkdir(parents=True, exist_ok=True)
                (args.output / "failure.json").write_text(json.dumps({
                    "mode": failure.signature[0], "kind": failure.signature[1], "detail": str(failure)
                }, indent=2) + "\n")
                for filename in ("original", "minimal"):
                    if filename == "minimal":
                        while True:
                            for tree in reductions(case["tree"]):
                                candidate = dict(case, tree=tree)
                                try:
                                    check(candidate, args, work)
                                except Mismatch as other:
                                    if failure.signature == other.signature:
                                        case = candidate
                                        break
                            else:
                                break
                    (args.output / (filename + ".json")).write_text(json.dumps(case) + "\n")
                    (args.output / (filename + ".infera")).write_text(render(case["tree"], case["start"])[0])
                raise
    summary = dict(cases=len(cases), nodes=coverage, seed=args.seed,
                   modes=["reference", "tree", "stream", "native"])
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary))


if __name__ == "__main__":
    main()
