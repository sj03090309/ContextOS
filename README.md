<p align="center"><img src="assets/icon.png" width="96" alt="ContextOS 아이콘"></p>
<h1 align="center">ContextOS</h1>
<p align="center"><b>Claude Code·Codex가 읽을 코드를 골라 건네는 macOS 메뉴 막대 앱</b><br>모든 분석은 이 Mac 안에서 끝납니다.</p>

<p align="center">
  <a href="https://github.com/sj03090309/ContextOS/actions/workflows/ci.yml"><img src="https://github.com/sj03090309/ContextOS/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black" alt="macOS 14 이상">
  <img src="https://img.shields.io/badge/Swift-6-F05138" alt="Swift 6">
</p>

<p align="center">
  <a href="#설치">설치</a> ·
  <a href="#동작-원리">동작 원리</a> ·
  <a href="#측정해-본-것">측정해 본 것</a> ·
  <a href="#보안">보안</a> ·
  <a href="docs/STATUS.md">현재 상태</a> ·
  <a href="README.en.md">English</a>
</p>

<p align="center"><img src="assets/readme/hero.png" width="860" alt="ContextOS 대시보드와 메뉴 막대 창"></p>

## 무엇을 하나요

AI 코딩 도구는 필요한 코드를 찾으려고 파일을 통째로 읽거나 여러 번 검색합니다. ContextOS는 프로젝트를 미리 색인해 두었다가, 도구가 물으면 파일 전체 대신 **관련 있는 함수만 잘라서** 건넵니다.

