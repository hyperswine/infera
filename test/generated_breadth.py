"""Generated programs across the wider language, each with an independent Python model.

The fact, join and composition generators cover the engine's basic contract.
This one trades depth for breadth: every family below targets an area they do
not reach (tabling on cyclic graphs, the well-founded semantics, the list
library, big-integer arithmetic in compiled loops, unification and the term
toolkit, modules and library isolation, delayed goals, grammars, several
constraints at once, dynamic facts, strings and association lists).

Each family builds a program and a list of goals, and predicts every goal's
complete answer list without calling Infera. A goal then runs through
`infera query --json` on three Core configurations, and the file's inline
queries go through the parity tool, which compares Core with the reference
interpreter. A failure is saved with its sources and is replayable by seed.
"""
import argparse
from collections import Counter
import itertools
import json
import math
import os
from pathlib import Path
import random
import subprocess
import tempfile

from native_mode import jit_env

MODES = [("tree", "0", "0"), ("stream", "1", "0"), ("native", "1", "1")]


# ---------------------------------------------------------------- terms

class Atom(str):
    """An Infera atom; a plain Python str is an Infera string."""


class Var(str):
    """A named variable in a goal."""


def show(value, nested=False):
    """Render a model value the way Infera prints a binding."""
    if isinstance(value, bool):
        raise TypeError(value)
    if isinstance(value, int):
        return str(value)
    if isinstance(value, (Atom, Var)):
        return str(value)
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, list):
        return "[" + ", ".join(show(x) for x in value) + "]"
    if isinstance(value, tuple):
        name, *args = value
        text = " ".join([name, *(show(a, True) for a in args)])
        return f"({text})" if nested else text
    raise TypeError(value)


def lit(value, nested=False):
    """Render a model value as source text."""
    if isinstance(value, list):
        return "[" + ", ".join(lit(x) for x in value) + "]"
    if isinstance(value, tuple):
        name, *args = value
        text = " ".join([name, *(lit(a, True) for a in args)])
        return f"({text})" if nested else text
    return show(value, nested)


def answer(**bindings):
    return {name: show(value) for name, value in bindings.items()}


def goal(text, answers, ordered=True, undefined=None, fault=False):
    """One expected observation. `undefined` lists a truth flag per answer."""
    return dict(goal=text, answers=answers, ordered=ordered, fault=fault,
                undefined=undefined or [False] * len(answers))


# ---------------------------------------------------------------- families

NODES = [Atom(c) for c in "abcde"]


def gen_graph(rng):
    """Transitive closure on a cyclic graph in three recursion shapes, all tabled."""
    edges = [(rng.choice(NODES), rng.choice(NODES)) for _ in range(rng.randint(2, 8))]
    shape = rng.choice(["left", "right", "double"])
    rule = {"left": "path X Y <- path X Z, edge Z Y.",
            "right": "path X Y <- edge X Z, path Z Y.",
            "double": "path X Y <- path X Z, path Z Y."}[shape]
    lines = [f"edge {u} {v}." for u, v in edges] + [f"node {n}." for n in NODES]
    lines += ["path : table.", "path X Y <- edge X Y.", rule,
              "unreach X Y <- node X, node Y, not (path X Y)."]
    reach = set(edges)
    while True:
        more = {(u, y) for u, v in reach for x, y in edges if v == x} - reach
        if not more:
            break
        reach |= more
    start, end = rng.choice(NODES), rng.choice(NODES)
    goals = [
        goal(f"path {start} X", [answer(X=y) for u, y in sorted(reach) if u == start], ordered=False),
        goal("path X Y", [answer(X=u, Y=y) for u, y in sorted(reach)], ordered=False),
        goal(f"path {start} {end}", [{}] if (start, end) in reach else []),
        goal(f"unreach {start} Y", [answer(Y=y) for y in NODES if (start, y) not in reach]),
    ]
    return {"main": "\n".join(lines)}, goals, shape


def gen_dag(rng):
    """An untabled walk over an acyclic graph: every proof, in clause order."""
    edges = []
    for _ in range(rng.randint(2, 7)):
        i = rng.randrange(len(NODES) - 1)
        edges.append((NODES[i], NODES[rng.randrange(i + 1, len(NODES))]))
    lines = [f"edge {u} {v}." for u, v in edges]
    lines += ["walk : notable.", "walk X Y <- edge X Y.", "walk X Y <- edge X Z, walk Z Y."]

    def walk(x):
        out = [y for u, y in edges if u == x]
        for u, z in edges:
            if u == x:
                out += walk(z)
        return out
    start = rng.choice(NODES[:3])
    found = walk(start)
    goals = [goal(f"walk {start} Y", [answer(Y=y) for y in found]),
             goal(f"aggregate_all count (walk {start} _) N", [answer(N=len(found))]),
             goal(f"findall Y (walk {start} Y) L, msort L S", [answer(L=found, S=sorted(found))])]
    if found:
        goals.append(goal(f"once (walk {start} Y)", [answer(Y=found[0])]))
    return {"main": "\n".join(lines)}, goals, "dag"


