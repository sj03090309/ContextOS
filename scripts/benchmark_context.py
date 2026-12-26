#!/usr/bin/env python3
"""Exercise the real stdio MCP binary with disposable, deterministic projects.

Usage: python3 scripts/benchmark_context.py --binary /path/to/contextos-mcp
Requires macOS sandbox-exec: benchmark deliveries must not change real analytics.
Legacy estimates keep the historical character-based comparison reproducible.
For budget checks, use the MCP server's text estimate when available.
"""
import argparse
import json
import math
import os
import pathlib
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time


_fixtures = None


def fixtures_root():
    """One folder for every fixture project of this run.

    The server only accepts an explicit `path` inside its own working
    directory or inside CONTEXTOS_ALLOWED_ROOTS, so fixtures must share a
    root that is not an ancestor of the server's (temporary) home folder.
    """
    global _fixtures
    if _fixtures is None:
        import atexit
        _fixtures = os.path.realpath(tempfile.mkdtemp(prefix="contextos-fixtures-"))
        atexit.register(shutil.rmtree, _fixtures, True)
        tempfile.tempdir = _fixtures  # later temporary projects land inside it
    return _fixtures


class MCP:
    EXIT_TIMEOUT = 15  # seconds to exit after stdin closes; normally well under one

    def __init__(self, binary, cwd=None, environment=None):
        sandbox = shutil.which("sandbox-exec")
        if sandbox is None:
            raise RuntimeError("sandbox-exec is required to isolate usage analytics")
        fixtures = fixtures_root()
        self.home = tempfile.TemporaryDirectory(prefix="contextos-mcp-home-", dir=os.path.dirname(fixtures))
        real_home = pathlib.Path.home()
        blocked = [real_home / name for name in [".claude", ".claude.json", ".codex", ".ssh", ".aws", ".contextos-backups", "Library/Application Support/ContextOS"]]
        profile = '(version 1)(allow default)(deny network*)'
        for path in blocked:
            profile += '(deny file-read* file-write* (subpath ' + json.dumps(str(path)) + '))'
        child_environment = dict(os.environ)
        child_environment.update(environment or {})
        child_environment.setdefault("CONTEXTOS_ALLOWED_ROOTS", fixtures)
        child_environment["CFFIXED_USER_HOME"] = self.home.name
        self.process = subprocess.Popen(
            [sandbox, "-p", profile, str(pathlib.Path(binary).resolve())],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, cwd=cwd, env=child_environment)
        self.counter = 0
        self.last_text_estimate = None

    def request(self, method, params):
        self.counter += 1
        request = {"jsonrpc": "2.0", "id": self.counter, "method": method, "params": params}
        start = time.perf_counter()
        self.process.stdin.write(json.dumps(request) + "\n")
        self.process.stdin.flush()
        # A bounded wait makes a dead or wedged server a benchmark failure.
        import select
        if not select.select([self.process.stdout], [], [], 30)[0]:
            raise TimeoutError("MCP did not respond within 30 seconds")
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError(self.process.stderr.read())
        response = json.loads(line)
        assert response["id"] == self.counter, response
        assert "error" not in response, response
        return response["result"], (time.perf_counter() - start) * 1000

    def call(self, name, root, **args):
        result, elapsed = self.request("tools/call", {"name": name, "arguments": {"path": str(root), **args}})
        assert not result.get("isError"), result
        self.last_text_estimate = result.get("_meta", {}).get("sj03090309.github.io/contextos", {}).get("estimated_tokens")
        return result["content"][0]["text"], elapsed

    def close(self):
        """End the session. A server that hangs or dies at stdin EOF is a failure,
        unless the caller is already failing: that error is the one to show."""
        failing = sys.exc_info()[0] is not None
        try:
            self.process.stdin.close()
        except BrokenPipeError:
            pass  # already gone; the exit status below says how
        hung = False
        try:
            self.process.wait(timeout=self.EXIT_TIMEOUT)
        except subprocess.TimeoutExpired:
            hung = True
            self.process.kill()
            self.process.wait()
        self.process.stdout.close()
        diagnostics = self.process.stderr.read()
        self.process.stderr.close()
        self.home.cleanup()
        assert "DUMMY_PRIVATE_VALUE" not in diagnostics, "Sensitive fixture appeared in MCP diagnostics"
        if failing:
            return
        if hung:
            raise RuntimeError("MCP did not exit after stdin closed")
        if self.process.returncode != 0:
            raise RuntimeError(f"MCP exited with status {self.process.returncode} after stdin closed: {diagnostics}")


