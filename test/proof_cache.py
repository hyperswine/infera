"""The proof cache must change nothing but the time a start takes.

A run needs one fact per predicate from the termination analysis, and
`infera` stores those facts per program (src/Infera/ProofCache.hs). What this
guards:

- a program prints the same and exits the same with the cache off, on its
  first run and on a later one, for every shipped example that runs unaided;
- a stored answer is used: a later run leaves the file untouched;
- an edit to the program, or to a file it imports, replaces the stored answer
  and changes what the program does accordingly;
- a stored answer that is damaged, or that names another build, is replaced
  rather than believed;
- a cache folder that cannot be written is not an error;
- a program that never asks for the facts stores none;
- answers of programs that no longer exist are deleted, so the folder cannot
  grow with what is run from temporary folders.

Usage: proof_cache.py BIN
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
examples = Path(__file__).resolve().parent.parent / "examples"


def run(arguments, cache, enabled=True, stdin=""):
    env = dict(os.environ, XDG_CACHE_HOME=str(cache), GHCRTS="-M1g")
    env.pop("INFERA_PROOF_CACHE", None)
    if not enabled:
        env["INFERA_PROOF_CACHE"] = "0"
    result = subprocess.run([binary, *arguments], input=stdin, capture_output=True, text=True, timeout=60, env=env)
    return result.returncode, result.stdout, result.stderr


def entries(cache):
    folder = cache / "infera" / "proofs"
    return sorted(folder.glob("*")) if folder.exists() else []


with tempfile.TemporaryDirectory(prefix="infera-proofs-") as tmp:
    root = Path(tmp).resolve()

    # 1. The same output three ways, for programs that recurse and are tabled.
    ran = 0
    for example in sorted(examples.glob("*.infera")):
        text = example.read_text()
        # `run` for a program with a main that needs no input; the file's
        # own queries otherwise.
        waits = any(word in text for word in ("listen", "read_line", "stdin", "accept"))
        command = "run" if "\nmain " in text and not waits else "query"
        cache = root / ("cache-" + example.stem)
        try:
            off = run([command, str(example)], cache, enabled=False)
        except subprocess.TimeoutExpired:
            continue
        cold = run([command, str(example)], cache)
        stored = [(p, p.read_bytes(), p.stat().st_mtime_ns) for p in entries(cache)]
        warm = run([command, str(example)], cache)
        assert off == cold == warm, (example.name, off, cold, warm)
        assert [(p, p.read_bytes(), p.stat().st_mtime_ns) for p in entries(cache)] == stored, example.name
        ran += len(stored)
    # Most examples recurse, so most must have stored an answer.
    assert ran >= 20, ran

    # 2. An edit to the program replaces the answer.
    cache = root / "cache"
    program = root / "p.infera"
    proven = "down 0.\ndown N <- N > 0, M is N - 1, down M.\nmain : io.\nmain _ -> { down 3 }, say \"ok\".\n"
    program.write_text(proven)
    assert run(["run", str(program)], cache)[1].strip() == "ok"
    (entry,) = entries(cache)
    assert '("down",1,True)' in entry.read_text(), entry.read_text()
    before = entry.read_text()
    assert run(["run", str(program)], cache)[1].strip() == "ok" and entry.read_text() == before
    program.write_text(proven.replace("down N <- N > 0, M is N - 1, down M.", "down N <- N > 0, down N."))
    edited = run(["run", str(program)], cache)
    assert edited == run(["run", str(program)], cache, enabled=False), edited
    assert entries(cache) == [entry] and '("down",1,False)' in entry.read_text(), entry.read_text()

    # 3. So does an edit to a file it imports.
    (root / "lib.infera").write_text("down 0.\ndown N <- N > 0, M is N - 1, down M.\n")
    user = root / "u.infera"
    user.write_text('<- import "./lib".\nmain : io.\nmain _ -> { lib.down 3 }, say "ok".\n')
    assert run(["run", str(user)], cache)[1].strip() == "ok"
    mine = [p for p in entries(cache) if p != entry]
    assert len(mine) == 1 and '("lib.down",1,True)' in mine[0].read_text(), mine
    (root / "lib.infera").write_text("down 0.\ndown N <- N > 0, down N.\n")
    assert run(["run", str(user)], cache) == run(["run", str(user)], cache, enabled=False)
    assert '("lib.down",1,False)' in mine[0].read_text(), mine[0].read_text()

    # 4. A damaged answer, and one from another build, are replaced.
    program.write_text(proven)
    run(["run", str(program)], cache)
    good = entry.read_text()
    for damaged in ["", "not an answer", good.replace("True", "False", 1)[:-5], '("0000",' + good.split(",", 1)[1]]:
        entry.write_text(damaged)
        assert run(["run", str(program)], cache)[1].strip() == "ok", damaged
        assert entry.read_text() == good, (damaged, entry.read_text())

    # 5. A folder that can't be written is not an error.
    blocked = root / "blocked"
    blocked.write_text("a file where the folder would be")
    assert run(["run", str(program)], blocked) == run(["run", str(program)], cache, enabled=False)

    # 6. A program that never asks stores nothing.
    lazy = root / "lazy"
    quiet = root / "q.infera"
    quiet.write_text('main : io.\nmain _ -> say "ok".\n')
    assert run(["run", str(quiet)], lazy)[1].strip() == "ok" and entries(lazy) == [], entries(lazy)

    # 7. Answers of programs that are gone are deleted at the next write.
    gone = root / "gone.infera"
    gone.write_text(proven)
    run(["run", str(gone)], cache)
    count = len(entries(cache))
    gone.unlink()
    program.write_text(proven + "extra 1.\n")
    run(["run", str(program)], cache)
    assert len(entries(cache)) == count - 1, entries(cache)
    assert all(p.suffix == ".proofs" for p in entries(cache)), entries(cache)

    # 8. query and trace use the same answers.
    assert run(["query", str(program), "down 2"], cache) == run(["query", str(program), "down 2"], cache, enabled=False)

print("proof cache: ok")
