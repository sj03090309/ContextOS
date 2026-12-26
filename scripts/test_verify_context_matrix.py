#!/usr/bin/env python3
"""Run matrix checks, optionally exercising the supplied real stdio MCP binary."""
import argparse
import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path

from benchmark_context import MCP, fixtures_root
from verify_context_matrix import META_KEY, freeze, missing_bodies, parse_sections, read_response, run

BINARY = None


class MatrixTests(unittest.TestCase):
    def setUp(self):
        fixtures_root()  # the MCP server only reads projects inside this folder
        temp = tempfile.TemporaryDirectory(prefix="contextos-matrix-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "fixture"
        self.root.mkdir()
        self.frozen = Path(temp.name) / "frozen.json"
        self.report = Path(temp.name) / "report.json"
        self.function = 'def name():\n    return "shared"'
        padding = "\n\ndef unrelated():\n" + "    x = 7\n" * 110
        for name in ("Left", "Right"):
            (self.root / (name + ".py")).write_text(self.function + "\n# comment selector\n" + padding)
        (self.root / "Message.py").write_text('def message():\n    return "필수 코드 안내"\n' + padding)

    def case(self, query="Right.py name", **kwargs):
        return dict(name="sample", project="example", query=query,
                    required=[{"path": "Right.py", "python": "name"}], **kwargs)

    def frozen_case(self, case):
        freeze({"projects": {"example": str(self.root)}, "cases": [case]}, self.frozen)
        return json.loads(self.frozen.read_text())

    def evaluate(self, case, verify=True):
        data = self.frozen_case(case)
        with contextlib.redirect_stdout(io.StringIO()):
            run(BINARY, data, self.report, verify)
        return json.loads(self.report.read_text())["cases"][0]

    def test_file_ownership(self):
        body = "// ===== FILE: Left.py =====\n" + self.function + "\n\n"
        sections, _ = parse_sections(body, self.root)
        self.assertTrue(missing_bodies(self.case(), [self.function], sections))
        self.assertNotIn("Right.py", sections)

    def test_preserve_semantic_indentation_and_directives(self):
        spec = self.case()
        expected = "def name():\n    if enabled:\n        send()\n    finish()"
        nested = expected.replace("    finish()", "        finish()")
        self.assertTrue(missing_bodies(spec, [expected], {"Right.py": nested}))
        self.assertTrue(missing_bodies(spec, ["#if DEBUG\nrun()\n#endif"], {"Right.py": "run()"}))

    def test_ambiguous_heading_from_source(self):
        # A generated documentation example may itself contain the separator.
        heading = "// ===== FILE: Right.py ====="
        (self.root / "guide.md").write_text(f"Example output\n\n{heading}\n")
        text = f"// ===== FILE: guide.md =====\nExample output\n\n{heading}\n{self.function}\n"
        with self.assertRaisesRegex(ValueError, "Ambiguous file heading"):
            parse_sections(text, self.root)

    def test_literal_and_outline(self):
        spec = self.case()
        spec["required"] = [{"path": "Right.py", "literal": "# comment selector"}]
        self.assertTrue(missing_bodies(spec, ["# comment selector"], {}))
        self.assertFalse(missing_bodies(spec, ["# comment selector"], {"Right.py": "# comment selector"}))
        text = "// ===== FILE: Right.py =====\nnot delivered\n\n// 시그니처 목차 (본문 예산 초과)\n" + self.function
        sections, _ = parse_sections(text, self.root)
        self.assertTrue(missing_bodies(self.case(), [self.function], sections))

    def test_freeze_does_not_copy_selected_body(self):
        frozen = self.frozen_case(self.case())
        ref = frozen["cases"][0]["required"][0]
        self.assertNotIn("body", ref)
        self.assertNotIn("shared", self.frozen.read_text())
        self.assertEqual(len(ref["body_sha256"]), 64)
        empty = self.case()
        empty["required"] = [{"path": "Right.py", "literal": " "}]
        with self.assertRaisesRegex(ValueError, "Empty/missing literal"):
            self.frozen_case(empty)

    def test_status_source_and_legacy_contract(self):
        class Fake:
            def __init__(self, result):
                self.result = result

            def request(self, method, params):
                self.call = params
                return self.result, 1

        payload = {"content": [{"type": "text", "text": "Incomplete"}]}
        server = Fake(payload)
        self.assertIsNone(read_response(server, {}, self.root, self.case())[2])
        with self.assertRaisesRegex(ValueError, "missing delivery metadata"):
            read_response(server, {"model": {}}, self.root, self.case())
        with self.assertRaisesRegex(ValueError, "does not support requested options"):
            read_response(server, {}, self.root, self.case(model="gpt-4o"))
        options = {"model": "gpt-4o", "remaining_context_tokens": 49, "reserved_tokens": 9, "token_scale": 1.2}
        server.result = dict(payload, _meta={META_KEY: {"budget": 40, "status": "incomplete", "estimated_tokens": 3}})
        _, _, meta = read_response(server, dict.fromkeys(options), self.root, self.case(**options))
        self.assertEqual(meta["status"], "incomplete")
        self.assertTrue(all(server.call["arguments"][k] == v for k, v in options.items()))

    def test_session_end_failures_are_reported(self):
        def end(script, body_error=None):
            server = self.root.parent / "server.sh"
            server.write_text("#!/bin/sh\ncat >/dev/null\n" + script + "\n")
            os.chmod(server, 0o755)
            client = MCP(server)
            client.EXIT_TIMEOUT = 2
            try:
                if body_error:
                    raise body_error
            finally:
                client.close()

        end("exit 0")
        with self.assertRaisesRegex(RuntimeError, "did not exit"):
            end("exec sleep 60")
        with self.assertRaisesRegex(RuntimeError, "status -5"):
            end("kill -TRAP $$")
        with self.assertRaisesRegex(ValueError, "the first failure"):
            end("exit 3", ValueError("the first failure"))

    def test_stdio_matrix(self):
        if not BINARY:
            self.skipTest("Supply --binary to exercise the real stdio MCP")
        wrong_path = self.case(query="Left.py name")
        with self.assertRaisesRegex(ValueError, "Required context"):
            self.evaluate(wrong_path)
        row = json.loads(self.report.read_text())["cases"][0]
        self.assertEqual(row["included"], ["Left.py"])
        self.assertEqual(row["missing"], [{"path": "Right.py", "expectation": 1}])

        authored = self.case(query="Message.py message", model="gpt-4o", token_scale=1.1,
                             remaining_context_tokens=512, reserved_tokens=96)
        authored["required"] = [{"path": "Message.py", "python": "message"}]
        row = self.evaluate(authored)
        self.assertEqual(row["mcp"]["status"], "ok")
        self.assertEqual(row["mcp"]["profile"], "o200k_base")
        self.assertEqual(row["mcp"]["budget"], 416)
        self.assertFalse(row["incomplete"])
        self.assertFalse(list(self.report.parent.glob("*.txt")))

        excluded = self.case(model="Qwen/Qwen3-Coder-Next", remaining_context_tokens=0)
        excluded["required"] = [{"path": "Right.py", "literal": "# comment selector"}]
        with self.assertRaisesRegex(ValueError, "Required context"):
            self.evaluate(excluded)
        row = json.loads(self.report.read_text())["cases"][0]
        self.assertEqual(row["mcp"]["status"], "no_budget")
        self.assertEqual(row["mcp"]["estimated_tokens"], 0)
        self.assertTrue(row["missing"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary")
    args = parser.parse_args()
    BINARY = args.binary
    unittest.main(argv=["test_verify_context_matrix"])