토큰이 실제로 줄어드는지는 아직 측정으로 확인되지 않았습니다. 자세한 결과는 [측정해 본 것](#측정해-본-것)에 있습니다.

- **필요한 코드만 잘라서.** AI 도구가 MCP(AI 도구가 외부 기능을 부르는 표준 방식) 도구 `read_optimized`를 부르면 관련 파일을 고르고 함수 본문과 주변 시그니처를 토큰 예산 안에 담습니다. 예산 때문에 필요한 코드를 빼면 조용히 생략하지 않고 "불완전"으로 표시합니다.
- **AI가 처음 할 검색을 미리.** 요청을 보낼 때마다 실행되는 Claude Code 훅이, 요청에 코드식 이름(`snake_case`·`camelCase`)이나 백틱·따옴표 안 문구가 있으면 색인된 파일에서 같은 글자를 찾아 `grep -rn` 결과처럼 붙입니다. 요청에 파일·함수 이름이 정확히 나오면 그 위치와 함수 본문도 붙입니다. 그런 것이 없으면 아무것도 붙이지 않습니다.
- **모델에 맞춰 셉니다.** Claude Code가 훅에 알려 주는 현재 모델을 기록해 두고, 모델을 따로 넘기지 않아도 그 모델에 맞춘 추정 배율로 토큰 예산을 셉니다.
- **설정은 미리 보고 바꿉니다.** Claude Code·Codex 연결은 바뀔 내용을 먼저 보여 주고, 적용 전에 백업을 남기며, 한 번에 되돌릴 수 있습니다.
- **자체 서버가 없습니다.** 분석과 집계에 외부 AI API나 원격 서버를 쓰지 않습니다. 고른 코드는 연결한 AI 도구에만 건네고, 그 뒤는 그 도구의 정책을 따릅니다. `.env`·키 파일은 기본으로 읽지 않고, 전달하는 코드 속 API 키 형식은 가립니다. 프로젝트 밖 폴더는 읽지 않습니다([보안](#보안)).

## 동작 원리

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/flow-ko-dark.svg">
  <img src="assets/readme/flow-ko-light.svg" width="860" alt="AI 코딩 도구가 프롬프트 훅과 MCP 서버를 거쳐, 로컬 인덱스로 고른 코드 조각을 받는 흐름">
</picture>

1. 프로젝트의 파일·심볼·import 관계를 프로젝트별 SQLite에 색인합니다. 이후에는 바뀐 파일만 다시 읽습니다.
2. 도구가 `read_optimized`를 부르면 파일명·심볼·import 그래프와 Git 신호로 관련 파일을 고르고, 함수 단위로 잘라 예산에 맞춥니다.
3. 같은 대화가 직전 응답의 `receipt`(이미 받은 본문의 목록)를 돌려주면 그 본문은 다시 보내지 않습니다.
4. Swift·Python·JS/TS를 포함한 15개 언어를 읽고, TS 경로 별칭·Go 모듈·Rust `crate::` 경로까지 따라갑니다. 애매하면 추측하지 않고 "확인 필요"로 표시합니다.

MCP 도구 8개와 CLI 명령은 [사용 안내](docs/USAGE.md)에 정리했습니다.

## 측정해 본 것

"토큰을 줄여 준다"는 말이 맞는지 실제 Claude Code(`claude-opus-5-5`, `-p` 모드)로 같은 과제를 ContextOS를 켜고 끄며 반복해 쟀습니다. 지금까지 600회 넘게 실행했고, 아래 그림은 과제 12개를 3회씩 돌린 앞선 세 번의 측정입니다.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme/measure-ko-dark.svg">
  <img src="assets/readme/measure-ko-light.svg" width="820" alt="켬÷끔 총 입력 토큰 비율: 0.90(0.79–1.03), 1.03(0.94–1.12), 지금÷옛 0.96(0.85–1.10). 모두 1을 포함">
</picture>

**결론부터: 아직 "토큰을 줄여 준다"고 일반화할 수 없습니다.** 그림의 세 번은 모두 차이가 오차 범위(95% 구간) 안이었습니다. 그 뒤 AI가 처음 할 검색을 훅이 미리 하도록 바꾸고(빌드 2214) 같은 12과제를 다시 재니, 켬÷끔이 요청 수 **0.85**(0.75~0.96), 총 입력 **0.87**(0.75~0.99)로 처음 구간이 1 아래에 놓였습니다. 힌트 설계에 쓰지 않은 새 과제 12개로 다시 재도 요청 수 0.88(0.79~0.98), 총 입력 0.87(0.76~1.00)로 비슷했습니다. 합친 24과제에서는 총 입력 −13%, 비용 −6%입니다. 다만 힌트가 나가지 않은 과제도 비슷하게 줄어, 줄어든 몫을 모두 힌트 덕으로 보지는 않습니다([설계 과제](docs/AB_REPLAY_2026-12-15.md#실측-2026-12-15-72회), [새 과제](docs/AB_HELDOUT_2026-12-15.md)).

| 알아낸 것 | 값 |
|---|---|
| 껐을 때 입력 토큰 중 호출마다 다시 보내는 고정분 | **약 72%** (도구 결과는 18%). 토큰을 줄이려면 호출 수를 줄여야 함 |
| 켰을 때 첫 호출에 더 붙는 토큰 (힌트를 좁히고 안내문을 줄인 뒤) | 954 → **319** |
| 지시가 없을 때 AI가 ContextOS 도구를 부른 실행 | 161회 중 0회 (12월 14일까지) |
| `pytest`가 없다는 오류로 테스트를 다시 돌린 실행 | 36회 중 7회 → **0회** (p = 0.011) |
| `read_optimized` 응답 시간 (이 저장소, 중앙값) | 112 ms |
| 쉬는 동안 메뉴 막대 앱의 CPU | 약 0.02% |

측정 방법과 자료는 [원인 분석](docs/AB_ROOT_CAUSE_2026-12-14.md), [성능 측정](docs/PERFORMANCE.md)에 있습니다. 한 대의 Mac에서 잰 값입니다.

## 화면

<table>
  <tr>
    <td width="40%"><img src="assets/readme/popover.png" alt="메뉴 막대 창"></td>
    <td><img src="assets/readme/connect.png" alt="연결 화면"><br><br><img src="assets/readme/history.png" alt="기록 화면"></td>
  </tr>
  <tr>
    <td align="center">메뉴 막대 창 · 오늘 AI를 도운 기록</td>
    <td align="center">연결 화면 · 도구별 설정과 실제 호출 / 기록 화면 · 달력과 프로젝트별 사용량</td>
  </tr>
</table>

화면의 프로젝트 이름과 경로는 앱의 "개인 정보 숨기기"로 가린 상태입니다.

## 설치

> [!NOTE]
> 서명·공증을 마친 공개 배포판은 아직 없습니다. 소스에서 빌드해 이 Mac에서만 서명(ad-hoc)한 앱을 씁니다.

macOS 14 이상, Swift 6와 Xcode Command Line Tools가 필요합니다.

```sh
git clone https://github.com/sj03090309/ContextOS.git && cd ContextOS
./scripts/package_app.sh            # 릴리스 빌드 후 dist/ 에 앱을 만듦
./scripts/install_app.sh dist/ContextOS.app --to "$HOME/Applications/ContextOS.app"
open "$HOME/Applications/ContextOS.app"
```

다시 만들 때는 먼저 `dist/`를 지웁니다. 위젯은 별도로 패키징하며 이 절차에 들어 있지 않습니다([위젯](docs/WIDGETS.md)).

메뉴 막대의 **연결** 화면에서 Claude Code 또는 Codex를 고르고 **연결 설정 미리보기 → 적용**을 누릅니다. 그다음 AI 도구를 다시 시작합니다. 같은 일을 CLI로도 할 수 있습니다.

```sh
CLI="$HOME/Applications/ContextOS.app/Contents/Resources/contextos"
"$CLI" doctor                                  # 설치 상태 확인
"$CLI" connect --agent "Claude Code"           # 바뀔 내용 미리보기
"$CLI" connect --agent "Claude Code" --apply   # 적용 (백업을 남김)
```

업데이트·해제·복구는 [설치 안내](docs/INSTALL.md), 저장하는 데이터와 위치는 [개인정보](docs/PRIVACY.md)를 보세요.

## 지금 되는 것과 안 되는 것

| | 상태 |
|---|---|
| Claude Code | MCP 도구, 프롬프트 훅, 모델 자동 인식 |
| Codex | MCP 도구, 프롬프트 훅(Codex에서 `/hooks`로 승인해야 실행). 모델 자동 인식은 없음 |
| Gemini CLI · Cursor · Windsurf | 설치 여부만 감지 |
| 코드 해석 | 정규식과 괄호 수로 추정. 동적 호출·매크로는 따라가지 못함 |
| 토큰 절감 | 24과제에서 총 입력 −13%(0.79~0.95), 비용 −6%(0.89~0.99). 원인이 모두 힌트인지는 미확인 |
| 공개 배포 · Windows | 계획 단계 |

전체 목록과 근거는 [현재 상태](docs/STATUS.md)에 있습니다.

## 구조

| 모듈 | 역할 |
|---|---|
| `ContextOSCore` | 색인, 관련 파일 순위, 함수 단위 잘라내기, 토큰 추정 |
| `contextos-mcp` | stdio MCP 서버 (프로토콜 `2025-06-18`) |
| `contextos` | CLI와 Claude Code 훅 |
| `ContextOSApp` | SwiftUI 메뉴 막대 앱과 대시보드 |
| `NativeWidgets` | WidgetKit 위젯 |

Swift 약 2만 7천 줄, 테스트 약 1만 6천 줄입니다. 외부 의존성은 Apple의 `swift-argument-parser` 하나이고 나머지는 macOS 시스템 프레임워크와 SQLite입니다.

## 보안

열어 본 저장소와 AI 도구가 보내는 인자를 믿지 않는 것을 전제로 만들었습니다. 2026-12-15에 전 영역을 점검해 아래를 고쳤습니다.

| 위험 | 막는 방법 |
|---|---|
| AI가 `path`로 작업 폴더 밖 코드를 읽음 | 명시한 `path`는 서버를 시작한 폴더 안(또는 `CONTEXTOS_ALLOWED_ROOTS`)만 받음. `/`나 홈에서 시작되면 그 목록, 없으면 표지 있는 프로젝트만 |
| 서버가 `/`·홈 폴더에서 시작돼 디스크 전체를 훑음 | 디스크 루트·홈·시스템 폴더·`~/Library`·`~/.claude` 등은 어떤 경로로도 프로젝트 루트가 될 수 없음 |
| 내려받은 저장소의 `.git/config`가 git으로 프로그램을 실행시킴 | 필터·textconv·`gpg.program`·설정으로 정한 훅 등이 있거나 설정을 읽지 못하면 git을 실행하지 않고, 안쪽 저장소에는 들어가지 않음 |
| 저장소 안의 링크로 파일을 덮어쓰거나 밖의 파일을 읽음 | 파일은 `O_NOFOLLOW`로 열고 일반 파일만 읽음. 훅 상태 파일도 링크를 따라가지 않음 |
| 비밀값이 AI에게 전달됨 | `.env`·키·`.kube`·`.docker`·`terraform.tfstate` 등 제외, 키·JWT 형식은 가림 |
| 기억 파일에 숨은 지시(보이지 않는 문자 등)가 들어 있음 | 저장할 때와 전달할 때 모두 검사해 걸리면 전달하지 않음 |
| 변조된 로그·DB·큰 로그 한 개로 앱이 죽거나 메모리를 다 씀 | NULL·음수 값에 안전하게 처리, 항목 수·파일 크기 상한 |

막지 못하는 것(같은 사용자 권한의 악성 프로그램, 코드 속 일반 비밀번호, 개발용 자동 업데이트 등)도 [보안 문서](docs/SECURITY.md)에 적었습니다.

## 개발

CI가 돌리는 검사 중 핵심 세 가지입니다.

```sh
swift build && swift test --no-parallel
python3 scripts/verify_contract.py --cli "$(swift build --show-bin-path)/contextos" --mcp "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/smoke_hook.py --cli "$(swift build --show-bin-path)/contextos"
```

나머지 검사, 저장하면 설치 앱이 바뀌는 개발 환경, 측정 스크립트는 [개발 안내](docs/DEVELOPMENT.md)와 [사용 안내](docs/USAGE.md#검증성능)에 있습니다.

## 문서

- [현재 상태](docs/STATUS.md) · 되는 것, 제한, 실제 세션에서 잰 값
- [사용 안내](docs/USAGE.md) · 기능 자세히, MCP 도구, CLI, 빌드·검증
- [보안](docs/SECURITY.md) · [설치](docs/INSTALL.md) · [개인정보](docs/PRIVACY.md) · [모델별 토큰 계산](docs/MODEL_CONTEXT.md) · [성능](docs/PERFORMANCE.md)

## 라이선스

ContextOS 자체의 라이선스는 아직 정하지 않았습니다. 포함한 의존성의 고지는 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)에 있습니다.
