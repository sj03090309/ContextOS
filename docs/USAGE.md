# 사용 안내 (자세한 설명)

[README](../README.md)에서 줄인 기능 설명, 연결·MCP·CLI 사용법, 빌드·검증 명령을 모았습니다. 지금 되는 것과 안 되는 것은 [현재 상태](STATUS.md)에 있습니다.

## 기능 자세히

- 파일·심볼·import 관계를 프로젝트별 SQLite에 인덱싱하고 변경 파일만 재파싱합니다. 쿼리마다 크기·수정 시간뿐 아니라 파일 식별자·변경 시간도 확인해, 수정 시간을 보존한 파일 복원·교체를 반영합니다.
- 파일명·심볼·경로·import의 어휘 매칭, IDF, import 그래프와 선택적 Git 신호로 관련 파일을 고릅니다. 규칙 기반 휴리스틱이며 정확도나 작업 성공을 보장하는 판정은 아닙니다.
- Swift·Python·JS/TS는 파일 간 바인딩을 따라갑니다. TS/JS 경로 별칭(`tsconfig.json`·`jsconfig.json`, 하위 폴더 설정 포함), Go `go.mod`, Java/Kotlin 패키지, Rust `crate::` 경로도 해석하고, 모호하면 추측하지 않고 "확인 필요"로 표시합니다. 파싱 언어는 Swift, Python, JS/TS, Go, Rust, Java, Kotlin, C, C++, Objective-C, Ruby, C#, PHP, Dart, Scala입니다.
- 함수 단위 슬라이싱, 예산에 맞는 주변 심볼 목차, 같은 대화 안의 중복 전달 제거를 제공합니다. 중복 생략은 직전 응답의 `receipt`를 돌려준 호출에만 적용되므로, 같은 MCP 연결을 쓰는 서브에이전트나 `/clear`·압축 뒤의 대화는 본문을 다시 받습니다. `fresh=true`는 receipt를 무시하고 모두 다시 보냅니다.
- `.env`, 자격증명·개인 키 파일 등은 기본 제외합니다. 중첩 `.gitignore`를 적용하고 심볼릭 링크·루트 밖 본문 읽기를 제한합니다. 허용된 소스에 하드코딩한 비밀을 완전히 탐지하지는 못합니다.
- Claude Code·Codex 연결/해제/복구는 미리보기 후 적용합니다. 사용자 키·다른 MCP·혼합 훅·주석을 보존하고 변경 전 private 백업을 남깁니다. 형식 오류·동시 수정이 감지되면 중단합니다.
- Claude의 `UserPromptSubmit` 훅은 요청에 백틱 안 글자, 따옴표 안 문구, 코드식 이름(`snake_case`·`camelCase`·`이름(`)이 있으면 색인된 파일에서 찾아 결과를 붙입니다. 코드식 이름은 이름 전체가 같은 곳만(`grep -rnw`와 같음), 따옴표 문구는 글자 그대로(`grep -rn`과 같음) 찾습니다(이름마다 정의 → 코드 → 테스트 → 주석 순 최대 6줄, 나머지는 파일별 줄 번호, 코드 줄 120곳을 넘는 이름은 생략, 색인에 없는 이름은 "없음", 1.5초를 넘기면 "불완전"). 세션마다 같은 문구는 한 번만 찾습니다. 그와 별도로 요청이 직접 가리킨 파일도 알려 줍니다. 요청에 파일 이름·경로가 그대로 나왔거나, 코드로 쓴 이름(camelCase·snake_case, 백틱, `이름(`, `.이름`)이 심볼 이름 전체와 같은 파일을 최대 2개, 파일당 한 줄(경로와 줄 번호)로 씁니다. 그런 파일이 없으면 아무것도 넣지 않고, 일부만 겹치는 이름이나 흔한 낱말로는 내지 않습니다. 5자 이상인 함수 이름을 코드로 정확히 쓰면 그 함수 본문(최대 60줄)이 붙습니다. 루트에 `.venv/bin/pytest`나 `venv/bin/pytest`가 있으면 세션마다 한 번 `테스트 실행: .venv/bin/python -m pytest -q` 한 줄을 붙입니다. 루트에 없고 바로 아래 폴더 하나에만 있으면 `테스트 실행: cd backend && .venv/bin/python -m pytest -q`처럼 씁니다(둘 이상이면 생략). `CLAUDE.md`·`AGENTS.md`·`.claude/CLAUDE.md`·`CLAUDE.local.md`가 이미 가상환경 경로(`venv/bin/`)나 다른 실행 방법(`uv run`·`poetry run`·`make test`·`tox`·`nox`·`hatch`)을 알려 주면 생략하고, `pytest`라고만 적혀 있으면 붙입니다. 백그라운드 작업 알림이나 다른 세션이 쓴 메시지에는 넣지 않습니다. 에이전트가 하위 폴더에 서 있어도(`cd backend` 뒤, 또는 하위 폴더에서 시작한 세션) 위로 올라가며 색인된 프로젝트를 찾고, 경로는 서 있는 폴더 기준으로 씁니다(그 폴더 밖 파일은 절대 경로). Codex는 MCP 등록과 같은 프롬프트 훅(`UserPromptSubmit`·`Stop`)을 제공합니다. 에이전트가 실제로 도구를 호출하는지는 해당 도구에서 확인해야 합니다.
- "검색 뒤 정의"(Claude Code): 연결을 적용하면 `PostToolUse`(`Bash|Grep`) 훅이 등록됩니다. 셸의 첫 명령이 `grep`·`rg`·`git grep`(앞의 `cd 폴더 &&`는 허용, 뒤에는 `| head` 같은 걸러내기만)이거나 `Grep` 도구이고, 검색어가 코드식 이름(4자 이상 camelCase·snake_case·여러 낱말, `\b`·`(`·`func ` 정도만 허용)이며 출력이 40줄 이하이면, 색인에 그 이름의 정의가 대소문자까지 같게 정확히 1개일 때 본문을 출력 옆에 붙입니다(이름 최대 2개, 이름당 40줄, 2,000자, 0.3초 상한). 앞의 `cd 폴더;`도 허용하고, 파일 목록만 묻는 `-l` 검색에는 붙이지 않습니다. 출력이 이미 본문의 절반 이상을 보여 주면(`-A`·`-C`) 생략하고, 같은 대화에서 이미 준 이름(프롬프트 힌트가 준 함수 본문 포함)은 다시 붙이지 않습니다. 서브에이전트는 따로 셉니다. 검색이 0건이면 색인의 정의 위치만 최대 6줄 알립니다. 색인이 없는 프로젝트에서는 아무것도 하지 않고 색인을 만들지도 않습니다. Codex에는 등록하지 않습니다(셸 결과의 `tool_response` 형식이 문서에 없음). 2026-12-16 이전에 연결했다면 연결을 다시 적용해야 등록됩니다.
- "큰 파일은 목차 먼저"(Claude Code, 선택)는 기본으로 꺼져 있습니다. 연결을 적용하면 `PreToolUse`(`Read`) 훅이 함께 등록되어, 꺼져 있어도 `Read`마다 `contextos hook`이 실행됩니다(꺼져 있으면 세션 모델만 기록하고 그대로 통과). 설정에서 켜면 2만 자가 넘는 코드 파일을 통째로 읽으려는 `Read`를 세션·파일마다 한 번 선언 목차로 답하고, 같은 `Read`를 다시 부르면 그대로 읽힙니다. Claude 설정 파일의 `permissions`에 `Read` 거부·확인 규칙이 있거나 설정 파일을 읽지 못하면 작동하지 않습니다. **효과는 확인되지 않았습니다**(실측 24회에서 발동 0회).
- "대화가 길어지면 알림"(Claude Code·Codex, 기본 켜짐): 한 대화의 마지막 요청이 20만 토큰 이상을 보냈으면, 다음 프롬프트 때 Claude Code나 Codex 화면에 `ContextOS: 이 대화는 요청마다 약 23만 토큰을 다시 보내요. 작업이 바뀌면 /clear, 이어 가려면 /compact 하면 덜 들어요.` 한 줄이 나옵니다. 20만 토큰 단위로 한 번씩(20만, 40만 …), 압축한 뒤에는 처음부터 다시 셉니다. 알린 선 바로 아래로 조금 줄었다가 다시 넘는 것은 다시 알리지 않습니다. 이 줄은 사용자에게만 보이고 AI에게는 전달되지 않아 토큰이 들지 않습니다. 프로젝트 밖 폴더(홈 폴더 등)의 대화에도 나오고, 백그라운드 작업 알림에는 나오지 않습니다. Codex에서는 `/hooks`에서 ContextOS 훅을 승인한 뒤부터 나옵니다. 설정에서 끌 수 있습니다.
- "claude.ai 커넥터·안 쓴 스킬 설명 빼기"(Claude Code, 선택, 기본 꺼짐): 켜면 `~/.claude/settings.json`에 `"disableClaudeAiConnectors": true`(claude.ai 커넥터의 도구 이름·안내·스킬을 모든 요청에서 뺌)와, 최근 30일(`--days`로 바꿈) Claude Code 기록에서 목록에 있었지만 한 번도 쓰지 않은 스킬마다 `"skillOverrides": {"<이름>": "name-only"}`를 넣습니다. 스킬은 이름만 남고 설명이 빠지며, 이름으로는 계속 부를 수 있습니다. 접두어 없는 스킬과 `anthropic-skills:*`만 고르고(마켓플레이스 플러그인 스킬·MCP가 주는 스킬에는 이 설정이 듣지 않음), 사용자가 직접 입력해야만 시작하는 스킬(설명에 그렇게 적힌 스킬, `ship-local`·`steward` 등)은 설명이 그 제한을 담고 있어 고르지 않으며, 기록에서는 스킬·서버 이름과 횟수만 읽습니다(프롬프트 글은 읽어 두거나 보여 주지 않음). 기간 안 기록 파일이 2만 개를 넘으면 다 읽지 못하므로 스킬은 고르지 않습니다. 미리보기는 최근 쓴 커넥터(서버와 호출 횟수, 끄면 다시 켤 때까지 못 씀)와 이름만 남길 스킬을 보여 줍니다. 읽지 못한 기록이나 너무 긴 줄이 있으면 스킬과 플러그인을 고르지 않습니다. 새로 여는 Claude Code 세션부터 적용되고, Claude 데스크톱 앱 자체의 커넥터는 영향이 없을 수 있습니다. 연결 화면의 스위치나 `contextos slim`으로 켜고 끄며, 적용할 때 백업합니다. 사용자가 이미 넣은 키·항목은 바꾸지 않고, 끄면 ContextOS가 넣고 그대로 남아 있는 것만 지웁니다(파일 모양이 그대로면 바이트 단위로 원래대로). 연결·해제·설정 복구는 이 설정을 그대로 둡니다(켜진 채로 연결·해제한 뒤 이 설정을 껐다면, 설정 복구는 이 항목을 뺀 채로 복구합니다). ContextOS가 넣은 값을 지운 뒤 같은 값을 다시 직접 넣으면, 그 사이에 이 설정을 다시 적용하지 않았다면 ContextOS가 넣은 것과 구분하지 못합니다(끄기 미리보기에 이름이 나옴).
  - 같은 설정이 두 가지를 더 넣습니다. ① claude.ai에서 동기화된 플러그인(`~/.claude/plugins/synced`, 매니페스트의 이름 기준) 중 기간 안에 그 스킬(`<플러그인>:<스킬>`), 그 에이전트(Agent·Task 호출의 `subagent_type`이 `<플러그인>:<에이전트>`), 그 MCP 리소스(`ReadMcpResourceTool`·`ReadMcpResourceDirTool`·`ListMcpResourcesTool`의 서버가 `plugin:<플러그인>:<서버>`), 그 MCP 도구(`mcp__plugin_<플러그인>_…`)를 하나도 쓰지 않은 것마다 `"enabledPlugins": {"<이름>@synced": false}`를 넣어 끕니다. 에이전트·명령·훅·출력 스타일·LSP·모니터·실행 파일·설정·테마(`monitors`·`bin`·`settings.json`·`themes`와 `agents/`·`commands/`·`hooks/`·`output-styles/` 폴더, `.lsp.json`, 매니페스트의 `agents`·`commands`·`hooks`·`outputStyles`·`lspServers` 키)가 있는 플러그인은 쓴 흔적이 기록에 다 남지 않아(훅은 조용히 실행됨) 고르지 않고, 그 플러그인 MCP 서버의 프롬프트를 슬래시 명령으로 쓴 것도 사용으로 봅니다. 사용자가 이미 넣은 `<이름>@synced` 키는 값과 상관없이 그대로 두고, 플러그인의 `.mcp.json`(서버 주소·헤더)은 열지 않습니다. ② 데스크톱 앱이 시작한 세션에 늘 실리는 플러그인 추천 도구(`SuggestPluginInstall`·`SearchPlugins`·`SuggestSkills`) 중 기간 안에 한 번도 부르지 않았고 `permissions`의 `allow`·`deny`·`ask`에 없는 것을 `permissions.deny`에 넣습니다(도구 정의가 요청에서 빠짐). 둘 다 대화 기록이 기간 전체를 덮고 그 기록을 다 읽었을 때만 고릅니다: settings.json의 `cleanupPeriodDays`(숫자일 때, 없으면 Claude Code 기본값 30일)가 기간보다 짧지 않고, 기간보다 오래된 기록 파일이 하나 이상 남아 있어야 하며, 기간 안 기록이 없거나 2만 개를 넘거나 도구 이름이 1만 개를 넘으면 그 이유를 보여 주고 그대로 둡니다. 기록에서는 도구 이름과 횟수, 에이전트 종류와 MCP 리소스 서버 이름만 읽습니다. 미리보기는 끌 플러그인 이름과 뺄 도구를 보여 주고, 끄면 ContextOS가 넣고 그대로 남아 있는 키·항목만 지웁니다(`permissions`·`deny`·`enabledPlugins`를 ContextOS가 새로 만들었다면 비었을 때 함께 지움). 스킬 설명 길이를 줄이는 `skillListingMaxDescChars`는 "Never call it yourself" 같은 보호 문구까지 자를 수 있어 쓰지 않습니다.
