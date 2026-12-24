from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import swift_lint


def errors(source):
    return [message for _, message in swift_lint.scan(source).errors]


class ScanTest(unittest.TestCase):
    def test_balanced_sources_are_accepted(self):
        for source in (
            'let a = "}"',
            'let a = "\\"}"',
            'let a = "\\(b[c("}")])"',
            'let a = "\\(b.map { "\\($0) {" })"',
            'let a = #"\\(" "}"#',
            'let a = #"\\#(b { c })"#',
            'let a = """\n  "}" \\\n  \\(b)\n  """',
            "let a = 1 /* } /* { */ } */ + 2",
            "let a = b // }",
            "let a = #/[{(]/#",
            "let a = /[{(]/",
            "let a = b / c / d",
            "let a = \"https://example.com\"",
        ):
            with self.subTest(source):
                self.assertEqual(errors(source), [])

    def test_unbalanced_sources_are_rejected(self):
        for source, message in (
            ("func a() {", "unclosed '{'"),
            ("func a() }", "unexpected '}'"),
            ("let a = [1, 2)", "unexpected ')', '[' from line 1 is still open"),
            ('let a = "\\(b"', "unterminated string"),
            ('let a = "b\nlet c = 1', "unterminated string"),
            ('let a = """\nb', "unterminated string"),
            ("/* /* */", "unterminated comment"),
        ):
            with self.subTest(source):
                self.assertIn(message, errors(source))

    def test_errors_point_at_their_line(self):
        self.assertEqual(swift_lint.scan('let a = """\n{\n"""\nfunc b() {\n').errors, [(4, "unclosed '{'")])

    def test_only_real_comments_are_recorded(self):
        source = 'let a = "// no"\nlet b = 1 // yes\n/* yes\nyes */\nlet c = "\\(d /* yes */)"\n'
        self.assertEqual(swift_lint.scan(source).comments, {2, 3, 4, 5})

    def test_code_keeps_its_line_numbers(self):
        source = 'let a = """\n{\n"""\n/*\n*/\nlet b = 1\n'
        self.assertEqual(swift_lint.scan(source).code.split("\n")[5], "let b = 1")


class EscapeHatchTest(unittest.TestCase):
    def test_new_escape_hatches_are_reported(self):
        for source in (
            "nonisolated(unsafe) var a = 1",
            "final class A: @unchecked Sendable {}",
            "@preconcurrency import AppKit",
            "MainActor.assumeIsolated { }",
        ):
            with self.subTest(source):
                self.assertEqual(len(swift_lint.check_escape_hatches("Sources/A/a.swift", source)), 1)

    def test_baseline_is_a_ceiling(self):
        path = "Sources/Common/model/Init.swift"
        line = "nonisolated(unsafe) var a = 1\n"
        self.assertEqual(swift_lint.check_escape_hatches(path, line * 2), [])
        self.assertEqual(swift_lint.check_escape_hatches(path, line * 3)[0].line, 3)

    def test_baseline_has_no_slack(self):
        for path, allowed in swift_lint.ESCAPE_HATCH_BASELINE.items():
            code = swift_lint.scan((swift_lint.ROOT / path).read_text(encoding="utf-8")).code
            found = {name: len(pattern.findall(code)) for name, pattern in swift_lint.ESCAPE_HATCHES.items()}
            with self.subTest(path):
                self.assertEqual({name: count for name, count in found.items() if count}, allowed)


