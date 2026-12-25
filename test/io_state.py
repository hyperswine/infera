"""What an io loop carries is what the same steps make of it in one search.

The runtime searches for each pure goal by itself and hands values from one
search to the next: some by address, some as copies, some with constraints. A
program must not see any of that. So each random program here runs twice. One
loop has effects between its steps, and one is a predicate that takes the same
steps in a single search. Both have to print the same.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import tempfile

from native_mode import jit_env

# A step takes the turn's number and a value to the next value, and says
# something about it that has no unbound variable.
LIBRARY = """<- notable.
<- import "std/assoc".
<- import "std/dcg".
<- import "std/str".
<- import "std/coroutine".
line X -> wr X, "\\n".
lines [] -> [].
lines [X | Xs] -> line X, lines Xs.
keep : io.
keep X Y -> { Y = X }.
later : io.
later X Y -> now _, { X = Y }, now _.
never : io.
never nothing -> [].
twice X (p X X).
agree : io.
agree X X same -> [].
agree X Y different -> { X != Y }.

join [] Ys Ys.
join [X | Xs] Ys [X | Zs] <- join Xs Ys Zs.
turn Xs Ys <- turn Xs [] Ys.
turn [] Ys Ys.
turn [X | Xs] Ys Zs <- turn Xs [X | Ys] Zs.
size [] 0.
size [_ | Xs] N <- size Xs M, N is M + 1.
nth 0 [X | _] X.
nth N [_ | Xs] X <- N > 0, M is N - 1, nth M Xs X.
total : det (list int: <=) (int: =>).
total [] 0.
total [X | Xs] S <- total Xs T, S is X + T.
grown 0 leaf.
grown N (node T N T) <- N > 0, M is N - 1, grown M T.
nodes leaf 0.
nodes (node A _ B) N <- nodes A X, nodes B Y, N is X + Y + 1.

table_start N M <- assoc.empty_assoc E, filled N E M.
filled 0 M M.
filled N M R <- N > 0, assoc.put_assoc N M (at N "start") M1, K is N - 1, filled K M1 R.
table_put I M N I <- K is I * 7 % 50, assoc.put_assoc K M (at I "text") N.
table_big I M N I <- V is 2 ^ 70 + I, F is I + 0.5, assoc.put_assoc I M [V, F, 'c'] N.
table_get I M M V <- K is I * 3 % 60, (assoc.get_assoc K M W -> V = W ; V = none).
table_new I M N new <- not (assoc.get_assoc I M _), assoc.put_assoc I M I N.
table_new I M M old <- assoc.get_assoc I M _, true.
table_keys _ M M N <- assoc.assoc_to_keys M Ks, size Ks N.
table_read _ M M (read S T) <- assoc.assoc_to_values M Vs, read Vs 0 S "" T.
read [] S S T T.
read [V | Vs] S R T U <- read_one V S S1 T T1, read Vs S1 R T1 U.
read_one X S R T U <-
  (X = at _ A -> R = S, str_concat A "!" U
  ; X = [V, F, _] -> R is V - 2 ^ 70 + S + F, U = T
  ; R = S, U = T).

list_start N Xs <- numlist 1 N Xs.
list_push I Xs [I | Xs] I.
list_put I Xs Ys I <- join Xs [I] Ys.
list_turn _ Xs Ys turned <- turn Xs Ys.
list_drop _ Xs Ys N <- size Xs N, (N > 20 -> Xs = [_ | Ys] ; Ys = Xs).
list_nth I Xs Xs V <- K is I % 30, (nth K Xs W -> V = W ; V = none).
list_total _ Xs Xs S <- total Xs S.
list_find I Xs Xs R <- (member I Xs -> R = in ; R = out).
list_copy _ Xs Ys N <- findall X (member X Xs) Ys, size Ys N.
list_call I Xs Xs N <- P = holds Xs, call P I N.
holds Xs I (n N I) <- size Xs N.
list_churn I Xs Xs S <- (7 is I % 10 -> numlist 1 120000 Ys ; numlist 1 200 Ys), sum_list Ys S.

record_start N (record 0 Xs none) <- numlist 1 N Xs.
record_push I (record N Xs K) (record M [I | Xs] K) M <- M is N + 1.
record_name I (record N Xs _) (record N Xs (name I "new")) I.
record_wrap I (record N Xs K) (record N Xs L) I <- (0 is I % 3 -> L = none ; L = [K, K]).
record_open _ (record N Xs _) (record N Xs _) open.
record_read _ R R (pair N L) <- R = record N Xs _, size Xs L.

text_start N T <- (N < 100 -> T = "" ; numlist 1 N Xs, maplist letter Xs Cs, str_chars T Cs).
letter _ 'x'.
text_add _ T U added <- str_concat T "ab\\n" U.
text_size _ T T N <- str_chars T Cs, size Cs N.