- 메뉴 막대 앱(팝오버)과 창 대시보드는 홈·연결·기록·설정 화면으로 이뤄집니다. 홈 맨 위에 ContextOS가 작동 중인지(최근 24시간 호출 여부, CLI·MCP 버전 일치)를 두고, 그 아래에 파일 안내 → AI의 요청 → 다시 안 보냄(코드 읽기 m회 중 receipt로 중복을 뺀 n회) → 빠진 코드 횟수, 최근 전달, 프로젝트 인덱스 상태, 참고 지표(AI 사용량·모델·덜 전달한 토큰(추정)·개발 시간)를 보여 줍니다. 연결된 도구가 없거나 확인이 필요하면 팝오버 홈이 이유와 시작 방법을, 로그 집계가 꺼져 있으면 켜는 버튼을 보여 줍니다. 연결 화면은 도구마다 MCP 설정·요청 때 파일 안내(Claude Code·Codex 프롬프트 훅)·마지막 실제 호출을 따로 보여 줍니다. 연결 직후 호출 기록이 없으면 경고가 아닌 "연결됨 · 첫 호출 대기"로, 예전에 호출이 있었는데 7일 넘게 없을 때만 주황 경고로 표시합니다. 설정 적용 뒤 "도구를 다시 시작해 주세요" 안내는 닫거나 첫 호출이 확인될 때까지 남습니다. 메뉴 막대에 덜 전달한 토큰(추정)을 띄우는 설정은 기본으로 꺼져 있습니다. 토큰 수는 화면·위젯 모두 만/억 단위로 표시합니다. Git 빌드 로그·코드 부채 휴리스틱과 마스코트도 있습니다. Gemini/Cursor/Windsurf는 설치 여부만 탐지하며, 설정을 바꾸는 연결 기능은 Claude Code·Codex만 제공합니다.
- AI 로컬 로그 집계는 기본 꺼짐입니다. 설정에서 세션 파일에 대화·도구 출력이 포함될 수 있음을 확인한 뒤 켜고, 언제든 중지할 수 있습니다. 기존 원본·저장 기록은 삭제하지 않습니다.