def well_founded(rules):
    """The well-founded model of ground rules {head: [[(atom, positive)]]} by alternating fixpoint."""
    def least(assumed_false_unless):
        true = set()
        while True:
            new = {h for h, bodies in rules.items() for body in bodies
                   if all((a in true) if pos else (a not in assumed_false_unless) for a, pos in body)}
            if new == true:
                return true
            true = new
    known = set()
    while True:
        possible = least(known)
        again = least(possible)
        if again == known:
            return known, possible - known
        known = again


def gen_wfs(rng):
    """Propositional rules with negation through recursion: three truth values."""
    atoms = [f"p{i}" for i in range(rng.randint(3, 5))]
    rules, lines = {}, []
    for a in atoms:
        # An empty body is a fact. Negation is the more likely literal, so cycles through it are common.
        bodies = [[(rng.choice(atoms), rng.random() < 0.4) for _ in range(rng.choice([0, 1, 1, 1, 2, 2]))]
                  for _ in range(rng.choice([0, 1, 1, 2]))]
        rules[a] = bodies
        lines.append(f"{a} : " + ("table." if bodies else "dynamic."))
        for body in bodies:
            text = ", ".join(b if pos else f"not {b}" for b, pos in body)
            lines.append(f"{a} <- {text}." if body else f"{a}.")
    true, undefined = well_founded(rules)
    goals = []
    for a in atoms:
        if a in true:
            goals.append(goal(a, [{}]))
        elif a in undefined:
            goals.append(goal(a, [{}], undefined=[True]))
        else:
            goals.append(goal(a, []))
    return {"main": "\n".join(lines)}, goals, "propositional"


def gen_game(rng):
    """The win/move game on a random board: won, lost and drawn positions."""
    moves = sorted({(rng.choice(NODES), rng.choice(NODES)) for _ in range(rng.randint(2, 7))})
    rules = {n: [[(y, False)] for x, y in moves if x == n] for n in NODES}
    true, undefined = well_founded(rules)
    lines = [f"move {x} {y}." for x, y in moves] + ["win X <- move X Y, not (win Y)."]
    answers = [answer(X=n) for n in NODES if n in true | undefined]
    flags = [n in undefined for n in NODES if n in true | undefined]
    goals = [goal("win X", answers, ordered=False, undefined=flags)]
    pick = rng.choice(NODES)
    goals.append(goal(f"win {pick}", [{}] if pick in true | undefined else [], undefined=[pick in undefined]
                      if pick in true | undefined else []))
    return {"main": "\n".join(lines)}, goals, "game"


def gen_lists(rng):
    """The list library, sorting and aggregation against Python's own."""
    def ints(low=0):
        return [rng.randint(0, 9) for _ in range(rng.randint(low, 5))]
    a, b, some = ints(), ints(), ints(1)
    k, i = rng.randint(0, 9), rng.randint(0, 5)
    pairs = [("pair", Atom(rng.choice("abc")), rng.randint(0, 9)) for _ in range(rng.randint(0, 5))]
    lo, hi = rng.randint(0, 4), rng.randint(0, 6)
    A, B, S = lit(a), lit(b), lit(some)
    pool = [
        goal(f"append {A} {B} R", [answer(R=a + b)]),
        goal(f"append X Y {A}", [answer(X=a[:n], Y=a[n:]) for n in range(len(a) + 1)]),
        goal(f"reverse {A} R, length {A} N", [answer(R=a[::-1], N=len(a))]),
        goal(f"msort {A} R", [answer(R=sorted(a))]),
        goal(f"sort 0 lt {A} R", [answer(R=sorted(set(a)))]),
        goal(f"sort 0 gte {A} R", [answer(R=sorted(a, reverse=True))]),
        goal(f"sum_list {A} N", [answer(N=sum(a))]),
        goal(f"max_list {S} X, min_list {S} Y", [answer(X=max(some), Y=min(some))]),
        goal(f"nth0 {i} {A} X", [answer(X=a[i])] if i < len(a) else []),
        goal(f"nth1 {i} {A} X", [answer(X=a[i - 1])] if 1 <= i <= len(a) else []),
        goal(f"nth0 I {A} X", [answer(I=n, X=x) for n, x in enumerate(a)]),
        goal(f"last {A} X", [answer(X=a[-1])] if a else []),
        goal(f"take {S} {min(i, len(some))} R, drop {S} {min(i, len(some))} D",
             [answer(R=some[:min(i, len(some))], D=some[min(i, len(some)):])]),
        goal(f"zip {A} {B} R", [answer(R=[("pair", x, y) for x, y in zip(a, b)])] if len(a) == len(b) else []),
        goal(f"numlist {lo} {lo + hi} R", [answer(R=list(range(lo, lo + hi + 1)))]),
        goal(f"between {lo} {hi} X", [answer(X=x) for x in range(lo, hi + 1)]),
        goal(f"member X {A}", [answer(X=x) for x in a]),
        goal(f"select X {A} R", [answer(X=x, R=a[:n] + a[n + 1:]) for n, x in enumerate(a)]),
        goal(f"permutation {lit(a[:4])} P", [answer(P=list(p)) for p in itertools.permutations(a[:4])], ordered=False),
        goal(f"maplist dbl {A} R", [answer(R=[2 * x for x in a])]),
        goal(f"include (big {k}) {A} I, exclude (big {k}) {A} E",
             [answer(I=[x for x in a if x > k], E=[x for x in a if x <= k])]),
        goal(f"partition (big {k}) {A} I E", [answer(I=[x for x in a if x > k], E=[x for x in a if x <= k])]),
        goal(f"foldl add {A} {k} R", [answer(R=k + sum(a))]),
        goal(f"findall (pair X Y) (member X {A}, member Y {B}, X < Y) R",
             [answer(R=[("pair", x, y) for x in a for y in b if x < y])]),
        goal(f"aggregate_all count (member _ {A}) N, aggregate_all (sum X) (member X {A}) T",
             [answer(N=len(a), T=sum(a))]),
        goal(f"aggregate_all (max X) (member X {S}) M", [answer(M=max(some))]),
        goal(f"setof X (member X {A}) R", [answer(R=sorted(set(a)))] if a else []),
        goal(f"bagof X (member X {A}) R", [answer(R=a)] if a else []),
        goal(f"forall (member X {A}) (X > {k})", [{}] if all(x > k for x in a) else []),
        goal(f"once (member X {S}), (X > {k} -> Y = high ; Y = low)",
             [answer(X=some[0], Y=Atom("high" if some[0] > k else "low"))]),
        goal(f"member X {A}, not (member X {B})", [answer(X=x) for x in a if x not in b]),
        goal(f"keysort {lit(pairs)} R", [answer(R=sorted(pairs, key=lambda p: p[1]))]),
        goal(f"pairs_keys_values {lit(pairs)} K V", [answer(K=[p[1] for p in pairs], V=[p[2] for p in pairs])]),
    ]
    lines = ["dbl X Y <- Y is X * 2.", "big K X <- X > K.", "add X A B <- B is A + X."]
    return {"main": "\n".join(lines)}, rng.sample(pool, 7), "library"