class DuplicateTest(unittest.TestCase):
    def duplicates(self, *sources):
        found = []
        for index, source in enumerate(sources):
            found.extend(swift_lint.declarations("A", f"{index}.swift", swift_lint.scan(source).code))
        return [problem.message for problem in swift_lint.check_duplicates(found)]

    def test_repeated_declarations_are_reported(self):
        for first, second in (
            ("struct A {}", "final class A {}"),
            ("func a(_ b: Int) -> Int { b }", "func a(_ b: Int) -> Int { 1 }"),
            ("let a = 1", "@MainActor\nvar a: Int { 2 }"),
            ("func a(\n    b: Int,\n) {}", "func a(b: Int) {}"),
        ):
            with self.subTest(first):
                self.assertEqual(len(self.duplicates(first, second)), 1)

    def test_legal_repetition_is_accepted(self):
        for first, second in (
            ("func a(_ b: Int) {}", "func a(_ b: String) {}"),
            ("private struct A {}", "private struct A {}"),
            ("extension A { func b() {} }", "extension A { func c() {} }"),
            ("struct A { let b = 1 }", "struct C { let b = 1 }"),
            ("#if DEBUG\nlet a = 1\n#else\nlet a = 2\n#endif", "let b = 1"),
        ):
            with self.subTest(first):
                self.assertEqual(self.duplicates(first, second), [])


class TrailerTest(unittest.TestCase):
    def test_ai_trailers_are_found(self):
        for trailer in (
            "Co-authored-by: Claude <noreply@anthropic.com>",
            "Co-Authored-By: Claude Opus 5.6 (1M context) <noreply@anthropic.com>",
            "Co-authored-by: Copilot <1+Copilot@users.noreply.github.com>",
            "co-authored-by: codex",
            "Generated with [Claude Code](https://claude.com/claude-code)",
        ):
            with self.subTest(trailer):
                self.assertEqual(len(swift_lint.ai_trailers(f"fix x\n\n{trailer}\n")), 1)

    def test_people_are_not_mistaken_for_tools(self):
        for message in (
            "Co-authored-by: Alan Chen <github@zenan.ch>",
            "Co-authored-by: Claude Dupont <1+cdupont@users.noreply.github.com>",
            "fix cursor flicker with claude",
        ):
            with self.subTest(message):
                self.assertEqual(swift_lint.ai_trailers(f"fix x\n\n{message}\n"), [])


class GitTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.source = self.root / "Sources/A/a.swift"
        self.source.parent.mkdir(parents=True)
        self.git("init", "-q")
        self.source.write_text("let a = 1 // old\n")
        self.commit("start")
        self.git("branch", "base")

    def git(self, *arguments):
        identity = ["-c", "user.name=a", "-c", "user.email=a@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]
        subprocess.run(["git", "-C", str(self.root), *identity, *arguments], check=True, stdout=subprocess.DEVNULL)

    def commit(self, message):
        self.git("add", ".")
        self.git("commit", "-q", "-m", message)

    def test_only_added_comments_are_reported(self):
        self.source.write_text('let a = 1 // old\nlet b = "// text"\nlet c = 3 // new\n')
        base = swift_lint.merge_base(self.root, "base")
        self.assertEqual([problem.line for problem in swift_lint.check_added_comments(self.root, base)], [3])
        self.commit("change")
        self.assertEqual([problem.line for problem in swift_lint.check_added_comments(self.root, base)], [3])

    def test_untracked_files_count_as_added(self):
        (self.source.parent / "b.swift").write_text("let b = 1\n// new\n")
        (self.root / "c.py").write_text("#!/usr/bin/env python3\nc = '# text'\nd = 1  # new\n")
        found = swift_lint.check_added_comments(self.root, "base")
        self.assertEqual([(problem.path, problem.line) for problem in found], [("Sources/A/b.swift", 2), ("c.py", 3)])

    def test_only_outgoing_commits_are_checked(self):
        self.source.write_text("let a = 2\n")
        self.commit("change\n\nCo-authored-by: Claude <noreply@anthropic.com>")
        self.assertEqual(len(swift_lint.check_commits(self.root, "base")), 1)
        self.assertEqual(swift_lint.check_commits(self.root, "HEAD"), [])

    def test_missing_base_is_not_an_error(self):
        self.assertIsNone(swift_lint.merge_base(self.root, "origin/main"))


class RepositoryTest(unittest.TestCase):
    def test_sources_are_clean(self):
        count, problems = swift_lint.check_sources(swift_lint.ROOT)
        self.assertGreater(count, 500)
        self.assertEqual([str(problem) for problem in problems], [])


if __name__ == "__main__":
    unittest.main()
