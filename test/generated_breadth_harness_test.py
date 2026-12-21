"""Show that the breadth harness rejects wrong results, without running a compiler."""
import copy
import unittest

import generated_breadth as breadth


def observed(expected, status=None):
    """The JSON a correct engine would print for an expectation."""
    answers = [dict(bindings=b, constraints=[], undefined=u)
               for b, u in zip(expected["answers"], expected["undefined"])]
    defined = [u for u in expected["undefined"] if not u]
    result = dict(goal=expected["goal"], answers=answers, errors=[], limited=False, incomplete=False)
    return result, (0 if defined else 1) if status is None else status


class CompareTests(unittest.TestCase):
    def cases(self):
        for family in breadth.FAMILIES:
            for seed in range(6):
                for goal in breadth.build(family, seed)["goals"]:
                    if not goal["fault"]:
                        yield family, seed, goal

    def test_correct_results_pass(self):
        for family, seed, goal in self.cases():
            with self.subTest(family=family, seed=seed, goal=goal["goal"]):
                self.assertIsNone(breadth.compare(goal, *observed(goal)))

    def test_injected_defects_fail(self):
        caught = dict.fromkeys(["dropped", "repeated", "binding", "truth", "status", "residual", "limit", "fault"], 0)
        for family, seed, goal in self.cases():
            good, status = observed(goal)
            if good["answers"]:
                mutants = {"dropped": copy.deepcopy(good), "repeated": copy.deepcopy(good),
                           "truth": copy.deepcopy(good), "residual": copy.deepcopy(good)}
                mutants["dropped"]["answers"].pop()
                mutants["repeated"]["answers"].append(copy.deepcopy(good["answers"][-1]))
                mutants["truth"]["answers"][0]["undefined"] ^= True
                mutants["residual"]["answers"][0]["constraints"] = ["X in 0 .. 1"]
                if good["answers"][0]["bindings"]:
                    mutants["binding"] = copy.deepcopy(good)
                    name = sorted(mutants["binding"]["answers"][0]["bindings"])[0]
                    mutants["binding"]["answers"][0]["bindings"][name] += "0"
                for kind, mutant in mutants.items():
                    with self.subTest(family=family, seed=seed, goal=goal["goal"], defect=kind):
                        self.assertIsNotNone(breadth.compare(goal, mutant, status))
                        caught[kind] += 1
            for kind, mutant, code in [("status", good, status ^ 1), ("limit", dict(good, limited=True), status),
                                       ("fault", dict(good, errors=["division by zero"]), 2)]:
                with self.subTest(family=family, seed=seed, goal=goal["goal"], defect=kind):
                    self.assertIsNotNone(breadth.compare(goal, mutant, code))
                    caught[kind] += 1
        self.assertTrue(all(caught.values()), caught)

    def test_order_matters_only_where_specified(self):
        goal = breadth.goal("member X [1, 2]", [{"X": "1"}, {"X": "2"}])
        swapped, status = observed(goal)
        swapped["answers"].reverse()
        self.assertEqual(breadth.compare(goal, swapped, status), "answers differ")
        self.assertIsNone(breadth.compare(dict(goal, ordered=False), swapped, status))

    def test_expected_fault(self):
        goal = breadth.goal("calc 0 Y", [], fault=True)
        fault = dict(goal="calc 0 Y", answers=[], errors=["division by zero"], limited=False, incomplete=False)
        self.assertIsNone(breadth.compare(goal, fault, 2))
        self.assertIsNotNone(breadth.compare(goal, dict(fault, errors=[]), 1))
        self.assertIsNotNone(breadth.compare(goal, fault, 0))


class ModelTests(unittest.TestCase):
    def test_well_founded_model(self):
        # a and b attack each other, c is lost, d wins against c, e depends on an undefined atom.
        rules = {"a": [[("b", False)]], "b": [[("a", False)]], "c": [], "d": [[("c", False)]],
                 "e": [[("a", True), ("d", True)]], "f": [[("f", True)]], "g": [[("g", False)]]}
        true, undefined = breadth.well_founded(rules)
        self.assertEqual(true, {"d"})
        self.assertEqual(undefined, {"a", "b", "e", "g"})

    def test_unification(self):
        A, B = breadth.Var("A"), breadth.Var("B")
        subst = {}
        self.assertTrue(breadth.unify(("g", A, ("f", B)), ("g", ("f", B), A), subst))
        self.assertEqual(breadth.resolve(A, subst), ("f", B))
        self.assertFalse(breadth.unify(A, ("f", A), {}))
        self.assertFalse(breadth.unify(("g", A, A), ("g", B, ("f", B)), {}))
        self.assertFalse(breadth.unify(breadth.Atom("a"), "a", {}))
        self.assertFalse(breadth.unify([A], [A, B], {}))

    def test_arithmetic(self):
        self.assertEqual(breadth.evaluate(["/", -7, 2], 0), -4)
        self.assertEqual(breadth.evaluate(["%", -7, 2], 0), 1)
        self.assertEqual(breadth.evaluate(["%", 7, -2], 0), -1)
        self.assertEqual(breadth.evaluate(["^", "X", 70], 2), 2 ** 70)
        with self.assertRaises(ZeroDivisionError):
            breadth.evaluate(["%", 1, ["-", "X", "X"]], 5)

    def test_rendering(self):
        pair = ("pair", breadth.Atom("a"), -3)
        self.assertEqual(breadth.show([pair, "x y", 2]), '[pair a -3, "x y", 2]')
        self.assertEqual(breadth.lit([pair, -1]), "[pair a -3, -1]")

    def test_seeds_are_reproducible(self):
        for family in breadth.FAMILIES:
            self.assertEqual(breadth.build(family, 7), breadth.build(family, 7))
            distinct = {repr(breadth.build(family, seed)) for seed in range(8)}
            self.assertGreater(len(distinct), 4, family)


if __name__ == "__main__":
    unittest.main()
