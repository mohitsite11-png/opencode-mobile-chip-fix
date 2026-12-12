import tempfile
import unittest
from pathlib import Path

import expect_check
from expect_check import check_expect_swallowed


class ExpectCheckTests(unittest.TestCase):
    def check(self, source, path="OpenCodeTests/Example.swift"):
        errors = []
        check_expect_swallowed(path, source, errors)
        return errors

    def test_flags_parenthesised_optional_chain_receiver_with_member_call(self):
        for source in (
            '#expect((wait?["x"] as? String ?? "").contains("v"))',
            '#expect((wait?["x"] as? String ?? "").contains("v"), "message")',
            '#expect((state.first?.name ?? "").hasPrefix("a"))',
            '#expect((state.items?.map(\\.id) ?? []).isEmpty)',
            '#require((a?.b ?? "").contains("v"))',
            '#expect(try (a?.b ?? "").contains("v"))',
            '#expect(\n  (a?.b ?? "")\n    .contains("v")\n)',
        ):
            errors = self.check(source)
            self.assertEqual(len(errors), 1, source)
            self.assertIn("OpenCodeTests/Example.swift:1:", errors[0])

    def test_reports_the_line_of_the_macro(self):
        errors = self.check('let x = 1\n\n#expect((a?.b ?? "").isEmpty)')
        self.assertIn("Example.swift:3:", errors[0])

    def test_allows_shapes_swift_testing_checks_correctly(self):
        for source in (
            '#expect(value.contains("v"))',
            '#expect((wait?["x"] as? String ?? "").contains("v") == true)',
            '#expect(!(a?.b ?? "").contains("v"))',
            '#expect((a?.b ?? "") == "v")',
            '#expect((a?.b ?? "").count > 1)',
            '#expect((a as? String ?? "").contains("v"))',
            '#expect((a?.b ?? "").contains { $0 == "v" })',
            '#expect((a?.b)?.contains("v") == true)',
            '#expect(foo((a?.b ?? "")).isEmpty)',
            '#expect(a.map { (a?.b ?? "").contains("v") } == true)',
        ):
            self.assertEqual(self.check(source), [], source)

    def test_ignores_strings_and_comments(self):
        self.assertEqual(self.check('// #expect((a?.b ?? "").contains("v"))'), [])
        self.assertEqual(self.check('let s = "#expect((a?.b ?? \\"\\").contains(1))"'), [])

    def test_repository_tests_have_none(self):
        errors = []
        count = expect_check.check(errors)
        self.assertGreater(count, 100)
        self.assertEqual(errors, [])

    def test_check_scans_both_test_directories(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for directory in ("OpenCodeTests", "OpenCodeUITests"):
                (root / directory).mkdir()
                (root / directory / "A.swift").write_text('#expect((a?.b ?? "").isEmpty)\n')
            errors = []
            self.assertEqual(expect_check.check(errors, root), 2)
            self.assertEqual(len(errors), 2)


if __name__ == "__main__":
    unittest.main()
