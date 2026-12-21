"""Exercise the negative cases without depending on a buggy compiler."""
from pathlib import Path
import unittest
from unittest.mock import patch

import generated_io as io


class RejectionTests(unittest.TestCase):
    def test_invalid_rejections(self):
        for case in [io.gen_pure_rejection(4), io.gen_handle_lifecycle(1), io.gen_committed_backtrack(2)]:
            for response in [(-11, "", ""), (1, "", "unexpected failure"), (2, "", "Fault: unrelated")]:
                with self.subTest(family=case["family"], response=response):
                    def run(binary, root, args):
                        if args[0] == "check":
                            if case["family"] == "io-pure-rejection":
                                return 1, '{"diagnostics":[{"code":"effect-in-query","severity":"error"}]}', ""
                            return 0, "", ""
                        if args == ["run", "prog.infera"]:
                            Path(root, case["filename"]).write_text(case["expected_file"])
                            return 0, case["expected_stdout"], ""
                        return response

                    with patch.object(io, "run_cmd", run), self.assertRaises(io.Failure) as caught:
                        io.verify_case("stub", case)
                    self.assertIn(caught.exception.kind, {
                        "pure-io-query-diagnostic", "use-after-close-fault", "nondet-io-not-rejected"
                    })

    def test_unrelated_check_error(self):
        wrong = (1, '{"diagnostics":[{"code":"syntax","severity":"error"}]}', "")
        with patch.object(io, "run_cmd", return_value=wrong), self.assertRaises(io.Failure) as caught:
            io.verify_case("stub", io.gen_pure_rejection(4))
        self.assertEqual(caught.exception.kind, "pure-io-check-diagnostic")


if __name__ == "__main__":
    unittest.main()
