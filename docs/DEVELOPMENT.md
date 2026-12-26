# 소스 저장 시 설치 앱 자동 반영

이 Mac의 기존 `/Applications/ContextOS.app`을 소스와 함께 업데이트하는 개발용 서비스입니다. 새 버전을 다운로드하는 배포용 자동 업데이트와는 별개입니다.

```sh
python3 scripts/dev_auto_update.py enable
python3 scripts/dev_auto_update.py status
python3 scripts/dev_auto_update.py disable
```

`enable`은 현재 체크아웃 경로를 사용자 LaunchAgent에 등록합니다. 로그인할 때 다시 시작하며, 터미널을 닫아도 감시합니다. 소스 폴더를 옮기면 기존 위치에서 `disable`한 뒤 새 위치에서 다시 `enable`하세요. 다른 설치 위치는 `enable --to "$HOME/Applications/ContextOS.app"`처럼 명시합니다.

체크아웃이 바탕화면 안에 있으면 첫 실행에서 macOS가 Python의 바탕화면 폴더 접근을 요청할 수 있습니다. 허용하기 전에는 감시가 시작되지 않습니다. 자동화 도구 자체인 `dev_auto_update.py`를 수정한 경우에는 `enable`을 다시 실행하여 서비스 코드도 새로 읽게 합니다.

소스 확인은 FSEvents 헬퍼(`app-watch`, 서비스가 시작될 때 `dev_app_control.swift`에서 컴파일)가 변경을 알릴 때만 합니다. 쉬는 동안에는 CPU를 거의 쓰지 않습니다. 헬퍼를 만들지 못하거나 멈추면 예전처럼 0.5초마다 확인하고 30초마다 헬퍼를 다시 띄워 봅니다. 알림을 놓칠 때를 위해 조용해도 30초마다 한 번은 확인합니다.

저장 후 약 2초 동안 편집이 없으면 Release 빌드, 기존 위젯 패키징·서명·번들 검증을 진행합니다. 이어서 번들 안의 `contextos`·`contextos-mcp`(설치될 바로 그 파일)로 CI와 같은 `verify_contract.py`와 `smoke_hook.py`를 각각 180초 상한으로 돌립니다(보통 합쳐 11~17초). 두 검사는 임시 HOME에서 실행되어 실제 에이전트 설정·ContextOS 데이터를 건드리지 않습니다. 전체 `swift test`는 몇 분이 걸려 저장마다 돌리기엔 느리므로 CI에만 둡니다. 검증이 끝난 뒤 대상 앱만 정상 종료하고 같은 경로에 설치하여 다시 실행합니다. 다시 실행한 뒤에는 그 앱의 위젯 확장 프로세스도 종료합니다. WidgetKit은 앱을 바꿔 설치해도 확장 프로세스를 계속 두어 옛 코드로 그리기 때문이며(2026-12-07~17에 설치 네 번 동안 같은 프로세스가 남았음), 새 확장은 위젯이 다음에 갱신을 요청할 때 시작됩니다. 반영 시간에는 Swift·WidgetKit 빌드 시간이 포함됩니다. SwiftUI 코드를 실행 중에 주입하는 방식은 아닙니다.

- `Sources/`, `NativeWidgets/`, `scripts/`, 라이선스·아이콘·패키지 설정과 번들에 포함되는 문서를 감시합니다. `Tests/`와 일반 문서 편집은 설치 앱을 바꾸지 않습니다.
- `.build/`, `dist/`, Git·인덱스·캐시 출력은 감시하지 않습니다. 연속 저장을 묶고, 빌드 중 소스가 바뀌면 그 후보를 설치하지 않은 채 최신 내용으로 다시 빌드합니다. 빌드 중 허용하지 않은 브랜치로 바뀌면 멈추고 설치하지 않으며, `main`으로 돌아오면 다시 빌드합니다.
- 빌드·서명·검증·계약/훅 검사 실패 시 설치하지 않고 기존 실행 앱을 유지합니다. 같은 실패를 무한 반복하지 않고 다음 편집에서 재시도합니다. 재실행 실패 시 이전 번들로 복구를 시도하고 오류를 남깁니다. 앱이 20초 안에 꺼지지 않으면 설치하지 않고, 2분 더 지켜보다 늦게 꺼지면 기존 앱을 다시 켭니다.
- 실패하면 macOS 알림(예: "실패: 훅 검사 실패 · 기존 앱 유지 · build.log·watcher.log 확인")을 띄웁니다. 같은 소스 상태가 같은 단계에서 다시 실패하면(서비스 재시작 뒤 포함) 알리지 않고 로그에만 남깁니다. 알린 실패 뒤 설치에 성공하면 "다시 정상"을 한 번 알립니다. `once`는 터미널에 오류를 내므로 알림을 띄우지 않습니다.
- 최초 자동 업데이트 전 앱과 가장 최근 이전 앱을 보관합니다. 교체된 앱은 새 앱이 실행된 것을 확인한 뒤 zip(`~/Library/Application Support/ContextOS/DevAutoUpdate/<키>/previous/`)으로 옮기고 번들은 지웁니다. 같은 번들 ID의 `.app`이 `/Applications`에 남아 있으면 Launch Services와 Spotlight가 ContextOS를 하나 더 있는 것으로 보기 때문입니다. zip을 만들거나 검사하지 못하면 번들을 그대로 두고 로그에 남깁니다. 이 서비스가 만든 중간 백업만 정리하고 수동 설치 백업은 건드리지 않습니다. 서비스를 시작할 때 예전 방식으로 남은 백업도 zip으로 옮깁니다.
- 기존 인증서와 승인된 위젯 App Group을 그대로 사용합니다. 현재 `sign_production_widgets.sh`와 일치하는 설치가 필요하며, 키체인에 해당 서명 키가 없으면 업데이트를 중단합니다. 인증서·계정을 새로 만들지 않습니다.
- 설정·인덱스·사용 기록은 삭제하지 않습니다. 정상 종료는 활동 집계를 저장하지만, 실행 중인 수동 작업 타이머는 앱 재시작으로 중단됩니다.
- 자동 교체 기능이 활성화된 MCP는 진행 중인 요청을 마친 뒤, 다음 요청을 읽기 전에 설치 위치의 새 실행 파일을 검증하여 같은 PID·표준 입출력 연결에서 로드합니다. 호환되는 업데이트는 ChatGPT·Codex 등 클라이언트를 다시 시작하지 않아도 다음 요청부터 적용됩니다.
- MCP는 입력이 없으면 운영체제에서 대기합니다. 업데이트 확인을 위한 주기적 파일 검사나 별도 감시 프로세스를 추가하지 않습니다.
- 새 실행 파일의 서명과 MCP 계약을 확인하며, 기존 연결의 프로토콜·도구 입력 스키마가 바뀌면 자동 교체를 미루고 기존 연결을 유지합니다. 이 경우 MCP를 다시 연결해야 합니다. 새 도구가 추가된 경우에도 클라이언트가 도구 목록을 갱신해야 사용할 수 있습니다.

