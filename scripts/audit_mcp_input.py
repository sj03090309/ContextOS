#!/usr/bin/env python3
"""Verify real MCP framing and argument errors in a disposable sandboxed home."""
import argparse
import json
import pathlib
import re
import select
import tempfile
from benchmark_context import MCP


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    args = parser.parse_args()
    checks = []
    with tempfile.TemporaryDirectory(prefix="contextos-wire-audit-") as directory:
        root = pathlib.Path(directory)
        # Each initialization starts a new transport, as real clients do.
        # Supported revisions are echoed; an unsupported one selects a revision
        # the server implements, never newer than the client's when avoidable.
        for requested, expected in [("2024-11-05", "2024-11-05"), ("2025-06-18", "2025-06-18"),
                                    ("2025-03-26", "2024-11-05"), ("2099-01-01", "2025-06-18"),
                                    ("1999-01-01", "2025-06-18")]:
            negotiation = MCP(args.binary, cwd=directory)
            try:
                response, _ = negotiation.request("initialize", {
                    "protocolVersion": requested,
                    "capabilities": {},
                    "clientInfo": {"name": "ContextOS Wire Fixture", "version": "1"},
                })
                assert response["protocolVersion"] == expected, response
                checks.append("supported revision negotiated from " + requested)
                if requested == "2024-11-05":
                    assert response.get("capabilities", {}).get("tools", {}).get("listChanged") is True, response
                    checks.append("tool-list change notifications advertised")
                    tools, _ = negotiation.request("tools/list", {})
                    by_name = {tool["name"]: tool for tool in tools["tools"]}
                    assert by_name["read_optimized"]["annotations"]["readOnlyHint"] is True
                    assert by_name["index_project"]["annotations"]["readOnlyHint"] is False
                    assert "receipt" in by_name["read_optimized"]["inputSchema"]["properties"]
                    checks.append("tool annotations and receipt input advertised")
                    # Memory writes are the only edits to project files besides the index.
                    assert by_name["remember"]["annotations"]["readOnlyHint"] is False
                    assert by_name["remember"]["annotations"]["destructiveHint"] is True
                    assert by_name["remember"]["inputSchema"]["required"] == ["text"]
                    assert by_name["recall"]["annotations"]["readOnlyHint"] is True
                    assert by_name["recall"]["annotations"]["destructiveHint"] is False
                    checks.append("memory tool annotations advertised")
            finally:
                negotiation.close()
        server = MCP(args.binary, cwd=directory, environment={"CONTEXTOS_MODEL": "gpt-4"})
        try:
            def exchange(raw):
                server.process.stdin.write(raw + "\n")
                server.process.stdin.flush()
                if not select.select([server.process.stdout], [], [], 5)[0]:
                    raise TimeoutError("MCP failed to answer the invalid request")
                return json.loads(server.process.stdout.readline())

            for raw, code in [("{broken", -32700), ("{}", -32600), ("[]", -32600), ("42", -32600)]:
                response = exchange(raw)
                assert response["id"] is None and response["error"]["code"] == code, response
                checks.append("parse/request error " + raw)

            invalid = [
                {"jsonrpc": "1.0", "id": 1, "method": "ping"},
                {"jsonrpc": "2.0", "id": True, "method": "ping"},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": []},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "project_stats", "arguments": {"path": 12}}},
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "read_optimized", "arguments": {"query": "x", "token_budget": True}}},
                {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "read_optimized", "arguments": {"query": "x", "fresh": 1}}},
                {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "read_optimized", "arguments": {}}},
                {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "project_stats", "arguments": []}},
            ]
            for bad_args in [
                {"model": 3}, {"remaining_context_tokens": -1}, {"remaining_context_tokens": True},
                {"remaining_context_tokens": 100, "reserved_tokens": -1}, {"reserved_tokens": 5},
                {"token_scale": True}, {"token_scale": 0}, {"token_scale": -0.2}
            ]:
                invalid.append({"jsonrpc": "2.0", "id": len(invalid) + 10, "method": "tools/call",
                                "params": {"name": "read_optimized", "arguments": {"query": "x", **bad_args}}})
            for name, bad_args in [
                ("remember", {}), ("remember", {"text": 3}), ("remember", {"text": "x", "kind": 1}),
                ("remember", {"text": "x", "files": ["a.py"]}), ("recall", {"limit": 0}),
                ("recall", {"limit": True}), ("recall", {"query": 7})
            ]:
                invalid.append({"jsonrpc": "2.0", "id": len(invalid) + 10, "method": "tools/call",
                                "params": {"name": name, "arguments": bad_args}})
            for request in invalid:
                response = exchange(json.dumps(request))
                assert response.get("error", {}).get("code") in [-32600, -32602], response
                checks.append("reject malformed request " + str(request["id"]))
            assert not (root / ".contextos").exists(), "Invalid requests indexed their fallback working directory"

            server.process.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
            server.process.stdin.flush()
            response = exchange('{"jsonrpc":"2.0","id":"recovered","method":"ping"}')
            assert response == {"jsonrpc": "2.0", "id": "recovered", "result": {}}, response
            checks.append("valid notification stays silent and ping still responds")

            (root / "entry.py").write_text("def selected():\n    return 'CURRENT_BODY'\n")
            text, _ = server.call("read_optimized", root, query="selected", token_budget=8000.0)
            assert "CURRENT_BODY" in text
            checks.append("valid integral numeric budget and real body delivery")

            # recall's query is optional and may be empty (newest notes); an
            # empty memory answers without creating any file.
            for arguments in [{}, {"query": ""}, {"query": "  ", "limit": 3}]:
                response, _ = server.request("tools/call", {"name": "recall", "arguments": {"path": str(root), **arguments}})
                assert not response.get("isError") and "memory.md" not in str(list((root / ".contextos").iterdir())), response
            checks.append("optional empty recall query accepted without writing")

            def context(tool="read_optimized", **arguments):
                call_args = {"path": str(root), "query": "entry.py", **arguments}
                response, _ = server.request("tools/call", {"name": tool, "arguments": call_args})
                assert not response.get("isError"), response
                text = response["content"][0]["text"]
                usage = response["_meta"]["sj03090309.github.io/contextos"]
                assert usage["estimated_tokens"] <= usage["budget"], usage
                return text, usage

            assert context()[1]["profile"] == "cl100k_base"
            assert context(model="gpt-6.2-sol")[1]["profile"] == "openai-english"
            assert context()[1]["profile"] == "cl100k_base"
            checks.append("fixed deployment model is overridden only for the requesting turn")

            # A host may route adjacent turns to different models on one transport.
            source = "def selected():\n    return '" + "변경된 파일만 🧑‍💻 " * 60 + "CURRENT_BODY'\n"
            (root / "entry.py").write_text(source)
            def code(text):
                return re.sub(r"\n// receipt: [a-z0-9]+ [^\n]*\n$", "", text)

            full, raw = context(model="gpt-4o", fresh=True)
            assert "CURRENT_BODY" in full and raw["estimated_tokens"] == raw["unscaled_tokens"]
            first_cost = raw["estimated_tokens"]
            receipt = raw["receipt"]
            assert f"// receipt: {receipt} " in full
            # A subagent or a cleared conversation shares this transport but
            # holds no receipt: it must receive the body, not a marker.
            unreceipted, _ = context(model="gpt-4o")
            assert "CURRENT_BODY" in unreceipted and "이미 전달됨" not in unreceipted
            repeated, again = context(model="gpt-4o", receipt=receipt)
            assert "이미 전달됨" in repeated and "CURRENT_BODY" not in repeated and again["receipt"] == receipt
            assert "CURRENT_BODY" in context(model="gpt-4o", receipt="not-a-receipt")[0]
            assert "CURRENT_BODY" in context(model="gpt-4o", receipt=receipt, fresh=True)[0]
            switched, new = context(model="vendor/future-model", receipt=receipt)
            assert code(switched) == code(full) and new["profile"] != raw["profile"]
            assert "이미 전달됨" in context(model="vendor/future-model", receipt=new["receipt"])[0]
            checks.append("elision only for the receipt holder; new context after model change, fresh or no receipt")

            for tool in ["get_relevant_context", "read_optimized"]:
                empty, usage = context(tool, remaining_context_tokens=128, reserved_tokens=200)
                assert empty == "" and usage["budget"] == 0 and usage["status"] == "no_budget"
                refresh = {"fresh": True} if tool == "read_optimized" else {}
                for free, reserved, cap in [(15, 5, 8000), (200, 180, 10), (4000, 20, 8000)]:
                    _, usage = context(tool, model="gpt-4o", remaining_context_tokens=free,
                                       reserved_tokens=reserved, token_budget=cap, **refresh)
                    assert usage["budget"] == min(cap, free - reserved)
            for tool in ["get_relevant_context", "read_optimized"]:
                short, usage = context(tool, token_budget=4, model="gpt-4o")
                assert short == "Incomplete" and usage["status"] == "incomplete", (short, usage)
            checks.append("remaining context and reserve cap planning and delivery, including zero")

            scaled, adjusted = context(model="gpt-4o", fresh=True, token_scale=2, token_budget=first_cost)
            assert "CURRENT_BODY" not in scaled and adjusted["status"] == "incomplete"
            # The body and its receipt line are each rounded up when fitted, so
            # doubling the whole-text count can fall short by a token.
            complete, adjusted = context(model="gpt-4o", fresh=True, token_scale=2, token_budget=2 * first_cost + 2)
            assert code(complete) == code(full) and adjusted["unscaled_tokens"] == first_cost
            assert abs(adjusted["estimated_tokens"] - 2 * first_cost) <= 1
            (root / "another.py").write_text(source)
            _, huge = context(query="selected", token_scale=1e100, fresh=True)
            assert huge["estimated_tokens"] <= huge["budget"]
            context(query="selected", token_scale=1, fresh=True)
            checks.append("host text calibration affects selection and extreme finite scales do not break the session")

            # Claude 4.7 and later have no public tokenizer. Their measured
            # default applies only until the caller supplies its own scale.
            _, current = context(model="claude-fable-5-2", fresh=True)
            assert current["profile"] == "claude-modern-english" and current["token_scale"] == 1.4, current
            assert current["estimated_tokens"] > current["unscaled_tokens"], current
            _, own = context(model="claude-fable-5-2", fresh=True, token_scale=1)
            assert own["token_scale"] == 1 and own["estimated_tokens"] == own["unscaled_tokens"], own
            _, earlier = context(model="claude-sonnet-4-6", fresh=True)
            assert earlier["profile"] == "claude-early-english" and earlier["token_scale"] == 1, earlier
            checks.append("current Claude models default to the measured scale and a caller can replace it")
        finally:
            server.close()
    print(json.dumps({"passed": len(checks), "checks": checks}, indent=2))


if __name__ == "__main__":
    main()
