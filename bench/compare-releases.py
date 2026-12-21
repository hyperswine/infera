"""Measure released and candidate binaries on the same macOS runner."""
import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stable", type=Path)
    parser.add_argument("alpha", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    env = dict(os.environ, GHCRTS="-N1", NO_COLOR="1")
    with tempfile.TemporaryDirectory() as temp:
        old = Path(temp)
        archive = subprocess.check_output(["git", "archive", "v2.7.0", "bench"])
        subprocess.run(["tar", "-xf", "-", "-C", old], input=archive, check=True)
        # The 2.7 driver uses the old prompt and output builtins. Its seven
        # goals and checksums match the 3.0 driver, which uses main and say.
        for name, binary in vars(args).items():
            driver = (old if name == "stable" else Path.cwd()) / "bench/run.py"
            command = [sys.executable, driver, "--engine", "infera", "--binary", binary.resolve(),
                       "--runs", "5", "--json"]
            result = subprocess.run(command, env=env, text=True, check=True, stdout=subprocess.PIPE)
            rows = [json.loads(line) for line in result.stdout.splitlines()]
            if len(rows) != 7 or any(row["status"] != "ok" for row in rows):
                raise ValueError(rows)
            for row in rows:
                print(name, row['case'], round(row['median_seconds'] * 1000, 2), "ms", flush=True)
            Path(f"{name}-timing.json").write_text(json.dumps(rows, indent=2))
            source = old / ("memory.nprolog" if name == "stable" else "memory.infera")
            source.write_text("<- notable.\nadd X A B <- B is A + X.\n"
                              "total R <- numlist 1 1000000 L, foldl add L 0 R.\n> total R?\n")
            cmd = [binary.resolve(), source] if name == "stable" else [binary.resolve(), "query", source]
            peaks = []
            for _ in range(3):
                run = subprocess.run(["/usr/bin/time", "-l", *cmd], cwd=temp, input=":q\n",
                                     text=True, capture_output=True, env=env, check=True, timeout=60)
                if "R = 500000500000" not in run.stdout:
                    raise ValueError(run.stdout[:300])
                peaks.append(int(re.search(r'(\d+)\s+maximum resident set size', run.stderr)[1]))
            print(name, "fold peak RSS bytes", statistics.median(peaks), flush=True)


if __name__ == "__main__":
    main()
