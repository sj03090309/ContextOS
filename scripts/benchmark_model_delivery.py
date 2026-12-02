#!/usr/bin/env python3
"""Measure complete MCP text deliveries against two local reference tokenizers.

Install tiktoken and tokenizers in a separate Python environment. Supply
Qwen/Qwen3-Coder-Next tokenizer.json from revision a7fbcb5c0e12d62a448eaa0e260346bf5dcc0feb.
Preload tiktoken's o200k_base once if running offline. Requires macOS sandbox-exec.

Example: python scripts/benchmark_model_delivery.py --binary /path/to/contextos-mcp \
    --qwen-tokenizer /path/to/tokenizer.json --output /tmp/model-delivery.json
Use --sweep for warm reads at every multiple of 32 up to 1024.
Run once per binary. The baseline receives its original arguments and the candidate
receives the model ID when tools/list advertises it. No provider inference is used.
"""
import argparse
import hashlib
import json
import pathlib
import statistics
import tempfile

from benchmark_context import MCP

BUDGETS = (128, 384, 1024)
QWEN_SHA256 = "19564a48c4f71a2a1b937cce34c737a1e662b171c5f5d7edf641a15cd896f07d"
COPY = {
    "english": "Only changed files appear in the review. Keep the original filename.",
    "korean": "검토 목록에는 변경된 파일만 표시합니다. 원래 파일 이름을 유지하세요.",
    "emoji": "👨‍👩‍👧‍👦 📁 🧑🏽‍💻 ✅ 🏳️‍🌈 👩🏾‍🔧 🗂️ 🔄",
    "swift": "rows.compactMap(\\.fileID).filter { selectedIDs.contains($0) }",
}
OUTCOME_MARKERS = ('"PRIMARY_OK"', '"HELPER_OK"')


def create_fixture(root, case):
    root.mkdir()
    if case in COPY:
        copy = COPY[case]
        literal = json.dumps(copy, ensure_ascii=False)
        (root / "ChangePresenter.swift").write_text(
            "struct ChangePresenter {\n"
            "    func describeChange(_ name: String) -> String {\n"
            '        return renderName(name) + "PRIMARY_OK"\n'
            "    }\n"
            "    private func renderName(_ name: String) -> String {\n"
            '        return "HELPER_OK" + name + ' + literal + "\n"
            "    }\n}\n", encoding="utf-8")
        for number in range(12):
            (root / f"ChangeMessage{number:02}.swift").write_text(
                f"struct ChangeMessage{number:02} {{\n"
                "    func describeChange(_ name: String) -> String {\n"
                f"        return name + {literal}\n"
                "    }\n}\n", encoding="utf-8")
        return "ChangePresenter.swift describeChange ChangeMessage"
    if case == "json":
        root.joinpath("change-labels.json").write_text(json.dumps({
            "first": "PRIMARY_OK", "changes": [
                {"path": f"Sources/파일{i}.swift", "change": "updated", "ids": [7, 19, 42]}
                for i in range(18)
            ], "last": "HELPER_OK",
        }, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        return "change-labels.json"
    root.joinpath("change-review.md").write_text(
        '# Change review\n\nThe first required field is "PRIMARY_OK".\n\n'
        + "\n".join(f"{i+1}. Review the filename, keep the initial revision, and record the chosen changes."
                    for i in range(24)) + '\n\nThe final required field is "HELPER_OK".\n', encoding="utf-8")
    return "change-review.md"


def measured_call(server, root, query, budget, model, fresh, encode):
    args = {"path": str(root), "query": query, "token_budget": budget, "fresh": fresh}
    if model:
        args["model"] = model
    result, duration = server.request("tools/call", {"name": "read_optimized", "arguments": args})
    if result.get("isError"):
        raise ValueError(result["content"])
    content = result["content"]
    if len(content) != 1 or content[0]["type"] != "text":
        raise ValueError("Expected exactly one MCP text item")
    body = content[0]["text"]
    tokens = len(encode(body))
    return {
        "reference_tokens": tokens, "over_tokens": max(0, tokens - budget),
        "text_sha256": hashlib.sha256(body.encode("utf-8")).hexdigest(),
        "unused_tokens": max(0, budget - tokens),
        "primary": OUTCOME_MARKERS[0] in body, "helper_or_end": OUTCOME_MARKERS[1] in body,
        "ms": round(duration, 2),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=pathlib.Path, required=True)
    parser.add_argument("--qwen-tokenizer", type=pathlib.Path, required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    parser.add_argument("--sweep", action="store_true", help="Run a fine-grained warm budget sweep")
    args = parser.parse_args()
    import tiktoken
    import tokenizers
    if hashlib.sha256(args.qwen_tokenizer.read_bytes()).hexdigest() != QWEN_SHA256:
        parser.error("Qwen tokenizer SHA-256 must match the pinned revision")
    qwen = tokenizers.Tokenizer.from_file(str(args.qwen_tokenizer))
    models = {
        "gpt-4o": tiktoken.get_encoding("o200k_base").encode_ordinary,
        "Qwen/Qwen3-Coder-Next": lambda body: qwen.encode(body, add_special_tokens=False).ids,
    }
    output = {
        "binary_sha256": hashlib.sha256(args.binary.read_bytes()).hexdigest(), "sweep": args.sweep,
        "tiktoken_version": tiktoken.__version__, "tokenizers_version": tokenizers.__version__,
        "qwen_tokenizer_sha256": QWEN_SHA256, "deliveries": [],
    }
    server = MCP(args.binary)
    try:
        server.request("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                      "clientInfo": {"name": "model-delivery-benchmark", "version": "1"}})
        available, _ = server.request("tools/list", {})
        read = next(tool for tool in available["tools"] if tool["name"] == "read_optimized")
        supports_model = "model" in read["inputSchema"]["properties"]
        output["accepts_model"] = supports_model
        with tempfile.TemporaryDirectory(prefix="contextos-model-delivery-") as directory:
            for case in [*COPY, "json", "prose"]:
                for model, encode in models.items():
                    selected = model if supports_model else None
                    if args.sweep:
                        root = pathlib.Path(directory) / f"project-{len(output['deliveries']):03}"
                        query = create_fixture(root, case)
                        server.call("index_project", root)
                        for budget in range(32, 1025, 32):
                            reading = measured_call(server, root, query, budget, selected, True, encode)
                            output["deliveries"].append({
                                "case": case, "model": model, "budget": budget, "warm": reading,
                            })
                        continue
                    for budget in BUDGETS:
                        root = pathlib.Path(directory) / f"project-{len(output['deliveries']):03}"
                        query = create_fixture(root, case)
                        cold = measured_call(server, root, query, budget, selected, True, encode)
                        warm = [measured_call(server, root, query, budget, selected, True, encode)
                                for _ in range(3)]
                        for hit in warm:
                            if {k: v for k, v in hit.items() if k != "ms"} != {
                                k: v for k, v in cold.items() if k != "ms"
                            }:
                                raise ValueError("Fresh replay changed delivery", case, model, budget)
                        repeat = measured_call(server, root, query, budget, selected, False, encode)
                        normal_repeat = measured_call(server, root, query, budget, selected, False, encode)
                        output["deliveries"].append({
                            "case": case, "model": model, "budget": budget, "cold": cold,
                            "warm_median_ms": statistics.median(hit["ms"] for hit in warm),
                            "first_ordinary_after_fresh": repeat, "second_ordinary": normal_repeat,
                        })
    finally:
        server.close()
    args.output.write_text(json.dumps(output, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