def evaluate(node, x):
    """Integer arithmetic as Infera defines it: unbounded, with floored division."""
    if node == "X":
        return x
    if isinstance(node, int):
        return node
    op, *args = node
    vals = [evaluate(a, x) for a in args]
    if op == "+":
        return vals[0] + vals[1]
    if op == "-":
        return vals[0] - vals[1]
    if op == "*":
        return vals[0] * vals[1]
    if op in "/%":
        if vals[1] == 0:
            raise ZeroDivisionError
        return vals[0] // vals[1] if op == "/" else vals[0] % vals[1]
    if op == "^":
        return vals[0] ** vals[1]
    if op == "min":
        return min(vals)
    if op == "max":
        return max(vals)
    if op == "abs":
        return abs(vals[0])
    raise ValueError(op)


def expression(rng, depth):
    if depth == 0 or rng.randrange(4) == 0:
        return rng.choice(["X", "X", rng.randint(-20, 20), rng.randint(0, 3),
                           rng.choice([2 ** 62, 2 ** 63 - 1, 2 ** 64 + 1, 10 ** 30])])
    op = rng.choice(["+", "-", "*", "*", "/", "%", "^", "min", "max", "abs"])
    if op == "^":
        return [op, expression(rng, depth - 1), rng.randint(0, 5)]
    return [op, *(expression(rng, depth - 1) for _ in range(1 if op == "abs" else 2))]


def render_expression(node):
    if isinstance(node, int):
        return lit(node)
    if node == "X":
        return "X"
    op, *args = node
    parts = [render_expression(a) for a in args]
    if op in ("min", "max", "abs"):
        return "(" + " ".join([op, *parts]) + ")"
    return f"({parts[0]} {op} {parts[1]})"


def gen_arith(rng):
    """Random integer expressions, compiled in a clause and evaluated in a query."""
    tree = expression(rng, 4)
    text = render_expression(tree)
    lines = ["calc X Y <- Y is " + text + "."]
    goals = []
    for x in [rng.randint(-9, 9), rng.choice([0, 1, 2 ** 63, -(2 ** 63)])]:
        try:
            y = evaluate(tree, x)
        except ZeroDivisionError:
            goals.append(goal(f"calc {lit(x)} Y", [], fault=True))
            continue
        goals.append(goal(f"calc {lit(x)} Y", [answer(Y=y)]))
        goals.append(goal(f"X is {lit(x)}, Y is {text}, Y >= {lit(y)}, Y <= {lit(y)}", [answer(X=x, Y=y)]))
        goals.append(goal(f"calc {lit(x)} Y, Y < {lit(y)}", []))
    return {"main": "\n".join(lines)}, goals, "expression"