토큰 수는 로컬 근사치입니다. 전체 파일 대비 선택한 텍스트의 추정 차이는 실제 모델 청구액 절감·모델별 호환성·생산성·수익성이 검증됐다는 뜻이 아닙니다. 기존 UI 자료와 수치는 현재 릴리스의 외부 고객 실험을 대신하지 않습니다.

배포 점검 기록은 [2026-11-03 상세 분석](PRODUCTION_AUDIT_2026-11-03.md)에 있습니다. 로컬 앱 검증과 공개 배포용 Developer ID·공증·Gatekeeper 검증을 각각 기록합니다.

[2026-11-05 기능 점검](BUG_AUDIT_2026-11-05.md)에서는 로그 수집이 꺼진 상태의 달력 기록 복원, 화면 잠금 시 타이머 중단, 화면 이동과 MCP 초기화·자동 반영 회귀를 확인했습니다.

## 빌드·패키징

```sh
swift build
swift test
swift build -c release
./scripts/package_app.sh
```

`dist/`에 `ContextOS.app`, 아키텍처별 ZIP, SHA256과 메타데이터를 만듭니다. 기본은 **로컬 ad-hoc 서명**입니다. 앱을 설치하거나 실행 중인 앱을 종료하지 않습니다. `build_app.sh`도 패키징만 수행합니다.

