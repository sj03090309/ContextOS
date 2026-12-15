#!/usr/bin/env python3
"""Paired MCP checks on real source, with independently specified required bodies.

No project code executes. Queries may refresh the derived .contextos index;
source, settings and operating processes are unchanged. The MCP harness isolates analytics. Savings compare
against the SAME required source files, not all files the optimizer happens to
select. Character-based token estimates are not billing or model measurements.
"""
import argparse
import ast
import hashlib
import json
import math
from pathlib import Path

from benchmark_context import MCP


def swift_block(path, declaration):
    lines = path.read_text().splitlines()
    starts = [i for i, line in enumerate(lines) if line.strip().startswith(declaration)]
    if len(starts) != 1:
        raise ValueError(f"Expected one declaration: {path.name}: {declaration}")
    start = starts[0]
    indent = len(lines[start]) - len(lines[start].lstrip())
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == " " * indent + "}")
    return "\n".join(lines[start:end + 1])


def python_block(path, name):
    source = path.read_text()
    matches = [n for n in ast.walk(ast.parse(source))
               if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name == name]
    if len(matches) != 1:
        raise ValueError(f"Expected one function: {path.name}: {name}")
    return ast.get_source_segment(source, matches[0])


def normalized(text):
    return "\n".join(line.strip() for line in text.splitlines()
                     if line.strip() and not line.lstrip().startswith(("//", "#")))


def estimate(text):
    return math.ceil(len(text) / 4)


def cases(project, python_project):
    memory = "Sources/ContextOSCore/Service/SessionMemory.swift"
    token = "Sources/ContextOSCore/Tokenizer/TokenEstimator.swift"
    language = "Sources/ContextOSCore/Model/Language.swift"
    refiner = "Sources/ContextOSCore/Optimizer/QueryRefiner.swift"
    tokens = "Sources/ContextOSCore/Optimizer/TextTokens.swift"
    specs = [
        ("swift-session-expiration", project, f"SessionMemory.isUnchanged in {memory}", [
            (memory, "public func isUnchanged("), (memory, "private func key(")]),
        ("swift-token-estimate", project, f"TokenEstimator.estimate in {token}", [
            (token, "public func estimate(text:"), (token, "public func estimate(characterCount:"),
            (token, "private func divisor("), (language, "public var isCode:")]),
        ("swift-typo-disambiguation", project, f"QueryRefiner.closest in {refiner}", [
            (refiner, "static func closest("), (refiner, "static func editDistance(")]),
        ("swift-file-reference-detection", project, f"TextTokens.fileReferences in {tokens}", [
            (tokens, "static func fileReferences("), (language, "public static func detect(fromExtension ext: String) ->")]),
    ]
    if python_project:
        specs += [
            ("python-price-barriers", python_project, "barriers in src/example_app/costs.py", [
                ("src/example_app/costs.py", "barriers"), ("src/example_app/costs.py", "exit_factor"),
                ("src/example_app/config.py", "D")]),
            ("python-orderbook-imbalance", python_project, "book_imbalance in src/example_app/frequent.py", [
                ("src/example_app/frequent.py", "book_imbalance"), ("src/example_app/config.py", "D")]),
        ]
    # Required bodies are fixed before either binary runs and are not inferred
    # from the optimized output. The source hashes make each run reproducible.
    result = []
    for name, root, query, required in specs:
        blocks = []
        hashes = {}
        for relative, symbol in required:
            path = root / relative
            body = (python_block if path.suffix == ".py" else swift_block)(path, symbol)
            blocks.append({"file": relative, "symbol": symbol, "body": body})
            hashes[relative] = hashlib.sha256(path.read_bytes()).hexdigest()
        full = "\n".join((root / relative).read_text() for relative in sorted(hashes))
        result.append({"case": name, "root": root, "query": query, "blocks": blocks,
                       "source_sha256": hashes, "required_files_estimated_tokens": estimate(full)})
    return result


def evaluate(binary, fixed, project):
    server = MCP(binary)
    report = {"cases": [], "navigation": []}
    try:
        server.request("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                      "clientInfo": {"name": "contextos-real-source-quality", "version": "1"}})
        server.process.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        server.process.stdin.flush()
        for case in fixed:
            text, ms = server.call("read_optimized", case["root"], query=case["query"], token_budget=8000, fresh=True)
            body = normalized(text)
            missing = [{"file": block["file"], "symbol": block["symbol"]} for block in case["blocks"]
                       if normalized(block["body"]) not in body]
            delivered = estimate(text)
            baseline = case["required_files_estimated_tokens"]
            report["cases"].append({"case": case["case"], "query": case["query"],
                "source_sha256": case["source_sha256"], "required_body_count": len(case["blocks"]),
                "missing_bodies": missing, "incomplete_notice": "필수 코드" in text or "부분 코드" in text,
                "response_estimated_tokens": delivered, "required_files_estimated_tokens": baseline,
                "reduction_percent": round(100 * (1 - delivered / baseline), 2), "elapsed_ms": round(ms, 1)})
            for relative, expected in case["source_sha256"].items():
                assert hashlib.sha256((case["root"] / relative).read_bytes()).hexdigest() == expected, "Source changed during evaluation"
        for query in ["컨텍스트 최적화 기능이 필요한 코드를 유지하면서 토큰을 얼마나 줄이는지 확인",
                      "Check context optimization effectiveness preserving required code while reducing tokens"]:
            text, _ = server.call("get_relevant_context", project, query=query, token_budget=8000)
            first = next((line for line in text.splitlines() if line.startswith("  - ")), "")
            report["navigation"].append({"query": query, "first_file": first,
                "optimizer_first": "Sources/ContextOSCore/Optimizer/ContextOptimizer.swift" in first,
                "incomplete_notice": "Required code incomplete" in text})
    finally:
        server.close()
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--baseline-binary")
    parser.add_argument("--project", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--python-project", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--verify", action="store_true")
    args = parser.parse_args()
    fixed = cases(args.project, args.python_project)
    report = {"measurement": "local character estimate, complete response vs same required full files",
              "scope": "source retention and retrieval; no LLM task success or billing claim"}
    if args.baseline_binary:
        report["before"] = evaluate(args.baseline_binary, fixed, args.project)
    report["after"] = evaluate(args.binary, fixed, args.project)
    rows = report["after"]["cases"]
    report["after"]["summary"] = {
        "cases": len(rows), "required_bodies": sum(r["required_body_count"] for r in rows),
        "missing_bodies": sum(len(r["missing_bodies"]) for r in rows),
        "required_files_estimated_tokens": sum(r["required_files_estimated_tokens"] for r in rows),
        "response_estimated_tokens": sum(r["response_estimated_tokens"] for r in rows)}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(report, ensure_ascii=False, indent=2))
    if args.verify:
        assert all(not r["missing_bodies"] and not r["incomplete_notice"] for r in rows), "Required body missing or incomplete"
        assert all(r["reduction_percent"] > 0 for r in rows), "No saving against required files"
        assert all(r["optimizer_first"] for r in report["after"]["navigation"]), "Natural language retrieval missed optimizer"


if __name__ == "__main__":
    main()
