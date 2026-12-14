#!/usr/bin/env python3
"""Measure how Claude Code really used ContextOS, from this Mac's own session transcripts.

Reads ~/.claude/projects/**/*.jsonl line by line and changes nothing. It prints
counts only: no prompt, code, file name or project name leaves the transcripts.

    python3 scripts/measure_agent_usage.py --days 30
    python3 scripts/measure_agent_usage.py --days 90 --json

It answers four questions: how often each ContextOS tool was called, whether
read_optimized receipts came back, what the agent did after the prompt hook
listed files, and how often those files were the ones it then edited or read.

--calibration-out DIR also writes DIR/samples.jsonl: ContextOS results paired
with the tokens the API counted for them. Those samples hold delivered code, so
DIR must lie outside any Git repository.
"""
import argparse
import collections
import datetime
import hashlib
import json
import os
import pathlib
import re
import sys
import unicodedata

PREFIX = "mcp__contextos__"
TOOLS = ["get_relevant_context", "read_optimized", "index_project", "project_stats", "get_project_rules",
         "restore_session"]
CONTEXT_READS = {PREFIX + "read_optimized", PREFIX + "get_relevant_context"}
READ_TOOLS = {"Read", "Grep", "Glob"}
EDIT_TOOLS = {"Edit", "Write", "NotebookEdit", "MultiEdit"}
# The prompt hook's hint is stored as an attachment entry of type
# hook_additional_context, after the prompt it answers and before the first response.
HINT = "[ContextOS] 이 요청에 관련된 파일"
HINT_PATH = re.compile(r"^- (.+?)  \(~[^)]*\)", re.M)
# Since 2026-12-15 the hint lists only files the prompt named, one line each.
NAMED_HINT = "[ContextOS] 요청에 나온 이름이 있는 파일"
RECEIPT = re.compile(r"^// receipt: ([a-z]{10})\b", re.M)
ELIDED = re.compile(r"^// FILE: .+ \(이미 전달됨", re.M)
WORKTREE = re.compile(r"/\.claude/worktrees/[^/]+")
# Rows the harness writes as if a user had sent them.
HARNESS_TEXT = ("<task-notification", "<local-command-", "<bash-", "<heartbeat", "<ci-monitor-event",
                "<system-reminder", "[Request interrupted")
# Attachments that list the tools on offer; a server listing names the server instead.
TOOL_LISTINGS = {"deferred_tools_delta", "deferred_tools_record"}
NOT_API = {"<synthetic>", "codex-import", None}


def nfc(text):
    return unicodedata.normalize("NFC", text)


def project_of(cwd):
    """A worktree session belongs to the repository it was cut from."""
    return WORKTREE.split(cwd)[0].rstrip("/")


def is_contextos(cwd):
    """The ContextOS checkout itself, its subfolders and its worktrees."""
    return "/ContextOS/" in cwd + "/"


def relative(path, cwd):
    """A tool's path as the hook would list it: relative to cwd, a worktree copy
    mapped onto its repository. None when the file lies outside cwd."""
    root = cwd.rstrip("/") + "/"
    if not cwd or not path.startswith(root):
        return None
    rest = path[len(root):]
    worktree = WORKTREE.match("/" + rest)
    return nfc(rest[worktree.end():] if worktree else rest)


def hint_paths(text):
    """Paths one hint listed: its "- <path>  (~N) — reason" lines. Hints written
    before 2026-09-25 quote the prompt in their header, so the list need not
    start on the second line. A named-files hint lists "- <path>" or
    "- <path>  L12 name" lines right under its header; a saved note further
    down also starts with "- "."""
    if NAMED_HINT in text:
        paths = set()
        for line in text[text.index(NAMED_HINT):].split("\n")[1:]:
            if not line.startswith("- "):
                break
            paths.add(nfc(line[2:].split("  ")[0]))
        return paths
    return {nfc(path) for path in HINT_PATH.findall(text[text.index(HINT):])}


def prompt_origin(row, text):
    """Who sent a prompt: "human", "harness" (notification, peer, command output)
    or None for a meta row that is no prompt at all."""
    origin = row.get("origin")
    if isinstance(origin, dict):
        return "human" if origin.get("kind") == "human" and not row.get("isMeta") else "harness"
    if row.get("isMeta"):
        return None
    return "harness" if str(text).lstrip().startswith(HARNESS_TEXT) else "human"


