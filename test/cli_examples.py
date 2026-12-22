"""Black-box checks for the four CLI examples. --bench times validated runs separately."""
import argparse
import itertools
import json
import math
import os
from pathlib import Path
import random
import re
from statistics import median
import subprocess
import tempfile
from time import monotonic

EXAMPLES = Path(__file__).resolve().parents[1] / "examples"
TOOLS = ["rgrep", "lisp", "jsonpick", "tsort"]


def example(tool):
    return str(EXAMPLES / (tool + ".infera"))


def require(ok, why):
    if not ok:
        raise AssertionError(why)


class Runner:
    def __init__(self, binary, cwd):
        self.binary = binary
        self.cwd = cwd
        self.count = 0

    def invoke(self, args, data="", status=0, error=""):
        self.count += 1
        p = subprocess.run([self.binary, *args], cwd=self.cwd,
                           env=dict(os.environ, GHCRTS="-N1 -M768m"),
                           input=data, capture_output=True, text=True, timeout=15)
        require(p.returncode == status and (error in p.stderr if error else not p.stderr),
                f"{args}: exit {p.returncode}, stderr={p.stderr[:500]!r}, stdout={p.stdout[:200]!r}")
        return p.stdout

    def run(self, tool, *args, **kwargs):
        return self.invoke(["run", example(tool), *args], **kwargs)

    def expect(self, tool, *args, out="", **kwargs):
        actual = self.run(tool, *args, **kwargs)
        require(actual == out, f"{tool} {args}: expected {out[:200]!r}, got {actual[:200]!r}")


LOOP = "(define loop (lambda (n) (if (= 0 n) 0 (loop (- n 1)))))"


def workloads(n):
    line = "a" * n
    yield "regex near miss", "rgrep", ["(a|aa)+b$"], line + "\n", "", 1
    yield "Lisp countdown", "lisp", ["-"], f"{LOOP} (loop {n})", "0\n", 0
    yield "JSON rows", "jsonpick", ["/v"], '{"v":1}\n' * n, "1\n" * n, 0
    names = [f"x{i:05}" for i in range(n + 1)]
    for shape in ["chain", "star"]:
        edges = "".join(f"{names[i if shape == 'chain' else 0]} {names[i+1]}\n" for i in range(n))
        yield shape, "tsort", [], edges, names, 0


def benchmark(r, runs):
    for n in [1, 128, 512, 1024]:
        for label, tool, args, data, expected, status in workloads(n):
            times = []
            for _ in range(runs):
                t = monotonic()
                out = r.run(tool, *args, data=data, status=status)
                times.append(monotonic() - t)
                if label == "star":
                    order = out.splitlines()
                    require(order[0] == expected[0] and sorted(order) == expected, label)
                elif label == "chain":
                    require(out.splitlines() == expected, label)
                else:
                    require(out == expected, label)
            print(f"{label:16s} n={n:5} median={median(times):.3f}s", flush=True)


def check_regex(r):
    lines = ["".join(cs) for n in range(5) for cs in itertools.product("ab", repeat=n)]
    lines += ["αβ", "猫", "a.b", "$", "b-12", "a", " "]
    patterns = ["", "^$", "^a", "ab$", "(ab|b)+a?", "a+b|ba", "(a?)*",
                "((a+)+)+", "[a-z-]+[0-9]+", "[^a-b]+", "[α-ω]+", r"a\.b", r"\$"]
    for pattern in patterns:
        for args, match in [([], re.search), (["--full"], re.fullmatch)]:
            expected = "".join(s + "\n" for s in lines if match(pattern, s))
            r.expect("rgrep", *args, pattern, data="\n".join(lines),
                     out=expected, status=0 if expected else 1)
    r.expect("rgrep", "--ast", "a(b|c)*",
             out="pattern anywhere anywhere (cat (char 'a') (star (alt (char 'b') (char 'c'))))\n")
    for p in ["a|", "(", "[z-a]", "a**", r"\d", "x{3}"]:
        r.expect("rgrep", p, status=2, error="invalid regular expression")
    r.expect("rgrep", "-e", "--help", data="--help\n", out="--help\n")
    r.expect("rgrep", "x", data="abc", status=1)
    # Cross-check both matchers on parsed classes and guard linear nested-plus compilation.
    goal = ('pattern "((a+)+)+" (pattern _ _ R), regex.compile R (nfa _ _ Edges), length Edges N, '
            'forall (member P ["[a-z]+","[^a]","(a+|b)c"]) '
            '(pattern P (pattern _ _ Re), forall (member S ["","a","ab","aac","abc","c","3"]) '
            '(regex.agree Re S))')
    require(r.invoke(["query", example("rgrep"), goal]).strip().endswith("N = 10"), "NFA regression")