open_start N [_, X, X | Xs] <- numlist 1 N Xs.
open_push I Xs [I, _ | Xs] I.
open_share I Xs [f X X I | Xs] I.
open_bind I Xs Xs R <- (hole Xs X -> X = I, R = bound ; R = full).
open_size _ Xs Xs N <- size Xs N.
hole [X | _] X <- var X, !.
hole [f X _ _ | _] X <- var X, !.
hole [_ | Xs] X <- hole Xs X.
hole : unsafe.
open_bind : unsafe.

tree_start N T <- (N < 100 -> grown 4 T ; grown 9 T).
tree_grow I _ T N <- N is I % 7, grown N T.
tree_node I T (node T I leaf) I.
tree_size _ T T N <- nodes T N.
tree_half _ T A R <- (T = node A _ _ -> R = half ; A = T, R = leaf).

queue_start N (queue Xs []) <- numlist 1 N Xs.
queue_in I (queue Xs Ys) (queue Xs [I | Ys]) I.
queue_out _ (queue [X | Xs] Ys) (queue Xs Ys) X.
queue_out _ (queue [] Ys) (queue Xs []) turned <- turn Ys Xs.

facts_start _ 0.
facts_add I N M I <- M is N + 1, assert (fact I (value N [I, N])).
facts_take _ N N V <- (retract (fact K V1) -> V = K - V1 ; V = none).
facts_all _ N N L <- findall K (fact K _) Ks, size Ks L.
facts_add : unsafe.
facts_take : unsafe.
fact : dynamic.

domain_start _ (domain X Y) <- X in 1..200, Y in 1..200, X #< Y.
domain_not I D D I <- D = domain X _, X #!= I.
domain_above I D D I <- D = domain X Y, X + Y #> I.

# Goals that mention the variables in another order than they were made in.
knot_start _ (knot A B C).
knot_tie I K K I <- K = knot A B C, C in 1..900, A in 2..800, B in 3..700, A #!= I.
knot_turn _ (knot A B C) (knot C A B) turned.
knot_new I (knot A B _) (knot B C A) I <- C in 5..600, C #!= A.
knot_read _ K K (read X Y Z) <- K = knot A B C, range C Z, range A X, range B Y.
range X R <- (get_attr X clpz D -> R = D ; nonvar X -> R = X ; R = none).

