<p align="center"><img src="assets/icon.png" width="96" alt="ContextOS icon"></p>
<h1 align="center">ContextOS</h1>
<p align="center"><b>A macOS menu bar app that hands Claude Code and Codex selected functions instead of whole files</b><br>All analysis runs on your Mac.</p>

<p align="center">
  <a href="https://github.com/sj03090309/ContextOS/actions/workflows/ci.yml"><img src="https://github.com/sj03090309/ContextOS/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-6-F05138" alt="Swift 6">
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#what-we-measured">What we measured</a> ·
  <a href="#security">Security</a> ·
  <a href="docs/STATUS.md">Status (Korean)</a> ·
  <a href="README.md">한국어</a>
</p>

<p align="center"><img src="assets/readme/hero.png" width="860" alt="ContextOS dashboard and menu bar window"></p>

> The app UI and the detailed docs are in Korean. This page summarizes them in English.

## What it does

To find the code they need, AI coding agents often read whole files or search several times. ContextOS indexes your project ahead of time and, when the agent asks, **hands over the relevant functions instead of whole files**.

Whether this actually reduces tokens has not been confirmed by measurement yet. See [What we measured](#what-we-measured).

- **Only the code that matters.** When the agent calls the MCP (the standard way AI tools call external tools) tool `read_optimized`, it picks related files and fits function bodies plus nearby signatures into a token budget. If the budget forces it to drop required code, it marks the result "incomplete" instead of omitting it silently.
- **The agent's first search, done ahead.** A Claude Code hook, run on every prompt, looks up code-style names (`snake_case`, `camelCase`) and backticked or quoted text from your prompt in the indexed files and adds the hits like `grep -rn` output. When the prompt names a file or function exactly, it also points to it and adds the function body. Otherwise it adds nothing.
- **Counts for your model.** It records the model Claude Code reports to its hooks, so token budgets use an estimate scaled for that model even when the call names no model.
- **Preview before changing settings.** Connecting Claude Code or Codex shows the exact change first, backs up the original, and can be undone in one step.
- **No server of its own.** No external AI API or remote server is used for analysis. Selected code goes only to the AI tool you connected, whose own policy applies from there. `.env` and key files are excluded by default, and API-key patterns in delivered code are masked. Folders outside the project are not read ([Security](#security)).

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/flow-en-dark.svg">
  <img src="assets/readme/flow-en-light.svg" width="860" alt="The agent talks to a prompt hook and an MCP server, which pick code slices using a local index of the project">
</picture>

1. Files, symbols, and imports are indexed into a per-project SQLite database. After that, only changed files are re-read.
2. When the agent calls `read_optimized`, related files are ranked by names, symbols, the import graph, and Git signals, then sliced by function to fit the budget.
3. If the same conversation returns the `receipt` (a list of bodies it already has) from the previous reply, those bodies are not sent again.
4. It parses 15 languages including Swift, Python, and JS/TS, and follows TS path aliases, Go modules, and Rust `crate::` paths. When a reference is ambiguous it says "needs checking" rather than guessing.

The 8 MCP tools and CLI commands are listed in the [usage guide (Korean)](docs/USAGE.md).

## What we measured

To check whether it really saves tokens, we ran the same tasks in real Claude Code (`claude-opus-5-5`, `-p` mode) with ContextOS on and off. More than 600 runs so far; the chart shows the earlier three measurements of 12 tasks × 3 runs.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/measure-en-dark.svg">
  <img src="assets/readme/measure-en-light.svg" width="820" alt="On÷off total input token ratio: 0.90 (0.79–1.03), 1.03 (0.94–1.12), current÷old 0.96 (0.85–1.10). All intervals include 1">
</picture>

**Bottom line: we cannot yet claim in general that it reduces tokens.** The three runs in the chart were all within the margin of error (95% interval). After the hook started running the agent's first search ahead (build 2214), the same 12 tasks gave on÷off **0.85** requests (0.75–0.96) and **0.87** total input (0.75–0.99), the first interval below 1. Twelve new tasks that did not shape the hint gave much the same: 0.88 requests (0.79–0.98), 0.87 total input (0.76–1.00); across all 24 tasks total input is −13% and cost −6%. Tasks where the hint did not fire also dropped by a similar amount, so not all of it is credited to the hint ([design tasks](docs/AB_REPLAY_2026-12-15.md), [new tasks](docs/AB_HELDOUT_2026-12-15.md)). What we found along the way:

| Finding | Value |
|---|---|
| Share of input that is fixed context resent on every call (ContextOS off) | **about 72%** (tool results: 18%). Saving tokens means making fewer calls |
| Extra tokens on the first call with ContextOS on (after narrowing hints and shortening instructions) | 954 → **319** |
| Runs where the agent called a ContextOS tool unprompted | 0 of 161 (through Dec 14) |
| Runs that re-ran tests after a "No module named pytest" error | 7 of 36 → **0 of 36** (p = 0.011) |
| `read_optimized` response time (this repo, median) | 112 ms |
| Menu bar app CPU while idle | about 0.02% |

Methods and data: [root-cause analysis](docs/AB_ROOT_CAUSE_2026-12-14.md) and [performance](docs/PERFORMANCE.md) (Korean). Measured on one Mac.

## Screens

<table>
  <tr>
    <td width="40%"><img src="assets/readme/popover.png" alt="Menu bar window"></td>
    <td><img src="assets/readme/connect.png" alt="Connections screen"><br><br><img src="assets/readme/history.png" alt="History screen"></td>
  </tr>
  <tr>
    <td align="center">Menu bar window · today's activity</td>
    <td align="center">Connections · per-tool setup and real calls / History · calendar and usage by project</td>
  </tr>
</table>

Project names and paths are hidden with the app's "hide personal info" button.

## Install

> [!NOTE]
> There is no signed and notarized public release yet. You build from source and the app is signed ad hoc for your Mac.

Requires macOS 14 or later, Swift 6, and the Xcode Command Line Tools.

```sh
git clone https://github.com/sj03090309/ContextOS.git && cd ContextOS
./scripts/package_app.sh            # release build, app in dist/
./scripts/install_app.sh dist/ContextOS.app --to "$HOME/Applications/ContextOS.app"
open "$HOME/Applications/ContextOS.app"
```

Delete `dist/` before packaging again. Widgets are packaged separately and are not part of this procedure ([widgets](docs/WIDGETS.md), Korean).

On the **연결** (Connections) screen, pick Claude Code or Codex and choose **연결 설정 미리보기** (preview) → **적용** (apply). Then restart the AI tool. The CLI does the same:

```sh
CLI="$HOME/Applications/ContextOS.app/Contents/Resources/contextos"
"$CLI" doctor                                  # check the installation
"$CLI" connect --agent "Claude Code"           # preview the change
"$CLI" connect --agent "Claude Code" --apply   # apply (keeps a backup)
```

Updating, removing, and restoring: [install guide](docs/INSTALL.md). What is stored and where: [privacy](docs/PRIVACY.md). Both in Korean.

## Status

| | Status |
|---|---|
| Claude Code | MCP tools, prompt hook, model detection |
| Codex | MCP tools, prompt hook (approve it in Codex with `/hooks`). No model detection |
| Gemini CLI · Cursor · Windsurf | Detected only |
| Code analysis | Regex- and bracket-based. Dynamic calls and macros are not followed |
| Token savings | −13% total input (0.79–0.95), −6% cost (0.89–0.99) over 24 tasks; how much is due to the hint is unconfirmed |
| Public release · Windows | Planned |

Full list with evidence: [status](docs/STATUS.md) (Korean).

## Architecture

| Module | Role |
|---|---|
| `ContextOSCore` | Indexing, file ranking, function slicing, token estimates |
| `contextos-mcp` | stdio MCP server (protocol `2025-06-18`) |
| `contextos` | CLI and Claude Code hook |
| `ContextOSApp` | SwiftUI menu bar app and dashboard |
| `NativeWidgets` | WidgetKit widgets |

About 27k lines of Swift and 16k lines of tests. The only external dependency is Apple's `swift-argument-parser`; everything else is macOS system frameworks and SQLite.

## Security

The design assumes that a repository you open and the arguments an AI tool sends cannot be trusted. All areas were reviewed on 2026-12-15 and the following was fixed.

| Risk | How it is blocked |
|---|---|
| The AI reads code outside the working folder through `path` | An explicit `path` must be inside the folder the server started in (or `CONTEXTOS_ALLOWED_ROOTS`) |
| The server starts in `/` or the home folder and walks the whole disk | The disk root, home, system folders, `~/Library`, `~/.claude` and similar can never be a project root |
| A cloned repository's `.git/config` makes git run a program | No git commands run in a repository that sets filters, textconv, `gpg.program` and the like |
| Links inside a repository overwrite or expose files | Files are opened with `O_NOFOLLOW` and only regular files are read; hook state files never follow links |
| Secrets reach the AI | `.env`, keys, `.kube`, `.docker`, `terraform.tfstate` and more are excluded; key and JWT patterns are masked |
| A memory file hides instructions (invisible characters and so on) | Checked when saved and again when delivered; a note that fails is not delivered |
| A tampered log or database, or one huge log, crashes the app or eats memory | NULL and negative values are handled; entry counts and file sizes are capped |

What is not covered (a malicious program running as the same user, plain passwords in code, the development auto-update) is in the [security doc](docs/SECURITY.md) (Korean).

## Development

Three core checks that CI runs:

```sh
swift build && swift test --no-parallel
python3 scripts/verify_contract.py --cli "$(swift build --show-bin-path)/contextos" --mcp "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/smoke_hook.py --cli "$(swift build --show-bin-path)/contextos"
```

## Docs (Korean)

- [Status](docs/STATUS.md) · what works, limits, values measured in real sessions
- [Usage](docs/USAGE.md) · features in detail, MCP tools, CLI, build and checks
- [Security](docs/SECURITY.md) · [Install](docs/INSTALL.md) · [Privacy](docs/PRIVACY.md) · [Per-model token counting](docs/MODEL_CONTEXT.md) · [Performance](docs/PERFORMANCE.md)

## License

A license for ContextOS itself has not been chosen yet. Notices for bundled dependencies are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