```sh
# 사용자가 설치를 원할 때만 명시적으로 실행
./scripts/install_app.sh dist/ContextOS.app --to "$HOME/Applications/ContextOS.app"
```

설치 스크립트는 기존 앱을 이전 버전 백업으로 보존합니다. 설정·인덱스·사용 기록은 자동 삭제하지 않습니다. [설치·업데이트·해제·복구 안내](INSTALL.md), [개인정보와 데이터 위치](PRIVACY.md)를 먼저 읽어 주세요.

이 Mac에서 소스 저장 시 설치 앱도 자동으로 갱신하려면 `python3 scripts/dev_auto_update.py enable`을 실행합니다. 기존 서명·위젯을 유지하며 빌드 성공 후 정상 종료·설치·재실행합니다. 감시하는 것은 빌드 입력(`Sources/`·`NativeWidgets/`·`scripts/`·`ThirdPartyLicenses/`·`Package.swift` 등)뿐이라 README 수정은 앱을 다시 설치하지 않습니다. 끝나지 않은 작업은 git worktree에서 하세요. [자동 반영 개발 환경과 해제 방법](DEVELOPMENT.md)을 확인하세요.

## AI 도구 연결

먼저 번들 CLI의 `doctor`로 설치 상태를 확인할 수 있습니다. CLI·MCP 누락이나 서로 다른 버전을 알려 주며 계정 설정·프로젝트·대화 기록을 읽거나 바꾸지 않습니다. `--json`을 붙이면 기계가 읽는 보고서를 냅니다. 이 명령이 없는 번들은 오래된 빌드입니다.