ice_start N Xs <- numlist 1 N Xs.
ice_hold I Xs [ice X Y | Xs] I <- coroutine.freeze X (Y is X * 2).
ice_melt I Xs Xs R <- (frozen Xs X Y -> X = I, R = Y ; R = none).
ice_size _ Xs Xs N <- size Xs N.
frozen [ice X Y | _] X Y <- var X, !.
frozen [_ | Xs] X Y <- frozen Xs X Y.
frozen : unsafe.
ice_melt : unsafe.
"""
KINDS = {}
for kind, step in re.findall(r"^([a-z]+)_([a-z]+) ", LIBRARY, re.M):
    if step == "start":
        KINDS[kind] = []
    elif kind in KINDS and step not in KINDS[kind]:
        KINDS[kind].append(step)


class Program:
    """The same turns twice: `effects` with effects between them, `pure`."""

    def __init__(self, seed):
        self.random = random.Random(seed)
        self.names = 0
        choose = self.random.choice
        self.kinds = [choose(sorted(KINDS)) for _ in range(self.random.randint(1, 4))]
        turns = choose([10, 25, 60, 150])
        start = ["S%d" % k for k in range(len(self.kinds))]
        end = ["E%d" % k for k in range(len(self.kinds))]
        # Values that are copied, or handed on by address, or fill the store.
        begin = ", ".join("%s_start %d %s" % (kind, choose([3, 25, 25, 2000]), s) for kind, s in zip(self.kinds, start))
        ties = ["%s = knot X%s Y%s Z%s, [X%s, Y%s, Z%s] in 0..999, once (label [Z%s, X%s, Y%s])" % ((e,) * 10)
                for kind, e in zip(self.kinds, end) if kind == "knot"]
        finish = ", ".join(["true"] + ties + ["%s = domain X%s Y%s, once (label [X%s, Y%s])" % ((e,) + (e,) * 4)
                                       for kind, e in zip(self.kinds, end) if kind == "domain"])
        show = "".join(", say (line %s)" % e for e in end)
        clauses = 2 if self.random.random() < 0.3 else 1
        effects, pure, self.extra = [], [], []
        for number in range(clauses):
            mine = "I < %d" % turns + (", %d is I %% 2" % number if clauses == 2 else "")
            done, one, two = self.turn(start, end)
            effects.append("effects I %s -> { %s }, %s, effects J %s." % (
                " ".join(start + end), mine, ", ".join(one + ["{ J is I + 1 }"]), " ".join(done + end)))
            pure.append("pure I %s <- %s, %s, pure J %s." % (
                " ".join(start + end) + " Log", mine, ", ".join(two[0] + ["J is I + 1"]), " ".join(done + end) + " " + two[1]))
        both = " ".join(start + start)
        self.source = LIBRARY + "\n".join(
            ["main : io.", "effects : io.", "pure : unsafe.",
             'main ["effects"] -> { %s }, effects 0 %s, { %s }%s.' % (begin, " ".join(start + end), finish, show),
             'main ["pure"] -> { %s, pure 0 %s Log, %s }, say (lines Log)%s.' % (begin, " ".join(start + end), finish, show),
             "effects %d %s -> []." % (turns, both), "pure %d %s []." % (turns, both)] + effects + pure + self.extra) + "\n"

    def fresh(self):
        self.names += 1
        return "V%d" % self.names

    def refused(self, k, step):
        """An io predicate that takes this step in its second clause."""
        name = "refused%d" % len(self.extra)
        first = "%s_%s" % (self.kinds[k], self.random.choice(KINDS[self.kinds[k]]))
        self.extra.append("\n".join([
            "%s : io." % name,
            "%s I P W O -> { P = p V V, %s I V X _ }, never X, { W = X, O = refused }." % (name, first),
            "%s I P W O -> { P = p V X }, now _, { %s I X W O, V = X }." % (name, step)]))
        return name

    def turn(self, start, end):
        """What one turn leaves, its goals with effects, and those without."""
        now, one, two, log = list(start), [], [], "Log"
        for _ in range(self.random.randint(1, 5)):
            k = self.random.randrange(len(now))
            step = "%s_%s" % (self.kinds[k], self.random.choice(KINDS[self.kinds[k]]))
            new, seen, rest = self.fresh(), self.fresh(), self.fresh()
            goal = "%s I %s %s %s" % (step, now[k], new, seen)
            two += [goal, "%s = [%s | %s]" % (log, seen, rest)]
            log = rest
            other = self.fresh()
            call = self.random.choice(["keep", "later"])
            one += self.random.choices([
                ["{ %s }" % goal],
                ["({ %s } -> now _ ; halt 3)" % goal],
                # The step gets its value, or gives it, through an io call.
                ["%s %s %s" % (call, now[k], other), "{ %s I %s %s %s }" % (step, other, new, seen)],
                ["{ %s I %s %s %s }" % (step, now[k], other, seen), "%s %s %s" % (call, other, new)],
                # An io clause is given up after its first answer. The next
                # one has another value in the variable with the same number.
                ["{ twice %s %s }" % (now[k], other), "%s I %s %s %s" % (self.refused(k, step), other, new, seen)],
                # The first answer is not good enough for the next goal.
                ["{ member %s [none, I], %s }" % (other, goal), "{ %s = I }" % other],
            ], [5, 1, 1, 1, 2, 1])[0]
            one.append("say (line %s)" % seen)
            now[k] = new
            if self.kinds[k] not in ("domain", "knot", "ice") and self.random.random() < 0.15:
                # An io clause compares the value with a copy.
                copy, says, more = self.fresh(), self.fresh(), self.fresh()
                a, b, answer = self.random.choice([("a", "a", "same"), ("a", "b", "different")])
                one += ["{ findall C%s (C%s = %s) [%s] }" % (copy, copy, new, copy),
                        "agree (p %s %s) (p %s %s) %s" % (new, a, copy, b, says), "say (line %s)" % says]
                two.append("%s = [%s | %s]" % (log, answer, more))
                log = more
        return now, one, (two, log)


def canonical(text):
    """Unbound variables by the order in which a line first has them."""
    lines = []
    for line in text.split("\n"):
        names = {}
        lines.append(re.sub(r"_G\d+", lambda found: names.setdefault(found.group(), "_%d" % len(names)), line))
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--count", type=int, default=120)
    args = parser.parse_args()
    binary = str(args.binary.resolve())

    def check(seed):
        program = Program(seed)
        path = Path(tmp) / ("p%d.infera" % seed)
        path.write_text(program.source)
        env = jit_env(seed % 3 and 1)
        seen = []
        for how in ("pure", "effects"):
            try:
                result = subprocess.run([binary, "run", str(path), how], env=env, stdin=subprocess.DEVNULL,
                                        capture_output=True, text=True, timeout=30)
                seen.append((result.returncode, canonical(result.stdout), result.stderr.strip()[-600:]))
            except subprocess.TimeoutExpired:
                seen.append((None, [], "still running after 30 s"))
        good = seen[0] == seen[1] and seen[0][0] == 0
        return seed, program, None if good else seen

    failures, coverage = 0, Counter()
    with tempfile.TemporaryDirectory(prefix="infera-io-state-") as tmp:
        with ThreadPoolExecutor(4) as pool:
            for seed, program, seen in pool.map(check, range(args.seed, args.seed + args.count)):
                coverage.update(set(program.kinds))
                if seen is None:
                    continue
                failures += 1
                pure, effects = seen
                at = next((k for k, (a, b) in enumerate(zip(pure[1], effects[1])) if a != b), None)
                print("seed %d: exit %s and %s" % (seed, pure[0], effects[0]))
                if at is not None:
                    print("  line %d\n    one search:   %s\n    with effects: %s" % (
                        at + 1, pure[1][at][:300], effects[1][at][:300]))
                print("  " + (pure[2] or effects[2] or "").replace("\n", "\n  "))
                print(program.source[len(LIBRARY):])
    print(json.dumps({"seed": args.seed, "count": args.count, "failures": failures, "coverage": dict(sorted(coverage.items()))}))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