빌드 `2139`까지의 MCP에는 자동 교체 루프가 없습니다. 이 기능을 포함한 버전으로 처음 전환할 때는 MCP를 한 번 다시 연결해야 하며, 클라이언트에 개별 재연결 기능이 없으면 ChatGPT 등 해당 클라이언트를 한 번 다시 시작해야 합니다. 새 앱 설치만으로 이미 실행 중인 구버전 MCP에 이 기능을 소급 적용할 수는 없습니다. 이후 자동 교체 기능을 실행한 연결부터 위 동작을 사용합니다.

이전 앱으로 되돌릴 때는 먼저 `python3 scripts/dev_auto_update.py disable`을 실행합니다. 자동 업데이트를 켜 두면 복원한 앱을 현재 소스로 다시 덮어씁니다. 그다음 zip을 풀어 `install_app.py --restore`로 설치합니다. 앱을 먼저 종료해야 하고, 복원 뒤 `/Applications`에 생기는 `ContextOS.previous-*.app`은 직접 지웁니다.

```sh
RESTORE="$(mktemp -d)"   # 다른 사용자가 미리 만들어 둘 수 없는 새 폴더
ditto -x -k "$HOME/Library/Application Support/ContextOS/DevAutoUpdate/<키>/previous/<이름>.zip" "$RESTORE"
python3 scripts/install_app.py "$RESTORE/<이름>.app" --restore --to /Applications/ContextOS.app
```

`status`는 활성화 상태, 최근 설치 빌드, 오류와 로그 경로를 보여 줍니다. `watcher.log`는 감시·설치 결과, `build.log`는 마지막 시도의 상세 빌드 기록입니다. 소스가 바뀌지 않으면 재빌드하지 않습니다. `disable`은 자동 감시와 로그인 시작을 해제하며 설치 앱·설정·백업을 보존합니다. 설치가 진행 중이면 정상 종료·복구를 마칠 시간을 둡니다.

서비스 등록 없이 한 번 실행하려면 다음 명령을 사용합니다.

```sh
python3 scripts/dev_auto_update.py once
python3 scripts/smoke_dev_auto_update.py
python3 scripts/smoke_mcp_hot_reload.py
# 실제 MCP 실행 파일의 서명 검증과 연결 유지도 임시 복사본으로 확인
python3 scripts/smoke_mcp_hot_reload.py --binary .build/release/contextos-mcp
```

MCP 자동 교체 회귀 검사는 임시 실행 파일·표준 입출력 연결만 사용하며 실제 앱 설치나 키체인 변경을 하지 않습니다.

이 서비스는 감시하는 체크아웃의 `scripts/`와 `Sources/`를 빌드·실행하고 개발 인증서로 서명해 설치합니다. 그래서 체크아웃이 `main` 브랜치일 때만 빌드합니다. 다른 브랜치나 detached HEAD(`gh pr checkout` 등)에서는 "Not building"을 `watcher.log`에 남기고 아무것도 설치하지 않습니다. 다른 사람의 PR은 별도 worktree나 다른 폴더에서 열어 보세요. 특정 브랜치를 일부러 쓰려면 `CONTEXTOS_DEV_UPDATE_BRANCHES=main,다른브랜치 python3 scripts/dev_auto_update.py enable`로 등록합니다. 변수 없이 다시 `enable`하면 `main`만 빌드합니다. `main`에 들어온 코드는 믿는 것으로 봅니다.

복구 시 `install_app.py --restore`도 `codesign --verify --deep --strict`를 통과해야 설치합니다.

기존 `package_app.sh`와 `install_app.sh`의 수동 동작은 유지합니다. 패키징 명령만 실행하면 앱을 설치하거나 종료하지 않습니다.