```sh
"$HOME/Applications/ContextOS.app/Contents/Resources/contextos" doctor
```

앱을 최종 설치 위치에 둔 뒤 메뉴 막대 팝오버의 **연결** 화면에서 도구마다 **연결하기 → 바뀌는 내용 확인 → 적용**을 선택하고, 그 도구를 다시 시작합니다. CLI 기본 실행도 미리보기만 합니다.

```sh
CLI="$HOME/Applications/ContextOS.app/Contents/Resources/contextos"
"$CLI" connect --agent "Claude Code"
"$CLI" connect --agent "Claude Code" --apply
"$CLI" connect --agent "Codex" --apply
"$CLI" disconnect --agent "Codex"            # 미리보기
"$CLI" disconnect --agent "Codex" --apply
"$CLI" restore-settings --agent "Codex" --apply
"$CLI" slim --agent "Claude Code"                  # claude.ai 커넥터·안 쓴 스킬 설명·동기화 플러그인·추천 도구 빼기 미리보기(최근 30일)
"$CLI" slim --agent "Claude Code" --apply
"$CLI" slim --agent "Claude Code" --off --apply
```

| 도구 | 관리하는 설정 |
|---|---|
| Claude Code | `~/.claude.json`, `~/.claude/settings.json` |
| Codex | `~/.codex/config.toml`, `~/.codex/hooks.json` |