def context_tokens(usage):
    """Everything the API read for one response, or None when a field is missing."""
    parts = [usage.get(key) for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")]
    return sum(parts) if all(isinstance(part, int) for part in parts) else None


def result_text(content):
    """A tool result's text as stored, or None when it is not plain text."""
    if isinstance(content, str):
        return content
    if isinstance(content, list) and content and all(isinstance(b, dict) and b.get("type") == "text" for b in content):
        return "".join(block.get("text") or "" for block in content)
    return None


class Chain:
    """One conversation chain: a session's main thread or one subagent. Each has its own file."""

    def __init__(self):
        self.offer = None     # receipt most recently offered here
        self.calls = {}       # tool_use id -> ContextOS call waiting for its result
        self.writes = {}      # tool_use id -> (turn, path) of a Write that may have created the file
        self.prompt = None    # (uuid, origin) of a prompt no response has answered yet
        self.turn = None      # hinted turn being followed
        self.shown = set()    # every path the hook has listed so far
        self.response = None  # API response being read; its lines share message.id
        self.sample = None    # calibration candidate waiting for the next API response
        self.listed = False   # a tool or server listing named ContextOS
        self.session = None


class Scan:
    def __init__(self, cutoff, samples_file=None):
        self.cutoff = cutoff
        self.samples_file = samples_file
        self.seen, self.seen_calls = set(), set()
        self.sessions, self.projects, self.listed, self.hinted_sessions = set(), set(), set(), set()
        self.tools = {tool: self.tool_row() for tool in TOOLS}
        self.receipts = {chain: collections.Counter() for chain in ("main", "subagent")}
        self.hints, self.builtin_calls = collections.Counter(), collections.Counter()
        self.human_prompts = 0
        self.turns = {}       # prompt uuid -> hinted turn; a forked session continues the same turn
        self.candidates = 0
        self.samples_by_model, self.samples_by_tool = collections.Counter(), collections.Counter()
        self.skipped, self.between = collections.Counter(), collections.Counter()

    @staticmethod
    def tool_row():
        return {"calls": 0, "subagent_calls": 0, "errors": 0, "sessions": set(), "projects": set(),
                "first": None, "last": None}

    def scan_file(self, path):
        chain = Chain()
        with open(path, "rb") as lines:
            for raw in lines:
                try:
                    entry = json.loads(raw)
                except ValueError:
                    continue
                kind = entry.get("type") if isinstance(entry, dict) else None
                if kind == "tools-used":
                    chain.listed = chain.listed or PREFIX.encode() in raw
                if kind not in ("user", "assistant", "attachment", "system"):
                    continue
                # Resumed and forked sessions copy earlier entries: follow them for
                # state, count them once.
                uuid = entry.get("uuid")
                counted = uuid not in self.seen and (entry.get("timestamp") or "") >= self.cutoff
                self.seen.add(uuid)
                chain.session = entry.get("sessionId") or chain.session
                if kind == "assistant":
                    self.assistant(chain, entry, counted)
                elif kind == "user":
                    self.user(chain, entry, counted)
                elif kind == "attachment":
                    self.attachment(chain, entry, counted, raw)
                else:
                    self.interrupt_sample(chain, "system")
                    if entry.get("subtype") == "compact_boundary":
                        chain.offer = None   # a compacted conversation no longer holds the receipt
        if chain.listed:
            self.listed.add(chain.session)
        waiting = [call for call in chain.calls.values() if call["candidate"]]
        if waiting:
            self.skipped["no_result"] += len(waiting)
        if chain.sample:
            self.skipped["no_next_response"] += 1

    def assistant(self, chain, entry, counted):
        message = entry.get("message") or {}
        model, usage = message.get("model"), message.get("usage") or {}
        side, cwd = bool(entry.get("isSidechain")), entry.get("cwd") or ""
        if counted and model not in NOT_API:
            self.sessions.add(chain.session)
            self.projects.add(project_of(cwd))
        chain.prompt = None
        if chain.response is None or chain.response["id"] != message.get("id"):
            if chain.sample:
                self.finish_sample(chain.sample, model, usage)
                chain.sample = None
            chain.response = {"id": message.get("id"), "model": model, "context": context_tokens(usage),
                              "output": None, "tool_uses": 0}
        if isinstance(usage.get("output_tokens"), int):   # later lines of one response can report more
            chain.response["output"] = max(chain.response["output"] or 0, usage["output_tokens"])
        for block in message.get("content") or []:
            if not isinstance(block, dict) or block.get("type") != "tool_use":
                continue
            chain.response["tool_uses"] += 1
            name, args, call_id = str(block.get("name")), block.get("input") or {}, block.get("id")
            fresh = counted and call_id not in self.seen_calls
            self.seen_calls.add(call_id)
            if fresh and name in READ_TOOLS | {"Bash"}:
                self.builtin_calls[name] += 1
            if name.startswith(PREFIX):
                tool = name[len(PREFIX):]
                candidate = fresh and name in CONTEXT_READS
                self.candidates += candidate
                chain.calls[call_id] = {"tool": tool, "fresh": fresh, "side": side, "candidate": candidate,
                                        "response": chain.response}
                if fresh:
                    self.count_call(chain, tool, entry, args)
            if chain.turn is not None and not side:
                self.follow(chain, name, args, call_id)

    def count_call(self, chain, tool, entry, args):
        side, stamp = bool(entry.get("isSidechain")), entry.get("timestamp") or ""
        row = self.tools.setdefault(tool, self.tool_row())
        row["calls"] += 1
        row["subagent_calls"] += side
        row["sessions"].add(chain.session)
        row["projects"].add(project_of(entry.get("cwd") or ""))
        row["first"] = min(row["first"] or stamp, stamp)
        row["last"] = max(row["last"] or stamp, stamp)
        if tool != "read_optimized":
            return
        receipts = self.receipts["subagent" if side else "main"]
        receipts["calls"] += 1
        passed = args.get("receipt")
        if chain.offer is None:
            receipts["no_earlier_offer"] += 1
            receipts["receipt_without_offer"] += bool(passed)
        else:
            receipts["after_offer"] += 1
            receipts["returned"] += bool(passed)
            receipts["matched"] += passed == chain.offer

    def follow(self, chain, name, args, call_id):
        """Record what the agent did in a hinted turn."""
        turn = chain.turn
        turn["tools"].add(name)
        if name in EDIT_TOOLS or name == "Read":
            path = relative(str(args.get("file_path") or args.get("notebook_path") or ""), turn["cwd"])
            if path:
                turn["read" if name == "Read" else "edited"].add(path)
                if name == "Write":
                    chain.writes[call_id] = (turn, path)
        text = nfc(json.dumps(args, ensure_ascii=False))
        turn["mentioned"].update(path for path in turn["hint"] if path in text)

    def user(self, chain, entry, counted):
        content = (entry.get("message") or {}).get("content")
        blocks = content if isinstance(content, list) else []
        results = [block for block in blocks if isinstance(block, dict) and block.get("type") == "tool_result"]
        self.interrupt_sample(chain, "user")
        if not results:
            texts = [block.get("text") for block in blocks if isinstance(block, dict) and block.get("type") == "text"]
            text = content if isinstance(content, str) else (texts or [""])[0]
            self.on_prompt(chain, entry, prompt_origin(entry, text), counted)
        for block in results:
            written = chain.writes.pop(block.get("tool_use_id"), None)
            outcome = entry.get("toolUseResult")
            if written and isinstance(outcome, dict) and outcome.get("type") == "create":
                written[0]["created"].add(written[1])
            call = chain.calls.pop(block.get("tool_use_id"), None)
            if call:
                self.result(chain, entry, call, block, alone=len(blocks) == 1)

    def result(self, chain, entry, call, block, alone):
        text, tool = result_text(block.get("content")), call["tool"]
        if call["fresh"] and block.get("is_error"):
            self.tools[tool]["errors"] += 1
        if tool == "read_optimized":
            offered, elided = RECEIPT.findall(text or ""), len(ELIDED.findall(text or ""))
            if call["fresh"]:
                receipts = self.receipts["subagent" if call["side"] else "main"]
                receipts["offers"] += bool(offered)
                receipts["elided_results"] += bool(elided)
                receipts["elided_bodies"] += elided
            if offered:
                chain.offer = offered[-1]
        if not call["candidate"]:
            return
        if not alone:
            self.skipped["result_not_alone"] += 1
        elif text is None:
            self.skipped["non_text_result"] += 1
        else:
            chain.sample = {"tool": tool, "text": text, "response": call["response"], "session": chain.session,
                            "timestamp": entry.get("timestamp")}

    def interrupt_sample(self, chain, what):
        """Anything stored between a result and the next response may have been sent
        with it, so the token difference would no longer be the result alone."""
        if not chain.sample:
            return
        if chain.sample["response"]["tool_uses"] != 1:
            self.skipped["other_tool_use_in_response"] += 1
        else:
            self.skipped["user_input_between" if what == "user" else "attachment_or_system_between"] += 1
            self.between[what] += 1
        chain.sample = None

    def finish_sample(self, sample, model, usage):
        first, after = sample["response"], context_tokens(usage)
        if first["tool_uses"] != 1:
            reason = "other_tool_use_in_response"
        elif model in NOT_API:
            reason = "no_next_response"
        elif first["context"] is None or first["output"] is None or after is None:
            reason = "missing_usage"
        elif model != first["model"]:
            reason = "model_changed"
        elif after - first["context"] - first["output"] <= 0:
            reason = "non_positive_delta"
        else:
            self.samples_by_model[model] += 1
            self.samples_by_tool[sample["tool"]] += 1
            if self.samples_file:
                row = {"model": model, "delta": after - first["context"] - first["output"], "tool": sample["tool"],
                       "text": sample["text"], "text_chars": len(sample["text"]),
                       "session": hashlib.sha256(str(sample["session"]).encode()).hexdigest()[:12],
                       "timestamp": sample["timestamp"]}
                self.samples_file.write(json.dumps(row, ensure_ascii=False) + "\n")
            return
        self.skipped[reason] += 1

    def on_prompt(self, chain, row, origin, counted):
        if origin is None:
            return
        chain.prompt = (row.get("uuid"), origin)
        if origin == "human":
            chain.turn = None   # a turn ends at the next prompt a person sent
            self.human_prompts += counted and not row.get("isSidechain")

    def attachment(self, chain, entry, counted, raw):
        detail = entry.get("attachment") or {}
        kind = detail.get("type")
        self.interrupt_sample(chain, str(kind))
        if kind in TOOL_LISTINGS and PREFIX.encode() in raw:
            chain.listed = True
        elif kind == "mcp_instructions_delta" and "contextos" in (detail.get("addedNames") or []):
            chain.listed = True
        elif kind == "queued_command":   # a prompt delivered while the agent was busy
            origin = prompt_origin(detail, detail.get("prompt")) if detail.get("commandMode") == "prompt" else "harness"
            self.on_prompt(chain, entry, origin, counted)
        elif kind == "hook_additional_context":
            content = detail.get("content")
            for text in content if isinstance(content, list) else [content]:
                if isinstance(text, str) and (HINT in text or NAMED_HINT in text):
                    self.hint(chain, entry, hint_paths(text), counted)

    def hint(self, chain, entry, paths, counted):
        chain.shown |= paths
        uuid, origin = chain.prompt or (None, "unknown")
        if counted:
            self.hints[origin] += 1
            self.hinted_sessions.add(chain.session)
        if origin != "human":
            return
        if counted and uuid not in self.turns:
            self.turns[uuid] = {"cwd": entry.get("cwd") or "", "hint": paths, "shown": set(chain.shown),
                                "tools": set(), "edited": set(), "created": set(), "read": set(), "mentioned": set()}
        chain.turn = self.turns.get(uuid)

    def report(self):
        called = set().union(*(row["sessions"] for row in self.tools.values()))
        available = (self.listed | called) & self.sessions
        turns = list(self.turns.values())
        return {
            "sessions": len(self.sessions), "projects": len(self.projects),
            "tools": {tool: {**{key: row[key] for key in ("calls", "subagent_calls", "errors")},
                             "sessions": len(row["sessions"]), "projects": len(row["projects"]),
                             "first": local_date(row["first"]), "last": local_date(row["last"])}
                      for tool, row in self.tools.items()},
            "sessions_calling_any_tool": len(called & self.sessions),
            "sessions_tools_listed_or_called": len(available),
            "sessions_tools_listed_never_called": len(available - called),
            "sessions_availability_unknown": len(self.sessions - available),
            "sessions_with_hint": len(self.hinted_sessions & self.sessions),
            "sessions_with_hint_never_called": len((self.hinted_sessions & self.sessions) - called),
            "receipts": {chain: {key: row[key] for key in (
                "calls", "no_earlier_offer", "receipt_without_offer", "after_offer", "returned", "matched", "offers",
                "elided_results", "elided_bodies")} for chain, row in self.receipts.items()},
            "builtin_calls": {name: self.builtin_calls[name] for name in ("Read", "Grep", "Glob", "Bash")},
            "hook": {"human_prompts": self.human_prompts, "hints": sum(self.hints.values()),
                     "hints_on_human_prompts": self.hints["human"], "hints_on_harness_prompts": self.hints["harness"],
                     "hints_without_open_prompt": self.hints["unknown"]},
            "hinted_turns": {"all": turn_figures(turns),
                             "outside_contextos": turn_figures([t for t in turns if not is_contextos(t["cwd"])])},
            "calibration": {"candidates": self.candidates, "samples": sum(self.samples_by_model.values()),
                            "samples_per_model": dict(self.samples_by_model),
                            "samples_per_tool": dict(self.samples_by_tool), "skipped": dict(self.skipped),
                            "first_entry_in_between": dict(self.between)},
        }


def local_date(stamp):
    if not stamp:
        return None
    return datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone().date().isoformat()


def shares(pairs):
    """Turns, projects, turns with any overlap and mean overlap for (turn, share) pairs."""
    return {"turns": len(pairs), "projects": len({project_of(turn["cwd"]) for turn, _ in pairs}),
            "hit_turns": sum(1 for _, share in pairs if share > 0),
            "mean_share": round(sum(share for _, share in pairs) / len(pairs), 4) if pairs else None}


def overlap(turns, files, hints):
    """How the files a turn touched compare with the hint; a file the turn itself
    created is left out because no hint could have listed it."""
    touched = [(turn, turn[files] - turn["created"]) for turn in turns]
    return shares([(turn, len(found & turn[hints]) / len(found)) for turn, found in touched if found])


def turn_figures(turns):
    after = collections.Counter()
    for turn in turns:
        if turn["tools"] & CONTEXT_READS:
            after["contextos"] += 1
        elif turn["tools"] & READ_TOOLS:
            after["builtin_only"] += 1
        elif "Bash" in turn["tools"]:
            after["shell_only"] += 1
        else:
            after["no_reading"] += 1
    return {
        "turns": len(turns), "projects": len({project_of(turn["cwd"]) for turn in turns}),
        "after_hint": {key: after[key] for key in ("contextos", "builtin_only", "shell_only", "no_reading")},
        "edited_vs_hint": overlap(turns, "edited", "hint"), "edited_vs_session_hints": overlap(turns, "edited", "shown"),
        "read_vs_hint": overlap(turns, "read", "hint"), "read_vs_session_hints": overlap(turns, "read", "shown"),
        "turns_only_new_files": sum(1 for turn in turns if turn["edited"] and not turn["edited"] - turn["created"]),
        "turns_editing_outside_cwd": sum(1 for turn in turns if turn["tools"] & EDIT_TOOLS and not turn["edited"]),
        "hint_path_in_tool_input": shares([(turn, len(turn["mentioned"]) / len(turn["hint"]))
                                           for turn in turns if turn["tools"] and turn["hint"]]),
    }


def ratio(part, whole):
    return f"{part}/{whole} ({part / whole:.1%})" if whole else f"{part}/{whole} (—)"


def percent(value):
    return "—" if value is None else f"{value:.1%}"


def print_summary(report, days, files, seconds):
    print(f"ContextOS 사용 실측: 최근 {days}일, 기록 파일 {files}개, 세션 {report['sessions']}개, "
          f"작업 폴더 {report['projects']}개 ({seconds:.1f}초)")
    print("\n1. 도구 호출 (API 응답 기준, 복사된 기록은 한 번만)")
    for tool, row in report["tools"].items():
        period = f"{row['first']} ~ {row['last']}" if row["calls"] else "기록 없음"
        print(f"  {tool:<21} 호출 {row['calls']:>4} (서브에이전트 {row['subagent_calls']}, 오류 {row['errors']})"
              f" · 세션 {row['sessions']} · 작업 폴더 {row['projects']} · {period}")
    print(f"  도구를 한 번이라도 부른 세션: {ratio(report['sessions_calling_any_tool'], report['sessions'])}")
    print(f"  도구 목록에 ContextOS가 있었거나 호출한 세션 {report['sessions_tools_listed_or_called']}개 중 "
          f"한 번도 부르지 않은 세션 {report['sessions_tools_listed_never_called']}개, "
          f"목록 기록이 없어 알 수 없는 세션 {report['sessions_availability_unknown']}개")
    print(f"  훅 힌트를 받은 세션 {report['sessions_with_hint']}개 중 도구를 부르지 않은 세션 "
          f"{report['sessions_with_hint_never_called']}개")
    print("\n2. receipt (read_optimized)")
    for chain, label in (("main", "본 대화"), ("subagent", "서브에이전트")):
        row = report["receipts"][chain]
        print(f"  {label}: 호출 {row['calls']} · 앞선 제안 없음(첫 호출) {row['no_earlier_offer']}"
              f" · 제안 뒤 호출 {row['after_offer']} → receipt 전달 {ratio(row['returned'], row['after_offer'])},"
              f" 최근 제안과 일치 {ratio(row['matched'], row['after_offer'])}")
        print(f"    receipt를 제안한 결과 {row['offers']} · 본문을 생략한 결과 {row['elided_results']}"
              f" (생략 본문 {row['elided_bodies']}개) · 제안 없이 receipt를 보낸 호출 {row['receipt_without_offer']}")
    hook = report["hook"]
    print("\n3. 훅 힌트 뒤의 행동")
    print("  기간 중 기본 도구 호출: " + ", ".join(f"{name} {count}" for name, count in report["builtin_calls"].items()))
    print(f"  사람이 보낸 프롬프트(슬래시 명령 포함) {hook['human_prompts']}개 · 주입된 힌트 {hook['hints']}개 "
          f"(사람 프롬프트 {hook['hints_on_human_prompts']}, 작업 알림 등 자동 프롬프트 "
          f"{hook['hints_on_harness_prompts']}, 프롬프트를 찾지 못함 {hook['hints_without_open_prompt']})")
    for key, label in (("all", "전체"), ("outside_contextos", "ContextOS 저장소 제외")):
        group = report["hinted_turns"][key]
        after, total = group["after_hint"], group["turns"]
        print(f"  [{label}] 힌트가 붙은 사람 프롬프트 턴 {total}개 · 작업 폴더 {group['projects']}개")
        print(f"    read_optimized/get_relevant_context 호출 {ratio(after['contextos'], total)}"
              f" · Read/Grep/Glob만 {ratio(after['builtin_only'], total)}"
              f" · Bash만(셸로 읽었을 수 있음) {ratio(after['shell_only'], total)}"
              f" · 읽기 도구·Bash 없음 {ratio(after['no_reading'], total)}")
    print("\n4. 힌트 정확도 (힌트가 붙은 사람 프롬프트 턴)")
    for key, label in (("all", "전체"), ("outside_contextos", "ContextOS 저장소 제외")):
        group = report["hinted_turns"][key]
        print(f"  [{label}]")
        for name, now, session in (("수정한 기존 파일", "edited_vs_hint", "edited_vs_session_hints"),
                                   ("Read로 연 파일", "read_vs_hint", "read_vs_session_hints")):
            row, wide = group[now], group[session]
            print(f"    {name}: 턴 {row['turns']} · 작업 폴더 {row['projects']} · 적중 턴 "
                  f"{ratio(row['hit_turns'], row['turns'])} · 평균 재현율 {percent(row['mean_share'])}"
                  f" | 세션 누적 힌트 기준 {ratio(wide['hit_turns'], wide['turns'])} · {percent(wide['mean_share'])}")
        row = group["hint_path_in_tool_input"]
        print(f"    힌트 경로가 도구 입력에 등장(추정): 턴 {ratio(row['hit_turns'], row['turns'])}"
              f" · 힌트 파일 중 평균 {percent(row['mean_share'])}")
        print(f"    정확도에서 뺀 턴: 새 파일만 만든 턴 {group['turns_only_new_files']}개, "
              f"작업 폴더 밖만 고친 턴 {group['turns_editing_outside_cwd']}개")
    print("""
5. 읽는 법
  - 작업 폴더는 기록의 cwd입니다(워크트리는 원래 저장소로 합침). 한 세션이 여러 폴더를 오가며, 같은 저장소의 하위 폴더는 따로 셉니다.
  - 힌트는 훅이 실제로 주입한 것만 셉니다. 짧은 프롬프트, 프로젝트 폴더가 아닌 곳, 일치하는 단어가 없는 요청에는 훅이 아무것도 넣지 않습니다.
  - 수정·읽기는 Edit/Write/Read 도구의 경로만 봅니다. Bash(cat, sed, rg 등)로 읽거나 고친 파일과 서브에이전트가 한 일은 보이지 않습니다.
  - "Bash만"은 Bash를 불렀다는 사실만 뜻하며 실제로 파일을 읽었는지는 알 수 없습니다.
  - 그 턴에 새로 만든 파일(Write 결과가 create)은 힌트가 맞힐 수 없어 뺐습니다. Bash로 만든 새 파일은 구분하지 못합니다.
  - 힌트는 한 번에 최대 6개 파일이고, 훅은 직전 프롬프트에 알려 준 파일을 다음 힌트에서 뺍니다. "이번 힌트" 기준은 낮게, "세션 누적 힌트" 기준은 높게 나옵니다.
  - 적중은 "힌트 목록과 겹쳤다"는 뜻입니다. 힌트 때문에 그 파일을 골랐는지, 어차피 열었을지는 구분하지 못합니다.
  - receipt 제안은 결과에 "// receipt:" 줄이 있을 때만 셉니다. 압축(compact) 뒤에는 제안이 없는 것으로 봅니다.
  - "한 번도 부르지 않은 세션"은 기록에 도구·서버 목록이 남은 세션만 판단합니다. 나머지는 알 수 없음입니다.""")


def open_samples(folder):
    target = pathlib.Path(folder).expanduser().resolve()
    if any((parent / ".git").exists() for parent in [target, *target.parents]):
        sys.exit("보정 표본에는 다른 프로젝트의 코드가 들어갑니다. Git 저장소 밖의 폴더를 지정하세요.")
    target.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(target / "samples.jsonl", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    return target, open(descriptor, "w", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--days", type=int, default=30, help="entries from the last N days (default 30)")
    parser.add_argument("--json", action="store_true", help="print the aggregates as JSON")
    parser.add_argument("--calibration-out", metavar="DIR", help="also write token calibration samples here")
    parser.add_argument("--projects-dir", default="~/.claude/projects", help="Claude Code transcript folder")
    args = parser.parse_args()
    now = datetime.datetime.now(datetime.timezone.utc)
    start = now - datetime.timedelta(days=args.days)
    target, samples_file = open_samples(args.calibration_out) if args.calibration_out else (None, None)
    scan = Scan(start.strftime("%Y-%m-%dT%H:%M:%S"), samples_file)
    files = []
    for folder, _, names in os.walk(os.path.expanduser(args.projects_dir)):
        for name in names:
            status = os.stat(os.path.join(folder, name))
            # A file untouched since the period began holds no entry inside it.
            if name.endswith(".jsonl") and status.st_mtime >= start.timestamp():
                files.append((getattr(status, "st_birthtime", status.st_mtime), os.path.join(folder, name)))
    for _, path in sorted(files):   # oldest first, so a copied entry counts for its original session
        scan.scan_file(path)
    report = {"days": args.days, "files": len(files), **scan.report()}
    if samples_file:
        samples_file.close()
        summary = {"days": args.days, "generated": now.isoformat(timespec="seconds"), **report["calibration"]}
        (target / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print_summary(report, args.days, len(files), (datetime.datetime.now(datetime.timezone.utc) - now).total_seconds())
        if samples_file:
            calibration = report["calibration"]
            print(f"\n보정 표본: 후보 {calibration['candidates']}개 중 {calibration['samples']}개 저장 "
                  f"(모델별 {calibration['samples_per_model']}, 제외 {calibration['skipped']}) → {target}")


if __name__ == "__main__":
    main()
