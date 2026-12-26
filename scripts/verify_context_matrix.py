#!/usr/bin/env python3
"""Freeze and audit independently specified required source bodies on local projects.

Freeze records selectors (including supplied literals), source and body hashes,
and the project locations.
Run writes metrics only, unless --save-responses is passed. Both sides of the
historical size comparison use ceil(Unicode code points / 4). Model-aware MCP
budget/status/estimate metadata are checked and reported separately.
"""
import argparse
import ast
import hashlib
import json
import math
import re
from pathlib import Path

from benchmark_context import MCP

HEADER = re.compile(r"^// ===== FILE: (.+?)(  \((?:\d+줄 중 \d+줄, 관련 심볼만|부분 코드; 필수 본문 미포함)\))? =====$")
NOTICE = re.compile(r"^// 필수 코드 (?:예산 부족|탐색 미완료|누락)(?:[: (]|$)")
OUTLINE = "// 시그니처 목차 ("  # followed by why the bodies are missing
OPTIONS = ("model", "remaining_context_tokens", "reserved_tokens", "token_scale")
META_KEY = "sj03090309.github.io/contextos"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def source_path(root, relative):
    path = Path(relative)
    if path.is_absolute() or ".." in path.parts or not (root / path).resolve().is_relative_to(root.resolve()):
        raise ValueError(f"Source path escapes project: {relative}")
    return root / path


def declaration_lines(text):
    # Preserve indentation, preprocessor directives and comment-like string data.
    # A selector for a full declaration requires all of its source lines.
    return "\n".join(line.rstrip() for line in text.splitlines()).strip("\n")


def extract(source, spec):
    lines = source.splitlines()
    if "python" in spec:
        node = ast.parse(source)
        for part in spec["python"].split("."):
            matches = [n for n in node.body if isinstance(n, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef))
                       and n.name == part]
            if len(matches) != 1:
                raise ValueError(f"Ambiguous/missing Python declaration in {spec['path']}: {part}")
            node = matches[0]
        start = min([node.lineno] + [d.lineno for d in node.decorator_list]) - 1
        end = node.end_lineno
    elif "literal" in spec:
        value = spec["literal"]
        if not value.strip() or value not in source:
            raise ValueError(f"Empty/missing literal in {spec['path']}")
        return value
    else:
        starts = [i for i, line in enumerate(lines) if line.strip().startswith(spec["start"])]
        if len(starts) != 1:
            raise ValueError(f"Ambiguous/missing declaration in {spec['path']}")
        start = starts[0]
        if "until" in spec:
            end = next((i for i in range(start + 1, len(lines))
                        if lines[i].strip().startswith(spec["until"])), None)
        elif spec.get("line"):
            end = start + 1
        else:
            indent = len(lines[start]) - len(lines[start].lstrip())
            end = next((i + 1 for i in range(start + 1, len(lines))
                        if lines[i] in (" " * indent + "}", " " * indent + "};")), None)
        if end is None:
            raise ValueError(f"Missing end of declaration in {spec['path']}")
    body = "\n".join(lines[start:end])
    if not declaration_lines(body).strip():
        raise ValueError(f"Empty declaration in {spec['path']}")
    return body


def check_cases(data):
    names = set()
    if not data["cases"]:
        raise ValueError("At least one case is required")
    for case in data["cases"]:
        if not case["required"] or case["name"] in names:
            raise ValueError("Cases must have required expectations and unique names")
        names.add(case["name"])


def source_text(data):
    # Match the original Path.read_text() handling of CRLF and CR inputs.
    return data.decode("utf-8").replace("\r\n", "\n").replace("\r", "\n")


def reference_tokens(raw):
    return math.ceil(len("\n".join(source_text(raw[p]) for p in sorted(raw))) / 4)