지침 파일(`~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`)에는 2026-12-19부터 아무것도 쓰지 않습니다. 예전 연결이 넣은 ContextOS 블록이 그대로 남아 있을 때만 연결을 다시 적용하면 그 블록을 지웁니다(미리보기에 표시, 백업됨). 직접 고친 블록은 건드리지 않습니다.

설정 적용 후 AI 도구를 재시작합니다. 깨진 JSON, JSONC 주석, 중복 키/테이블 또는 안전하게 해석할 수 없는 TOML은 원본을 재작성하지 않고 오류를 표시합니다. 관리 기록 없는 기존 항목은 해제 명령으로 지우지 않습니다. 백업은 `~/.contextos-backups/`에 저장되며 개인정보·사용자 키가 들어 있을 수 있으므로 공유하지 마세요.

## MCP·CLI

| MCP 도구 | 역할 |
|---|---|
| `get_relevant_context` | 관련 파일과 선택 이유 |
| `read_optimized` | 관련 본문·시그니처, receipt 기반 중복 제거, 예산 제한 |
| `index_project` | 강제 재인덱싱 |
| `project_stats` | 인덱스 통계 |
| `get_project_rules` | 루트의 규칙 파일(`.contextos/rules.md`, `CLAUDE.md`, `.claude/CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, Copilot·Cursor·Windsurf 규칙) |
| `restore_session` | 브랜치·미커밋 변경·최근 활동 요약, 저장된 기억 몇 줄 |
| `remember` | 사용자가 정한 결정·규칙·교훈을 `.contextos/memory.md`에 한 줄 저장(비밀값·숨은 문자·지시문 형태는 거부) |
| `recall` | 저장한 기억 찾기. 질의를 비우면 최신순 |

### 프로젝트 기억

`remember`가 쓰는 `.contextos/memory.md`는 사람이 읽고 고칠 수 있는 Markdown입니다. `.contextos/.gitignore`(`*`) 때문에 기본은 이 컴퓨터에만 남고, 팀과 나누려면 그 파일에 `!memory.md`를 더해 커밋합니다. 기억은 에이전트가 부르지 않아도 전달됩니다. 기억이 묶인 파일을 `read_optimized`·`get_relevant_context`로 읽으면 그 기억이 함께 붙고, Claude 훅은 프롬프트와 겹치는 기억을 세션마다 한 번만 붙입니다. 기억은 참고 자료이며 지금 코드·사용자 요청과 다르면 그쪽을 따르라고 함께 적습니다. 틀린 기억은 `remember`의 `replaces`로 바꾸거나 파일을 직접 고칩니다.

### 모델별 컨텍스트 예산

`get_relevant_context`와 `read_optimized`는 호출 시점의 `model`을 받아 계획과 전달에 같은 로컬 추정기를 사용합니다. 고정 모델로 실행하는 클라이언트는 MCP 서버 환경 변수 `CONTEXTOS_MODEL`을 설정할 수 있고, 호출에 지정한 모델이 우선합니다. Claude Code에서는 둘 다 없어도 훅이 기록한 그 세션의 모델을 씁니다(호출의 `model` → `CONTEXTOS_MODEL` → 훅이 남긴 세션 모델 → 기본값 순). 모델을 모르는 Auto 모드에서는 생략하세요. 기본값은 다국어 추정과 응답당 8,000토큰입니다.

예를 들어 다음 호출은 대화에 남은 3,000토큰 중 추론·답변 등에 1,200토큰을 남기고, 파일 헤더·누락 안내·시그니처를 포함한 본문에 최대 1,800 **추정 토큰**을 사용합니다. `remaining_context_tokens`에는 기존 대화와 도구 정의를 반영한 잔량을 넣습니다. 호스트가 이미 답변 몫까지 제외했다면 `reserved_tokens`를 생략합니다.

```json
{"query":"AuthService.login","model":"claude-opus-5-5","token_budget":4000,"remaining_context_tokens":3000,"reserved_tokens":1200}
```

반환값의 `_meta["sj03090309.github.io/contextos"]`에서 적용된 프로필, 예산, 실제 반환 **텍스트의 추정치**와 상태를 확인할 수 있습니다. 비공개·신규 모델도 호출할 수 있습니다. 호스트에 해당 모델의 카운터가 있다면 대표적인 응답 본문의 측정값을 같은 응답의 `unscaled_tokens`로 나눈 값을 이후 비슷한 요청의 `token_scale`로 전달하세요. 예를 들어 본문이 250토큰으로 측정되고 기본 추정이 200이면 1.25입니다. 대화 전체의 입력·출력·캐시 토큰은 이 비율에 넣지 않습니다. 압축으로 이전 본문이 사라진 경우 `fresh: true`로 다시 받습니다.

Claude 4.7 이후 모델은 공개 토크나이저가 없고 이 Mac의 실제 세션에서 API가 추정치의 1.44~1.74배를 셌기 때문에, `model`로 확인되면 기본 배율 1.4를 곱합니다. `token_scale`을 주면 그 값이 우선합니다. `model`을 넘기지 않아도 Claude Code에서는 훅이 기록한 세션 모델로 같은 배율을 적용합니다(결과 `_meta`의 `model`·`model_source`로 확인). 훅이 모델을 받기 전(첫 턴이 끝나기 전. 연결을 다시 적용해 `Read` 훅이 등록된 경우에는 첫 `Read` 전)에는 같은 프로젝트의 12시간 이내 기록이 있으면 그것을, 없으면 기본값을 씁니다. Codex 등 다른 도구는 자동 인식이 없어 `model`을 넘기지 않으면 곱하지 않으므로 실제보다 적게 셀 수 있습니다. [모델별 조사, 추정 방법과 검증](MODEL_CONTEXT.md)을 참고하세요.

```sh
.build/release/contextos context "로그인 수정" --path /path/to/project
.build/release/contextos watch /path/to/project
.build/release/contextos usage --days 7
.build/release/contextos --version
.build/release/contextos-mcp --version
.build/release/contextos contract
.build/release/contextos-mcp --contract
```

`usage`(기본 최근 7일, `--days`로 변경)는 에이전트가 각 MCP 도구를 실제로 몇 번 불렀는지, `read_optimized`에 receipt를 돌려줬는지(반환율·일치율·생략된 본문 수)와 훅이 힌트를 넣은 횟수를 최근 N일 기준으로 보여 줍니다. 이 컴퓨터에 저장한 날짜·프로젝트·도구별 횟수만 읽으며, 요청 문장이나 파일 이름은 기록하지 않습니다([개인정보](PRIVACY.md)).

코어 로직은 `ContextOSCore`, 어댑터는 CLI `contextos`, stdio 서버 `contextos-mcp`, SwiftUI 앱 `ContextOSApp`입니다. `contextos-bench`는 합성 입력을 쓰는 개발용 벤치마크이며 앱 번들에 포함하지 않습니다.

인덱싱 중 SQLite가 프로젝트 인덱스의 손상을 보고하면 기존 인덱스와 sidecar를 `.contextos/index-recovery-<UUID>/`에 보존하고 소스로부터 재생성합니다. 인덱싱 요청끼리는 복구 잠금을 공유하며, 권한·잠금·스키마 오류를 손상으로 간주해 초기화하지 않습니다. 이 복구는 파생 프로젝트 인덱스에만 적용됩니다. 조회 중 손상을 만나면 그 요청은 실패하고, 다음 요청이 색인을 다시 만듭니다. 중간에 끊긴 색인은 끝낸 파일부터 이어서 합니다. 사용자 통계 DB는 자동 초기화하지 않으며, 읽기에 실패하면 화면은 마지막 정상값과 오류 상태를 유지합니다. 첫 읽기부터 실패했다면 수치를 `—`로 표시합니다. 새로고침이 성공하면 오류가 해제됩니다.

`Context Score`는 검색 선택 점수이며 코드의 완전성이나 수정의 안전성을 보증하지 않습니다. 명시한 파일·구현의 범위를 우선하며, 지원하는 Swift 매개변수 타입·Python wildcard 재수출·CommonJS 참조도 따라갑니다. 예산 부족 또는 확인하지 못한 의존 구현 표시가 있으면 해당 본문을 추가로 확인해야 합니다.

## 검증·성능

현재 상태·제한·측정값은 [docs/STATUS.md](STATUS.md), 성능 수치는 [성능 보고서](PERFORMANCE.md)에 있습니다. 이전 개선은 [작은 예산·다른 파일의 보조 구현](CONTEXT_DEPENDENCIES_2026-10-23.md), [상시 실행 최적화·최초 진단](CONTEXT_AUDIT_2026-10-22.md), [검색·같은 파일의 보조 함수·화살표 함수](CONTEXT_QUALITY_2026-10-22.md)에 전후 실행 증거와 함께 보존했습니다.

CI의 핵심 확인(`main` push는 macOS 15 arm64, PR과 주간 실행은 Intel도 포함):

```sh
swift build && swift test --no-parallel
python3 scripts/verify_contract.py --cli "$(swift build --show-bin-path)/contextos" --mcp "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/smoke_mcp_hot_reload.py --binary "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/audit_mcp_input.py --binary "$(swift build --show-bin-path)/contextos-mcp"
```

릴리스 빌드(`.build/release`) 기준 추가 검사:

```sh
python3 scripts/smoke_connections.py --binary .build/release/contextos
python3 scripts/benchmark_context.py --binary .build/release/contextos-mcp --verify
python3 scripts/verify_context_reliability.py --binary .build/release/contextos-mcp
# 실제 코드의 사전 지정 필수 본문 보존·로컬 추정 토큰 비교 (소스 실행 없음)
python3 scripts/verify_context_quality.py --binary .build/release/contextos-mcp --output /tmp/contextos-quality.json --verify
# 빈 임시 디렉터리 경로만 지정. 사용자 프로젝트를 사용하지 않음.
.build/release/contextos-bench /tmp/contextos-bench-example-unique 500
python3 scripts/verify_bundle.py dist/ContextOS.app
```

벤치마크는 합성 소스만 사용합니다. MCP 검사는 임시 사용자 폴더를 쓰고 실제 설정·세션·분석 기록과 네트워크를 차단합니다. 앱의 실제 에이전트 호출, 서명·공증 설치, 오래된 macOS 실기기 시험은 별도로 확인해야 합니다.

실제 사용을 재는 스크립트는 위 검사와 달리 이 Mac의 로컬 기록·실행 중인 프로세스를 읽습니다. 요청 문장·코드·다른 프로젝트의 파일 이름은 출력하지 않고 숫자만 냅니다.

```sh
python3 scripts/measure_agent_usage.py --days 90   # 힌트 뒤 에이전트의 도구 호출·적중 비율
python3 scripts/measure_idle.py --hours 8          # 앱·MCP 서버·위젯의 CPU·메모리
```

의존성은 Apple `swift-argument-parser`와 macOS 시스템 프레임워크·SQLite입니다. [의존성 고지](../THIRD_PARTY_NOTICES.md)를 포함합니다. ContextOS 자체 라이선스·판매 조건은 소유자가 공개 배포 전에 결정해야 합니다.

### 네이티브 위젯 및 동시 AI 사용 현황

메뉴 막대 팝오버 홈의 **AI 사용량** 줄을 누르면 열리는 **AI 사용량** 화면에서 Codex·Claude Code의 주 세션별 상태와 관측 토큰을 확인합니다. 별도 WidgetKit 확장은 작은·중간·큰 크기를 지원하며 `scripts/package_widgets.sh`로 패키징합니다. 이 Mac의 설치 앱에는 기존 서명과 승인된 App Group으로 확장이 들어 있고(`scripts/sign_production_widgets.sh`), 다른 Mac·공개 배포용 서명은 아직 범위 밖입니다. [지원 데이터, 빌드, 검증 및 서명 절차](WIDGETS.md)를 참고하세요.
