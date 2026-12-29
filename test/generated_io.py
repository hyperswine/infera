"""Generated scripted IO host verification against independent Python models.

Runs bounded, reproducible IO programs in isolated temporary workspaces with
scripted stdin, file handles, ordered stdout/stderr logs, committed-IO
backtracking checks, and halt exit statuses.
"""
import argparse
from collections import Counter
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import random
import select
import signal
import subprocess
import tempfile
import time

FAMILIES = (
    "io-scripted-stdin",
    "io-handle-lifecycle",
    "io-committed-backtrack",
    "io-stderr-halt",
    "io-pure-rejection",
)
SECONDS = 5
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
        stderr=subprocess.PIPE,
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


def run_cmd(binary, root, args, stdin_text=""):
    with process([binary, *args], root) as proc:
        if stdin_text:
            proc.stdin.write(stdin_text.encode())
        proc.stdin.close()
        deadline = time.monotonic() + SECONDS
        out_buf = bytearray()
        err_buf = bytearray()
        open_fds = {proc.stdout.fileno(): out_buf, proc.stderr.fileno(): err_buf}
        while open_fds:
            wait = deadline - time.monotonic()
            require(wait > 0, "timeout", [args, out_buf[:200], err_buf[:200]])
            ready, _, _ = select.select(list(open_fds), [], [], wait)
            require(ready, "timeout", args)
            for fd in ready:
                chunk = os.read(fd, 8192)
                if not chunk:
                    del open_fds[fd]
                else:
                    open_fds[fd].extend(chunk)
                    require(len(open_fds[fd]) <= MAX_OUTPUT, "output-limit", args)
        code = proc.wait(timeout=SECONDS)
        require(code >= 0, "compiler-signal", [args, code, err_buf[:200]])
        return code, out_buf.decode(errors="replace"), err_buf.decode(errors="replace")


def gen_scripted_stdin(seed):
    rng = random.Random(seed)
    n = rng.randint(1, 5)
    words = [f"item_{rng.randrange(1000)}" for _ in range(n)]
    stdin_text = "".join(w + "\n" for w in words)
    source = "\n".join([
        "main : io.",
        "main _ -> loop 1.",
        "loop : io.",
        "loop N -> read_line stdin R,",
        "  ({ R = eof } -> say \"done\\n\"",
        "  ; { R = ok Line } -> say (fmt \"~d:~s\\n\" [N, Line]), { N1 is N + 1 }, loop N1",
        "  ; halt 2).",
    ]) + "\n"
    expected_stdout = "".join(f"{i}:{w}\n" for i, w in enumerate(words, 1)) + "done\n"
    return dict(
        seed=seed,
        family="io-scripted-stdin",
        source=source,
        stdin=stdin_text,
        expected_stdout=expected_stdout,
    )


def gen_handle_lifecycle(seed):
    rng = random.Random(seed)
    lines = [f"row_{i}_{rng.randrange(1000)}" for i in range(rng.randint(2, 4))]
    filename = f"log_{seed}.txt"
    writes = ",\n  ".join(
        f'write H "{ln}\\n" W{i}, {{ W{i} = ok }}' for i, ln in enumerate(lines)
    )
    source = "\n".join([
        "main : io.",
        f'main _ -> open (file "{filename}") write RW, {{ RW = ok H }},',
        f"  {writes},",
        "  close H,",
        f'  open (file "{filename}") read RR, {{ RR = ok H2 }},',
        "  dump H2,",
        "  close H2.",
        "dump : io.",
        "dump H -> read_line H R,",
        "  ({ R = eof } -> say \"EOF\\n\"",
        "  ; { R = ok Line } -> say (fmt \">~s\\n\" [Line]), dump H",
        "  ; halt 3).",
    ]) + "\n"
    use_after_close = "\n".join([
        "main : io.",
        f'main _ -> open (file "{filename}") write RW, {{ RW = ok H }},',
        "  close H,",
        '  write H "late\\n" _.',
    ]) + "\n"
    return dict(
        seed=seed,
        family="io-handle-lifecycle",
        source=source,
        use_after_close=use_after_close,
        filename=filename,
        expected_file="".join(ln + "\n" for ln in lines),
        expected_stdout="".join(f">{ln}\n" for ln in lines) + "EOF\n",
    )


def gen_committed_backtrack(seed):
    rng = random.Random(seed)
    a, b = rng.randint(1, 50), rng.randint(51, 99)
    nondet_src = "\n".join([
        "pick : notable.",
        f"pick {a}.",
        f"pick {b}.",
        "main : io.",
        'main _ -> { pick X }, say (fmt "~d\\n" [X]).',
    ]) + "\n"
    committed_src = "\n".join([
        "pick : notable.",
        f"pick {a}.",
        f"pick {b}.",
        "main : io.",
        'main _ -> { once (pick X) }, say (fmt "~d\\n" [X]).',
    ]) + "\n"
    return dict(
        seed=seed,
        family="io-committed-backtrack",
        nondet_src=nondet_src,
        committed_src=committed_src,
        expected_stdout=f"{a}\n",
    )


def gen_stderr_halt(seed):
    rng = random.Random(seed)
    code = rng.randint(1, 7)
    tag = f"tag_{rng.randrange(10000)}"
    source = "\n".join([
        "main : io.",
        f'main _ -> say "out:{tag}\\n", say_to stderr "err:{tag}\\n", halt {code}, say "unreachable\\n".',
    ]) + "\n"
    return dict(
        seed=seed,
        family="io-stderr-halt",
        source=source,
        expected_code=code,
        expected_stdout=f"out:{tag}\n",
        expected_stderr=f"err:{tag}\n",
    )