def estimate(text):
    # Fixtures use ASCII and precomposed Hangul, so Python len == Swift .count.
    return math.ceil(len(text) / 4)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--output")
    parser.add_argument("--verify", action="store_true", help="Fail if the fixed MCP behavior regresses")
    args = parser.parse_args()
    server = MCP(args.binary)
    report = {}
    try:
        server.request("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                      "clientInfo": {"name": "contextos-benchmark", "version": "1"}})
        tools, _ = server.request("tools/list", {})
        assert len(tools["tools"]) == 8
        report["tools_list"] = {"tool_count": len(tools["tools"])}
        with tempfile.TemporaryDirectory(prefix="contextos-benchmark-") as directory:
            base = pathlib.Path(directory)

            def project(name, files):
                root = base / name
                for path, body in files.items():
                    destination = root / path
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.write_text(body)
                return root

            root = project("filenames", {
                "Package.swift": "let package = 1\n",
                "Tests/PackageTests.swift": "func package() {}\n",
                "Sources/Noise.swift": "func unrelated() {}\n"})
            text, elapsed = server.call("get_relevant_context", root, query="Package.swift", token_budget=8000)
            paths = [line.strip().split("  (")[0][2:] for line in text.splitlines() if line.startswith("  - ")]
            report["explicit_filename"] = {"selected": paths, "cold_ms": round(elapsed, 2)}
            timings = [server.call("get_relevant_context", root, query="Package.swift", token_budget=8000)[1]
                       for _ in range(10)]
            report["explicit_filename"]["warm_median_ms"] = round(statistics.median(timings), 2)

            large = "def target():\n    return 'NEEDED_BODY'\n\ndef unrelated():\n" + "    print('unrelated payload')\n" * 600
            root = project("large", {"large.py": large})
            text, elapsed = server.call("read_optimized", root, query="target", token_budget=250)
            report["large_file_small_budget"] = {
                "budget": 250, "body_present": "NEEDED_BODY" in text,
                "response_tokens": estimate(text), "whole_source_tokens": estimate(large),
                "response_bytes": len(text.encode()), "elapsed_ms": round(elapsed, 2)}
            first, _ = server.call("read_optimized", root, query="target", token_budget=8000, fresh=True)
            receipt = re.search(r"// receipt: ([a-z0-9]+) ", first)
            receipt = {"receipt": receipt.group(1)} if receipt else {}
            # A caller holding the receipt skips the body; another context on the
            # same transport (no receipt) still receives it.
            repeat, _ = server.call("read_optimized", root, query="target", token_budget=8000, **receipt)
            other, _ = server.call("read_optimized", root, query="target", token_budget=8000)
            fresh, _ = server.call("read_optimized", root, query="target", token_budget=8000, fresh=True, **receipt)
            report["session_dedup"] = {"first_tokens": estimate(first), "repeat_tokens": estimate(repeat),
                                       "repeat_body_present": "NEEDED_BODY" in repeat,
                                       "other_context_body_present": "NEEDED_BODY" in other,
                                       "fresh_body_present": "NEEDED_BODY" in fresh}

            root = project("budget", {f"module{i}.py": "def target():\n" + "    print('payload')\n" * 10 for i in range(10)})
            report["complete_response_budgets"] = []
            for budget in [1, 30, 100, 250, 500]:
                text, _ = server.call("read_optimized", root, query="target", token_budget=budget, fresh=True)
                reported = server.last_text_estimate
                report["complete_response_budgets"].append({"budget": budget,
                    "response_tokens": reported if reported is not None else estimate(text)})

            first, _ = server.call("index_project", root)
            second, _ = server.call("index_project", root)
            report["forced_reindex"] = {"first": first.splitlines()[1], "second": second.splitlines()[1]}

            for name, arguments in [
                ("project_stats", {}), ("get_project_rules", {}), ("restore_session", {})
            ]:
                text, _ = server.call(name, root, **arguments)
                report[name] = {"responded": bool(text)}
                if name == "project_stats":
                    report[name]["counts_match"] = "files: 10, symbols: 10," in text

            # Project memory: a saved decision is found by recall, travels with
            # reads of the file it names, and a secret is refused unsaved.
            root = project("memory", {"auth/login.py": "def login():\n    return 'LOGIN_BODY'\n"})
            saved, _ = server.call("remember", root, text="로그인 검증은 auth/login.py의 login에서만 한다",
                                   kind="rule", files="auth/login.py")
            note = re.search(r"\b(m[a-z0-9]{6})\b", saved).group(1)
            recalled, _ = server.call("recall", root, query="로그인 검증 위치")
            plain, _ = server.call("read_optimized", root, query="login", token_budget=8000, fresh=True)
            secret, _ = server.request("tools/call", {"name": "remember", "arguments": {
                "path": str(root), "text": "배포 키는 AKIAABCDEFGHIJKLMNOP 이다"}})
            stored = (root / ".contextos" / "memory.md").read_text()
            linked = [line for line in plain.splitlines() if note in line]
            report["project_memory"] = {
                "recall_found": note in recalled, "recall_tokens": estimate(recalled),
                "linked_on_read": bool(linked), "linked_note_tokens": estimate("\n".join(linked)),
                "secret_refused": secret.get("isError") is True and "AKIA" not in stored,
                "git_ignored": (root / ".contextos" / ".gitignore").read_text() == "*\n"}

            root = project("privacy", {"public.py": "def login():\n    return 'PUBLIC_BODY'\n",
                         ".env": "DUMMY_PRIVATE_VALUE", "credentials.json": "DUMMY_PRIVATE_VALUE",
                         "nested/.gitignore": "private.py\n", "nested/private.py": "def login():\n    return 'DUMMY_PRIVATE_VALUE'\n"})
            text, _ = server.call("read_optimized", root, query="login .env credentials.json", token_budget=8000, fresh=True)
            assert all(value not in text for value in ["DUMMY_PRIVATE_VALUE", "credentials.json", ".env", "nested/private.py"]), text
            # A malformed JSON request returns a bounded protocol error; its
            # bytes must not reach stderr or poison the next valid response.
            server.process.stdin.write('{"DUMMY_PRIVATE_VALUE":\n')
            server.process.stdin.flush()
            import select
            assert select.select([server.process.stdout], [], [], 5)[0], "Missing parse error"
            malformed = json.loads(server.process.stdout.readline())
            assert malformed.get("id") is None and malformed.get("error", {}).get("code") == -32700
            server.request("ping", {})
            report["privacy"] = {"sensitive_fixtures_excluded": True, "malformed_request_recovery": True}

            # Rules use the same file boundary as source reads. Never consult
            # the user's actual files: all symlink targets below are fixtures.
            root = project("rule-boundary", {".env": "DUMMY_PRIVATE_VALUE", ".cursorrules": "PUBLIC_RULE"})
            outside = project("rule-boundary-other", {"rules.md": "DUMMY_PRIVATE_VALUE"})
            (root / "AGENTS.md").symlink_to(outside / "rules.md")
            (root / "CLAUDE.md").symlink_to(root / ".env")
            (root / ".contextos").symlink_to(outside, target_is_directory=True)
            text, _ = server.call("get_project_rules", root)
            assert "PUBLIC_RULE" in text and "DUMMY_PRIVATE_VALUE" not in text, text
            result, _ = server.request("tools/call", {"name": "project_stats", "arguments": {"path": str(root)}})
            assert result.get("isError") and "DUMMY_PRIVATE_VALUE" not in json.dumps(result), result
            assert not (outside / "index.sqlite").exists()
            private_root = project(".aws/nested", {"AGENTS.md": "DUMMY_PRIVATE_VALUE"})
            text, _ = server.call("restore_session", private_root)
            assert text == "Project is unavailable or protected.", text
            text, _ = server.call("get_project_rules", private_root)
            assert "DUMMY_PRIVATE_VALUE" not in text
            assert not (private_root / ".contextos").exists()
            report["project_boundary"] = {"rule_links_excluded": True, "linked_index_rejected": True,
                                          "protected_root_not_read_or_indexed": True}

            # A launcher may itself be inside a Git operation. Its GIT_DIR and
            # GIT_WORK_TREE must not redirect a request for another project or
            # disclose the wrong repository's history in restore_session.
            requested = project("git-requested", {"public.py": "def public():\n    pass\n"})
            foreign = project("git-foreign", {"other.py": "def other():\n    pass\n"})
            for repository, subject in [(requested, "REQUESTED_PROJECT_COMMIT"), (foreign, "FOREIGN_PROJECT_COMMIT")]:
                for command in [["init", "-q"], ["add", "."],
                                ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                 "-c", "core.hooksPath=/dev/null", "commit", "-q", "-m", subject]]:
                    subprocess.run(["/usr/bin/git", "-C", str(repository), *command], check=True,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            inherited_git = MCP(args.binary, environment={"GIT_DIR": str(foreign / ".git"),
                                                         "GIT_WORK_TREE": str(foreign)})
            try:
                text, _ = inherited_git.call("restore_session", requested)
                assert "REQUESTED_PROJECT_COMMIT" in text and "FOREIGN_PROJECT_COMMIT" not in text, text
            finally:
                inherited_git.close()
            report["git_repository_isolation"] = {"inherited_git_dir_ignored": True,
                                                   "requested_project_history_only": True}
    finally:
        server.close()
    rendered = json.dumps(report, ensure_ascii=False, indent=2)
    if args.output:
        pathlib.Path(args.output).write_text(rendered + "\n")
    print(rendered)
    if args.verify:
        assert report["explicit_filename"]["selected"] == ["Package.swift"]
        assert report["large_file_small_budget"]["body_present"]
        assert report["session_dedup"]["repeat_tokens"] < report["session_dedup"]["first_tokens"]
        assert not report["session_dedup"]["repeat_body_present"]
        assert report["session_dedup"]["fresh_body_present"]
        assert report["session_dedup"]["other_context_body_present"]
        assert all(item["response_tokens"] <= item["budget"] for item in report["complete_response_budgets"])
        assert "symbols: 10" in report["forced_reindex"]["second"]
        assert report["project_stats"]["counts_match"], "project_stats does not report the indexed project"
        assert report["get_project_rules"]["responded"] and report["restore_session"]["responded"]
        memory = report["project_memory"]
        assert memory["recall_found"] and memory["linked_on_read"] and memory["secret_refused"] and memory["git_ignored"]
        assert memory["linked_note_tokens"] <= 80, memory
        matrix_tests = pathlib.Path(__file__).with_name("test_verify_context_matrix.py")
        subprocess.run([sys.executable, str(matrix_tests), "--binary", args.binary], check=True)


if __name__ == "__main__":
    main()
