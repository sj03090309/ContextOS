# ContextOS 현재 상태 (2026-12-03, v2.1.0)

빌드별 보고서가 `docs/`에 흩어져 있어 "지금 되는 것 / 안 되는 것"만 모았습니다. 공개 배포(서명·공증·판매)와 Windows는 계획 단계라 제외합니다. 근거 문서는 각 항목 끝에 적습니다.

## 되는 것

| 영역 | 상태 |
|---|---|
| 관련 파일 찾기 | 파일명·심볼·경로·import 어휘, IDF, import 그래프, 선택적 Git 신호로 순위를 매깁니다. 점수가 낮으면 응답에 "함수·파일 이름을 지정하거나 예산을 올리라"는 안내를 붙입니다. |
| 코드 잘라내기 | 함수 단위 슬라이싱과 예산 안의 시그니처 목차. 필요한 코드가 예산 밖이면 "불완전"으로 표시합니다(`CONTEXT_QUALITY_2026-10-22.md`). |
| 의존 코드 추적 | Swift·Python·JS/TS는 파일 간 바인딩을 따라갑니다. TS/JS 경로 별칭(루트 `tsconfig.json`·`jsconfig.json`의 `baseUrl`/`paths`), Python `src/` 구조, Go(`go.mod` 모듈 경로), Java/Kotlin 패키지 경로, Rust `crate::`/`self::`/`super::`/`mod`를 해석합니다. 모호하면 추측하지 않고 "확인 필요"로 표시합니다(`CONTEXT_DEPENDENCIES_2026-10-23.md`). |
| 언어 | Swift, Python, JS/TS, Go, Rust, Java, Kotlin, C, C++, Objective-C, Ruby, C#, PHP, Dart, Scala. `.h`는 내용으로 C·C++·Objective-C를 구분합니다. |
| 중복 전달 제거 | 같은 대화가 직전 응답의 `receipt`를 돌려줄 때만 이미 받은 본문을 생략합니다. 같은 MCP 프로세스를 쓰는 서브에이전트, `/clear`·압축 뒤의 대화는 receipt가 없으므로 본문을 다시 받습니다. |
| MCP | 프로토콜 `2025-06-18`·`2024-11-05` 협상, 도구 6개, 도구 속성 표시(`readOnlyHint` 등), 실행 중 자동 교체(스키마가 같을 때만). |
| 규칙 파일 | 루트의 `.contextos/rules.md`, `CLAUDE.md`, `.claude/CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.github/copilot-instructions.md`, `.cursorrules`, `.windsurfrules`, `.cursor/rules/*.mdc`(최대 16개). 심볼릭 링크는 따라가지 않습니다. |
| 연결 | Claude Code·Codex 연결/해제/복구를 미리보기 후 적용하고 백업을 남깁니다. Claude 훅은 `"<경로> hook"` 한 줄로 등록합니다. Gemini·Cursor·Windsurf는 설치 여부만 탐지하고 설정은 바꾸지 않습니다(옛 연결 코드는 2026-12-03 삭제). |
| 사용량·활동 | Claude Code·Codex 로컬 기록 집계(기본 꺼짐, 한 줄 2MiB 상한, 넘친 사용량 기록은 "큰 사용량 기록 누락"으로 표시), IDE·터미널(Terminal·iTerm2·Warp·Ghostty·WezTerm·Alacritty·kitty)·Zed·Sublime·Windsurf·Nova가 앞에 있을 때의 활동 시간, 메뉴바·대시보드·위젯. |
| 도구 호출 기록 | 성공한 MCP 도구 호출과 훅의 힌트 주입을 날짜·프로젝트·도구별 **횟수**로 셉니다. `read_optimized`는 receipt를 돌려준 횟수, 그 receipt가 살아 있는 전달 기록과 맞은 횟수, 생략한 본문 수도 셉니다. `contextos usage --days 7`로 봅니다. 요청 문장·파일 이름은 저장하지 않고 365일이 지난 날짜는 지웁니다(`PRIVACY.md`). |
| 비밀값 가림 | 전달 코드, 규칙 파일, 세션 요약, 저장되는 질의에서 PEM 개인 키와 AWS·GitHub·Slack·Anthropic·OpenAI(`sk-proj-`)·Google·Stripe 키 형식을 `[ContextOS: 비밀값 가림]`으로 바꿉니다. |

## 제한 (알고 쓰는 것)

