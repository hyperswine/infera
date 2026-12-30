#!/usr/bin/env python3
"""Goals of io clauses, which the loop judges once and then runs many times.

Intent: the io loop works out once, for each goal written in a clause,
whether it can change the world and what running it takes: an effect, a
call of an io predicate with its clauses, a conjunction, a conditional, or a
goal for a search. These programs pin what a user sees of that: which arm of
a conditional runs, which clause a call enters, where a pure goal with a
variable in it is searched, and the faults for a failure after an effect.
Each one pins its output, its exit status and the start of the fault.

The checker refuses a variable or a `call` where an io goal goes, so those
goals reach the loop only from the REPL's `:do`; they are not covered here.

    python3 test/io_goals.py BIN            check against the pinned results
    python3 test/io_goals.py BIN --show     print what BIN gives instead
"""
import os
import subprocess
import sys
import tempfile

CASES = [
    ("pure goal in a variable", r"""main _ -> { G = member X [3], call G }, say (fmt "~w\n" [X]).""", '3\n', 0, ''),
    ("pure goal that leaves a choice", r"""main _ -> { G = member X [1,2,3] }, { call G }, say (fmt "~w\n" [X]).""", '', 2, "Fault: I can't backtrack across an effect"),
    ("condition in a variable", r"""main _ -> { C = (1 < 2) }, ( { C } -> say "yes" ; say "no" ), say "\n".""", 'yes\n', 0, ''),
    ("condition that fails", r"""main _ -> { C = (2 < 1) }, ( { C } -> say "yes" ; say "no" ), say "\n".""", 'no\n', 0, ''),
    ("condition without an else", r"""main _ -> ( { 1 < 2 } -> say "then" ), say "\n".""", 'then\n', 0, ''),
    ("failed condition without an else", r"""main _ -> say "before", ( { 2 < 1 } -> say "then" ), say "\n".""", 'before', 2, 'Fault: This `io` grammar failed after an effect'),
    ("failure after an effect", r"""main _ -> say "before", ( { fail } -> [] ; { fail } ), say "after".""", 'before', 2, 'Fault: This `io` grammar failed after an effect'),
    ("io calls in both arms", r"""main _ -> pick 1, pick 2, pick 7, say "\n".
pick : io.
pick N -> ( { N == 1 } -> one ; ( { N == 2 } -> two ; many N ) ).
one : io.
one -> say "one ".
two : io.
two -> say "two ".
many : io.
many N -> say (fmt "~w " [N]).""", 'one two 7 \n', 0, ''),
    ("clause chosen by its head", r"""main _ -> pick 1, pick 2, pick 7, pick [a], pick [], say "\n".
pick : io.
pick 1 -> say "one ".
pick 2 -> say "two ".
pick [] -> say "empty ".
pick [_ | _] -> say "list ".
pick _ -> say "other ".""", 'one two other list empty \n', 0, ''),
    ("loop with a condition and a tail call", r"""main _ -> loop 0, say "\n", loop 3, say "\n".
loop : io.
loop 5 -> say "five".
loop N -> { N < 5, M is N + 1 }, ( { M == 2 } -> say "two " ; [] ), loop M.""", 'two five\nfive\n', 0, ''),
    ("no clause matches", r"""main _ -> say "before", pick 3, say "after".
pick : io.
pick 1 -> say "one".""", 'before', 2, 'Fault: This `io` grammar failed after an effect'),
    ("goals after a nested block", r"""main _ -> ( { X = 1 } -> ( { X == 1 } -> say "a", say "b" ; say "c" ), say "d" ; say "e" ), say "f\n".""", 'abdf\n', 0, ''),
    ("collected answers between effects", r"""main _ -> { findall Y (member Y [1,2]) L }, say (fmt "~w\n" [L]).""", '[1, 2]\n', 0, ''),
]

def run(binary, folder, number, body):
    path = os.path.join(folder, f"case{number}.infera")
    with open(path, "w") as f:
        f.write("main : io.\n" + body + "\n")
    env = dict(os.environ, INFERA_PROOF_CACHE="0")
    done = subprocess.run([binary, "run", path], capture_output=True, text=True, timeout=60, env=env)
    return done.stdout, done.returncode, done.stderr


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    binary, show = sys.argv[1], "--show" in sys.argv[2:]
    failures = 0
    with tempfile.TemporaryDirectory() as folder:
        for number, (name, body, out, status, fault) in enumerate(CASES):
            got_out, got_status, got_err = run(binary, folder, number, body)
            first = got_err.splitlines()[0] if got_err else ""
            if show:
                print(f"{name}: {got_out!r} {got_status} {first[max(0, first.find('error')):][:120]!r}")
                continue
            wrong = []
            if out is not None and got_out != out:
                wrong.append(f"printed {got_out!r}, expected {out!r}")
            if got_status != status:
                wrong.append(f"exit status {got_status}, expected {status}")
            if not first.startswith(fault) or (not fault and first):
                wrong.append(f"stderr starts {first!r}, expected {fault!r}")
            if wrong:
                failures += 1
                print(f"FAIL {name}: " + "; ".join(wrong))
    if show:
        return
    print({"cases": len(CASES), "failures": failures})
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