def gen_pure_rejection(seed):
    rng = random.Random(seed)
    tag = f"secret_{rng.randrange(10000)}"
    source = "\n".join([
        "main : io.",
        f'main _ -> say "{tag}\\n".',
        "> main []?",
    ]) + "\n"
    return dict(
        seed=seed,
        family="io-pure-rejection",
        source=source,
        forbidden=tag,
    )


def generate(seed):
    family = FAMILIES[seed % len(FAMILIES)]
    if family == "io-scripted-stdin":
        return gen_scripted_stdin(seed)
    if family == "io-handle-lifecycle":
        return gen_handle_lifecycle(seed)
    if family == "io-committed-backtrack":
        return gen_committed_backtrack(seed)
    if family == "io-stderr-halt":
        return gen_stderr_halt(seed)
    return gen_pure_rejection(seed)


def verify_case(binary, case):
    with tempfile.TemporaryDirectory() as root:
        family = case["family"]

        if family == "io-scripted-stdin":
            p = Path(root, "prog.infera")
            p.write_text(case["source"])
            # Checking must succeed and produce zero side-effect output.
            code, out, err = run_cmd(binary, root, ["check", "--json", "prog.infera"])
            require(code == 0 and not err, "check-failed", [code, out, err])
            diags = json.loads(out)["diagnostics"]
            require(not [d for d in diags if d["severity"] == "error"], "check-errors", diags)
            # Running with scripted stdin must match exact ordered stdout.
            code, out, err = run_cmd(binary, root, ["run", "prog.infera"], stdin_text=case["stdin"])
            require(code == 0 and not err, "run-failed", [code, out, err])
            require(out == case["expected_stdout"], "stdin-mismatch", [case["expected_stdout"], out])
            return out

        if family == "io-handle-lifecycle":
            p = Path(root, "prog.infera")
            p.write_text(case["source"])
            code, out, err = run_cmd(binary, root, ["check", "--json", "prog.infera"])
            require(code == 0 and not err, "check-failed", [code, out, err])
            code, out, err = run_cmd(binary, root, ["run", "prog.infera"])
            require(code == 0 and not err, "handle-run-failed", [code, out, err])
            require(out == case["expected_stdout"], "handle-stdout-mismatch", [case["expected_stdout"], out])
            actual_file = Path(root, case["filename"]).read_text()
            require(actual_file == case["expected_file"], "handle-file-mismatch", [case["expected_file"], actual_file])
            # Use-after-close must fail cleanly.
            bad = Path(root, "bad.infera")
            bad.write_text(case["use_after_close"])
            code, out, err = run_cmd(binary, root, ["run", "bad.infera"])
            require(code == 2 and not out and err.startswith("Fault: This handle is closed or invalid.\nGoal: write "),
                    "use-after-close-fault", [code, out, err])
            require(Path(root, case["filename"]).read_bytes() == b"", "write-after-close", err)
            return out

        if family == "io-committed-backtrack":
            nondet = Path(root, "nondet.infera")
            nondet.write_text(case["nondet_src"])
            code, out, err = run_cmd(binary, root, ["run", "nondet.infera"])
            require(code == 2 and not out and err.startswith("Fault: I can't backtrack across an effect or an `io` return.\n"),
                    "nondet-io-not-rejected", [code, out, err])
            committed = Path(root, "committed.infera")
            committed.write_text(case["committed_src"])
            code, out, err = run_cmd(binary, root, ["run", "committed.infera"])
            require(code == 0 and not err and out == case["expected_stdout"],
                    "committed-io-mismatch", [code, out, err, case["expected_stdout"]])
            return out

        if family == "io-stderr-halt":
            p = Path(root, "prog.infera")
            p.write_text(case["source"])
            code, out, err = run_cmd(binary, root, ["run", "prog.infera"])
            require(code == case["expected_code"], "halt-code-mismatch", [case["expected_code"], code])
            require(out == case["expected_stdout"], "halt-stdout-mismatch", [case["expected_stdout"], out])
            require(err == case["expected_stderr"], "halt-stderr-mismatch", [case["expected_stderr"], err])
            return [code, out, err]

        # io-pure-rejection
        p = Path(root, "prog.infera")
        p.write_text(case["source"])
        code, out, err = run_cmd(binary, root, ["check", "--json", "prog.infera"])
        require(code == 1 and not err, "pure-io-check-status", [code, out, err])
        require(case["forbidden"] not in out and case["forbidden"] not in err, "pure-io-executed-on-check", [out, err])
        diagnostics = json.loads(out)["diagnostics"]
        errors = [d["code"] for d in diagnostics if d["severity"] == "error"]
        require(errors == ["effect-in-query"], "pure-io-check-diagnostic", diagnostics)
        code, out, err = run_cmd(binary, root, ["query", "prog.infera"])
        require(code == 2 and out == "> main []\n" and err.startswith("Error: ") and "queries are pure" in err,
                "pure-io-query-diagnostic", [code, out, err])
        require(case["forbidden"] not in out and case["forbidden"] not in err,
                "pure-io-executed-on-query", [code, out, err])
        return "rejected"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", required=True, type=Path)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--count", type=int, default=40)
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