- **검색 정확도 근거:** ContextOS 저장소의 고정 질문 세트뿐입니다. 다른 저장소·언어용 질문 세트는 없습니다.
- **파서:** 정규식과 괄호 수로 추정합니다. 동적 호출·다형성·매크로는 따라가지 못합니다. Vue/Svelte는 지원하지 않습니다.
- **설정 해석 범위:** tsconfig `extends`, 하위 폴더의 tsconfig·go.mod는 읽지 않습니다. 별칭·go.mod 연결은 본문 조립에만 쓰이고 순위 계산에는 반영되지 않습니다.
- **토큰 추정:** 비공개 토크나이저 모델은 다국어 추정치를 씁니다. `remaining_context_tokens`·`token_scale`을 Claude Code·Codex가 실제로 넘기는지는 확인하지 않았습니다.
- **중복 제거 효과:** 에이전트가 receipt를 돌려줘야 생략됩니다. 돌려주지 않으면 매번 전체를 보냅니다(안전한 쪽).
- **비밀값:** 형식이 확실한 키만 가립니다. `password = …`, 옛 형식 OpenAI `sk-…`, JWT는 가리지 않고, `xoxb-your-token-here` 같은 자리표시자는 가려질 수 있습니다(`PRIVACY.md`).
- **사용량 집계:** 로컬 기록 형식이 바뀌면 깨질 수 있고, 이를 자동으로 알리지 않습니다. 두 집계 경로가 따로 해석합니다.
- **개발 시간:** "개발 앱이 앞에 있고 최근 5분 안에 입력이 있음" 규칙이라 읽기·생각·AI 대기를 구분하지 못하고, 터미널에서 한 개발 외 작업도 셉니다. 일별 이력은 당일 파일만 있습니다. iTerm2·Sublime·Windsurf·Nova 번들 ID는 이 Mac에서 확인하지 못했습니다.
- **빌드 로그·코드 부채:** "테스트 없는 파일"과 AI 기여는 휴리스틱입니다.
- **비ASCII 파일 이름:** 한글 등은 자모가 분해된 표기(파일 시스템 표기)로 인덱스에 기록되고 그대로 전달됩니다. 조합형으로 바꾸면 전달 토큰이 줄 수 있으나 측정하지 않았고, 기존 인덱스의 경로 키가 바뀌는 변경입니다.
- **절감량:** "전체 파일 크기 − 실제 전달량"이며, 에이전트가 원래 전체 파일을 읽었을 거라는 가정에 기댑니다. 켰을 때/껐을 때 비교 실험은 없습니다.

## 결정이 필요한 것

- `~/.contextos-backups/`(설정 원문 포함)와 `usage.sqlite`의 질의 기록에 보관 기간이 없습니다. 자동 정리 기준을 정해야 합니다.
- "정의 찾기"·"호출하는 곳 찾기" 같은 정밀 도구를 추가할지.

## 측정이 필요한 것 (코드로 해결 불가)

- 에이전트가 ContextOS 도구를 실제로 얼마나 부르는지, receipt를 돌려주는지. 2026-12-03부터 횟수가 쌓이므로 며칠 쓴 뒤 `contextos usage`로 확인합니다. 스크립트로 보낸 호출만 검증했고 실제 Claude Code·Codex 세션의 수치는 아직 없습니다. 반환율은 대화의 첫 호출 때문에 100%가 되지 않습니다.
- 켰을 때/껐을 때 같은 작업의 실제 토큰·시간·수정 품질.
- 하루 이상 켜 둘 때의 CPU·메모리·배터리. `python3 scripts/measure_idle.py --hours 8`이 실행 중인 앱·MCP·위젯·개발용 자동 업데이트를 읽기만 해서 잽니다. 1분 측정에서는 앱 약 0.02%, MCP·위젯 0%, 개발용 자동 업데이트 약 3%(코어 1개 기준)였고, 하루 측정은 아직 없습니다.
- 대형 실제 저장소에서의 질의 시간. 이 저장소(파일 385개)에서 MCP 질의 중앙값은 약 450ms에서 약 110ms로 줄었습니다(응답은 글자 단위로 동일). 합성 저장소(Release) 질의 시간은 파일 500개 46ms, 2,000개 176ms, 5,000개 415ms이고, 5,000개에서 질의마다 하는 파일 목록 재확인은 약 87ms입니다. 남은 시간의 약 74%는 본문 조립(의존 코드 추적·잘라내기)이고, 탈락한 문서를 다시 읽는 비용이 큽니다(`PERFORMANCE.md`).
- 메뉴바 팝업의 실제 클릭·키보드·Escape, 바탕화면 위젯 장기 갱신.

## 확인 방법

`CLAUDE.md`의 확인 명령과 `.github/workflows/ci.yml`을 따릅니다.
