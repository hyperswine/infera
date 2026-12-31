"""Exercise the real compiler CLI contract, including imported locations."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())


def styled(message):
    """Whether a message keeps the diagnostic style.

    Intent: the sentences of the checker, the loader and the command line
    were brought to one style on 30 December 2026 (see the audit of the day
    before in docs/). This guard is applied to every message the cases below
    produce and to every diagnostic of every example, so a fragment, an
    internal variable number or a parser dump fails here when it comes back.
    """
    return (bool(message) and (message[0].isupper() or message[0] == "`")
            and message[-1] in ".`" and "_G" not in message and "\n" not in message
            and not any(old in message for old in ("cannot ", "unknown ", "unexpected ", "expecting ", " but got")))

with tempfile.TemporaryDirectory(prefix="infera-cli-") as tmp:
    root = Path(tmp).resolve()
    version = subprocess.run([binary, "--version"], cwd=root, capture_output=True,
                             text=True, timeout=20, check=True)
    assert re.fullmatch(r"infera \d+\.\d+\.\d+\n", version.stdout), version
    assert not version.stderr and not (root / ".infera_history").exists(), version

    def check(source, expected_code=None, success=False):
        target = root / "main.infera"
        target.write_text(source)
        result = subprocess.run([binary, "check", "--json", str(target)], cwd=root,
                                capture_output=True, text=True, timeout=20)
        rows = json.loads(result.stdout)["diagnostics"]
        assert (result.returncode == 0) == success, (result, rows)
        if expected_code:
            assert any(d["code"] == expected_code for d in rows), rows
        for d in rows:
            assert d["severity"] in ("error", "warning", "information")
            assert d["range"]["start"]["line"] >= 0
            assert d["range"]["start"]["character"] >= 0
            assert styled(d["message"]), d
        return rows

    assert check("p 1.\n> p 1?\n", success=True) == []
    # Imported modules reserve operator names even at unrelated arities.
    # At the entry point only builtin predicate signatures are reserved.
    for name in ["gt", "unify", "plus"]:
        (root / "ops.infera").write_text(f"{name} a.\n")
        rows = check('<- import "./ops".\n', "load-error")
        assert any(f"{name}/1" in d["message"] and "Rename the predicate." in d["message"] for d in rows), rows
        check(f"{name} a.\n", success=True)
    for name in ["gt", "unify"]:
        check(f"{name} a b.\n", "builtin-redefined")
    check("plus a b.\n", success=True)
    rows = check("p 1.\n\nbad <- missing 1.\n", "undefined-predicate")
    assert rows[0]["range"]["start"] == {"line": 2, "character": 7}, rows
    assert rows[0]["range"]["end"] == {"line": 2, "character": 14}, rows
    prefix = 'p "😀".\t'
    rows = check(prefix + "bad <- missing.\n", "undefined-predicate")
    assert rows[0]["range"]["start"]["character"] == len(prefix.encode("utf-16-le")) // 2 + 7, rows
    rows = check("price tea 3.\r\n> prcie tea X, prcie tea X?\r\n", "undefined-predicate")
    assert [r["range"] for r in rows] == [
        {"start": {"line": 1, "character": c}, "end": {"line": 1, "character": c + 5}}
        for c in (2, 15)], rows
    assert all("Did you mean `price`?" in r["message"] for r in rows), rows
    shown = subprocess.run([binary, "check", str(root / "main.infera")], cwd=root,
                           capture_output=True, text=True, timeout=20)
    assert shown.returncode == 1 and not shown.stdout and "|   ^^^^^" in shown.stderr, shown
    rows = check("price tea 3.\npride tea 4.\n> prize tea X?", "undefined-predicate")
    assert "Did you mean" not in rows[0]["message"], rows
    rows = check('price : det (int: <=).\nprice 1.\n> prcie "bad"?', "undefined-predicate")
    assert "Did you mean" not in rows[0]["message"], rows
    rows = check('p : det (int: <=).\r\np 1.\r\n> p "🍵", p "🍵"?', "call-sort-mismatch")
    assert all('`"🍵"`' in row["message"] for row in rows), rows
    assert [(r["range"]["start"]["character"], r["range"]["end"]["character"])
            for r in rows] == [(4, 8), (12, 16)], rows
    rows = check('p : det (int: <=).\np : det (str: <=).\np 1.\n> p tea?', "call-sort-mismatch")
    assert "`(int)` or `(str)`" in rows[0]["message"] and "I expected" not in rows[0]["message"], rows
    for source, code, hint, line, start, end in [
        ("price tea 3.\n> price tea?", "wrong-arity", "You gave `price` 1 argument", 1, 2, 7),
        ('p : det (int: <=).\np 1.\n> p "bad"?', "call-sort-mismatch", "an integer for argument 1", 2, 4, 9),
        ('price "a#b" 3\n> price "a#b" X?', "load-error", "Add `.` here", 0, 13, 13),
        ("price tea 3 # comment\n> price tea X?", "load-error", "Add `.` here", 0, 11, 11),
        ("price tea 3.\n> price tea X\n", "load-error", "expected `?`", 1, 13, 13),
    ]:
        row, = check(source, code)
        assert hint in row["message"] and row["severity"] == "error", row
        assert row["range"] == {"start": {"line": line, "character": start},
                                "end": {"line": line, "character": end}}, row
    check("p 1.\nbad <- p.\n", "wrong-arity")
    check("p : det (int: <=).\n", "declaration-without-clauses")
    check('p : det (int: <=).\np 1.\n> p "bad"?\n', "call-sort-mismatch")
    check("p X.\n", "singleton-variable", success=True)
    # Query variables are answer variables, never singleton mistakes.
    assert check("p 1.\n> p X?\n> p Y, true?\n", success=True) == []
    rows = check("p X <- true.\n> p Z?\n", "singleton-variable", success=True)
    assert [d["range"]["start"]["line"] for d in rows] == [0], rows  # the clause, not the query
    # A program cannot define a builtin; one error per predicate, on the head.
    rows = check("same S T <- S == T.\nis S T <- S == T.\nis S T <- S = T.\n", "builtin-redefined")
    shadowed = [d for d in rows if d["code"] == "builtin-redefined"]
    assert len(shadowed) == 1 and shadowed[0]["severity"] == "error", rows
    assert "`is/2`" in shadowed[0]["message"] and "Rename" in shadowed[0]["message"], rows
    assert shadowed[0]["range"] == {"start": {"line": 1, "character": 0},
                                    "end": {"line": 1, "character": 2}}, rows
    check("findall A B C <- A = B, B = C.\n", "builtin-redefined")
    check("nl -> \"x\".\n", "builtin-redefined")
    assert check("my_is S T <- S == T.\n> my_is 1 1?\n", success=True) == []
    check("p : det (int: <=).\np 2.\n> p (1 + 1)?\n", success=True)
    check("p X <- call X.\n", success=True)
    rows = check("walk X <- walk X, true.\n", "perf-non-tail-recursion", success=True)
    suggestion = next(d for d in rows if d["code"] == "perf-non-tail-recursion")
    assert suggestion["severity"] == "information", rows
    assert suggestion["range"] == {"start": {"line": 0, "character": 10},
                                   "end": {"line": 0, "character": 14}}, rows
    target = root / "main.infera"
    text_check = subprocess.run([binary, "check", str(target)], cwd=root,
                                capture_output=True, text=True, timeout=20)
    assert text_check.returncode == 0 and "information [perf-non-tail-recursion]" in text_check.stderr
    assert ": ok" in text_check.stdout, text_check
    check("fresh <- label [X].\n", "perf-unbounded-labeling", success=True)
    for goal in ["once missing", "not missing", "findall X (missing X) _",
                 "forall true missing", "call missing", "phrase missing []", "minimize C (missing C)"]:
        check(f"bad <- {goal}.\n", "undefined-predicate")
    rows = check("p 1.\n> p [1, ?\n", "load-error")
    assert rows[0]["range"]["start"]["line"] == 1, rows
    # A parse error is one sentence. This catches the parser library's
    # multi-line report coming back into the message.
    message = rows[0]["message"]
    assert "\n" not in message and "unexpected" not in message and "expecting" not in message, rows
    # query and run report a file that will not load as check does: the same
    # place, code and sentence, with no `Fault: load-error` line.
    broken = root / "broken.infera"
    broken.write_text("p [1, 2.\n")
    for command in (["query", str(broken), "p X"], ["run", str(broken)]):
        result = subprocess.run([binary] + command, cwd=root, capture_output=True, text=True, timeout=20)
        assert result.returncode == 2 and result.stdout == "", result
        assert "broken.infera:1:3: error [load-error]: I didn't expect `[1` here." in result.stderr, result
        assert "Fault:" not in result.stderr and "expecting" not in result.stderr, result
    # A load refusal carries no machine tag or compiler-side arity.
    broken.write_text('main : io.\nmain _ <- say (wr "hi").\n')
    result = subprocess.run([binary, "run", str(broken)], cwd=root, capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and "error [io-error]: " in result.stderr, result
    assert "io-error: (" not in result.stderr and '("main"' not in result.stderr, result
    # A fault frame names an io predicate at the arity the source wrote.
    broken.write_text("main : io.\nmain _ -> { X is 1 / 0 }, say (wr X).\n")
    result = subprocess.run([binary, "run", str(broken)], cwd=root, capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and "main/1 at " in result.stderr and "main/3" not in result.stderr, result
    # A fault names variables as the program wrote them: in the sentence and
    # in the goal, which is printed without the world pair the compiler adds.
    # A variable shared with a caller takes the name in the clause at fault.
    broken.write_text('main : io.\nmain _ -> show 3 Other.\nshow : io.\nshow N M -> say (fmt "~w ~d" [N, M]).\n')
    result = subprocess.run([binary, "run", str(broken)], cwd=root, capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and result.stderr.startswith(
        'Fault: I expected an integer for the `fmt` directive `~d`, but I found the unbound variable `M`.\nGoal: say (fmt "~w ~d" [3, M])\nshow/2 at '), result
    assert "_G" not in result.stderr and "$world" not in result.stderr, result
    broken.write_text("main : io.\nmain _ -> { X is Y + 1 }, say (wr X).\n")
    result = subprocess.run([binary, "run", str(broken)], cwd=root, capture_output=True, text=True, timeout=20)
    assert result.stderr.startswith("Fault: I can't evaluate the arithmetic expression `Y + 1` because `Y` is still unbound.\nGoal: X is Y + 1\n"), result
    # A variable that only a called clause knows has no name the reader
    # wrote here, so the sentence does not invent one.
    broken.write_text("helper A B <- B is A + Zed.\nmain : io.\nmain _ -> { helper 1 R }, say (wr R).\n")
    result = subprocess.run([binary, "run", str(broken)], cwd=root, capture_output=True, text=True, timeout=20)
    assert result.stderr.startswith("Fault: I can't evaluate this arithmetic expression because part of it is still unbound.\nGoal: helper 1 R\n"), result
    # A trace line names variables as the clause and the query wrote them,
    # and its fault is the same sentence. Two activations of one clause never
    # share a name within a line.
    broken.write_text("len [] 0.\nlen [_ | Rest] N <- len Rest M, N is M + Bad.\n")
    result = subprocess.run([binary, "trace", str(broken), "len [a, b] Total"], cwd=root, capture_output=True, text=True, timeout=20)
    lines = result.stderr.splitlines()
    assert lines[0] == "Call len [a, b] Total" and lines[1].startswith("Call len [b] M at "), result
    assert any(line.startswith("Exception ") and "I can't evaluate the arithmetic expression `0 + Bad` because `Bad` is still unbound." in line
               for line in lines), result
    assert not any("_G" in line for line in lines), result
    # A query names its own variables the same way.
    result = subprocess.run([binary, "query", "--json", str(broken), "X is Why + 1"], cwd=root, capture_output=True, text=True, timeout=20)
    assert json.loads(result.stdout)["queries"][0]["errors"] == ["I can't evaluate the arithmetic expression `Why + 1` because `Why` is still unbound."], result
    # The recursion warning is one sentence that names the clause's own
    # variables and ends with the line the editor quick fix reads.
    rows = check("count N <- M is N + 1, count M.\n", "partial-recursion", success=True)
    message = next(d["message"] for d in rows if d["code"] == "partial-recursion")
    assert message.startswith("I can't prove that `count/1` terminates: no argument of the call `count M` in clause 1 of `count/1` certainly gets smaller; an integer that counts down needs a lower/upper guard before the call."), message
    assert "_G" not in message and message.endswith("Add `count : partial.` if you intend partial recursion."), message
    imported = root / "lib.infera"
    imported.write_text("greet <- missing.\n")
    rows = check('<- import "./lib".\n> lib.greet?\n', "undefined-predicate")
    assert rows[0]["file"] == str(imported), rows
    imported.write_text("greet.\n")
    check('<- import "./lib".\n> lib.greet?\n', success=True)
    # Reflection includes imported user code under its qualified name.
    imported.write_text("item a.\nitem b.\n")
    target = root / "reflect.infera"
    target.write_text('<- import "./lib".\n> findall X (clause (lib.item X) true) Result?\n')
    reflected = subprocess.run([binary, "repl", str(target)], input=":sig functor\n:quit\n",
                               cwd=root, capture_output=True, text=True, timeout=20)
    assert reflected.returncode == 0 and "Result = [a, b]" in reflected.stdout, reflected
    assert "functor : semidet" in reflected.stdout, reflected
    imported.write_text("walk X <- walk X, true.\n")
    rows = check('<- import "./lib".\n> lib.walk 1?\n', "perf-non-tail-recursion", success=True)
    suggestion = next(d for d in rows if d["code"] == "perf-non-tail-recursion")
    assert suggestion["file"] == str(imported), rows
    assert suggestion["range"]["start"] == {"line": 0, "character": 10}, rows
    imported.write_text("greet <- .\n")
    rows = check('<- import "./lib".\n', "load-error")
    assert rows[0]["file"] == str(imported), rows

    result = subprocess.run([binary, "check", "--json"], capture_output=True, text=True)
    assert result.returncode == 2 and "Usage:" in result.stderr, result
    print("CLI diagnostics acceptance passed")

    # 3.x still reads the 2.x extension, and says so once for each file. A
    # running program's stdout is unchanged.
    old_lib = root / "old_lib.nprolog"
    old_lib.write_text("greet a.\n")
    rows = check('<- import "./old_lib".\nmain : io.\nmain _ -> say "hi".\n', success=True)
    assert [(row["code"], row["severity"], row["file"]) for row in rows] == [
        ("old-extension", "warning", str(old_lib))], rows
    old_main = root / "old_main.nprolog"
    old_main.write_text('main : io.\nmain _ -> say "hi".\n')
    result = subprocess.run([binary, "run", str(old_main)], cwd=root, capture_output=True, text=True)
    assert result.returncode == 0 and result.stdout == "hi" and "Rename this file to `.infera`" in result.stderr, result
    print("Old extension acceptance passed")

    # Live checking uses the same compiler path and never writes source files.
    target = root / "unsaved.infera"
    target.write_text("disk_only.\n")
    source = 'p "😀".\tbad <- missing.\n'
    target_on_disk = target.read_text()
    stdin_result = subprocess.run([binary, "check", "--json", "--stdin", str(target)],
                                  input=source, cwd=root, capture_output=True, text=True)
    assert stdin_result.returncode == 1, stdin_result
    target.write_text(source)
    disk_result = subprocess.run([binary, "check", "--json", str(target)], cwd=root,
                                 capture_output=True, text=True)
    assert json.loads(stdin_result.stdout) == json.loads(disk_result.stdout)
    target.write_text(target_on_disk)
    before = target.read_text()
    result = subprocess.run([binary, "check", "--json", "--stdin", str(target)], input="live.\n",
                            cwd=root, capture_output=True, text=True)
    assert result.returncode == 0 and json.loads(result.stdout)["diagnostics"] == [], result
    assert target.read_text() == before
    new_file = root / "not-yet-saved.infera"
    result = subprocess.run([binary, "check", "--json", "--stdin", str(new_file)], input="new.\n",
                            cwd=root, capture_output=True, text=True)
    assert result.returncode == 0 and not new_file.exists(), result
    # The frozen tabling rule, reported per predicate: left recursion with no
    # termination proof is tabled, list descent is not, and flags win.
    tabling = "edge a b.\nedge b a.\npath X Y <- path X Z, edge Z Y.\npath X Y <- edge X Y.\n" \
        "len [] 0.\nlen [_ | T] N <- len T M, N is M + 1.\nwalk : notable.\nwalk X <- edge X Y, walk Y.\n"
    result = subprocess.run([binary, "check", "--json", "--stdin", str(root / "tabling.infera")], input=tabling,
                            cwd=root, capture_output=True, text=True)
    tabled = {p["name"]: p["tabled"] for p in json.loads(result.stdout)["predicates"]}
    assert tabled == {"edge": False, "path": True, "len": False, "walk": False}, (tabled, result.stderr)
    imported.write_text("greet.\n")
    snapshot = root / "snapshot with spaces"
    snapshot.write_text("greet <- missing.\n")
    result = subprocess.run([binary, "check", "--json", "--stdin", str(target),
                             "--buffer", str(imported), str(snapshot)],
                            input='<- import "./lib".\nmain <- lib.greet.\n', cwd=root,
                            capture_output=True, text=True)
    rows = json.loads(result.stdout)["diagnostics"]
    assert result.returncode == 1 and rows[0]["file"] == str(imported), (result, rows)
    assert rows[0]["code"] == "undefined-predicate" and imported.read_text() == "greet.\n", rows
    for args in [["--stdin"], ["--stdin", str(target), "--buffer", str(imported)]]:
        result = subprocess.run([binary, "check", "--json", *args], input="new.\n",
                                capture_output=True, text=True)
        assert result.returncode == 2 and "Usage:" in result.stderr, result
    print("Live-buffer diagnostics acceptance passed")

    # The tracing consumer uses the same answer stream. Events are opt-in and
    # CLI tracing leaves ordinary answer/output text on stdout.
    traced_file = root / "trace.infera"
    traced_source = "<- notable.\nroot X <- choose X.\nchoose a.\nchoose b.\n"
    traced_file.write_text(traced_source + "> root X?\n")
    for arguments in [["trace", str(traced_file), "root X?"],
                      ["trace", str(traced_file), "root X"],
                      ["trace", str(traced_file)]]:
        result = subprocess.run([binary, *arguments], cwd=root, capture_output=True,
                                text=True, timeout=20)
        assert result.returncode == 0, result
        labels = [] if len(arguments) == 3 else ["> root X"]
        assert result.stdout.splitlines() == labels + ["X = a", "X = b"], result
        for port in ["Call", "Exit", "Redo"]:
            assert port in result.stderr, result
        assert str(traced_file) in result.stderr and "root/1" in result.stderr, result
        assert "Call" not in result.stdout, result

    result = subprocess.run([binary, "repl"], cwd=root,
                            input=f":load {traced_file}\n:trace root X?\n:quit\n",
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and "Call root" in result.stdout, result
    assert "Exit root" in result.stdout and "X = a" in result.stdout and "X = b" in result.stdout, result
    result = subprocess.run([binary, "repl"], cwd=root,
                            input="p a.\np b.\n:trace p X?\n:quit\n",
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and "<repl>:" in result.stdout, result
    assert "X = a" in result.stdout and "X = b" in result.stdout, result

    traced_file.write_text("<- notable.\nouter <- inner.\ninner <-\n  X is 1 / 0.\n")
    result = subprocess.run([binary, "trace", str(traced_file), "outer?"], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and "Exception" in result.stderr, result
    assert "I can't divide by zero." in result.stderr and f"{traced_file}:4:" in result.stderr, result
    assert "outer/0" in result.stderr and "inner/0" in result.stderr, result
    assert result.stdout == "", result
    imported.write_text("greet <-\n  X is 1 / 0.\n")
    traced_file.write_text('<- import "./lib".\n> lib.greet?\n')
    result = subprocess.run([binary, "trace", str(traced_file)], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and f"{imported}:2:" in result.stderr, result
    imported.write_text("greet : table.\ngreet <- helper.\nhelper <-\n  X is 1 / 0.\n")
    result = subprocess.run([binary, "trace", str(traced_file)], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and f"{imported}:4:" in result.stderr, result
    assert "lib.helper/0" in result.stderr and "lib.greet/0" in result.stderr, result

    traced_file.write_text("p a.\n")
    # A file without queries has nothing to run, which is not an error.
    result = subprocess.run([binary, "trace", str(traced_file)], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and result.stdout == "" and result.stderr == "", result
    for arguments in [["trace"], ["trace", str(traced_file), "p X?", "extra"]]:
        result = subprocess.run([binary, *arguments], cwd=root, capture_output=True,
                                text=True, timeout=20)
        assert result.returncode == 2 and "Usage:" in result.stderr, result
    print("Trace CLI, REPL and located runtime-error acceptance passed")

    # DCG newline helpers and flags-only dynamic declarations are current syntax.
    assert not [d for d in check("grid_row _ -> [].\ngrid [] -> [].\ngrid [Row | Rows] -> grid_row Row, nl, grid Rows.\n", success=True)
                if d["severity"] == "error"]
    assert not [d for d in check("best_so_far : dynamic.\n", success=True) if d["severity"] == "error"]
    # A dynamic name's facts come only from assert: clauses for it are refused,
    # once, at the predicate's first clause, in check and at load.
    rows = check("f : dynamic.\nf 4.\nf 5.\n", "dynamic-with-clauses")
    dynamic_rows = [d for d in rows if d["code"] == "dynamic-with-clauses"]
    assert len(dynamic_rows) == 1 and dynamic_rows[0]["severity"] == "error", rows
    assert dynamic_rows[0]["range"]["start"] == {"line": 1, "character": 0}, rows
    assert "`f/1`" in dynamic_rows[0]["message"] and "f : dynamic." in dynamic_rows[0]["message"], rows
    dynamic_file = root / "dynamic_clauses.infera"
    dynamic_file.write_text("f : dynamic.\nf 4.\n")
    result = subprocess.run([binary, "query", str(dynamic_file), "f X"], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and "dynamic-with-clauses" in result.stderr and result.stdout == "", result
    dynamic_file.write_text("f : dynamic.\nrun : unsafe.\nrun L <- assert (f 3), assert (f 4), retract (f 3), findall X (f X) L.\n")
    result = subprocess.run([binary, "query", str(dynamic_file), "run L"], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and result.stdout == "L = [4]\n", result
    rows = check("f : dynamic.\nsay <- retractall (f _).\n", "unsafe-call")
    unsafe_row = next(d for d in rows if d["code"] == "unsafe-call")
    assert "say : unsafe." in unsafe_row["message"] and "retractall/1" in unsafe_row["message"], rows
    assert unsafe_row["range"]["start"] == {"line": 1, "character": 7}, rows
    # io-error pinpoints the clause or offending goal with actionable guidance.
    rows = check('main : io.\nmain _ <- say (wr "hi").\n', "io-error")
    io_row = next(d for d in rows if d["code"] == "io-error")
    assert "Write its clauses with `->`" in io_row["message"] or "Write `io` clauses with `->`" in io_row["message"], rows
    # 3.0: output builtins are removed, and queries are pure.
    rows = check("p X <- writeln X.\n", "removed-name")
    assert any("say (wr T)" in d["message"] for d in rows), rows
    check('main : io.\nmain _ -> say "hi".\n> main []?\n', "effect-in-query")

    negative = Path(__file__).parent / "fixtures" / "invalid-declarations.infera"
    errors = [d for d in check(negative.read_text(), "call-sort-mismatch") if d["severity"] == "error"]
    assert len(errors) == 2, errors
    examples = Path(__file__).resolve().parent.parent / "examples"
    for example in sorted(examples.glob("*.infera")):
        result = subprocess.run([binary, "check", "--json", str(example)], cwd=root,
                                capture_output=True, text=True, timeout=20)
        issues = [d for d in json.loads(result.stdout)["diagnostics"] if d["severity"] != "information"]
        assert result.returncode == 0 and not issues, (example, issues)
        # The notes the examples do get are the widest sample of checker
        # sentences there is: each keeps the style.
        unstyled = [d["message"] for d in json.loads(result.stdout)["diagnostics"] if not styled(d["message"])]
        assert not unstyled, (example, unstyled)
    print("Shipped-example diagnostics acceptance passed")

    # The classic example programs print the answers their comments describe:
    # answers from `infera query`, reports from `infera run` (main).
    # Timetable checks avoid the exact slots, which depend on labeling order.
    classics = {
        "facts.infera": ["R = 120", "R = [a, b, c]"],
        "facts2.infera": ["_R = 24"],
        "v2_decls.infera": ["R = 120", "X = 4", "S = neg"],
        "v2_tabling.infera": ["F = 12586269025", "X = 6"],
        "v2_clp.infera": ["X = 7", "X = 6, Y = 4"],
        "circuit_equiv.infera": ["T = 1", "ROut = [", "FOut = ["],
        "blending.infera": ["A = 3, B = 2, Cost = 13"],
        "mortgage.infera": ["F = 88.84878", "F = 1012.9569"],
        "mathexpr.infera": ["R = 3", "R = 14"],
        "my8bitcpu.infera": ["R = cpu 3 44 100 0 1"],
        "stdlib.infera": ["Result = [1, 2, 3, 4]", "Result = [3, 2, 1]"],
        "minesweeper.infera": ["Grid = [["],
        "io.infera": ["2 players, total 15", "Rows = [row carol 7, row dave 10]"],
        "queens.infera": ["Qs = [2, 4, 6, 1, 3, 5]", "N = 92, F = 12",
                           "   9        352           46"],
        "blocks.infera": ["Moves = [move c a table, move b table c, move a table b]",
                           "trade: 5 moves", "N = 13\n", "N = 73\n", "N = 501\n"],
        "timetable.infera": ["N = 6, Rooms = [0]", "smith    6 lessons  [maths, physics]",
                              "> checked\ntrue."],
        "stable_matching.infera": [
            "leads propose, 18 offers: ada-nia ben-lea cal-ola dan-jo eli-ivy finn-mia gus-pam hal-kim",
            "follows propose, 15 offers: ada-jo ben-lea cal-ivy dan-pam eli-mia finn-nia gus-ola hal-kim",
            "], N = 7\n", "no elective: [eli]", "> fair_admission\ntrue.",
            "S = cara\nS = eli\nS = gus\n"],
        "win_game.infera": [
            "> win X\nX = c\nX = a (undefined)\nX = b (undefined)\n",
            "> lost X\nX = a (undefined)\nX = b (undefined)\nX = d\n",
            "X = bob\nX = barber (undefined)\n", "> isolated X\nX = 4\n"],
        "three_valued.infera": [
            "> rain\nundefined.\n", "> open\ntrue.\n", "> shut\nfalse.\n",
            "> go_out\nundefined.\ntrue.\n", "> not liar, open\nundefined.\n",
            "> liar, shut\nfalse.\n", "L = [wet] (undefined)"],
        "coroutines.infera": [
            "X = 21, Y = 42", "> A != B, A = 1, B = 1\nfalse.\n",
            "A = 1, f 1 B != f 1 2\n",
            "Map = [pair wa red, pair nt green, pair sa blue, pair q red, pair nsw green, pair v red]",
            "N = 6\n"],
        "theorem_prover.infera": ["Depth = 2\n", "Depth = 1\n", "_G1)\ntrue."],
        "probabilistic.infera": ["P = 0.836", "P = 0.418"],
        "program_induction.infera": [
            "Program = [clause chain [target, parent, parent]]",
            "Program = [clause chain [target, parent, target], clause ident [target, parent]]"],
        "backwards_interpreter.infera": [
            "V = pr (num 3) (num 3)",
            "Programs = [pair (num 1) (num 1), app (lam _0 (var _0)) (pair (num 1) (num 1))]",
            "F = lam _0 (pair (var _0) (var _0))"],
        "partial_evaluation.infera": [
            "Zs = [1, 2, 3 | Ys], Residue = true",
            "Residue = (_0 is X * 1 , _1 is X * _0) , P is X * _1"],
        "logical_form.infera": [
            "LF = all _0 (imp (man _0) (ex _1 (and (woman _1) (loves _0 _1))))",
            "LF = loves john mary", "\"woman\"]\ntrue.", "\"sleeps\"]\nfalse."],
        "database_access.infera": [
            "none: 148 reachable states", "careless: 365 reachable states",
            "readers_first: 397 reachable states", "turnstile: 787 reachable states",
            "an update is lost:", "deadlock:", "readers can keep writer 1 out forever:",
            "a waiting writer is never overtaken forever"],
    }
    for name, expected in classics.items():
        result = subprocess.run([binary, "query", str(examples / name)], cwd=examples.parent, input="",
                                capture_output=True, text=True, timeout=120)
        output = result.stdout + result.stderr
        assert result.returncode == 0 and "Error" not in output and "raised an error" not in output, (name, result)
        stdout = result.stdout
        if "\nmain : io." in (examples / name).read_text():
            ran = subprocess.run([binary, "run", str(examples / name)], cwd=examples.parent, input="",
                                 capture_output=True, text=True, timeout=120)
            assert ran.returncode == 0, (name, ran)
            stdout += ran.stdout
        missing = [text for text in expected if text not in stdout]
        assert not missing, (name, missing, stdout)
    print("Classic example answers acceptance passed")

    # Imports are paths relative to the importing file, so a copied project
    # works wherever it is put, without any configuration.
    project = root / "portable-project"
    (project / "examples").mkdir(parents=True)
    for name in ["facts.infera", "facts2.infera"]:
        (project / "examples" / name).write_text((examples / name).read_text())
    portable = project / "examples" / "facts2.infera"
    result = subprocess.run([binary, "check", "--json", str(portable)], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and not [d for d in json.loads(result.stdout)["diagnostics"]
                                          if d["severity"] == "error"], result
    result = subprocess.run([binary, "query", str(portable)], cwd=root, input="",
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and "_R = 24" in result.stdout, result

    # Module IDs and registration are gone, with a hint at the new form.
    stale = project / "stale.infera"
    stale.write_text('<- import "facts#f12568529f605753c20ea9210f40d00b8318ebc4".\n')
    result = subprocess.run([binary, "check", "--json", str(stale)], cwd=project,
                            capture_output=True, text=True, timeout=20)
    rows = json.loads(result.stdout)["diagnostics"]
    assert result.returncode == 1 and rows[0]["code"] == "load-error" and '<- import \"./facts\"' in rows[0]["message"], result
    result = subprocess.run([binary, "reg", str(portable)], cwd=project, capture_output=True, text=True, timeout=20)
    assert result.returncode == 2 and "Import a file by its path" in result.stderr, result
    assert not (project / "neoprolog.conf").exists()
    print("DCG newline, dynamic declaration and portable module acceptance passed")

    # Namespaces (the 3.0 plan, section 3.2 as decided): an import makes a
    # namespace, names are qualified with a full stop, aliases are per file,
    # and a library always calls its own definitions.
    space = root / "namespaces"
    (space / "lib").mkdir(parents=True)
    (space / "lib" / "shapes.infera").write_text(
        "area (rect W H) A <- A is W * H.\n"
        "double X Y <- Y is X * 2.\n"
        "doubled Xs Ys <- maplist double Xs Ys.\n"
        "> area (rect 1 1) A?\n")
    (space / "other").mkdir()
    (space / "other" / "shapes.infera").write_text("sides 4.\n")
    (space / "lib" / "inner.infera").write_text('<- import "../other/shapes".\nfour S <- shapes.sides S.\n')
    def ns(source, *goal):
        target = space / "main.infera"
        target.write_text(source)
        return subprocess.run([binary, "query", str(target), *goal], cwd=root,
                              capture_output=True, text=True, timeout=20)
    result = ns('<- import "./lib/shapes".\n> shapes.area (rect 2 3) A?\n')
    # The imported file's own query does not run.
    assert result.returncode == 0 and result.stdout == "> shapes.area (rect 2 3) A\nA = 6\n", result
    # A name passed as data is looked up in the file where it is written.
    result = ns('<- import "./lib/shapes".\ndouble X Y <- Y is X * 3.\n'
                '> shapes.doubled [1, 2] A?\n> maplist double [1, 2] B?\n')
    assert result.stdout.splitlines()[1] == "A = [2, 4]" and result.stdout.splitlines()[3] == "B = [3, 6]", result
    # A program's append replaces the name in the program only: the library's
    # number still parses with the library's append.
    result = ns('<- import "std/dcg".\nnumber <- alias dcg.number.\nappend X Y <- X = Y.\n'
                '> phrase (number N) "1.5"?\n> append A 1?\n> list.append [1] [2] L?\n')
    assert "N = 1.5" in result.stdout and "A = 1" in result.stdout and "L = [1, 2]" in result.stdout, result
    # A goal on the command line is read as the file reads its own queries:
    # its aliases and the names it gave its imports apply.
    scoped = ('<- import "std/dcg" as d.\n<- import "./lib/shapes" as sh.\nnumber <- alias d.number.\n'
              'area <- alias sh.area.\n')
    for text, line in [('phrase (number N) "1.5"', "N = 1.5"), ('phrase (d.integer N) "42"', "N = 42"),
                       ("area (rect 2 3) A", "A = 6"), ("sh.area (rect 2 3) A", "A = 6"),
                       ("findall A (area (rect 1 2) A) L", "L = [2]")]:
        result = ns(scoped, text)
        assert result.returncode == 0 and result.stdout == line + "\n", (text, result)
    result = ns(scoped, "nowhere.area (rect 2 3) A")
    assert result.returncode == 2 and "I don't know the namespace `nowhere`" in result.stderr, result
    result = subprocess.run([binary, "trace", str(space / "main.infera"), "area (rect 2 3) A"], cwd=root,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and "A = 6" in result.stdout and "sh.area" in result.stderr, result
    result = subprocess.run([binary, "repl", str(space / "main.infera")], cwd=root, input="area (rect 2 3) A?\n:quit\n",
                            capture_output=True, text=True, timeout=20)
    assert "A = 6" in result.stdout, result
    # Import with a chosen name; two imports with one name are an error.
    result = ns('<- import "./lib/shapes".\n<- import "./other/shapes" as other.\n> other.sides S, shapes.double S D?\n')
    assert result.returncode == 0 and "S = 4, D = 8" in result.stdout, result
    for source, message in [
            ('<- import "./lib/shapes".\n<- import "./other/shapes".\n', "Two imports are named `shapes`."),
            ('> str.split "a" "," P?\n', "I don't know the namespace `str` in `str.split`: no import in this file has that name. Import it first with `<- import \"std/str\".`"),
            ('<- import "./lib/inner".\n> shapes.sides S?\n', "I don't know the namespace `shapes` in `shapes.sides`: no import in this file has that name."),
            ('<- import "./lib/shapes".\n> shapes.missing?\n', "I can't find `missing` in the namespace `shapes`."),
            ('<- import "./lib/shapes".\n> shapes:area (rect 1 1) A?\n', "written `shapes.area`, not `shapes:area`."),
            ('<- import "std/dcg".\nnumber <- alias dcg.number.\nnumber 1.\n', "The alias `number` clashes with this file's own predicate `number`."),
            ('number <- alias number.\n', "An alias names a qualified predicate"),
            ('<- import "./lib/nothing".\n', "I can't find the import `./lib/nothing`."),
            ('<- import "lib/shapes".\n', "or a file relative to this one (`\"./lib/shapes\"`)."),
            ('<- import "./lib/shapes" as Shapes.\n', "<- import \"PATH\" as NAME"),
            ('<- frobnicate.\n', "I don't know the directive `frobnicate`.")]:
        result = ns(source)
        assert result.returncode == 2 and message in result.stderr, (source, result)
        reported = re.search(r"error \[load-error\]: (.*)", result.stderr)
        assert reported and styled(reported.group(1)), (source, result)
    # Imports are not transitive, but a module's own imports work inside it.
    result = ns('<- import "./lib/inner".\n> inner.four S?\n')
    assert result.returncode == 0 and "S = 4" in result.stdout, result
    # Library helpers do not clash with a program's names.
    result = ns('std_list_rev X X.\n> reverse [1, 2, 3] R, std_list_rev a B?\n')
    assert result.returncode == 0 and "R = [3, 2, 1], B = a" in result.stdout, result
    # check reports a missing namespace at the import's line.
    target = space / "main.infera"
    target.write_text('p.\n<- import "./lib/nothing".\n')
    rows = json.loads(subprocess.run([binary, "check", "--json", str(target)], cwd=root,
                                     capture_output=True, text=True, timeout=20).stdout)["diagnostics"]
    assert rows[0]["code"] == "load-error" and rows[0]["range"]["start"]["line"] == 1, rows
    print("Namespace, alias and library isolation acceptance passed")

    # The command line of the 3.0 plan, section 3.1: commands, options and
    # exit statuses (0 success, 1 a negative result, 2 no result).
    def cli(*arguments, stdin=""):
        return subprocess.run([binary, *arguments], cwd=root, input=stdin,
                              capture_output=True, text=True, timeout=20)

    # A conditional can observe a missing proof, including one that is
    # still undefined in a recursive table. Trace and query must agree.
    conditional = root / "conditional.infera"
    for program, goal in [
            ("r <- (r -> fail ; true).", "r"),
            ("u <- not u.\nr <- (r -> fail ; true).", "r"),
            ("u <- not u.\np <- (u -> fail ; true).", "p")]:
        conditional.write_text(program + "\n")
        for command in ("query", "trace"):
            result = cli(command, str(conditional), goal)
            assert result.returncode == 1 and result.stdout.strip() == "undefined.", result

    # Mixed comparisons must preserve the exact integer on either side.
    conditional.write_text("base.\n")
    for goal, expected in [
            ("9007199254740993 <= 9007199254740992.0", False),
            ("9007199254740992.0 < 9007199254740993", True),
            ("(-9007199254740993 < -9007199254740992.0)", True),
            ("9007199254740992 <= 9007199254740992.0", True),
            ("1 < 1.5", True)]:
        result = cli("query", str(conditional), goal)
        assert result.returncode == int(not expected), (goal, result)
        assert result.stdout.strip() == ("true." if expected else "false."), result

    eff = root / "io-boundary.infera"
    eff.write_text('main : io.\nmain _ -> say "hi".\n')
    for command in ("query", "trace"):
        result = cli(command, str(eff), "main []")
        assert result.returncode == 2 and "queries are pure" in result.stderr + result.stdout, result
    session = cli("repl", str(eff), stdin='bad -> say "bad".\n:preds\n:trace main []?\nok.\nok?\n:quit\n')
    assert "isn't declared `io`" in session.stdout and "queries are pure" in session.stdout, session
    assert session.stdout.count("Added 1 item(s).") == 1 and "true." in session.stdout, session

    # Names removed in 3.0 (plan section 3.6) are errors that name what to
    # write instead, in check and when a call reaches them. The names are free
    # for a program to define.
    removed = root / "removed.infera"
    for goal, use in [("false", "use fail"), ("memberchk 1 [1]", "use once (member X L)"),
                      ("all_distinct [1, 2]", "use all_different Vs"), ("labeling [X]", "use label Vs"),
                      ("labeling [min C] [C]", "use minimize Cost (label Vs)"), ("dif 1 2", "use A != B"),
                      ("write a", "use say (wr T)"), ("print a", "use say (wr T)"),
                      ("writeln a", "use say (wr T), say nl"), ("nl", "use say nl"),
                      ("emit a", "use say G"), ('read_file "p" S', "use open"),
                      ('phrase_from_file a "p"', "use phrase_from_file G Path")]:
        removed.write_text(f"p <- {goal}.\n")
        result = cli("check", "--json", str(removed))
        diagnostics = json.loads(result.stdout)["diagnostics"]
        assert result.returncode == 1 and [d["code"] for d in diagnostics if d["severity"] == "error"] == ["removed-name"], (goal, result)
        expected_use = "Use `" + use[4:]
        assert "was removed in Infera 3.0. " + expected_use in diagnostics[0]["message"], (goal, diagnostics)
        result = cli("query", str(removed), "p")
        assert result.returncode == 2 and expected_use in result.stderr, (goal, result)
    removed.write_text("<- import \"std/coroutine\".\np <- coroutine.dif 1 2.\n")
    result = cli("check", str(removed))
    assert result.returncode == 1 and "`dif` was removed in Infera 3.0. Use `A != B` instead." in result.stderr, result
    removed.write_text("false.\nmemberchk X [X | _].\n> false?\n> memberchk 2 [2]?\n")
    result = cli("query", str(removed))
    assert result.returncode == 0 and result.stdout == "> false\ntrue.\n> memberchk 2 [2]\ntrue.\n", result
    # minimize over label is branch and bound, with labeling's old answers.
    result = cli("query", str(removed), "[X, Y] in 0..10, X + Y #>= 7, Cost #= 2 * X + Y, minimize Cost (label [X, Y])")
    assert result.returncode == 0 and result.stdout == "X = 0, Y = 7, Cost = 7\n", result

    queries = root / "queries.infera"
    queries.write_text("edge a b.\nedge b c.\nnat 0.\nnat N <- nat M, N is M + 1.\nnat : notable.\n"
                       "> edge a X?\n> edge c X?\n")
    result = cli("query", str(queries))
    assert result.returncode == 0 and result.stdout.splitlines() == ["> edge a X", "X = b", "> edge c X", "false."], result
    assert result.stderr == "", result
    for goal, status, out in [("edge a X", 0, ["X = b"]), ("edge c X", 1, ["false."]),
                              ("edge a X?", 0, ["X = b"]), ("X is 1 / 0", 2, [])]:
        result = cli("query", str(queries), goal)
        assert result.returncode == status and result.stdout.splitlines() == out, (goal, result)
    assert "Error: I can't divide by zero." in cli("query", str(queries), "X is 1 / 0").stderr
    # Options may follow the file; --limit stops an endless generator.
    result = cli("query", str(queries), "nat N", "--limit", "3")
    assert result.returncode == 0 and result.stdout.splitlines() == ["N = 0", "N = 1", "N = 2"], result
    result = cli("query", "--json", "--limit=1", str(queries), "nat N")
    assert result.returncode == 0, result
    assert json.loads(result.stdout) == {"queries": [{
        "goal": "nat N", "answers": [{"bindings": {"N": "0"}, "constraints": [], "undefined": False}],
        "errors": [], "errorCodes": [], "limited": True, "incomplete": False}]}, result
    result = cli("query", "--json", str(queries))
    assert [q["goal"] for q in json.loads(result.stdout)["queries"]] == ["edge a X", "edge c X"], result
    # A search stopped by the depth limit has no result.
    result = cli("query", "--max-depth", "5", str(queries), "nat 10")
    assert result.returncode == 2 and "I reached the search depth limit, so I can't say this query is false." in result.stderr, result
    # Running out of memory is reported and is no result.
    heavy = root / "heavy.infera"
    heavy.write_text("<- notable.\ngrow 0 [].\ngrow N [N | T] <- N > 0, M is N - 1, grow M T.\n")
    result = cli("query", "--memory", "32M", str(heavy), "grow 5000000 L, length L N")
    assert result.returncode == 2 and "Error: I ran out of memory: " in result.stderr and "`--memory`" in result.stderr, result
    # Each branch of this search takes a large part of the memory, so it can be
    # divided among cores only as far as that lasts. It needs no higher limit
    # than when it is done step by step.
    lists = root / "lists.infera"
    lists.write_text("<- notable.\ngrow 0 [].\ngrow N [N | T] <- N > 0, M is N - 1, grow M T.\n"
                     "len [] N N.\nlen [_ | T] A N <- B is A + 1, len T B N.\n"
                     "branch K X S <- grow K L, len L 0 A, len L 0 B, S is A + B + X.\n"
                     "total K T <- findall S (between 1 24 X, branch K X S) L, sum_list L T.\n")
    for length, limit in ((200000, "128M"), (1000000, "1000M")):
        result = cli("query", "--memory", limit, str(lists), f"total {length} T")
        assert result.returncode == 0 and result.stdout == f"T = {48 * length + 300}\n", (length, limit, result)
    # The query says once that the memory was not enough, and a session goes on,
    # also if two threads notice it at the same time. The runtime keeps 4 MB for
    # each core, and what is left here is enough for a store, but not for a
    # larger one.
    cores = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else os.cpu_count()
    limit = f"{28 + 4 * cores}M"
    message = "Error: I ran out of memory: this query exhausted the heap limit (three quarters of physical memory, or `--memory`)."
    with ThreadPoolExecutor(4) as pool:
        for result in pool.map(lambda _: cli("query", "--memory", limit, str(lists), "total 1000000 T"), range(40)):
            assert result.returncode == 2 and result.stdout == "" and result.stderr == message + "\n", (limit, result)
        for session in pool.map(lambda _: cli("repl", "--memory", limit, str(lists), stdin="total 1000000 T?\nX is 20 + 3?\n"), range(20)):
            assert session.returncode == 0 and session.stdout.count("out of memory") == 1 and "X = 23" in session.stdout, (limit, session)
    # Undefined answers are not answers.
    undefined = root / "undefined.infera"
    undefined.write_text("p : table.\np <- not p.\n")
    result = cli("query", str(undefined), "p")
    assert result.returncode == 1 and "undefined" in result.stdout, result
    # A program receives every argument after its file, +RTS included.
    echo = root / "echo.infera"
    echo.write_text("main : io.\nmain Args -> say (wr Args).\n")
    result = cli("run", str(echo), "a", "+RTS", "-s", "-RTS", "--json")
    assert result.returncode == 0 and result.stdout == '["a", "+RTS", "-s", "-RTS", "--json"]', result
    result = cli("run", "--memory", "1G", str(echo))
    assert result.returncode == 0 and result.stdout == "[]", result
    # Wrong usage, unreadable files and old forms: status 2 and a hint on stderr.
    for arguments, hint in [((), "You didn't give a command."), (("frobnicate",), "I don't know the command `frobnicate`."),
                            ((str(queries),), "infera query"), (("--trace", str(queries)), "infera trace"),
                            (("query", "--bogus", str(queries)), "I don't know the option `--bogus`."),
                            (("query", str(queries), "--limit", "0"), "positive"),
                            (("query", "--memory", "lots", str(queries)), "`--memory` needs a size, but I found `lots`."),
                            (("query", str(queries), "a", "b"), "one GOAL"),
                            (("query", str(root / "missing.infera")), "I can't read `"),
                            (("check", str(root / "missing.infera")), "I can't read `"),
                            (("run", str(root / "missing.infera")), "I can't read `"),
                            (("repl", "a", "b"), "one FILE"), (("help", "nothing"), "I don't know a command named `nothing`.")]:
        result = cli(*arguments)
        assert result.returncode == 2 and hint in result.stderr and result.stdout == "", (arguments, result)
        first = result.stderr.splitlines()[0]
        assert first.startswith("infera: ") and styled(first[len("infera: "):]), (arguments, result)
    # Help and the version go to stdout.
    for arguments, text in [(("help",), "Usage: infera COMMAND"), (("--help",), "Commands:"),
                            (("help", "query"), "--limit N"), (("query", "--help"), "--limit N"),
                            (("check", "-h"), "--stdin PATH"), (("--version",), "infera ")]:
        result = cli(*arguments)
        assert result.returncode == 0 and text in result.stdout and result.stderr == "", (arguments, result)
    # check: unchanged statuses for findings, and options after the files.
    broken = root / "broken.infera"
    broken.write_text("p <- missing.\n")
    result = cli("check", str(broken), "--json")
    assert result.returncode == 1 and json.loads(result.stdout)["diagnostics"], result
    # The prompt shows its banner and keeps history in the state directory.
    state = root / "state"
    result = subprocess.run([binary, "repl"], cwd=root, input="p 1.\np X?\n:quit\n",
                            capture_output=True, text=True, timeout=20,
                            env=dict(os.environ, XDG_STATE_HOME=str(state)))
    assert result.returncode == 0 and "Infera " in result.stdout and "X = 1" in result.stdout, result
    assert (state / "infera" / "history").exists() and not (root / ".infera_history").exists(), result
    # Every command that loads a program has no result for one that does not
    # parse, and says where; check has found an error.
    unparsed = root / "unparsed.infera"
    unparsed.write_text("p 1.\np <- <- 2.\n> p X?\n")
    for arguments, status in [(("run",), 2), (("query",), 2), (("trace",), 2), (("check",), 1)]:
        result = cli(*arguments, str(unparsed))
        assert result.returncode == status and "unparsed.infera:2:" in result.stderr, (arguments, result)
    # A fault and a limit are no result for the other commands as well, and
    # JSON says which goal had one.
    result = cli("query", "--json", str(queries), "X is 1 / 0")
    row = json.loads(result.stdout)["queries"][0]
    assert result.returncode == 2 and row["answers"] == [] and row["errorCodes"] == ["division-by-zero"] and len(row["errors"]) == 1, result
    result = cli("query", "--json", str(queries), "X in 1..3, X #> 1")
    row = json.loads(result.stdout)["queries"][0]
    assert result.returncode == 0 and row["answers"][0]["constraints"] == ["X in 2..3"], result
    assert set(row) == {"goal", "answers", "errors", "errorCodes", "limited", "incomplete"}, row
    # Every fault has its own stable code and a full sentence: none is a
    # bare fragment, and none falls back to a shared code.
    for goal, code in [("assert (edge a b)", "not-dynamic"), ('text (fmt "~d ~d" [1]) S', "fmt-arguments"),
                       ('text (fmt "~q" [1]) S', "fmt-directive"), ("X in 1..3, put_attr X clpz 1", "read-only-attribute")]:
        result = cli("query", "--json", str(queries), goal)
        row = json.loads(result.stdout)["queries"][0]
        assert result.returncode == 2 and row["errorCodes"] == [code], (goal, result)
        assert row["errors"][0][0].isupper() or row["errors"][0][0] == "`", row
        assert row["errors"][0].endswith("."), row
    for arguments in [("query", str(queries), "X is 1 / 0"), ("trace", str(queries), "X is 1 / 0")]:
        assert cli(*arguments).returncode == 2, arguments
    assert cli("trace", str(queries), "edge c X").returncode == 1
    result = cli("trace", "--limit", "2", str(queries), "nat N")
    assert result.returncode == 0 and result.stdout.splitlines() == ["N = 0", "N = 1"], result
    deep = root / "deep.infera"
    deep.write_text("<- notable.\ndown 0.\ndown N <- N > 0, M is N - 1, down M, true.\n"
                    "main : io.\nmain _ -> { down 1000 }, say \"done\".\n")
    assert cli("run", str(deep)).stdout == "done"
    result = cli("run", "--max-depth", "50", str(deep))
    assert result.returncode == 2 and "limit" in result.stderr and result.stdout == "", result
    # The fields of a diagnostic and a predicate are part of the interface.
    found = json.loads(cli("check", "--json", str(broken)).stdout)
    assert set(found) == {"diagnostics", "predicates"}, found
    assert set(found["diagnostics"][0]) == {"file", "severity", "code", "message", "range"}, found
    assert set(found["predicates"][0]) == {"file", "name", "arity", "line", "recursion", "unsafeReason",
                                           "tabled", "verdict"}, found
    # The commands of 2.x that are gone.
    for arguments, hint in [(("reg", str(queries)), "Import a file by its path"), (("--verson",), "I don't know the option `--verson`."),
                            (("chekc", str(queries)), "I don't know the command `chekc`.")]:
        result = cli(*arguments)
        assert result.returncode == 2 and hint in result.stderr and result.stdout == "", (arguments, result)
        first = result.stderr.splitlines()[0]
        assert first.startswith("infera: ") and styled(first[len("infera: "):]), (arguments, result)
    print("Command line and exit status acceptance passed")

    # Well-founded CLI reporting (docs/2026-12-08-WELL-FOUNDED.md, "Not done").
    def wf_check(name, source, stdin=False):
        target = root / name
        target.write_text(source)
        args = [binary, "check", "--json"] + (["--stdin", str(target)] if stdin else [str(target)])
        result = subprocess.run(args, cwd=root, input=source if stdin else None,
                                capture_output=True, text=True, timeout=20)
        rows = [d for d in json.loads(result.stdout)["diagnostics"]
                if d["code"].startswith("well-founded")]
        return result, rows

    def wf_run(name, source):
        target = root / name
        target.write_text(source)
        return subprocess.run([binary, "run", str(target)], cwd=root,
                              capture_output=True, text=True, timeout=20)

    undefined_note = "undefined: main is undefined in the well-founded model"

    # check: one note per tabled predicate of a negative cycle, located at its
    # first clause, and one note that Core evaluates the program under well-founded semantics.
    game = (examples / "win_game.infera").read_text()
    result, game_rows = wf_check("win_game.infera", game)
    assert result.returncode == 0, result
    assert [(d["code"], d["severity"], d["range"]["start"]["line"]) for d in game_rows] == [
        ("well-founded-semantics", "information", 34),
        ("well-founded-semantics", "information", 16),
        ("well-founded-core", "information", 16)], game_rows
    assert "`shaves/2`" in game_rows[0]["message"] and "well-founded semantics" in game_rows[0]["message"], game_rows
    assert "(`win/1`)" in game_rows[1]["message"] and "true, false, or undefined" in game_rows[1]["message"], game_rows
    assert "reference engine" not in str(game_rows), game_rows
    assert "Core" in game_rows[2]["message"] and "`shaves/2`; `win/1`" in game_rows[2]["message"], game_rows
    # Mutual negation names both predicates of the cycle.
    _, three_rows = wf_check("three_valued.infera", (examples / "three_valued.infera").read_text())
    mutual = [d["message"] for d in three_rows if d["message"].startswith("I evaluate `dry/0`")]
    assert len(mutual) == 1 and "(`dry/0`, `rain/0`)" in mutual[0], three_rows
    # The unsaved-buffer path reports the same notes.
    _, buffer_rows = wf_check("win_game.infera", game, stdin=True)
    assert [(d["code"], d["message"], d["range"]) for d in buffer_rows] == [(d["code"], d["message"], d["range"]) for d in game_rows], (buffer_rows, game_rows)
    # Text output carries the notes on stderr and still says ok.
    text_result = subprocess.run([binary, "check", str(root / "win_game.infera")], cwd=root,
                                 capture_output=True, text=True, timeout=20)
    assert text_result.returncode == 0 and ": ok" in text_result.stdout, text_result
    assert "information [well-founded-semantics]" in text_result.stderr, text_result
    assert "information [well-founded-core]" in text_result.stderr, text_result
    # Stratified negation, and negation through untabled recursion, are
    # two-valued and not routed, so they get no note.
    for name, source in [
        ("stratified.infera", "p a.\nq X <- p X, not (r X).\nr b.\n> q X?\n"),
        ("untabled.infera", "<- notable.\ns <- not s.\n> s?\n"),
        ("plain.infera", "p 1.\n> p X?\n"),
    ]:
        result, game_rows = wf_check(name, source)
        assert result.returncode == 0 and game_rows == [], (name, game_rows)
    # Only the shipped examples that negate through tabled recursion are noted.
    noted = sorted(example.name for example in examples.glob("*.infera")
                   if wf_check(example.name, example.read_text())[1])
    # The small Prolog interpreter implements cut by testing solve/2 in
    # a recursive conditional and trying the remaining rules on failure.
    assert noted == ["prolog_in_infera.infera", "three_valued.infera", "win_game.infera"], noted
    print("Well-founded check diagnostics acceptance passed")

    # run: an undefined main is not a success. It exits 1 like a failed main,
    # but says so on stderr; a true main exits 0 and a failed one is silent.
    result = wf_run("wf_true.infera", 'main : io.\nmain _ -> {true}, say "yes".\n')
    assert result.returncode == 0 and result.stdout == "yes" and result.stderr == "", result
    result = wf_run("wf_fail.infera", 'main : io.\nmain _ -> {fail}, say "no".\n')
    assert result.returncode == 1 and result.stdout == "" and result.stderr == "", result
    for name, body, output in [
        ("wf_undef.infera", '{r}, say "r".', "r"),
        ("wf_not.infera", '{not r}, say "nr".', "nr"),
        ("wf_later.infera", 'say "before", {r}, say "after".', "beforeafter"),
        ("wf_ite.infera", '({r} -> say "then" ; say "else").', "then"),
        ("wf_conj.infera", '{r, true}, say "c".', "c"),
        ("wf_rule.infera", '{u}, say "u".', "u"),
        ("wf_game.infera", '{win a}, say "a".', "a"),
    ]:
        source = ("r <- not r.\nu <- r.\nmove a b.\nmove b a.\nwin X <- move X Y, not (win Y).\n"
                  "main : io.\nmain _ -> " + body + "\n")
        result = wf_run(name, source)
        assert result.returncode == 1 and result.stdout == output, (name, result)
        assert result.stderr.strip() == undefined_note, (name, result)
    # A parse that rests on an undefined goal is undefined too.
    (root / "wf_in.txt").write_text("ok")
    result = wf_run("wf_phrase.infera",
                    'r <- not r.\nline -> "ok", {r}.\nmain : io.\nmain _ -> phrase_from_file (line) "wf_in.txt", say "parsed".\n')
    assert result.returncode == 1 and result.stdout == "parsed" and result.stderr.strip() == undefined_note, result
    # Decided goals in the same program keep their status: a won position is
    # true, a lost one is false.
    result = wf_run("wf_won.infera",
                    'move a b.\nmove b a.\nmove b c.\nmove c d.\nwin X <- move X Y, not (win Y).\n'
                    'main : io.\nmain _ -> {win c}, say "c".\n')
    assert result.returncode == 0 and result.stdout == "c" and result.stderr == "", result
    result = wf_run("wf_lost.infera",
                    'move a b.\nmove b a.\nmove b c.\nmove c d.\nwin X <- move X Y, not (win Y).\n'
                    'main : io.\nmain _ -> {not (win d)}, say "d".\n')
    assert result.returncode == 0 and result.stdout == "d" and result.stderr == "", result
    # An undefined goal followed by failure makes main fail, not undefined.
    result = wf_run("wf_undef_fail.infera", 'r <- not r.\nmain : io.\nmain _ -> {r}, {fail}.\n')
    assert result.returncode == 1 and result.stderr == "", result
    # An explicit halt keeps its own status.
    result = wf_run("wf_halt.infera", 'r <- not r.\nmain : io.\nmain _ -> {r}, halt 0.\n')
    assert result.returncode == 0 and result.stderr == "", result
    result = wf_run("wf_halt3.infera", 'r <- not r.\nmain : io.\nmain _ -> {r}, halt 3.\n')
    assert result.returncode == 3 and result.stderr == "", result
    # Dynamic predicates run pure goals with the full solver state.
    result = wf_run("wf_dynamic.infera",
                    'c : dynamic.\nr <- not r.\nmain : io.\nmain _ -> {assert (c 1)}, {r}, say "dyn".\n')
    assert result.returncode == 1 and result.stdout == "dyn" and result.stderr.strip() == undefined_note, result
    result = wf_run("wf_dynamic_true.infera",
                    'c : dynamic.\nmain : io.\nmain _ -> {assert (c 1)}, {c 1}, say "dyn".\n')
    assert result.returncode == 0 and result.stdout == "dyn" and result.stderr == "", result
    # A fault keeps exit 2.
    result = wf_run("wf_fault.infera", 'r <- not r.\nmain : io.\nmain _ -> {r}, {X is 1 / 0}.\n')
    assert result.returncode == 2 and "Fault" in result.stderr, result
    print("Well-founded run exit status acceptance passed")
