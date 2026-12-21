"""Malformed CLI observations that previously passed generated constraint checks."""
from copy import deepcopy
import unittest
from unittest.mock import patch

import generated_constraints as constraints


def answer(**bindings):
    return dict(bindings=bindings, undefined=False, constraints=[])


class ConstraintOracles(unittest.TestCase):
    def check_observations(self, case, rows, **flags):
        def run(binary, root, code, command, *args):
            if command == "check":
                return {"diagnostics": []}
            goal = args[-1]
            results = rows if goal == case["goal"] else [
                answer(X=str(x), Y=str(y)) for x, y in case["solutions"]]
            return {"queries": [dict(dict(goal=goal, answers=results, errors=[], incomplete=False,
                                          limited=False), **flags)]}
        with patch.object(constraints, "run_cli", run):
            constraints.verify_case("stub", case)

    def test_optimum_witness_and_flags(self):
        case = constraints.generate(1)
        x, y = case["winners"][0]
        valid = answer(C=str(case["best"]), X=str(x), Y=str(y))
        self.check_observations(case, [valid])
        bad = deepcopy(valid)
        bad["bindings"]["X"] = "999"
        for row, flags in [(bad, {}), (dict(valid, undefined=True), {}),
                           (dict(valid, constraints=["X in 0..1"]), {}),
                           (valid, {"limited": True}), (valid, {"incomplete": True})]:
            with self.subTest(row=row, flags=flags), self.assertRaises(constraints.Failure):
                self.check_observations(case, [row], **flags)

    def test_missing_boolean_answer_or_residual(self):
        case = constraints.generate(30)
        for rows in [[], [answer()]]:
            with self.subTest(rows=rows), self.assertRaises(constraints.Failure):
                self.check_observations(case, rows)


if __name__ == "__main__":
    unittest.main()
