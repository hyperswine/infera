"""Paired Infera programs. The model operates on rows, never on parsed text."""
import argparse
from collections import Counter
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import select
import signal
import subprocess
import tempfile
import time

VERSION = 1
FAMILIES = ("facts", "join", "rollback", "duplicates")
CODES = ("undefined-predicate", "wrong-arity", "call-sort-mismatch", "load-error")
SECONDS = 2
MAX_OUTPUT = 65536
ENV = {"LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "INFERA_MAX_DEPTH": "256"}


class Failure(Exception):
    def __init__(self, kind, detail):
        self.kind, self.detail = kind, detail
        super().__init__(f"{kind}: {detail}")


def require(test, kind, detail):
    if not test:
        raise Failure(kind, detail)


def generate(seed):
    rng = random.Random(seed)
    family = FAMILIES[seed % 4]
    key = "k" + str(rng.randrange(1000000))
    rows = [[key, rng.randrange(5)]]
    for _ in range(rng.randint(2, 6)):
        rows.append([rng.choice([key, key, "other"]), rng.randrange(5)])
    if family == "duplicates":
        rows.append(rows[0][:])
    rng.shuffle(rows)
    links = [[i, rng.randrange(100)] for i in range(5)]
    rng.shuffle(links)
    links.append([rng.choice(rows)[1], rng.randrange(100)])
    return dict(seed=seed, family=family, key=key, rows=rows,
                links=links if family == "join" else [],
                tabled=family == "duplicates" and bool(seed & 16),
                code=CODES[(seed // 4) % 4], variable=rng.choice(["X", "Cost", "Result"]))


def model(data):
    values = [n for key, n in data["rows"] if key == data["key"]]
    if data["family"] == "join":
        values = [v for n in values for i, v in data["links"] if n == i]
    # Rollback's first branch requires a value outside the finite domain.
    return sorted(set(values)) if data["tabled"] else values


def render(data, variant=False):
    family, key, var = data["family"], data["key"], data["variable"]
    lines = ["<- noprelude.", "price : table." if data["tabled"] else "price : notable.",
             "units : det (int: <=).", "units 1."]
    if variant:
        lines[3:] = ["units  1.", "unused never 42."]
        var = "Renamed"
    if family in ("join", "rollback"):
        lines.append("row : notable.")
        if family == "join":
            lines += ["link : notable.", "price K V <- row K I, link I V."]
            lines += [f"link {i} {v}." for i, v in data["links"]]
        else:
            lines += ["price K V <- row K V, V = 100.", "price K V <- row K V, _ = K, _ = V."]
        name = "row"
    else:
        name = "price"
    lines += [f"{name} {k} {v}." for k, v in data["rows"]]
    # A single-token edit on the last line, independent of the checker.
    goals = [f"price {key} {var}", f"price absent {var}, units 1"]
    lines.append(f"> {goals[0]}?")
    before = "> price absent "
    code = data["code"]
    prefix, old, new = {
        CODES[0]: ("> ", "price", "prcie"),
        CODES[1]: (before, var, ""),
        CODES[2]: (before + var + ", units ", "1", '"bad"'),
        CODES[3]: ("> " + goals[1], "?", ""),
    }[code]
    line = "> " + goals[1] + "?"
    require(line.startswith(prefix + old), "generator", line)
    mutated = prefix + new + line[len(prefix + old):]
    start, end = (2, 7) if code in CODES[:2] else (len(prefix), len(prefix + new))
    header = "\n".join(lines) + "\n"
    expected = model(data)
    require(0 < len(expected) <= 64, "generator", expected)
    return dict(data=data, valid=header + line + "\n", invalid=header + mutated + "\n",
                edit=dict(offset=len(header + prefix), old=old, new=new),
                location={"start": dict(line=len(lines), character=start),
                          "end": dict(line=len(lines), character=end)},
                goals=goals, expected=[expected, []])


def repair(case):
    text, edit = case["invalid"], case["edit"]
    offset = edit["offset"]
    fixed = text[:offset] + edit["old"] + text[offset + len(edit["new"]):]
    require(fixed == case["valid"] and text != fixed, "generator", edit)
    return fixed


def validate_answers(case, answers, repeated=True):
    require(len(answers) == (4 if repeated else 2), "query-count", answers)
    if repeated:
        require(answers[:2] == answers[2:], "unstable", answers)
    for i, (got, expected) in enumerate(zip(answers[:2], case["expected"])):
        if case["data"]["tabled"]:
            got = sorted(got)  # retain erroneous extra duplicate answers
        if got != expected:
            j = next(j for j in range(max(len(got), len(expected)))
                     if got[j:j+1] != expected[j:j+1])
            raise Failure("answer", dict(query=i, event=j, expected=expected[j:j+1], actual=got[j:j+1]))


def validate(case, result, repeated=True):
    def issues(rows):
        return [r for r in rows if (r["severity"], r["code"]) != ("information", "perf-unselective-index")]
    require(not issues(result["valid"]), "valid-diagnostics", result["valid"])
    errors = issues(result["invalid"])
    require(len(errors) == 1, "rejection", errors)
    error = errors[0]
    code = case["data"]["code"]
    require(error["severity"] == "error" and error["code"] == code, "reason", error)
    require(error["range"] == case["location"], "location", error)
    hint = dict(zip(CODES, ("Did you mean `price`?", "1 argument", "an integer", "expected `?`")))
    require(hint[code] in error["message"], "hint", error)
    validate_answers(case, result["answers"], repeated)


@contextmanager
def process(command, root):
    with subprocess.Popen(command, cwd=root, env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, start_new_session=True, bufsize=0) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def receive(proc, eof=False):
    deadline = time.monotonic() + SECONDS
    buf = bytearray()
    while True:
        wait = deadline - time.monotonic()
        require(wait > 0 and select.select([proc.stdout], [], [], wait)[0], "timeout", str(buf[:300]))
        chunk = os.read(proc.stdout.fileno(), 8192)
        if not chunk:
            require(eof, "worker-exit", str(buf[:2000]))
            return bytes(buf)
        buf.extend(chunk)
        require(len(buf) <= MAX_OUTPUT, "output-limit", len(buf))
        if not eof and b"\n" in buf:
            return bytes(buf)


@contextmanager
def worker(binary):
    with tempfile.TemporaryDirectory() as root, process(
            [binary, "--generated-worker", "+RTS", "-M256m", "-N1", "-RTS"], root) as proc:
        line = receive(proc)
        require(line == b"ready\n", "dispatch-canary", repr(line))
        def run(case):
            good, bad = repair(case), case["invalid"]
            msg = f"{good.count(chr(10))} {bad.count(chr(10))}\n" + good + bad
            require(len(msg.encode()) < 4096, "input-limit", len(msg))
            try:
                proc.stdin.write(msg.encode())
            except BrokenPipeError:
                raise Failure("worker-exit", proc.poll())
            row = receive(proc)
            try:
                return json.loads(row)
            except ValueError:
                raise Failure("worker-output", row.decode(errors="replace"))
        yield run
        proc.stdin.close()
        tail = receive(proc, eof=True)
        require(not tail and proc.wait(timeout=SECONDS) == 0, "worker-output", repr(tail))

def cli(binary, case):
    with tempfile.TemporaryDirectory() as root:
        def invoke(status, *args):
            with process([binary, *args], root) as proc:
                proc.stdin.close()
                raw = receive(proc, eof=True)
                code = proc.wait(timeout=SECONDS)
                require(code == status, "cli-status", [args, code, raw[:500].decode(errors="replace")])
                try:
                    return json.loads(raw)
                except ValueError:
                    raise Failure("cli-output", repr(raw[:500]))
        for name in ("valid", "invalid"):
            Path(root, name + ".infera").write_text(case[name])
        result = {}
        for name, status in (("valid", 0), ("invalid", 1)):
            result[name] = invoke(status, "check", "--json", name + ".infera")["diagnostics"]
        # Never run an invalid source. Require exact projected bindings, no
        # residual constraints, no unknown truth values or incomplete tails.
        answers = []
        for goal, expected in zip(case["goals"], case["expected"]):
            report = invoke(0 if expected else 1, "query", "--json", "--memory", "256M", "--max-depth", "256", "--limit", "65",
                            "valid.infera", goal)
            query, = report["queries"]
            require(query["goal"] == goal and not any(query[k] for k in ("errors", "limited", "incomplete")),
                    "cli-incomplete", report)
            values = []
            for answer in query["answers"]:
                var = case["data"]["variable"]
                require(not answer["constraints"] and not answer["undefined"]
                        and list(answer["bindings"]) == [var], "cli-binding", answer)
                values.append(int(answer["bindings"][var]))
            answers.append(values)
        result["answers"] = answers
        validate(case, result, repeated=False)


def canaries():
    # Corrupt the first and second observations identically so the oracle
    # itself must catch the mistake, independently of the stability check.
    case = render(generate(3))
    good = case["expected"][0]
    for corrupt in (good[1:], [999] + good[1:]):
        try:
            validate_answers(case, [corrupt, []] * 2)
        except Failure as error:
            if error.kind == "answer":
                continue
            raise
        raise Failure("oracle-canary", corrupt)


def candidates(data):
    # Keep at least one witness, including a repeated proof in that family.
    for key in ("rows", "links"):
        for i, (name, value) in enumerate(data[key]):
            for change, replacement in (("remove", []), ("zero", [[name, 0]])):
                if change == "zero" and value == 0:
                    continue
                reduced = data[key][:i] + replacement + data[key][i+1:]
                smaller = {**data, key: reduced}
                if not model(smaller):
                    continue
                if smaller["family"] == "duplicates":
                    vs = [n for k, n in smaller["rows"] if k == smaller["key"]]
                    if len(set(vs)) == len(vs):
                        continue
                yield f"{key}[{i}] {change}", render(smaller)


def checked(case, run, mode, compiler):
    result = run(case)
    try:
        validate(case, result)
        if mode == "cli":
            cli(compiler, case)
    except Failure as error:
        error.observed = result
        raise
    return result


def reproduce(case, args, mode):
    try:
        with worker(args.worker) as run:
            checked(case, run, mode, args.compiler)
    except Failure as error:
        return error
    except (KeyError, ValueError, TypeError, OSError, subprocess.TimeoutExpired) as exc:
        return Failure("protocol", repr(exc))
    return None


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")


def archive(args, meta, case, error, mode):
    path = args.output / ("seed-" + str(case["data"]["seed"]))
    path.mkdir(parents=True, exist_ok=True)
    def save(folder, sample, problem, steps):
        folder.mkdir(exist_ok=True)
        for key in ("valid", "invalid"):
            (folder / (key + ".infera")).write_text(sample[key])
        write_json(folder / "case.json", dict(meta=meta, case=sample, mode=mode, shrink=steps,
                   failure=problem.kind, detail=problem.detail, observed=getattr(problem, "observed", None)))
    save(path, case, error, [])
    print("Replay with infera-test --replay-case", path / "case.json", flush=True)
    if mode == "transformed" or error.kind in ("timeout", "dispatch-canary", "protocol"):
        return
    steps = []
    budget = 40
    while budget > 0:
        for step, smaller in candidates(case["data"]):
            if budget <= 0:
                break
            budget -= 1
            found = reproduce(smaller, args, mode)
            if found and found.kind == error.kind:
                steps.append(step)
                case = smaller
                break
        else:
            break
    again = reproduce(case, args, mode)
    if again and again.kind == error.kind:
        save(path / "minimal", case, again, steps)


def identity(binary):
    return hashlib.sha256(Path(binary).read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", required=True, type=Path)
    parser.add_argument("--compiler", type=Path)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--count", type=int, default=128)
    parser.add_argument("--output", type=Path, default=Path("dist-newstyle/generated"))
    parser.add_argument("--replay-case", type=Path)
    parser.add_argument("--compare", type=Path, help="summary from the same seeds on a previous revision")
    args = parser.parse_args()
    if args.count <= 0 or args.seed < 0:
        parser.error("use a nonnegative seed and a positive count")
    args.worker = args.worker.resolve()
    if args.compiler:
        args.compiler = args.compiler.resolve()
    canaries()
    if args.replay_case:
        report = json.loads(args.replay_case.read_text())
        mode, case = report["mode"], report["case"]
        if mode == "cli":
            if not args.compiler:
                parser.error("replaying a CLI failure requires --compiler")
            # Only the reviewed grammar may reach an external query process,
            # including when a failure has had facts removed by the shrinker.
            trusted = render(generate(case["data"]["seed"]))
            for step in report["shrink"]:
                trusted = next((c for key, c in candidates(trusted["data"]) if key == step), None)
                require(trusted is not None, "replay", "invalid shrink path")
            require(trusted == case, "replay", "unrecognized CLI input")
        failed = reproduce(case, args, mode)
        if failed:
            raise failed
        print("Passed saved case", args.replay_case)
        return
    args.output.mkdir(parents=True, exist_ok=True)
    revision = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True)
    meta = dict(version=VERSION, revision=revision.stdout.strip(), target=platform.platform(),
                worker_sha256=identity(args.worker), compiler_sha256=identity(args.compiler) if args.compiler else None,
                seed=args.seed, count=args.count, seconds=SECONDS, heap_mib=256, max_events=64,
                output_bytes=MAX_OUTPUT, env=ENV, engines=["Core strict", "Reference", "row model"])
    coverage = Counter()
    sources = set()
    digest = hashlib.sha256()
    check_ps = query_ps = samples = duplicates = tabled = variants = fresh = 0
    start = time.monotonic()
    with worker(args.worker) as run:
        for offset in range(args.count):
            seed = args.seed + offset
            mode = "worker"
            try:
                data = generate(seed)
                case = render(data)
            except Exception as exc:
                write_json(args.output / "generator-error.json", dict(meta=meta, seed=seed, detail=repr(exc)))
                raise
            try:
                outcome = checked(case, run, mode, args.compiler)
                check_ps += outcome["check_ps"]
                query_ps += outcome["query_ps"]
                fingerprint = hashlib.sha256(case["valid"].encode()).digest()
                sources.add(fingerprint)
                digest.update(fingerprint + case["invalid"].encode() + json.dumps(outcome["answers"]).encode())
                coverage[data["family"] + "/" + data["code"]] += 1
                tabled += data["tabled"]
                values = case["expected"][0]
                duplicates += len(set(values)) < len(values)
                if offset < 32:
                    mode = "transformed"
                    alt = render(data, variant=True)
                    changed = checked(alt, run, mode, args.compiler)
                    require(changed["answers"] == outcome["answers"], "transformation", changed)
                    variants += 1
                if offset < 4:
                    mode = "fresh"
                    with worker(args.worker) as isolated:
                        repeated = checked(case, isolated, mode, args.compiler)
                        require(repeated["answers"] == outcome["answers"], "fresh", repeated)
                    fresh += 1
                if args.compiler and offset < 32:
                    mode = "cli"
                    cli(args.compiler, case)
                    samples += 1
            except (Failure, KeyError, ValueError, TypeError, OSError, subprocess.TimeoutExpired) as exc:
                error = exc if isinstance(exc, Failure) else Failure("protocol", repr(exc))
                archive(args, meta, alt if mode == "transformed" else case, error, mode)
                raise error
    elapsed = time.monotonic() - start
    if args.count % 16 == 0:
        require(len(coverage) == 16 and set(coverage.values()) == {args.count // 16}, "coverage", coverage)
    summary = dict(meta=meta, coverage=coverage, valid=args.count, rejected=args.count,
                   repairs=args.count, queries=args.count*4, unique=len(sources), tabled=tabled,
                   duplicate_answers=duplicates, cli_samples=samples, fresh=fresh, transformed=variants,
                   skipped=0, limited=0, fallback=0, unexpected_effects=0, generator_failures=0,
                   digest=digest.hexdigest(), elapsed=round(elapsed, 3),
                   checks_per_cpu_s=round(2e12*args.count/max(1, check_ps)),
                   queries_per_cpu_s=round(4e12*args.count/max(1, query_ps)))
    if args.compare:
        old = json.loads(args.compare.read_text())
        require(old["digest"] == summary["digest"], "revision", [old["digest"], summary["digest"]])
    write_json(args.output / "summary.json", summary)
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
