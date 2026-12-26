# ContextOS 작업 규칙

`get_project_rules`가 이 파일을 에이전트에게 전달합니다. 짧게 유지합니다.

## 배포와 작업 위치
- `~/Desktop/coding/ContextOS` 체크아웃의 `Sources/`·`NativeWidgets/`·`scripts/` 등을 저장하면 개발용 자동 업데이트가 Release 빌드 후 `/Applications/ContextOS.app`을 교체합니다(`docs/DEVELOPMENT.md`). 끝나지 않은 작업은 git worktree에서 합니다.
- Windows(`Windows/`, `Sources/CWindowsNative`, `Platform/Windows`)는 계획 단계입니다. 요청 없이 고치지 않습니다.
- 공개 배포(서명·공증·판매)는 아직 범위 밖입니다.

## 바꾸면 안 되는 약속
- Claude Code 훅은 `"command": "<contextos 경로> hook"` 한 줄로 등록합니다. `args` 배열은 settings.json에서 사라질 수 있습니다.
- 프로젝트 파일은 `ProjectFileAccess`(루트 안, 심볼릭 링크 미추적)로 읽고 `SensitiveFilePolicy`를 지킵니다.
- 필요한 코드를 예산 때문에 빼면 조용히 생략하지 않고 "불완전"으로 표시합니다. 해석하지 못한 의존성을 다른 폴더의 비슷한 파일로 추측하지 않습니다.
- MCP 도구의 입력 스키마나 프로토콜 버전을 바꾸면 실행 중인 연결은 자동 교체되지 않습니다. 계약(`RuntimeContract`, `MCPToolContract`)과 `scripts/verify_contract.py`·`audit_mcp_input.py`를 같이 고치고, 입력 스키마가 바뀌면 `verify_contract.py --update-tool-schemas`로 `scripts/mcp_tool_schemas.json`도 갱신합니다.
- `read_optimized`의 중복 생략은 그 대화가 받은 `receipt`를 돌려줄 때만 적용됩니다. 서브에이전트·새 대화·압축 뒤에는 receipt 없이 호출합니다.

## 확인 명령 (CI의 핵심. CI는 연결·설치·패키징·위젯 검사도 돌립니다)
```sh
swift build && swift test --no-parallel
python3 scripts/verify_contract.py --cli "$(swift build --show-bin-path)/contextos" --mcp "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/audit_mcp_input.py --binary "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/benchmark_context.py --binary "$(swift build --show-bin-path)/contextos-mcp" --verify
python3 scripts/smoke_mcp_hot_reload.py --binary "$(swift build --show-bin-path)/contextos-mcp"
python3 scripts/smoke_hook.py --cli "$(swift build --show-bin-path)/contextos"
```
이식용 빌드는 `CONTEXTOS_PORTABLE_BUILD=1 swift build --scratch-path .build-portable` 후 `--filter PortableContractTests`로 확인합니다.

## 문서
- 현재 되는 것/안 되는 것: `docs/STATUS.md`
- 사용자에게 보이는 문구는 한국어로 씁니다.