def freeze(specs, output):
    check_cases(specs)
    frozen = {"projects": specs["projects"], "cases": []}
    for case in specs["cases"]:
        root = Path(specs["projects"][case["project"]])
        raw = {path: source_path(root, path).read_bytes() for path in sorted({s["path"] for s in case["required"]})}
        required = []
        for spec in case["required"]:
            body = extract(source_text(raw[spec["path"]]), spec)
            required.append(dict(spec, body_sha256=digest(body.encode("utf-8"))))
        frozen["cases"].append(dict(case, required=required, source_sha256={p: digest(b) for p, b in raw.items()},
                                    full_file_tokens=reference_tokens(raw)))
    output.write_text(json.dumps(frozen, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def expected_bodies(root, case):
    paths = {spec["path"] for spec in case["required"]}
    if paths != set(case["source_sha256"]):
        raise ValueError(f"Incomplete frozen source hashes for {case['name']}")
    raw = {p: source_path(root, p).read_bytes() for p in paths}
    for path, data in raw.items():
        if digest(data) != case["source_sha256"][path]:
            raise ValueError(f"Source drift: {path}")
    if case["full_file_tokens"] != reference_tokens(raw):
        raise ValueError(f"Frozen full-file comparison changed: {case['name']}")
    bodies = []
    for spec in case["required"]:
        body = extract(source_text(raw[spec["path"]]), spec)
        # Older frozen matrices contain the original body instead of its digest.
        matches = (digest(body.encode("utf-8")) == spec["body_sha256"] if "body_sha256" in spec
                   else body == spec.get("body"))
        if not matches:
            raise ValueError(f"Frozen declaration changed: {spec['path']}")
        bodies.append(body)
    return bodies


def parse_sections(text, root):
    """The wire uses unescaped headings. Reject ambiguous boundaries, never guess their owner."""
    sections = {}
    owner = None
    incomplete = False
    for line in text.splitlines():
        header = HEADER.fullmatch(line)
        if header:
            if owner and line in source_path(root, owner).read_text(encoding="utf-8").splitlines():
                raise ValueError(f"Ambiguous file heading inside {owner}")
            path, note = header.groups()
            if path in sections or not source_path(root, path).is_file():
                raise ValueError(f"Invalid or repeated response heading: {path}")
            owner = path
            sections[path] = []
            incomplete |= note == "  (부분 코드; 필수 본문 미포함)"
        elif line.startswith(OUTLINE) or NOTICE.match(line):
            # Status text and signature outlines are not delivered declarations.
            if owner and line in source_path(root, owner).read_text(encoding="utf-8").splitlines():
                sections[owner].append(line)
                continue
            incomplete |= bool(NOTICE.match(line))
            break
        elif owner:
            sections[owner].append(line)
        elif line.strip():
            # A notice, missing result or marker is not a code section.
            break
    return {p: "\n".join(lines) for p, lines in sections.items()}, incomplete


def missing_bodies(case, bodies, sections):
    missing = []
    for index, (spec, body) in enumerate(zip(case["required"], bodies)):
        section = sections.get(spec["path"], "")
        if "literal" in spec:
            found = bool(body.strip()) and body in section
        else:
            # Match entire normalized lines; 'return 1' cannot match 'return 10'.
            needle = declaration_lines(body)
            found = bool(needle.strip()) and f"\n{needle}\n" in f"\n{declaration_lines(section)}\n"
        if not found:
            missing.append({"path": spec["path"], "expectation": index + 1})
    return missing


def read_response(server, properties, root, case):
    budget = case.get("budget", case.get("token_budget", 8000))
    if "budget" in case and "token_budget" in case and budget != case["token_budget"]:
        raise ValueError("Conflicting budget and token_budget")
    options = {key: case[key] for key in OPTIONS if key in case}
    unsupported = options.keys() - properties.keys()
    if unsupported:
        raise ValueError(f"Binary does not support requested options: {', '.join(sorted(unsupported))}")
    args = dict(options, path=str(root), query=case["query"], token_budget=budget, fresh=True)
    result, ms = server.request("tools/call", {"name": "read_optimized", "arguments": args})
    if result.get("isError"):
        raise ValueError(f"MCP error in {case['name']}")
    items = result["content"]
    if len(items) != 1 or items[0].get("type") != "text":
        raise ValueError("Expected exactly one MCP text item")
    meta = result.get("_meta", {}).get(META_KEY)
    if meta is None and "model" in properties:
        raise ValueError("Model-aware MCP response is missing delivery metadata")
    if meta is not None:
        expected_budget = budget
        if "remaining_context_tokens" in options:
            expected_budget = min(budget, max(0, options["remaining_context_tokens"] - options.get("reserved_tokens", 0)))
        if (meta.get("budget") != expected_budget or type(meta.get("estimated_tokens")) is not int
                or meta["estimated_tokens"] < 0 or not isinstance(meta.get("status"), str)):
            raise ValueError(f"Invalid MCP delivery metadata in {case['name']}")
    return items[0]["text"], ms, meta


def run(binary, frozen, output, verify, save_responses=False):
    check_cases(frozen)
    report = {"measurement": "ceil(Unicode code points / 4) for response and required full files; MCP estimates separate",
              "cases": []}
    server = MCP(binary)
    try:
        server.request("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                      "clientInfo": {"name": "contextos-expanded-quality", "version": "1"}})
        server.process.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        server.process.stdin.flush()
        available, _ = server.request("tools/list", {})
        tool = next(t for t in available["tools"] if t["name"] == "read_optimized")
        properties = tool["inputSchema"]["properties"]
        for case in frozen["cases"]:
            root = Path(frozen["projects"][case["project"]])
            bodies = expected_bodies(root, case)
            text, ms, meta = read_response(server, properties, root, case)
            for path, digest_ in case["source_sha256"].items():
                if digest(source_path(root, path).read_bytes()) != digest_:
                    raise ValueError(f"Source changed during evaluation: {path}")
            sections, legacy_incomplete = parse_sections(text, root)
            missing = missing_bodies(case, bodies, sections)
            tokens, baseline = math.ceil(len(text) / 4), case["full_file_tokens"]
            row = dict(name=case["name"], project=case["project"], query=case["query"],
                       budget=case.get("budget", case.get("token_budget", 8000)),
                       options={key: case[key] for key in OPTIONS if key in case},
                       mcp=meta, status_source="mcp" if meta is not None else "legacy_text",
                       required=len(bodies), missing=missing,
                       incomplete=meta["status"] != "ok" if meta is not None else legacy_incomplete or not sections,
                       over_budget=meta["estimated_tokens"] > meta["budget"] if meta is not None else None,
                       tokens=tokens, baseline=baseline, saving_percent=round(100 * (1 - tokens / baseline), 2),
                       elapsed_ms=round(ms, 1), included=list(sections))
            report["cases"].append(row)
            if save_responses:
                output.with_name(f"{output.stem}-{len(report['cases']):03}.txt").write_text(text, encoding="utf-8")
            print(json.dumps(row, ensure_ascii=False), flush=True)
    finally:
        server.close()
    rows = report["cases"]
    report["summary"] = dict(projects=len(set(r["project"] for r in rows)), cases=len(rows),
        required=sum(r["required"] for r in rows), missing=sum(len(r["missing"]) for r in rows),
        incomplete=sum(r["incomplete"] for r in rows), tokens=sum(r["tokens"] for r in rows),
        baseline=sum(r["baseline"] for r in rows), increases=sum(r["tokens"] > r["baseline"] for r in rows),
        over_budget=sum(r["over_budget"] is True for r in rows))
    output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report["summary"], ensure_ascii=False), flush=True)
    if verify and any(r["missing"] or r["incomplete"] or r["over_budget"] or r["tokens"] > r["baseline"] for r in rows):
        raise ValueError("Required context, budget or size comparison failed; see the report")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--freeze", type=Path)
    mode.add_argument("--run", type=Path)
    parser.add_argument("--binary")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--verify", action="store_true")
    parser.add_argument("--save-responses", action="store_true", help="Also write one raw source response per case")
    args = parser.parse_args()
    if args.run and not args.binary:
        parser.error("--run requires --binary")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    if args.freeze:
        freeze(json.loads(args.freeze.read_text()), args.output)
    else:
        run(args.binary, json.loads(args.run.read_text()), args.output, args.verify, args.save_responses)


if __name__ == "__main__":
    main()
