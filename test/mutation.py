"""Run existing properties against isolated mutations of unification and integer arithmetic."""
import json
from pathlib import Path
import subprocess
import tempfile

UNIFICATION = {
    "allow-recursive-binding": ("Compound _ as -> any (occurs s v) as", "Compound _ _ -> False"),
    "accept-distinct-atoms": ("(Atom x, Atom y) | x == y", "(Atom _, Atom _)"),
    "ignore-constructor-name": ("f == g && length xs == length ys", "length xs == length ys"),
    "refuse-ground-integers": ("(IntLit x, IntLit y) | x == y", "(IntLit x, IntLit y) | x /= y"),
}
ARITHMETIC = {
    "add-instead-of-subtract": ("numericBinOp (-) (-)", "numericBinOp (+) (+)"),
    "add-instead-of-multiply": ("numericBinOp (*) (*)", "numericBinOp (+) (+)"),
    "reverse-minimum": ("numericBinOp min min", "numericBinOp max max"),
}


def main():
    plan = json.loads(Path("dist-newstyle/cache/plan.json").read_text())
    unit, = [x["id"] for x in plan["install-plan"] if x.get("component-name") == "lib:internal"
             and x["pkg-name"] == "infera"]
    run_module(unit, "Unify", "unifyPlain", "finiteUnificationProperty", UNIFICATION)
    run_module(unit, "Arith", "evalIntExpr", "finiteArithmeticProperty", ARITHMETIC)


def run_module(unit, module, function, prop, mutants):
    original = Path(f"src/Infera/{module}.hs").read_text()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        (work / "Main.hs").write_text(f"""module Main where
import Candidate ({function})
import CorrectnessTest ({prop})
import Hedgehog
import System.Exit
main = do
  ok <- check ({prop} {function})
  if ok then pure () else exitWith (ExitFailure 7)
""")
        killed = []
        for name, change in [("baseline", None), *mutants.items()]:
            source = original
            if change:
                old, new = change
                if source.count(old) != 1:
                    raise ValueError(f"stale mutation {name}")
                source = source.replace(old, new)
            (work / "Candidate.hs").write_text(source.replace(f"module Infera.{module}", "module Candidate", 1))
            cmd = ["cabal", "exec", "--", "ghc", "-v0", "-O0", "-package-id", unit,
                   "-package", "hedgehog", "-itest", "-i" + tmp, "-outputdir", tmp,
                   str(work / "Main.hs"), "-o", str(work / "probe")]
            subprocess.run(cmd, check=True)
            result = subprocess.run([work / "probe"], capture_output=True, text=True, timeout=90)
            if result.returncode == 7 and name != "baseline" and "failed" in result.stdout:
                killed.append(name)
            elif result.returncode:
                raise RuntimeError((name, result.returncode, result.stdout[-1800:], result.stderr))
        survivors = sorted(mutants.keys() - set(killed))
        print(json.dumps(dict(module=module, killed=killed, survived=survivors), indent=2))
        if survivors:
            raise SystemExit(1)


if __name__ == "__main__":
    main()
