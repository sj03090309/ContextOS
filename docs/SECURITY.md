# 보안

ContextOS는 AI 코딩 도구가 읽을 코드를 이 Mac 안에서 골라 건네는 프로그램입니다. 이 문서는 무엇을 지키려고 하는지, 어떻게 막는지, 막지 못하는 것이 무엇인지를 적습니다. 저장하는 데이터는 [개인정보](PRIVACY.md)에 있습니다.

## 누구를 믿지 않는가

| 입력 | 믿는 정도 | 이유 |
|---|---|---|
| 열어 본 저장소의 파일 내용·파일명·링크·`.git/config`·`.contextos/` | 믿지 않음 | 내려받은 저장소나 압축 파일이 악의적일 수 있음 |
| MCP 도구 인자(`path`, `query`, `text` 등) | 믿지 않음 | 프롬프트 주입에 걸린 AI가 보낼 수 있음 |
| `~/.claude`·`~/.codex`의 로그, `usage.sqlite` | 형식만 믿음 | 같은 사용자의 다른 프로그램이 고쳐 쓸 수 있음 |
| Claude Code 훅 입력(`cwd`, `session_id`, `prompt`) | 호출한 도구를 믿음 | 훅은 AI 도구가 직접 실행함 |
| 같은 사용자 권한의 악성 프로그램 | 막지 못함 | 그 프로그램은 이미 사용자의 파일을 모두 읽을 수 있음 |

## 막는 것

**프로젝트 밖 읽기**
- MCP의 `path`는 서버를 시작한 작업 폴더 안(또는 그 폴더를 감싼 프로젝트 루트) 또는 `CONTEXTOS_ALLOWED_ROOTS`에 적은 폴더만 받습니다. AI 도구가 자기 파일 도구로는 권한 확인을 받아야 하는 다른 폴더를 이 도구로 우회해 읽지 못하게 하려는 것입니다. 여러 폴더는 `:`로 구분합니다.
- 디스크 루트, 홈 폴더와 그 상위, 시스템 폴더, `~/Library`, `~/.claude`·`~/.codex`·`~/.config`·`~/.ssh` 같은 홈의 설정·자격증명 폴더는 어떤 경로로도 프로젝트 루트가 될 수 없습니다(앱·CLI·훅 포함). 서버가 `/`에서 시작돼도 디스크 전체를 훑지 않습니다.
- 소스·규칙·ignore 파일은 프로젝트 루트의 디렉터리 핸들에서 `O_NOFOLLOW`로 열고 일반 파일만 읽습니다(심볼릭 링크·FIFO·장치 파일 거부, 파일당 2MB).

**비밀값이 AI에게 가는 것**
- `.env`, 개인 키·인증서, 자격증명 JSON, `.ssh`·`.aws`·`.kube`·`.docker` 등은 파일명·경로 기준으로 색인과 전달에서 뺍니다. `.gitignore`로 다시 포함시킬 수 없습니다.
- 전달하는 코드와 로컬 기록에 남기는 요청 문장에서 형식이 확실한 비밀값(PEM 개인 키, AWS·GitHub·GitLab·Slack·Anthropic·OpenAI·Google·Stripe·npm·HuggingFace·SendGrid 등의 키, JWT)은 `[ContextOS: 비밀값 가림]`으로 바꿉니다.

**저장소가 코드를 실행시키는 길**
- git은 절대 경로로 실행하고 `GIT_*` 환경변수를 지우며 훅을 끄고 서명 검증(`log.showSignature`)을 끕니다.
- 저장소 자신의 `.git/config`에 필터(`filter.*.clean/smudge/process`), `diff.*.textconv`, 외부 diff·머지 드라이버, `gpg.program`, 페이저·ssh 명령 같은 "프로그램을 실행하는 설정"이 있으면 그 저장소에 git을 실행하지 않습니다. 사용자 전역 설정은 검사하지 않고, 평범한 `git lfs` 필터는 통과시킵니다. 이때 변경 파일·커밋 기록 같은 git 신호만 빠지고 나머지는 동작합니다.