def check_lisp(r):
    r.expect("lisp", str(EXAMPLES / "readings.lisp"), out="(15 27 21 29 24)\n2\n")
    fact = "(define fact (lambda (n) (if (< n 2) 1 (* n (fact (- n 1))))))"
    r.expect("lisp", "-e", fact + " (fact 25)", out=f"{math.factorial(25)}\n")
    r.expect("lisp", data="(define x 3)\n(plus x 5)\n", out="x\n8\n")
    script = """; Closures retain lexical bindings across recursive calls.
(define map (lambda (f xs)
  (if (null? xs) '() (cons (f (car xs)) (map f (cdr xs))))))
(define shift (lambda (x) (lambda (y) (+ x y))))
(let ((x 99)) (map (shift 10) '(-1 0 1)))
'(12abc (x 3))
"""
    (r.cwd / "map script.lisp").write_text(script)
    r.expect("lisp", "map script.lisp", out="(9 10 11)\n(12abc (x 3))\n")
    r.expect("lisp", "-", data=";" + "x" * 4200 + "\n(if 1 (+ 3 4) unknown)", out="7\n")
    r.expect("lisp", "-e", "42 (", status=2, error="syntax error")
    r.expect("lisp", "-e", "42 (car '())", status=1, out="42\n", error="form 2")
    r.expect("lisp", "-e", "((lambda (x) x) 1 2)", status=1, error="form 1")


def check_json(r):
    values = [None, False, 42, -1.25, "😀\nλ", {"f": 3}, [True, "x"]]
    data = "\n".join(json.dumps({"a/b": [{"~": value}]}) for value in values)
    actual = r.run("jsonpick", "/a~1b/0/~0", "-", data=data)
    require([json.loads(s) for s in actual.splitlines()] == values, actual)
    r.expect("jsonpick", "--raw", "/name", data='{"name":"Jane","name":"X"}', out="Jane\n")
    r.expect("jsonpick", "/a/", data='{"a":{"":42}}', out="42\n")
    r.expect("jsonpick", "", data=" [1, 2] \n", out="[1,2]\n")
    for key in ["/01", "/-1", "/1.0", "/3"]:
        r.expect("jsonpick", key, data="[1,2]", status=1, error="line 1: path not found")
    for key in ["x", "/~2"]:
        r.expect("jsonpick", key, status=2, error="invalid JSON pointer")
    r.expect("jsonpick", "/x", data='{"x":1}\n{"x":}', out="1\n", status=2, error="line 2: invalid JSON")


def check_graph(r):
    rng = random.Random(124)
    names = [f"task{i}" for i in range(25)]
    rng.shuffle(names)
    edges = [(x, y) for x, y in itertools.combinations(names, 2) if rng.random() < 0.2]
    rows = names + [f"{x}\t{y} # edge" for x, y in edges * 2]
    rng.shuffle(rows)
    order = r.run("tsort", data="# plan\n\n" + "\n".join(rows)).splitlines()
    require(sorted(order) == sorted(names), order)
    require(all(order.index(x) < order.index(y) for x, y in edges), order)
    r.expect("tsort", data="a b\nb c\nc d\nd b\n", status=1, error="cycle: b -> c -> d -> b")
    r.expect("tsort", data="a a", status=1, error="cycle: a -> a")
    r.expect("tsort", data="valid\ntoo many tasks", status=2, error="line 2")
    r.expect("tsort", data="")


def checks(r):
    files = [example(tool) for tool in TOOLS + ["cli_input", "regex"]]
    report = json.loads(r.invoke(["check", "--json", *files]))
    problems = [d for d in report["diagnostics"] if d["severity"] != "information"]
    require(not problems, problems)
    for tool in TOOLS:
        require("usage:" in r.run(tool, "--help"), tool)
        args = {"rgrep": ["a"], "jsonpick": ["/x"]}.get(tool, [])
        r.expect(tool, *args, "no such file", status=2, error="cannot open")
    (r.cwd / "log file").write_text("error: 404\nok\n")
    r.expect("rgrep", "^(warn|error): [0-9]+", "log file", out="error: 404\n")
    check_regex(r)
    check_lisp(r)
    check_json(r)
    check_graph(r)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--bench", action="store_true")
    parser.add_argument("--runs", type=int, default=3)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="infera-cli-") as cwd:
        runner = Runner(args.binary.resolve(), Path(cwd))
        if args.bench:
            if args.runs < 1:
                parser.error("--runs must be positive")
            benchmark(runner, args.runs)
        else:
            checks(runner)
            print(f"CLI examples passed ({runner.count} invocations)")


if __name__ == "__main__":
    main()