def gen_loops(rng):
    """Accumulator loops that the native compiler takes, pushed past 64 bits."""
    lines = [
        "fact 0 A A.",
        "fact N A F <- N > 0, B is A * N, M is N - 1, fact M B F.",
        "fib 0 A _ A.",
        "fib N A B F <- N > 0, C is A + B, M is N - 1, fib M B C F.",
        "gcd A 0 A.",
        "gcd A B G <- B > 0, C is A % B, gcd B C G.",
        "dsum 0 S S.",
        "dsum N A S <- N > 0, D is N % 10, B is A + D, M is N / 10, dsum M B S.",
        "steps 1 S S.",
        "steps N A S <- N > 1, R is N % 2, (R = 0 -> M is N / 2 ; M is 3 * N + 1), B is A + 1, steps M B S.",
        "pow _ 0 A A.",
        "pow B E A P <- E > 0, C is A * B, D is E - 1, pow B D C P.",
    ]
    if rng.random() < 0.5:
        lines.insert(0, "<- notable.")
    n, m = rng.randint(0, 40), rng.randint(0, 200)
    a, b = rng.randint(1, 10 ** 25), rng.randint(0, 10 ** 12)
    d = rng.choice([rng.randint(0, 10 ** 6), rng.randint(10 ** 18, 10 ** 40)])
    c = rng.randint(1, 60)
    base, exp = rng.randint(-9, 9), rng.randint(0, 80)
    fibs = [0, 1]
    for _ in range(m):
        fibs.append(fibs[-1] + fibs[-2])
    count, x = 0, c
    while x > 1:
        x, count = (x // 2 if x % 2 == 0 else 3 * x + 1), count + 1
    goals = [
        goal(f"fact {n} 1 F", [answer(F=math.factorial(n))]),
        goal(f"fib {m} 0 1 F", [answer(F=fibs[m])]),
        goal(f"gcd {a} {b} G", [answer(G=math.gcd(a, b))]),
        goal(f"dsum {d} 0 S", [answer(S=sum(map(int, str(d))))]),
        goal(f"steps {c} 0 S", [answer(S=count)]),
        goal(f"pow {lit(base)} {exp} 1 P", [answer(P=base ** exp)]),
        goal(f"fact {n} 1 F, fact {n} 1 G, F > G", []),
    ]
    return {"main": "\n".join(lines)}, goals, "loops"


def random_term(rng, depth, variables):
    kind = rng.randrange(7 if depth else 4)
    if kind == 0:
        return Atom(rng.choice("ab"))
    if kind == 1:
        return rng.randint(0, 1)
    if kind in (2, 3):
        return Var(rng.choice(variables))
    if kind == 4:
        return ("f", random_term(rng, depth - 1, variables))
    if kind == 5:
        return ("g", random_term(rng, depth - 1, variables), random_term(rng, depth - 1, variables))
    return [random_term(rng, depth - 1, variables) for _ in range(rng.randint(0, 2))]


def walk(term, subst):
    while isinstance(term, Var) and term in subst:
        term = subst[term]
    return term


def occurs(var, term, subst):
    term = walk(term, subst)
    if term == var and isinstance(term, Var):
        return True
    if isinstance(term, tuple):
        return any(occurs(var, t, subst) for t in term[1:])
    if isinstance(term, list):
        return any(occurs(var, t, subst) for t in term)
    return False


def unify(left, right, subst):
    """Unification with the occurs check. Returns False or extends `subst`."""
    left, right = walk(left, subst), walk(right, subst)
    if isinstance(left, Var) or isinstance(right, Var):
        if isinstance(left, Var) and isinstance(right, Var) and left == right:
            return True
        var, other = (left, right) if isinstance(left, Var) else (right, left)
        if occurs(var, other, subst):
            return False
        subst[var] = other
        return True
    if type(left) is not type(right):
        return False
    if isinstance(left, tuple):
        return (left[0] == right[0] and len(left) == len(right)
                and all(unify(x, y, subst) for x, y in zip(left[1:], right[1:])))
    if isinstance(left, list):
        return len(left) == len(right) and all(unify(x, y, subst) for x, y in zip(left, right))
    return left == right


def resolve(term, subst):
    term = walk(term, subst)
    if isinstance(term, tuple):
        return (term[0], *(resolve(t, subst) for t in term[1:]))
    if isinstance(term, list):
        return [resolve(t, subst) for t in term]
    return term


def order_key(term):
    """The standard order of ground terms: numbers, atoms, strings, compounds."""
    if isinstance(term, int):
        return (1, term)
    if isinstance(term, Atom):
        return (3, str(term))
    if isinstance(term, str):
        return (4, term)
    return (5, len(term) - 1, term[0], [order_key(t) for t in term[1:]])


def gen_terms(rng):
    """Unification with the occurs check, the term toolkit and the standard order."""
    variables = ["A", "B", "C", "D"]
    lines = ["fill : partial.", "fill [] _.",
             "fill [V | Vs] N <- (var V -> V = k N, M is N + 1 ; M = N), fill Vs M."]
    goals = []
    for _ in range(4):
        left, right = random_term(rng, 3, variables), random_term(rng, 3, variables)
        subst = {}
        text = f"{lit(left, True)} = {lit(right, True)}, fill [A, B, C, D] 0"
        if not unify(left, right, subst):
            goals.append(goal(text, []))
            continue
        count = 0
        for name in variables:
            if isinstance(walk(Var(name), subst), Var):
                subst[walk(Var(name), subst)] = ("k", count)
                count += 1
        goals.append(goal(text, [answer(**{v: resolve(Var(v), subst) for v in variables})]))
    ground = [resolve(random_term(rng, 2, variables), {Var(v): Atom("c") for v in variables})
              for _ in range(5)]
    ground = [t for t in ground if not isinstance(t, list) and "[" not in show(t)] + [Atom("b"), 7, "b", ("f", 2)]
    goals.append(goal(f"msort {lit(ground)} R", [answer(R=sorted(ground, key=order_key))]))
    x, y = ground[0], ground[-1]
    relation = "lt" if order_key(x) < order_key(y) else "gt" if order_key(x) > order_key(y) else "eq"
    goals.append(goal(f"compare O {lit(x, True)} {lit(y, True)}", [answer(O=Atom(relation))]))
    compound = ("g", ground[1], ("f", ground[2]))
    goals.append(goal(f"functor {lit(compound, True)} N A, arg 2 {lit(compound, True)} X, univ {lit(compound, True)} L",
                      [answer(N=Atom("g"), A=2, X=compound[2], L=[Atom("g"), *compound[1:]])]))
    goals.append(goal(f"univ T {lit([Atom('h'), *ground[:2]])}", [answer(T=("h", *ground[:2]))]))
    return {"main": "\n".join(lines)}, goals, "terms"


def gen_modules(rng):
    """Namespaces, aliases, names passed as arguments and library isolation."""
    vals = {m: [rng.randint(0, 9) for _ in range(rng.randint(1, 3))] for m in ("m1", "m2", "main")}
    bump = {m: rng.randint(1, 9) for m in ("m1", "m2", "main")}
    files = {}
    for m in ("m1", "m2"):
        files[m] = "\n".join([f"val {v}." for v in vals[m]] + [
            "twice X Y <- val X, Y is X * 2.",
            f"bump X Y <- Y is X + {bump[m]}.",
            "each L R <- maplist bump L R.",
            "join A B R <- append A B R.",
        ])
    order = rng.sample(["m1", "m2"], 2)
    files["main"] = "\n".join([f'<- import "./{m}".' for m in order] + [f"val {v}." for v in vals["main"]] + [
        "v <- alias m2.val.",
        f"bump X Y <- Y is X + {bump['main']}.",
        "append _ _ hijacked.",
        "each L R <- maplist bump L R.",
        "aliased X <- v X.",
    ])
    xs = [rng.randint(0, 9) for _ in range(rng.randint(1, 3))]
    goals = [
        goal("m1.val X", [answer(X=v) for v in vals["m1"]]),
        goal("aliased X", [answer(X=v) for v in vals["m2"]]),
        # A goal on the command line reads the file's aliases as the file does.
        goal("v X", [answer(X=v) for v in vals["m2"]]),
        goal(f"findall X (v X) L", [answer(L=vals["m2"])]),
        goal("val X", [answer(X=v) for v in vals["main"]]),
        goal("m2.twice X Y", [answer(X=v, Y=2 * v) for v in vals["m2"]]),
        goal(f"m1.each {lit(xs)} R", [answer(R=[x + bump["m1"] for x in xs])]),
        goal(f"each {lit(xs)} R", [answer(R=[x + bump["main"] for x in xs])]),
        goal(f"maplist m2.bump {lit(xs)} R", [answer(R=[x + bump["m2"] for x in xs])]),
        goal(f"m1.join {lit(xs)} [0] R", [answer(R=xs + [0])]),
        goal(f"append {lit(xs)} [0] R", [answer(R=Atom("hijacked"))]),
        goal(f"list.append {lit(xs)} [0] R, reverse R S", [answer(R=xs + [0], S=[0] + xs[::-1])]),
    ]
    return files, goals, "modules"


def gen_delay(rng):
    """Disequalities and frozen tests posted before, between and after the choices."""
    names = ["A", "B", "C"]
    domains = {n: sorted(rng.sample(range(4), rng.randint(1, 3))) for n in names}
    checks, items = [], [("member", n) for n in names]
    for _ in range(rng.randint(1, 4)):
        kind = rng.choice(["vars", "const", "freeze"])
        if kind == "vars":
            x, y = rng.sample(names, 2)
            items.append(f"{x} != {y}")
            checks.append(lambda env, x=x, y=y: env[x] != env[y])
        elif kind == "const":
            x, k = rng.choice(names), rng.randrange(4)
            items.append(f"{x} != {k}")
            checks.append(lambda env, x=x, k=k: env[x] != k)
        else:
            x, k = rng.choice(names), rng.randrange(3)
            items.append(f"coroutine.freeze {x} ({x} > {k})")
            checks.append(lambda env, x=x, k=k: env[x] > k)
    rng.shuffle(items)
    order = [item[1] for item in items if isinstance(item, tuple)]
    text = ", ".join(f"member {i[1]} {lit(domains[i[1]])}" if isinstance(i, tuple) else i for i in items)
    answers = []
    for values in itertools.product(*(domains[n] for n in order)):
        env = dict(zip(order, values))
        if all(check(env) for check in checks):
            answers.append(answer(**env))
    return {"main": '<- import "std/coroutine".\nunit.'}, [goal(text, answers)], "delay"


def gen_grammar(rng):
    """A grammar for nested lists read and written, and an ambiguous one counted."""
    def tree(depth):
        if depth == 0 or rng.randrange(3) == 0:
            return ("num", rng.randint(0, 120))
        return ("lst", [tree(depth - 1) for _ in range(rng.randint(0, 3))])

    def text(node):
        return str(node[1]) if node[0] == "num" else "[" + ",".join(text(t) for t in node[1]) + "]"
    lines = [
        '<- import "std/dcg".',
        "val : partial.", "items : partial.", "more : partial.",
        "out : partial.", "outs : partial.", "rest : partial.", "s : notable.", "s : partial.",
        "val (num N) -> dcg.integer N.",
        'val (lst Xs) -> "[", items Xs, "]".',
        "items [] -> [].",
        "items [X | Xs] -> val X, more Xs.",
        "more [] -> [].",
        'more [X | Xs] -> ",", val X, more Xs.',
        "out (num N) -> wr N.",
        'out (lst Xs) -> "[", outs Xs, "]".',
        "outs [] -> [].",
        "outs [X | Xs] -> out X, rest Xs.",
        "rest [] -> [].",
        'rest [X | Xs] -> ",", out X, rest Xs.',
        "s -> [].", 's -> "a", s.', 's -> "a", "a", s.',
    ]
    value = ("lst", [tree(2) for _ in range(rng.randint(0, 3))])
    source = text(value)
    broken = source[:-1] if rng.random() < 0.5 else source.replace("]", "", 1)
    n = rng.randint(0, 9)
    ways = [1, 1]
    for _ in range(n):
        ways.append(ways[-1] + ways[-2])
    goals = [
        goal(f"phrase (val V) {json.dumps(source)}", [answer(V=value)]),
        goal(f"phrase (val V) {json.dumps(broken)}", []),
        goal(f"text (out {lit(value, True)}) S", [answer(S=source)]),
        goal(f"text (out {lit(value, True)}) S, text (val V) S", [answer(S=source, V=value)]),
        goal(f"aggregate_all count (phrase s {json.dumps('a' * n)}) N", [answer(N=ways[n])]),
    ]
    return {"main": "\n".join(lines)}, goals, "grammar"


def gen_csp(rng):
    """Several integer constraints at once, labeled and bound by hand."""
    names = ["X", "Y", "Z"]
    size = rng.randint(2, 4)
    posts, checks = [], []
    for _ in range(rng.randint(1, 4)):
        kind = rng.choice(["linear", "linear", "differ", "all", "sum", "element"])
        if kind == "linear":
            x, y = rng.sample(names, 2)
            a, b, c = rng.randint(1, 3), rng.choice([-2, -1, 1, 2]), rng.randint(-3, 6)
            op, test = rng.choice([("#=", lambda l, r: l == r), ("#!=", lambda l, r: l != r),
                                   ("#<", lambda l, r: l < r), ("#>=", lambda l, r: l >= r),
                                   ("#<=", lambda l, r: l <= r), ("#>", lambda l, r: l > r)])
            term = f"{a} * {x} + {b} * {y}" if b > 0 else f"{a} * {x} - {-b} * {y}"
            posts.append(f"{term} {op} {lit(c)}")
            checks.append(lambda e, x=x, y=y, a=a, b=b, c=c, test=test: test(a * e[x] + b * e[y], c))
        elif kind == "differ":
            x, y = rng.sample(names, 2)
            k = rng.randint(0, 2)
            posts.append(f"{x} #!= {y} + {k}")
            checks.append(lambda e, x=x, y=y, k=k: e[x] != e[y] + k)
        elif kind == "all":
            posts.append("all_different [X, Y, Z]")
            checks.append(lambda e: len({e["X"], e["Y"], e["Z"]}) == 3)
        elif kind == "sum":
            total = rng.randint(0, 3 * size)
            posts.append(f"clpz.sum [X, Y, Z] {total}")
            checks.append(lambda e, total=total: e["X"] + e["Y"] + e["Z"] == total)
        else:
            table = [rng.randint(0, size) for _ in range(3)]
            x, y = rng.sample(names, 2)
            posts.append(f"clpz.element {x} {lit(table)} {y}")
            checks.append(lambda e, x=x, y=y, table=table: 1 <= e[x] <= 3 and table[e[x] - 1] == e[y])
    solutions = [dict(zip(names, values)) for values in itertools.product(range(size + 1), repeat=3)
                 if all(check(dict(zip(names, values))) for check in checks)]
    domain = f"[X, Y, Z] in 0 .. {size}"
    posted = ", ".join(posts)
    values = lit(list(range(size + 1)))
    binds = ", ".join(f"member {n} {values}" for n in names)
    goals = [
        goal(f"{domain}, {posted}, label [X, Y, Z]", [answer(**s) for s in solutions], ordered=False),
        goal(f"{domain}, {posted}, {binds}", [answer(**s) for s in solutions]),
        goal(f"{domain}, {binds}, {posted}", [answer(**s) for s in solutions]),
        goal(f"aggregate_all count ({domain}, {posted}, label [X, Y, Z]) N", [answer(N=len(solutions))]),
    ]
    return {"main": '<- import "std/clpz".\nunit.'}, goals, "constraints"


def gen_dynamic(rng):
    """Asserted and retracted facts, with a failed branch that must be undone."""
    # A dynamic predicate starts empty: clauses for it in the file are a separate, known problem.
    state, steps = [], []
    lines = ["f : dynamic.", "del : unsafe.", "del K <- retract (f K), !.", "del _.", "run : unsafe."]
    for _ in range(rng.randint(2, 6)):
        kind, k = rng.choice(["add", "add", "del", "undo", "count"]), rng.randint(0, 4)
        if kind == "add":
            steps.append(f"assert (f {k})")
            state.append(k)
        elif kind == "del":
            steps.append(f"del {k}")
            if k in state:
                state.remove(k)
        elif kind == "undo":
            steps.append(f"(assert (f {k}), del {state[0] if state else k}, fail ; assert (f {k + 5}))")
            state.append(k + 5)
        else:
            steps.append(f"aggregate_all count (f _) {len(state)}")
    lines.append("run L <- " + ", ".join(steps) + ", findall X (f X) L.")
    return {"main": "\n".join(lines)}, [goal("run L", [answer(L=state)])], "dynamic"


def gen_strings(rng):
    """Splitting, joining, trimming and characters against Python's string methods."""
    def word():
        return "".join(rng.choice("ab ") for _ in range(rng.randint(0, 3)))
    parts = [word() for _ in range(rng.randint(1, 4))]
    text = ",".join(parts)
    padded = " " * rng.randint(0, 2) + word() + "x" + word() + " " * rng.randint(0, 2)
    goals = [
        goal(f"str.split {lit(text)} \",\" P", [answer(P=text.split(","))]),
        goal(f"str.join {lit(parts)} \"-\" J", [answer(J="-".join(parts))]),
        goal(f"str.split {lit(text)} \",\" P, str.join P \",\" J", [answer(P=text.split(","), J=text)]),
        goal(f"str.trim {lit(padded)} T", [answer(T=padded.strip(" "))]),
        goal(f"str_chars {lit(padded)} Cs, length Cs N, str_chars S Cs", [dict(
            Cs="[" + ", ".join("'" + c + "'" for c in padded) + "]", N=str(len(padded)), S=show(padded))]),
    ]
    return {"main": '<- import "std/str".\nunit.'}, goals, "strings"


def gen_assoc(rng):
    """Association lists against a dictionary."""
    keys = [Atom(c) for c in "abcde"]
    model, steps, previous = {}, ["assoc.empty_assoc M0"], "M0"
    for n in range(1, rng.randint(2, 7)):
        key, value = rng.choice(keys), rng.randint(0, 9)
        steps.append(f"assoc.put_assoc {key} {previous} {value} M{n}")
        model[key], previous = value, f"M{n}"
    probe = rng.choice(keys)
    pairs = [("pair", k, model[k]) for k in sorted(model)]
    chain = ", ".join(steps)
    goals = [
        goal(f"look {probe} V", [answer(V=model[probe])] if probe in model else []),
        goal("listing L K V", [answer(L=pairs, K=sorted(model), V=[model[k] for k in sorted(model)])]),
        goal(f"from_list {lit(pairs[::-1])} L", [answer(L=pairs)]),
    ]
    lines = ['<- import "std/assoc".',
             f"built {previous} <- {chain}.",
             "look K V <- built M, assoc.get_assoc K M V.",
             "listing L K V <- built M, assoc.assoc_to_list M L, assoc.assoc_to_keys M K, assoc.assoc_to_values M V.",
             "from_list Ps L <- assoc.list_to_assoc Ps M, assoc.assoc_to_list M L."]
    return {"main": "\n".join(lines)}, goals, "assoc"


def gen_format(rng):
    """Text grammars as pure functions: writers, padding and format directives."""
    def value():
        return rng.choice([rng.randint(-99, 99999), Atom(rng.choice(["ab", "c", "long_atom"])),
                           "".join(rng.choice("xy ") for _ in range(rng.randint(0, 4))),
                           ("f", rng.randint(0, 9), "q"), [rng.randint(0, 9), Atom("a")]])

    def display(term):
        return term if isinstance(term, str) and not isinstance(term, (Atom, Var)) else show(term)
    left, right = rng.randint(0, 8), rng.randint(0, 8)
    lines = [f'row A B C -> padl A {left}, "|", padr B {right}, "|", wr C, nl.',
             'line W D S A -> fmt "~w=~d ~s/~a~n" [W, D, S, A], sp, "end".',
             "rows : partial.", "rows [] -> [].", "rows [X | Xs] -> wr X, sp, rows Xs."]
    a, b, c, w = value(), value(), value(), value()
    d, text, atom = rng.randint(-50, 50), "".join(rng.choice("xy ") for _ in range(3)), Atom(rng.choice(["ab", "c"]))
    items = [value() for _ in range(rng.randint(0, 3))]
    goals = [
        goal(f"text (row {lit(a, True)} {lit(b, True)} {lit(c, True)}) S",
             [answer(S=display(a).rjust(left) + "|" + display(b).ljust(right) + "|" + display(c) + "\n")]),
        goal(f"text (line {lit(w, True)} {d} {lit(text)} {atom}) S",
             [answer(S=f"{display(w)}={d} {text}/{atom}\n end")]),
        goal(f"text (rows {lit(items)}) S", [answer(S="".join(display(x) + " " for x in items))]),
    ]
    return {"main": "\n".join(lines)}, goals, "format"


FAMILIES = {
    "graph": gen_graph, "dag": gen_dag, "wfs": gen_wfs, "game": gen_game, "lists": gen_lists,
    "arith": gen_arith, "loops": gen_loops, "terms": gen_terms, "modules": gen_modules,
    "delay": gen_delay, "grammar": gen_grammar, "csp": gen_csp, "dynamic": gen_dynamic,
    "strings": gen_strings, "assoc": gen_assoc, "format": gen_format,
}
# Families whose inline queries the parity tool can also compare with the reference interpreter.
REFERENCE = {"graph", "dag", "lists", "arith", "loops", "grammar", "dynamic"}


# ---------------------------------------------------------------- checking

class Mismatch(Exception):
    def __init__(self, mode, kind, goal_text, detail):
        self.record = dict(mode=mode, kind=kind, goal=goal_text, detail=detail)
        super().__init__(mode, kind, goal_text)


def invoke(cmd, env, mode, goal_text, cwd=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=20, cwd=cwd)
    except subprocess.TimeoutExpired as exc:
        raise Mismatch(mode, "timeout", goal_text, " ".join(map(str, cmd[1:]))) from exc


def compare(expected, observed, status):
    """Why an observed query result differs from the expectation, or None."""
    if observed.get("limited") or observed.get("incomplete"):
        return "the search was limited or incomplete"
    answers = observed.get("answers", [])
    if any(a.get("constraints") for a in answers):
        return "an answer carries a residual constraint"
    if expected["fault"]:
        if not observed.get("errors") or status != 2:
            return "expected a fault with exit status 2"
        return None
    if observed.get("errors"):
        return "unexpected fault"
    got = [(a["bindings"], a["undefined"]) for a in answers]
    want = list(zip(expected["answers"], expected["undefined"]))
    if not expected["ordered"]:
        def key(item):
            return json.dumps(item, sort_keys=True)
        got, want = sorted(got, key=key), sorted(want, key=key)
    if got != want:
        return "answers differ"
    defined = [flag for flag in expected["undefined"] if not flag]
    if status != (0 if defined else 1):
        return "exit status does not match the answers"
    return None


def run_case(case, args, work):
    files, goals = case["files"], case["goals"]
    for name, source in files.items():
        text = source + "\n"
        if name == "main" and case["family"] in REFERENCE:
            text += "".join(f"> {g['goal']}?\n" for g in goals if not g["fault"])
        (work / f"{name}.infera").write_text(text)
    main = work / "main.infera"
    checked = subprocess.run([args.compiler, "check", str(main)], capture_output=True, text=True, timeout=60)
    if checked.returncode:
        raise Mismatch("check", "rejected", "", checked.stderr + checked.stdout)
    for mode, stream, jit in MODES:
        env = jit_env(jit, INFERA_CORE_STREAM=stream)
        for expected in goals:
            result = invoke([args.compiler, "query", "--json", str(main), expected["goal"]], env, mode,
                            expected["goal"])
            try:
                observed, = json.loads(result.stdout)["queries"]
            except (KeyError, ValueError) as exc:
                raise Mismatch(mode, "json", expected["goal"], result.stdout + result.stderr) from exc
            reason = compare(expected, observed, result.returncode)
            if reason:
                raise Mismatch(mode, reason, expected["goal"],
                               dict(expected=expected, observed=observed, status=result.returncode,
                                    stderr=result.stderr[-2000:]))
    if args.parity and case["family"] in REFERENCE:
        wanted = sum(1 for g in goals if not g["fault"])
        parity = invoke([args.parity, "parity", str(main)], dict(os.environ), "reference", "")
        if parity.returncode or parity.stdout.count("  ok  ") != wanted:
            raise Mismatch("reference", "parity", "", parity.stdout[-4000:] + parity.stderr[-2000:])


def build(family, seed):
    rng = random.Random(f"{family}:{seed}")
    files, goals, variant = FAMILIES[family](rng)
    return dict(family=family, seed=seed, variant=variant, files=files, goals=goals)


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--compiler", required=True)
    p.add_argument("--parity", help="bench:core-engine, to compare with the reference interpreter")
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--count", type=int, default=4, help="seeds per family")
    p.add_argument("--family", action="append", choices=sorted(FAMILIES))
    p.add_argument("--output", type=Path, default=Path("dist-newstyle/generated/breadth"))
    args = p.parse_args()
    args.compiler = str(Path(args.compiler).resolve())
    if args.parity:
        args.parity = str(Path(args.parity).resolve())
    families = args.family or list(FAMILIES)
    summary = dict(seed=args.seed, count=args.count, cases=0, goals=0, families=Counter(), variants=Counter(),
                   outcomes=Counter(), failures=[], modes=["reference"] * bool(args.parity) + [m[0] for m in MODES])
    for family in families:
        for seed in range(args.seed, args.seed + args.count):
            case = build(family, seed)
            summary["cases"] += 1
            summary["goals"] += len(case["goals"])
            summary["families"][family] += 1
            summary["variants"][case["variant"]] += 1
            for g in case["goals"]:
                summary["outcomes"]["fault" if g["fault"] else "undefined" if any(g["undefined"]) else
                                    "answers" if g["answers"] else "no answer"] += 1
            with tempfile.TemporaryDirectory() as root:
                try:
                    run_case(case, args, Path(root))
                except Mismatch as failure:
                    folder = args.output / f"{family}-{seed}"
                    folder.mkdir(parents=True, exist_ok=True)
                    for name, source in case["files"].items():
                        (folder / f"{name}.infera").write_text(source + "\n")
                    (folder / "case.json").write_text(json.dumps(dict(case, failure=failure.record), indent=2) + "\n")
                    summary["failures"].append(dict(family=family, seed=seed, **{
                        k: failure.record[k] for k in ("mode", "kind", "goal")}))
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary))
    raise SystemExit(1 if summary["failures"] else 0)


if __name__ == "__main__":
    main()
