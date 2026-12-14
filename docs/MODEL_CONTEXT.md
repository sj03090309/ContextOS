# 코딩 에이전트별 토큰 처리와 ContextOS의 응답 예산

2026년 12월 2일 기준. 조사 대상은 개발자 조사에서 사용률이 높은 도구와 공개 카탈로그에서 확인한 코딩 모델 계열이다. 사용자별 배포 ID, 비공개 가중치와 수시로 바뀌는 자동 라우팅까지 전수 열거할 수는 없다. 아래에서 제품 문서의 동작, 공개 인코더로 재현한 수치, 실제 ContextOS의 로컬 추정 방식을 각각 표시한다.

## 개발 도구의 사용 규모와 조사 범위

2026년 Stack Overflow 개발자 설문의 지난 1년 코딩 에이전트 사용 문항에서 응답자 12,255명 중 Claude Code를 고른 비율은 65.5%, GitHub Copilot 58.7%, OpenAI Codex 29.5%, Cursor 25.5%, Google Antigravity 16.0%, Gemini Code Assist 14.6%였다. 복수 선택 자기보고 조사이므로 이 비율을 호출량이나 토큰 점유율에 적용할 수 없다. 별도 모델 공급사 문항 응답자 11,895명 중 Anthropic 74.6%, OpenAI 74.3%, Google AI 54.5%, Microsoft 26.4%, DeepSeek 18.9%, Alibaba Qwen 10.1%, Mistral AI 9.8%, xAI 7.6%, Meta AI 6.3%, Moonshot AI 4.0%, Zhipu AI 2.2%였다. 이 두 질문은 호스트와 실제 모델을 따로 다뤄야 하는 이유를 보여 준다. [코딩 에이전트 조사 원표](https://survey.stackoverflow.co/2026/ai/data/ai-code-agent) · [모델 공급사 조사 원표](https://survey.stackoverflow.co/2026/technology/data/llm)

| 클라이언트 | 모델 선택과 컨텍스트 관리 |
| --- | --- |
| GitHub Copilot | GPT, Claude, Gemini 외에 MAI Code, Kimi, Grok를 제공한다. 플랜·IDE·관리 정책별로 선택지가 다르고 Auto는 요청에 맞춰 모델을 정한다. 지원 모델에서 기본 창과 확장 창, 추론 수준을 따로 고를 수 있다. [지원 모델과 클라이언트별 기능](https://docs.github.com/en/copilot/reference/ai-models/supported-models) · [Auto 라우팅](https://docs.github.com/en/copilot/concepts/models/auto-model-selection) |
| Cursor / Grok Build | 2026년 11월 30일 Cursor가 Grok Build로 통합됐다. Composer 2.5와 Grok 계열 외에 제3자 모델과 자동 라우팅을 지원한다. Composer 2.5의 200K, Grok 4.7 API의 500K, Grok Build 일부 플랜의 256K 한도처럼 제품과 모드가 같은 모델의 실제 한도에도 영향을 준다. [통합 공지](https://forum.cursor.com/t/cursor-is-now-grok-build/179623) · [Composer 2.5](https://cursor.com/docs/models/cursor-composer-2-5) · [플랜과 모델](https://docs.grok.com/build/agents-window/models-and-pricing) · [Grok 4.7](https://docs.x.ai/developers/release-notes?section=grok-47) |
| Gemini CLI / Antigravity | Gemini CLI에 Auto 및 수동 모델 선택이 있다. Google은 Antigravity CLI로 확장·MCP 설정을 옮기는 경로를 제공한다. Antigravity Orchestrator에서는 한 대화에서도 계획 모델과 실행 모델이 다를 수 있다. [Gemini CLI 모델 선택](https://geminicli.com/docs/cli/model/) · [이관 안내](https://antigravity.google/docs/cli/gcli-migration) · [Antigravity 모델 구성](https://antigravity.google/docs/models) |
| OpenCode / JetBrains AI / Kiro | OpenCode는 공급자·모델 ID와 세션 선택을 지원한다. JetBrains는 구독 모델·사용자 API·로컬 모델을 연결한다. Kiro 또한 Auto, 여러 공급자와 공개 가중치 모델을 지원한다. 로컬 Ollama 사용자는 실행 시점에 메모리 여건에 따라 컨텍스트 길이를 바꿀 수 있다. [OpenCode](https://opencode.ai/docs/models/) · [JetBrains](https://www.jetbrains.com/help/ai-assistant/use-custom-models.html) · [Kiro](https://kiro.dev/docs/cli/models/) · [Ollama](https://docs.ollama.com/context-length) |

## OpenAI와 Codex

**제품에서 보이는 모델.** 2026-12-02에 공식 Codex 안내와 로컬 Codex 모델 목록의 공개 표시 항목을 대조했다. 로컬 CLI는 0.172.0, 같은 날 받은 목록을 기록한 클라이언트 버전은 0.171.0이었다. 아래 기본 창은 그 로컬 목록의 설정값이다. 모델이 허용하는 API 최대치와 클라이언트 기본값을 구별해야 한다. 예를 들어 GPT-6.2 Astra와 Sol의 API 사양은 모두 1,050,000 컨텍스트와 최대 128,000 출력이지만 두 모델의 Codex 기본 창은 다르다. 한 계정의 목록은 다른 플랜·인증 방식·IDE에서 선택 가능한 모델 전체를 보장하지 않는다. [Codex의 모델과 기본 컨텍스트](https://learn.chatgpt.com/docs/models) · [GPT-6.2 API 모델 비교](https://developers.openai.com/api/docs/models/compare?model=gpt-6.2-astra&model=gpt-6.2-sol)

| 관찰한 Codex 모델 ID | 기본 컨텍스트 | 토큰 예산 해석 |
| --- | ---: | --- |
| `gpt-6.2-sol`, `gpt-6.1-sol`, `gpt-6.1-terra` | 각 500,000 | 동일한 기본 창을 가진 세 모델도 요청 이력·추론 강도·도구 사용에 따라 다음 턴의 가용량이 달라진다. |
| `gpt-6.2-astra`, `gpt-6-astra`, `gpt-6-sol`, `gpt-6-luna` | 각 272,000 | Astra는 복잡한 작업, Sol은 일반 작업, Luna는 집중된 반복 작업 용도로 안내한다. 제품 역할은 텍스트 인코딩을 특정하지 않는다. |
| `gpt-5.6-sol`, `gpt-5.6-terra`, `gpt-5.6-luna` | 각 272,000 | 로컬 선택기에 남은 이전 세대다. API 키와 ChatGPT 로그인은 제공 목록 및 지원 종료 시점이 다를 수 있다. |

**텍스트가 모델 입력이 되는 과정.** 공개 `tiktoken`의 BPE는 텍스트 패턴을 먼저 나누고 학습된 바이트 조각을 병합 순위에 따라 토큰 ID로 변환한다. UTF-8 바이트, 화면 글자 수, 단어 수는 서로 다른 측정값이다. `tiktoken` 0.14.0의 모델 조회를 로컬 실행하면 GPT-4는 `cl100k_base`, GPT-4o와 GPT-4.1은 `o200k_base`, GPT-OSS는 `o200k_harmony`로 연결된다. GPT-5.6 계열 이름은 라이브러리의 `gpt-5` 접두 규칙에 걸린다. GPT-6.2 Astra/Sol, GPT-6.1 Terra, GPT-6 Luna 조회는 미등록 오류였다. 이 경우 해당 라이브러리로 GPT-6의 정확한 토큰열을 단정할 근거가 없다. [OpenAI 공개 구현](https://github.com/openai/tiktoken) · [확인한 배포판](https://pypi.org/project/tiktoken/0.14.0/) · [OpenAI의 토큰 집계 안내](https://developers.openai.com/api/docs/guides/token-counting)

다음은 `tiktoken==0.14.0`에서 각 공개 인코딩의 `encode_ordinary(text)` 길이를 로컬 측정한 결과다. 입력에는 표 안의 문자열만 넣었으며 앞뒤 개행은 없다. 영어에서 같던 두 인코딩이 한국어·이모지에서 달라지고 JSON에서는 토큰 수의 대소 관계가 뒤집힌다. 모델별 균일한 문자 배율만으로는 이런 사례를 재현하기 어렵다.

| 입력 | UTF-8 바이트 | cl100k_base | o200k_base |
| --- | ---: | ---: | ---: |
| `Return the selected context files.` | 34 | 6 | 6 |
| `선택한 컨텍스트 파일을 반환합니다.` | 49 | 13 | 11 |
| `let tokenBudget = min(available, requested)` | 43 | 10 | 10 |
| `{"ok":true,"files":["a.swift","b.swift"]}` | 41 | 13 | 14 |
| 👩🏽‍💻 | 15 | 10 | 7 |

**요청·추론·캐시.** Responses API의 `/v1/responses/input_tokens`는 실제 요청과 같은 모델, 메시지, 도구 스키마, 이미지·파일 등을 받아 역할 및 메시지 경계까지 집계한다. 별도로 `max_output_tokens`는 추론과 보이는 응답을 포함한다. 추론 토큰은 생성 중 창을 사용하고 출력으로 과금된다. 후속 턴에서 이전 추론을 유지하는 기본값도 모델 세대와 지원 옵션에 따라 달라진다. MCP는 자신이 내보내는 텍스트를 조절할 수 있지만 이 정도의 요청 상태는 호스트가 가진다. [입력 토큰 집계](https://developers.openai.com/api/docs/guides/token-counting) · [추론과 출력 한도](https://developers.openai.com/api/docs/guides/reasoning)

동일한 렌더링 접두부가 있으면 공급자는 이전 계산을 재사용할 수 있다. GPT-5.6 이후 문서상 최소 캐시 가능 길이는 1,024토큰이며 모델에 따라 캐시 쓰기·읽기가 각각 보고된다. GPT-6.2의 Responses API는 최상위 `instructions`를 입력 뒤에 붙인다. 지속할 지시와 턴별 지시의 위치가 실제 접두부를 바꾸는 사례다. `input_tokens_details.cached_tokens`는 입력의 일부다. 캐시 적중량, 소스 본문이 생략된 양, 과금액 변화는 별개로 검증해야 한다. API의 compaction은 핵심 과거 상태를 암호화된 항목에 남긴다. 따라서 예전에 MCP가 보낸 상세 구현이 현재 창에 그대로 남아 있다고 전제할 수 없다. [캐시의 동작과 사용량 필드](https://developers.openai.com/api/docs/guides/prompt-caching) · [대화 압축](https://developers.openai.com/api/docs/guides/compaction)

## Anthropic과 Claude Code

| 확인한 계열 | 공개 API 컨텍스트 / 최대 출력 | 토큰 처리 및 호스트 동작 |
| --- | --- | --- |
| Fable 5, 5.1, 5.2 및 접근이 제한된 Mythos 대응 버전 | 1M / 128K | 여섯 모델이 Opus 4.7에서 도입된 같은 텍스트 토크나이저를 공유한다. 5.1·5.2에서는 이전 턴의 thinking 블록을 보존할 수 있다. |
| Opus 5.5, Sonnet 5.5, Haiku 5.5 | 1M / 128K | 모두 새 토크나이저를 쓰고 이전 thinking 블록을 보존한다. 같은 창 크기 안에서 실제로 재사용할 수 있는 소스 공간은 이력과 도구 결과에 따라 달라진다. |
| Opus 5, 4.8, 4.7 및 Sonnet 5 | 1M / 128K | 새 토크나이저 세대다. 이전 thinking 블록의 보존 조건은 5.5와 다르다. |
| Opus 4.6·Sonnet 4.6, Opus 4.5·Haiku 4.5 등 | 4.6 두 모델의 현재 API 표는 1M / 128K, Opus·Haiku 4.5는 200K / 64K | 구 토크나이저 세대다. API 사양과 다른 호스트 한도 사례로 Claude Code의 일부 게이트웨이 구성에서 Opus 4.6은 `[1m]` 없이 200K를 사용한다. |

모델별 공급 플랫폼 ID와 접근 조건은 배포 시점에 확인해야 한다. Claude Code에는 `opus`, `sonnet`, `haiku`, `fable` 같은 별칭이 있고 `opusplan`은 계획 시 Opus, 실행 시 Sonnet을 사용할 수 있다. 모델을 바꾸지 않아도 호스트의 자동 압축 한도를 낮출 수 있다. 모델 이름만으로 특정 호출의 잔여 창을 계산할 수 없다. [Claude 모델 사양과 플랫폼 ID](https://platform.claude.com/docs/en/models/overview) · [Claude Code 모델·별칭·압축 구성](https://code.claude.com/docs/en/model-config) · [thinking 보존 조건](https://platform.claude.com/docs/en/build-with-claude/thinking)

**계수 단위.** Anthropic은 Claude 4.7 이후와 Mythos Preview로 같은 텍스트를 보낼 때 이전 세대 대비 대략 30% 더 많은 토큰이 생긴다고 보고한다. 정확한 차이는 내용에 따라 달라진다. 다른 회사의 인코딩에 그대로 곱할 수 있는 수치가 아니다. `/v1/messages/count_tokens`는 지정한 모델과 구조화한 입력을 기준으로 계산하며 실제 Messages 사용량과 조금 다를 수 있다. 클라이언트 도구, 시스템 메시지, 이미지와 PDF를 지원하지만 원격 MCP 서버나 일부 서버 측 도구가 있는 요청에서는 실제 Messages 응답의 `usage`를 확인해야 한다. [Anthropic 토큰 집계와 지원 범위](https://platform.claude.com/docs/en/build-with-claude/token-counting) · [Haiku 4.5와 5.5 비교](https://platform.claude.com/docs/en/models/haiku-5-5/overview)

**캐시와 대화 수명.** Claude API는 도구 정의·시스템 프롬프트·메시지 순서로 접두부를 구성하고 지원되는 위치에 캐시 경계를 설정한다. Haiku 5.5의 최소 캐시 가능 길이는 512토큰, Haiku 4.5는 4,096토큰이다. 보고된 전체 입력은 `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`로 계산한다. Claude Code의 창에는 코드·명령 출력 외에도 CLAUDE.md와 시스템 지시 등이 들어간다. 큰 도구 응답이 반복되면 자동 압축 직후에도 창이 다시 찰 수 있다. 따라서 MCP의 응답 한도, 필요한 코드 본문의 우선순위, 압축 뒤 다시 읽을 수 있는 경로가 실제 효율에 직접 영향을 준다. [프롬프트 캐시 및 집계 공식](https://platform.claude.com/docs/en/build-with-claude/prompt-caching) · [Haiku 세대별 차이](https://platform.claude.com/docs/en/models/haiku-5-5/whats-new-haiku-5-5) · [Claude Code의 대화 수명](https://code.claude.com/docs/en/how-claude-code-works)

## Gemini와 공개 가중치·기타 코딩 모델의 동작 차이

**Google Gemini.** 공개 API 카탈로그의 Gemini 4 Carbon·Neon·Hydrogen·Argon은 각 1M 컨텍스트를 안내한다. Gemini 3 계열에는 3.8 Flash, 3.6 Flash, 3.5 및 3.1 Flash-Lite 등이 있다. 모델을 지정한 `count_tokens`는 호출 전 *입력* 길이를 구한다. Interactions API 호출 뒤의 `usage`에는 입력·출력·사고·캐시·도구 사용에 대한 서로 다른 필드가 있다. 이미지 등의 토큰은 텍스트 길이로 환산할 수 없다. Google의 ‘약 4자’ 안내는 근사치다. [Gemini 카탈로그](https://ai.google.dev/gemini-api/docs/models) · [측정 범위와 사용량](https://ai.google.dev/gemini-api/docs/tokens)

Gemini 4와 Interactions API는 일치하는 접두부를 암시적으로 캐시한다. Gemini 3·2.5의 GenerateContent에는 명시적 캐시도 있다. 캐시되는 기준 길이와 실제 적중은 모델·서비스 상태에 따라 달라진다. Interactions의 상태 저장 모드는 사고 서명을 서버가 관리하고, 무상태 모드는 전용 thought step에 보관한다. 도구는 재사용하기 좋은 결정적 코드 본문을 제공할 수 있다. 대화 서명과 캐시 실적은 호스트에서 관리해야 한다. [캐시 방식과 적중 관찰](https://ai.google.dev/gemini-api/docs/caching) · [사고 서명](https://ai.google.dev/gemini-api/docs/thought-signatures)

**Alibaba Qwen.** Qwen3-Coder-Next의 기본 컨텍스트는 262,144토큰이며 별도 thinking 출력 모드가 없다. Qwen3.8-27B는 요청별 thinking 전환·강도 조절·이전 사고 보존을 지원한다. 두 모델의 공개 tokenizer와 대화 템플릿을 사용하면 순수 본문과 역할·도구를 포함해 직렬화한 대화를 각각 셀 수 있다. 아래 측정에서는 두 어휘의 한국어 예문 길이가 같았고 이모지 예문은 큰 차이를 보였다. [Coder-Next 모델 카드](https://huggingface.co/Qwen/Qwen3-Coder-Next) · [Qwen3.8 모델 카드](https://huggingface.co/Qwen/Qwen3.8-27B)

**DeepSeek.** API의 `deepseek-flash`와 `deepseek-v4-pro`는 각각 V4.1-Flash-1017과 V4-Pro-0813을 가리켰다. 둘 다 1M 컨텍스트와 thinking 설정을 지원하며 FIM(커서 앞·뒤 코드를 주고 중간을 완성하는 방식)은 non-thinking 모드에서 제공한다. 공식 레시피는 V4와 V4.1에 맞는 tokenizer 및 프롬프트 인코딩을 따로 배포한다. OpenAI·Anthropic 호환 API는 요청 문법을 결정하고, 내부 토큰 경계는 실행 중인 DeepSeek 모델이 결정한다. [모델·별칭·기능](https://api-docs.deepseek.com/quick_start/pricing/) · [공식 tokenizer 연결 방식](https://github.com/deepseek-ai/deepseek-recipe/blob/main/docs/tokenizer.md)

DeepSeek의 thinking 모드에서는 요청에 tools를 제공하면 이전 턴의 reasoning_content를 다시 전달하고 컨텍스트에 포함한다. tools가 없으면 과거 reasoning_content를 무시한다. 캐시는 디스크에 기록된 접두부 단위와 일치할 때 적중한다. 같은 코드가 다시 등장해도 이전 메시지나 도구 순서가 달라지면 적중 실적은 달라질 수 있다. [사고 이력의 도구별 처리](https://api-docs.deepseek.com/guides/thinking_mode/) · [접두부 기록·재사용 조건](https://api-docs.deepseek.com/guides/kv_cache/)

**Mistral.** Small 4는 지시 수행·추론·Devstral 기능을 통합했고 Large 4도 하이브리드 모델이다. 기존 Devstral 2의 Mistral 호스팅 종료와 공개 가중치의 로컬 실행 가능 여부는 별개다. Codestral 25.08은 2026년 11월 30일 폐기 예정 대상으로 발표됐고 공식 종료 예정일은 12월 31일이다. 초기 Mistral tokenizer는 SentencePiece 기반, V3-Tekken은 tiktoken 기반이다. 같은 라이브러리여도 어휘·특수 토큰·함수 호출 템플릿은 버전에 맞춰야 한다. [모델 목록·수명 주기](https://docs.mistral.ai/models) · [토큰화·제어 토큰·도구 템플릿](https://docs.mistral.ai/resources/cookbooks/concept-deep-dive-tokenization)

**Moonshot Kimi.** K3는 1M 컨텍스트, K2.7 Code와 K2.6은 256K로 안내한다. K3의 입력·캐시 쓰기·캐시 적중은 별도 계량 항목이다. API의 estimate-token-count는 요청 전 모델별 입력 추정용이다. 공개 K3 체크포인트에는 자체 정규식과 병합 순위표가 있어 평문을 오프라인에서도 인코딩할 수 있다. 서비스가 도구를 포장한 후의 요청 길이는 따로 다룬다. [Kimi 모델 목록](https://platform.kimi.ai/) · [입력 추정 API](https://platform.kimi.ai/docs/api/estimate) · [K3 인코더 소스](https://huggingface.co/moonshotai/Kimi-K3/blob/0352df43ab9ad7b90c37b473adbcdda2d4a7a66b/tokenization_kimi.py)

**Z.ai GLM.** GLM-5.3은 텍스트 기반이고 5.3-Flash는 시각 입력도 받는다. 5.3 모델 카드는 low·high·max 사고 예산을 지원하고 대화 템플릿의 clear_thinking 기본값을 false로 안내한다. 같은 이전 대화라도 이 옵션이 직렬화 범위를 바꾼다. Flash의 이미지 예산에는 별도의 처리가 필요하다. [GLM-5.3의 모델·템플릿 설정](https://huggingface.co/zai-org/GLM-5.3) · [GLM-5.3-Flash](https://huggingface.co/zai-org/GLM-5.3-Flash)

**Meta, Google Gemma.** Llama 3의 tiktoken 기반 공개 tokenizer에는 자체 어휘·역할 제어 토큰이 있다. 3.3 Instruct는 모델 전용 템플릿을 적용한 토큰열을 입력으로 사용한다. Meta의 Muse Code와 Muse Wonder·Ember·Spark 모델은 별도 제품군이다. Google의 공개 Gemma 4 E2B·E4B·12B·26B A4B·31B는 크기별로 128K 또는 256K를 지원한다. 지역·전역 attention 구성, 파라미터 수와 텍스트의 토큰 개수는 서로 다른 속성이다. [Meta Llama 모델 표](https://github.com/meta-llama/llama-models) · [Llama 3.3 사용 예](https://huggingface.co/meta-llama/Llama-3.3-70B-Instruct) · [Meta Muse 모델](https://ai.meta.com/resources/models-and-libraries/llama-downloads) · [Gemma 4 모델 카드](https://gemma.ai/models/gemma-4/model-card/)

**Grok, Microsoft MAI, MiniMax.** Grok 4.5·4.6·4.7이 Copilot에 있고, 4.7 API는 500K 창과 요청별 추론 강도를 제공한다. xAI는 캐시를 같은 서버에서 재사용할 가능성을 높이는 요청 키와 실제 cached_tokens 계측을 문서화했다. MAI-Code-1.1-Flash의 제공 한도는 256K, MAI-Code-2-Flash는 1M이며 Copilot에는 MAI Code 2도 있다. MiniMax Code의 M3.1 Flash와 M3·M2.7 API는 모델·플랜별 입력·출력·캐시 집계 정책을 확인해야 한다. 해당 자료만으로 비공개 tokenizer의 병합 순위나 실제 MCP 본문의 청구량을 산출할 수는 없다. [Copilot 모델 목록](https://docs.github.com/en/copilot/reference/ai-models/supported-models) · [Grok 4.7](https://docs.x.ai/developers/release-notes?section=grok-47) · [Grok 캐시](https://docs.x.ai/developers/advanced-api-usage/prompt-caching/maximizing-cache-hits) · [MAI 1.1](https://ai.azure.com/catalog/models/mai-code-1.1-flash) · [MAI 2 Flash](https://ai.azure.com/catalog/models/mai-code-2-flash) · [MiniMax 모델](https://www.minimax.io/) · [MiniMax 계량 항목](https://platform.minimax.io/subscribe/token-plan)

## 공개 tokenizer로 같은 입력을 실행한 결과

2026년 12월 2일, 아래 다섯 입력을 줄바꿈 없이 각각 따로 인코딩했다. 공개 체크포인트 5종은 Hugging Face tokenizers 0.23.3의 `Tokenizer.from_file(...).encode(text, add_special_tokens=False)`를 사용했다. Kimi는 공식 정규식·병합 순위표로 구성한 tiktoken 0.14.0 인코더를 사용했다. 두 OpenAI 공개 인코딩도 같은 tiktoken의 `encode_ordinary`로 실행했다. 모델 호출이나 API 청구는 발생하지 않았다. 채팅 템플릿을 붙이면 역할·도구 스키마·생성 시작 토큰 등에도 입력 예산이 든다. [Transformers의 대화 템플릿 적용 예제](https://huggingface.co/docs/transformers/chat_templating)

| 입력 | 정확한 평문 |
| --- | --- |
| 영어 | `Return only the files that changed.` |
| 한국어 | `변경된 파일만 반환하세요.` |
| Swift | `let fileIDs = rows.compactMap(\.fileID)` |
| JSON | `{"path":"Sources/파일.swift","delta":[1,2,3]}` |
| 이모지 | `👨‍👩‍👧‍👦` (가족 구성원 넷을 U+200D로 연결) |

| 모델 또는 인코딩 | 영어 | 한국어 | Swift | JSON | 이모지 | 측정에 사용한 리비전 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Qwen3-Coder-Next | 7 | 8 | 13 | 17 | 10 | [a7fbcb5](https://huggingface.co/Qwen/Qwen3-Coder-Next/tree/a7fbcb5c0e12d62a448eaa0e260346bf5dcc0feb) |
| Qwen3.8-27B | 7 | 8 | 13 | 16 | 18 | [3756181](https://huggingface.co/Qwen/Qwen3.8-27B/tree/37561816e66b5b9153b1b64c10968c18c1e6f4a0) |
| DeepSeek-V4.1-Flash | 7 | 10 | 13 | 17 | 11 | [314113f](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash/tree/314113f8a7dadb388215396ba5fbee2c610a04d6) |
| GLM-5.3 | 7 | 9 | 13 | 17 | 7 | [ba32f8c](https://huggingface.co/zai-org/GLM-5.3/tree/ba32f8c19c8738e2c57c71798c601d477a7bf844) |
| Devstral-Small-2-24B-Instruct-2512 | 7 | 10 | 13 | 17 | 19 | [d9ff3a2](https://huggingface.co/mistralai/Devstral-Small-2-24B-Instruct-2512/tree/d9ff3a2e073c5593f4d4fef4513eb067e862839f) |
| Kimi-K3 | 7 | 10 | 13 | 18 | 11 | [0352df4](https://huggingface.co/moonshotai/Kimi-K3/tree/0352df43ab9ad7b90c37b473adbcdda2d4a7a66b) |
| o200k_base | 7 | 8 | 13 | 16 | 11 | [OpenAI tiktoken](https://github.com/openai/tiktoken) |
| cl100k_base | 7 | 9 | 13 | 18 | 18 | [OpenAI tiktoken](https://github.com/openai/tiktoken) |

같은 Swift 한 줄은 여덟 인코더에서 모두 13토큰이었다. 화면에서 한 글자로 보이는 가족 이모지는 7~19토큰이었다. 이 다섯 예시는 모델별 고정 환산 비율을 만들기에는 너무 작다. 용도는 텍스트 구성·어휘에 따른 차이를 재현하고, 문자 수·화면 글자 수·토큰 수를 구별하는 데 있다. 품질 개선은 별도로 같은 예산에서 필요한 코드가 실제로 전달되는지 확인해야 한다.

## 모델 정보가 MCP의 동작을 어떻게 바꾸는가

1. **어떤 모델이 읽는지 확인한다.** ContextOS가 협상하는 MCP 규격의 `initialize.clientInfo`는 클라이언트를 식별한다. `tools/call`은 도구 이름과 인자를 전달한다. Codex·Copilot 같은 제품명에서 활성 모델이나 잔여 창을 알아낼 수 없으므로 호출의 `model`, 고정 배포의 `CONTEXTOS_MODEL`, Claude Code 훅이 남긴 세션 모델, 다국어 기본값 순서로 선택한다. 세션 모델은 Claude Code의 도구·종료 훅 입력에 실린 모델 ID를 프로젝트 `.contextos`에 적어 둔 것으로, 그 세션의 기록이 없으면 같은 프로젝트의 12시간 이내 가장 최근 기록을 쓴다. Claude Code에서만 동작하고(Codex는 미지원), 훅이 모델을 받는 때(첫 턴 종료. 연결을 다시 적용해 `Read` 훅이 등록된 경우에는 첫 `Read`) 뒤부터 그 세션의 값이 적용되며 모델을 바꾼 직후 한 턴은 이전 모델로 셀 수 있다. 어느 것이 쓰였는지는 결과 메타데이터의 `model`과 `model_source`(`argument`·`environment`·`session`·`default`)에 나온다. 세는 방식(프로필)이 다른 모델로 바뀌거나 `fresh: true`로 대화를 압축했다고 알리면 본문 전달 이력을 새로 시작한다. 같은 프로필의 다른 표기(`…-5-5`와 `…-5-5[1m]`)나 같은 프로필을 쓰는 모델 사이에서는 이어 간다. [MCP 초기화](https://modelcontextprotocol.io/specification/2024-11-05/basic/lifecycle) · [MCP 도구 호출](https://modelcontextprotocol.io/specification/2024-11-05/server/tools)
2. **도구가 쓸 수 있는 몫을 계산한다.** `min(token_budget, max(0, remaining_context_tokens - reserved_tokens))`를 사용한다. 잔량을 생략하면 요청 예산(기본 8,000)을 쓴다. 모델의 광고 창 크기나 추론 강도 이름을 특정 토큰 수로 환산하지 않는다. 호스트가 답변, 사고 과정, 다음 도구 결과에 필요한 여유를 직접 반영할 수 있다.
3. **실제로 보낼 텍스트를 센다.** 공개 인코더 9종으로 얻은 밀도 계수를 이용해 ASCII 단어·숫자·공백·문장부호·한글·한자·가나·그 밖의 유니코드 스칼라를 한 번씩 읽는다. 현행 Codex GPT-6 계열과 Claude 두 세대, Gemini는 공급자가 공개한 영문 비율을 영문 구간에 적용한다. GPT-6의 실제 BPE 사전은 확인되지 않았고, 이 프로필의 한국어·코드에는 다국어 추정치를 쓴다. 미등록 모델은 전체 텍스트에 다국어 추정치를 사용한다. 호출자가 동일 종류의 도구 텍스트를 독립적으로 측정했다면 `token_scale`로 자기 배포를 보정할 수 있다. [OpenAI 영문 근사치](https://help.openai.com/en/articles/4936856-understanding-and-counting-tokens) · [Claude 토큰 단위](https://platform.claude.com/docs/en/about-claude/glossary) · [Gemini 토큰 단위](https://ai.google.dev/gemini-api/docs/tokens) · [고정 데이터와 추정 재현 코드](../Tests/Fixtures/TokenEstimator/calibrate.py)
4. **예산 안에 필요한 단위를 담는다.** 본문과 필수 구현을 먼저 배치한 뒤 남은 공간에 시그니처를 담는다. 헤더·중복 표식·누락 안내도 비용에 들어간다. 파일 목록만 요청해도 출력 텍스트에 같은 상한이 적용된다. 중복 표식이 원문보다 비싸면 원문을 보낸다. 독립적으로 확인한 잔여 예산이 0이면 프로젝트를 읽거나 인덱싱할 필요 없이 빈 결과와 상태를 반환한다.
5. **결과를 관측한다.** 도구 결과의 메타데이터는 어떤 추정기로 실제 반환 텍스트를 얼마나 크게 보았는지 기록한다. 필요한 구현이 누락된 호출은 절감량으로 적립하지 않는다. 정확한 청구액, 모델 응답의 정답률, 공급자 캐시 적중, 요약 후 모델이 실제로 보유한 지식은 이 측정 범위 밖이다. [사용 예와 응답 메타데이터](../README.md#모델별-컨텍스트-예산)

## Claude 4.7 이후 모델의 실측 배율 (2026-12-03)

Claude 4.7 이후는 공개 토크나이저가 없어 코드와 한국어에 다국어 추정치를 씁니다. 이 Mac의 Claude Code 세션 기록에서 API가 실제로 센 값과 비교했습니다. 한 응답이 ContextOS 도구 하나만 부르고 그 결과 바로 다음에 다음 응답이 온 경우만 골라, `다음 응답의 입력 토큰 − 이전 응답의 입력 토큰 − 이전 응답의 출력 토큰`을 그 결과가 차지한 토큰으로 봤습니다(`scripts/measure_agent_usage.py --calibration-out`).

| 표본 | 수 | API 계수 ÷ ContextOS 추정 |
|---|---:|---|
| ContextOS 결과, 추정 800토큰 이상 | 5 | 1.44, 1.49, 1.49, 1.66, 1.74 |
| ContextOS 결과 전체 (opus-4-8, opus-5, opus-5-5, sonnet-5, fable-5-2) | 18 | 중앙값 1.63, 최소 1.44 |
| 같은 모델의 기본 `Read` 결과 3,000자 이상 | 161 | 토큰당 2.33자(사분위 2.20~2.51). 추정기는 코드에 약 3.5자를 가정 |

- 작은 결과의 비율이 더 높은 것은 호출마다 붙는 포장(결과 60자 이하 770건의 중앙값 24토큰)이 섞이기 때문입니다.
- 이전 응답에 사고 과정이 있으면 그 토큰이 다음 입력에 다 실리지 않아 이 방법은 결과를 **적게** 셉니다. 따라서 실제 배율은 위 값 이상입니다.
- 그래서 `model`이 이 세대로 확인된 호출에는 기본 배율 **1.4**를 곱합니다. 모든 측정값보다 낮아서, 예산을 절반 가까이 넘기던 것이 몇 % 넘는 정도로 줄고 덜 보내는 일은 표본 안에서 없습니다. 호출자가 `token_scale`을 주면 그 값이 대신 쓰입니다. 응답 메타데이터의 `token_scale`과 `unscaled_tokens`에 그대로 드러납니다.
- 한 사람의 Mac, 한 호스트(Claude Code), 코드와 한국어가 섞인 결과로 잰 값입니다. 다른 호스트나 내용에서는 다를 수 있습니다. `model`을 넘기지 않은 호출은 Claude Code라면 훅이 남긴 세션 모델로 같은 배율을 적용하고, 그 밖에는 어느 모델인지 알 수 없어 그대로 둡니다. 목록에 없는 새 Claude ID도 `claude-<계열>-<5 이상>[-<부 버전>]` 꼴이면 같은 프로필로 봅니다.

## 추정 오차 검증

추정 계수를 맞추는 데 사용한 파일과 검증 파일을 분리했다. 이전 방식은 Swift의 화면 글자 수를 4로 나눠 올림했고, 새 방식은 같은 텍스트를 프로필별로 계산했다. 아래 오차율은 각 입력에서 발생한 절대 오차를 모두 더해 공개 인코더의 총 토큰 수로 나눈 값이다. 비공개 모델은 이 표본에 포함되지 않는다. [검증 입력과 고정 리비전](../Tests/Fixtures/TokenEstimator/calibrate.py) · [Swift 회귀 검사](../Tests/ContextOSCoreTests/ModelTokenEstimatorTests.swift)

| 학습에 쓰지 않은 입력 | 비교 인코더 | 기준 토큰 합계 | 이전 절대 오차율 | 새 절대 오차율 |
| --- | ---: | ---: | ---: | ---: |
| 다국어·코드 문자열 12개 | 9 | 2,938 | 44.8% | 16.5% |
| 소스 파일 전체 4개 | 9 | 87,389 | 9.2% | 1.7% |

## 실제 MCP 전달 예산과 본문 보존 측정

macOS에서 이전 디버그 MCP와 새 디버그 MCP를 같은 stdio 호출로 비교했다. `read_optimized`가 반환한 제목·생략 안내를 포함한 텍스트 전체를 GPT-4o용 공개 o200k_base와 Qwen3-Coder-Next의 고정 tokenizer로 다시 셌다. 두 모델의 각 실행에 같은 예산을 지정했고, 새 바이너리에는 모델 ID도 전달했다. 실제 API 호출·청구, MCP JSON 봉투, 대화 이력과 숨은 사고 토큰은 측정 범위 밖이다.

고정 입력은 영문·한국어·ZWJ 이모지·Swift 표현을 담은 Swift 프로젝트 4종, 여러 줄 JSON, 영문 Markdown이다. Swift에서는 호출자와 해당 호출자가 사용하는 구현의 본문 표식을 각각 확인했다. 문서에서는 첫 번째·마지막 표식을 검사했다. 기본 측정은 매번 새 프로젝트에 128·384·1024 예산을 주고, 3회 강제 재전송과 일반 호출 2회를 이어 실행했다. 별도 경계 실험은 미리 인덱싱한 프로젝트에서 32~1024를 32씩 늘리며 384회 읽었다. 두 실험 모두 같은 입력과 순서를 사용했다.

| 경계 실험 | 건수 | 실측 예산 초과 이전 → 이후 | 예산 안에서 두 표식 보존 이전 → 이후 | 평균 미사용 토큰 이전 → 이후 |
| --- | ---: | ---: | ---: | ---: |
| 영문 Swift | 64 | 3 → 0 | 60 → 60 | 451.9 → 452.3 |
| 한국어 Swift | 64 | 3 → 0 | 60 → 58 | 445.3 → 446.2 |
| 이모지 Swift | 64 | 5 → 0 | 58 → 58 | 424.6 → 425.9 |
| Swift 표현 | 64 | 3 → 0 | 60 → 60 | 446.2 → 446.7 |
| JSON | 64 | 14 → 3 | 14 → 14 | 192.8 → 286.0 |
| 영문 Markdown | 64 | 2 → 0 | 32 → 35 | 284.5 → 265.8 |
| 전체 | 384 | 30 → 3 | 284 → 285 | 374.2 → 387.1 |

누적 초과량은 1,189 → 48토큰, 단일 요청 최대 초과는 196 → 38토큰이었다. 전체 전달 여부만 보면 두 표식이 남은 경우는 298 → 288건이다. 필요한 본문을 다 보낸 뒤 남은 공간도 미사용량에 포함된다. 한국어 Swift에서 예산 96의 두 경우는 실제 84·86토큰인 본문을 새 추정기가 생략했다. 잔여 초과 3건은 모두 요청한 JSON 원문과 파일 제목만 반환했고, 별도 대조로 전체 파일 일치를 확인했다. o200k_base에서 736·768 예산에 실제 774토큰, Qwen에서 832 예산에 실제 836토큰이었다.

기본 36개 조합에서 예산 초과는 0 → 0건, 두 표식 보존은 28 → 28건이었다. 첫 호출 중앙값은 99.0 → 99.9ms, 강제 재전송 중앙값은 93.7 → 92.0ms였다. 네트워크를 차단한 한 머신의 디버그 빌드 시간이다. 강제 재전송 뒤 첫 일반 조회의 전체 텍스트는 합계 4,960 → 862토큰, 그 뒤 두 번째 일반 조회는 862 → 862토큰이었다.

재현 도구는 `scripts/benchmark_model_delivery.py`다. 기본 실행과 `--sweep` 실행이 각각 JSON을 저장한다. 선택 의존성은 `tiktoken==0.14.0`, `tokenizers==0.23.3`이며, Qwen 어휘 파일의 SHA-256을 확인한다. 계수는 이 비교 결과로 조정하지 않았다.

아래에서 BASE와 NEW는 비교할 두 MCP 실행 파일의 절대경로다. 출력에는 반환된 소스 본문을 저장하지 않는다.

```sh
python3 -m venv /tmp/contextos-delivery-env
/tmp/contextos-delivery-env/bin/python -m pip install tiktoken==0.14.0 tokenizers==0.23.3
curl -fsSL https://huggingface.co/Qwen/Qwen3-Coder-Next/resolve/a7fbcb5c0e12d62a448eaa0e260346bf5dcc0feb/tokenizer.json -o /tmp/contextos-qwen-tokenizer.json
for build in baseline candidate; do
  if [ "$build" = baseline ]; then binary="$BASE"; else binary="$NEW"; fi
  for mode in grid sweep; do
    if [ "$mode" = sweep ]; then set -- --sweep; else set --; fi
    /tmp/contextos-delivery-env/bin/python scripts/benchmark_model_delivery.py "$@" --binary "$binary" --qwen-tokenizer /tmp/contextos-qwen-tokenizer.json --output "/tmp/delivery-$build-$mode.json"
  done
done
```