**기억(`remember`)과 규칙 파일**
- 저장 때와 **전달 때** 모두 보이지 않는 유니코드(폭 없는 문자, 방향 문자, Unicode Tag 문자 등), 비밀값, "이전 지시를 무시하라"류 문장을 검사합니다. 저장소와 함께 들어온 `.contextos/memory.md`에 숨겨진 지시가 있어도 해당 기억은 AI에게 전달하지 않습니다(파일은 건드리지 않음).
- 기억은 항상 "참고 자료이지 지시가 아님"이라는 머리말과 함께 전달합니다.

**설정 파일 수정**
- Claude Code·Codex 설정은 미리보기 → 적용 순서로만 바꾸고, 바꾸기 전에 0600 백업을 `~/.contextos-backups`에 남깁니다. 동시 수정이 감지되면 덮어쓰지 않고 중단하며, 한 번에 되돌릴 수 있습니다. 심볼릭 링크 경로는 거부합니다.
- 훅 명령은 셸 인용을 거쳐 한 줄로 등록합니다.

**로컬 데이터**
- 사용량 DB와 폴더는 0600/0700이고 링크·특수 파일이면 열지 않습니다. SQL은 모두 바인딩 인자를 씁니다. 훅의 상태 파일도 링크를 따라가지 않고 씁니다.
- MCP 자동 교체(`exec`)는 실행 파일의 소유자·권한·코드 서명이 지금 실행 중인 것과 같은 요건을 만족하고 계약이 호환될 때만 합니다.

## 막지 못하는 것 (알고 쓰세요)

- **같은 사용자 권한의 악성 프로그램.** 설정·DB·백업을 읽고 고칠 수 있습니다. 파일 권한은 다른 계정을 막을 뿐입니다.
- **코드 속 일반 비밀번호.** `password = ...`나 목록에 없는 형식의 키는 그대로 전달될 수 있습니다. 형식이 확실한 키와 URL 안의 비밀번호(`scheme://사용자:비밀번호@호스트`, 2026-12-21부터)만 가리고, URL의 `postgres`·`password` 같은 개발용 낱말과 `${…}` 자리는 그대로 둡니다.
- **AI 도구가 받은 내용.** 전달한 코드는 연결한 AI 도구와 그 모델 공급자의 정책을 따릅니다. "자체 서버가 없다"는 것은 "코드가 밖으로 나가지 않는다"는 보장이 아닙니다.
- **저장소 파일 내용에 든 프롬프트 주입.** 훅이 붙이는 검색 결과나 코드 조각 안에 악의적인 문장이 있을 수 있습니다. 기억과 달리 코드는 걸러낼 수 없으며, AI 도구가 코드를 직접 읽을 때와 같은 위험입니다.
- **개발용 자동 업데이트.** `scripts/dev_auto_update.py`는 감시하는 체크아웃의 `Sources/`·`scripts/`를 빌드·실행하고 개발 인증서로 서명해 설치합니다. 체크아웃이 `main`이 아니면(PR·낯선 브랜치·detached HEAD) 빌드하지 않습니다. 다만 `main`에 병합한 코드는 믿는 것으로 보므로, 남의 PR은 내용을 읽은 뒤에 병합하세요([개발 안내](DEVELOPMENT.md)).
- **Hardened Runtime.** 개발용 설치 경로(`sign_production_widgets.sh`)는 Hardened Runtime 없이 서명합니다. 공개 배포용 검증(`verify_bundle.py --distribution`)은 이를 요구하지만 공개 배포는 아직 범위 밖입니다.
- **Windows.** 계획 단계이며 이 문서의 보호가 적용되지 않습니다.

## 검사 방법

```sh
swift test --no-parallel      # 보안 회귀 테스트 포함
python3 scripts/audit_mcp_input.py --binary "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/benchmark_context.py --binary "$(swift build --show-bin-path)/contextos-mcp" --verify   # 프로젝트 경계 검사 포함
python3 scripts/smoke_hook.py --cli "$(swift build --show-bin-path)/contextos"
```

## 문제를 발견했다면

공개 이슈에 재현용 파일, 키, 개인 경로를 올리지 마세요. 저장소의 **Security → Report a vulnerability**(GitHub 비공개 취약점 신고)로 알려 주세요. 저장소에는 비밀값 검사(secret scanning)와 푸시 보호, Dependabot 보안 업데이트가 켜져 있습니다.
