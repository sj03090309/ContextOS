#!/usr/bin/env python3
"""Prove verify_contract.py fails on the regressions it is there to catch.

Real binaries run behind small wrappers that add one defect each.
"""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import verify_contract

CLI = MCP = None
WRAPPER = """#!{python}
import json, os, pathlib, subprocess, sys
REAL, DEFECT = {real!r}, {defect!r}
stdin = "" if sys.stdin.isatty() or "--contract" in sys.argv or sys.argv[1:2] == ["contract"] else sys.stdin.read()
result = subprocess.run([REAL, *sys.argv[1:]], input=stdin, capture_output=True, text=True, encoding="utf-8")
if DEFECT == "folder" and sys.argv[1:2] == ["hook"]:
    (pathlib.Path(json.loads(stdin)["cwd"]) / ".contextos").mkdir(exist_ok=True)
if DEFECT == "folder" and sys.argv[1:2] == ["slim"]:
    (pathlib.Path(os.environ["CFFIXED_USER_HOME"]) / ".contextos-backups").mkdir(exist_ok=True)

def edit(value):
    if isinstance(value, dict):
        if DEFECT == "schema" and value.get("name") == "remember" and "inputSchema" in value:
            value["inputSchema"]["properties"].pop("replaces")
        if DEFECT == "instructions" and "instructions" in value:
            value["instructions"] = ""
        for item in value.values():
            edit(item)
    elif isinstance(value, list):
        for item in value:
            edit(item)
    return value

for line in result.stdout.splitlines():
    print(json.dumps(edit(json.loads(line)), ensure_ascii=False) if line.startswith("{{") else line)
sys.stderr.write(result.stderr)
sys.exit(result.returncode)
"""


class VerifyContractTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="contextos-verify-contract-test-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def verify(self, defect):
        paths = []
        for name, real in (("contextos", CLI), ("contextos-mcp", MCP)):
            path = self.root / name
            path.write_text(WRAPPER.format(python=sys.executable, real=str(real), defect=defect), encoding="utf-8")
            path.chmod(0o755)
            paths.append(str(path))
        return subprocess.run([sys.executable, str(Path(verify_contract.__file__).resolve()),
                               "--cli", paths[0], "--mcp", paths[1]], capture_output=True, text=True, timeout=120)

    def test_snapshot_sees_folders_and_links(self):
        before = verify_contract.snapshot(self.root)
        (self.root / "empty").mkdir()
        folder = verify_contract.snapshot(self.root)
        self.assertNotEqual(before, folder)
        (self.root / "link").symlink_to("missing")
        self.assertNotEqual(folder, verify_contract.snapshot(self.root))

    def test_each_regression_fails_the_check(self):
        result = self.verify("none")
        self.assertEqual(result.returncode, 0, result.stderr)
        for defect, message in (("folder", "modified home or project"), ("schema", "input schemas changed"),
                                ("instructions", "instructions are empty")):
            with self.subTest(defect=defect):
                result = self.verify(defect)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--mcp", type=Path, required=True)
    args = parser.parse_args()
    CLI, MCP = args.cli.resolve(), args.mcp.resolve()
    unittest.main(argv=["test_verify_contract"])
