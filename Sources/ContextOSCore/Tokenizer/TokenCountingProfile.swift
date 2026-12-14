import Foundation

/// A local ordinary-text estimation method. No provider request, chat template,
/// billing rule, or host-selected model is inferred from an MCP client name.
public enum TokenCountingProfile: String, Sendable, CaseIterable {
    case multilingual
    case openAIEnglish = "openai-english"
    case o200k = "o200k_base"
    case cl100k = "cl100k_base"
    case qwenCoder = "qwen-coder"
    case qwen38 = "qwen-3.8"
    case deepSeek = "deepseek-v3.2-v4"
    case glm47 = "glm-4.7"
    case glm53 = "glm-5.3"
    case devstral = "devstral-small-2"
    case kimi = "kimi-k3"
    case earlyClaude = "claude-early-english"
    case modernClaude = "claude-modern-english"
    case gemini = "gemini-english"

    public static func resolve(model: String?) -> Self {
        guard var id = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !id.isEmpty else { return .multilingual }
        // Hosted namespaces can shadow public model IDs. Only remove known owners
        // when the remaining model belongs to that owner.
        if let slash = id.firstIndex(of: "/") {
            let owner = String(id[..<slash])
            let shortID = String(id[id.index(after: slash)...])
            let prefixes: [String: [String]] = [
                "openai": ["gpt-", "chatgpt-", "o1", "o3", "o4-"],
                "anthropic": ["claude-"], "google": ["gemini-"],
                "qwen": ["qwen"], "deepseek-ai": ["deepseek-"], "deepseek": ["deepseek-"],
                "zai-org": ["glm-"], "z-ai": ["glm-"], "mistralai": ["devstral-"],
                "moonshotai": ["kimi-"],
            ]
            guard prefixes[owner]?.contains(where: shortID.hasPrefix) == true else { return .multilingual }
            id = shortID
        }
        // Standard cross-region Bedrock model IDs optionally carry a regional
        // inference prefix and the Bedrock revision, e.g. us.anthropic.…-v1:0.
        let bedrockPrefixes = ["anthropic.", "global.anthropic.", "us.anthropic.", "eu.anthropic.", "apac.anthropic."]
        if let prefix = bedrockPrefixes.first(where: id.hasPrefix) {
            id.removeFirst(prefix.count)
            guard id.hasPrefix("claude-") else { return .multilingual }
            id = id.replacingOccurrences(of: #"-v[0-9]+:[0-9]+$"#, with: "", options: .regularExpression)
        }
        if id.hasSuffix("[1m]") { id.removeLast(4) }
        // Anthropic supports datestamps and OpenAI supports ISO dates. Strip only
        // the trailing snapshot identifier; a numeric model generation is retained.
        id = id.replacingOccurrences(of: #"[-@](?:[0-9]{8}|[0-9]{4}-[0-9]{2}-[0-9]{2})$"#,
                                     with: "", options: .regularExpression)
        switch id {
        case "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-6.1-terra", "gpt-6.1-sol",
             "gpt-6.2-astra", "gpt-6.2-sol":
            // Upstream tiktoken has no public encoding mapping for these IDs.
            return .openAIEnglish
        case "gpt-4", "gpt-4-turbo", "gpt-4-turbo-preview", "gpt-4-32k",
             "gpt-4-0613", "gpt-4-0314", "gpt-4-1106-preview", "gpt-4-0125-preview",
             "gpt-3.5", "gpt-3.5-turbo", "gpt-3.5-turbo-0125", "gpt-3.5-turbo-1106", "gpt-35-turbo":
            return .cl100k
        case "gpt-4o", "gpt-4o-mini", "chatgpt-4o-latest", "gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano",
             "gpt-4.5-preview", "o1", "o1-mini", "o1-preview", "o1-pro", "o3", "o3-pro", "o3-mini", "o4-mini",
             "gpt-oss-20b", "gpt-oss-120b":
            // Harmony shares o200k ordinary mergeable ranks. Its framing is host-owned.
            return .o200k
        case "claude-3-opus", "claude-3-sonnet", "claude-3-haiku", "claude-3-5-sonnet", "claude-3-5-haiku",
             "claude-3-7-sonnet", "claude-opus-4", "claude-opus-4-1", "claude-opus-4-5", "claude-opus-4-6",
             "claude-sonnet-4", "claude-sonnet-4-5", "claude-sonnet-4-6", "claude-haiku-4-5":
            return .earlyClaude
        case "claude-opus-4-7", "claude-opus-4-8", "claude-opus-5", "claude-opus-5-5",
             "claude-sonnet-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-mythos-preview",
             "claude-mythos-5", "claude-mythos-5-1", "claude-mythos-5-2",
             "claude-fable-5", "claude-fable-5-1", "claude-fable-5-2":
            return .modernClaude
        case "qwen2.5-coder-7b-instruct", "qwen3-coder-30b-a3b-instruct",
             "qwen3-coder-480b-a35b-instruct", "qwen3-coder-next":
            return .qwenCoder
        case "qwen3.8-27b":
            return .qwen38
        case "deepseek-v3.2", "deepseek-v4-pro", "deepseek-v4-flash", "deepseek-v4.1-flash",
             "deepseek-v4.1-flash-1017", "deepseek-v4-pro-0813":
            return .deepSeek
        case "glm-4.7":
            return .glm47
        case "glm-5.3":
            return .glm53
        case "devstral-small-2-24b-instruct-2512", "devstral-small-2512",
             "devstral-2-123b-instruct-2512", "devstral-2512":
            return .devstral
        case "kimi-k2-instruct-0905", "kimi-k2.5", "kimi-k3":
            return .kimi
        default:
            // Restrict generational matching to the upstream tiktoken GPT-5 mapping.
            if id.range(of: #"^gpt-5(?:\.[1-6])?(?:-(?:codex(?:-max|-mini|-spark)?|pro|mini|nano|chat-latest|sol|terra|luna))?$"#,
                        options: .regularExpression) != nil { return .o200k }
            if id.range(of: #"^gemini-[0-9]"#, options: .regularExpression) != nil { return .gemini }
            // A hook reports the real ID, which can be newer than the list
            // above. Every listed Claude from 4.7 on counts the modern way, so
            // an unlisted family-generation[-minor] ID of generation 5 or later
            // does too. Generation 4 and earlier, where both ways exist, and
            // any other shape stay unrecognized.
            if id.range(of: #"^claude-(?:opus|sonnet|haiku|fable|mythos)-(?:[5-9]|[1-9][0-9])(?:-[0-9]{1,2})?$"#,
                        options: .regularExpression) != nil { return .modernClaude }
            return .multilingual
        }
    }

    /// What the provider counted for delivered tool text, divided by this
    /// profile's unscaled estimate, where that has been measured.
    ///
    /// There is no public tokenizer for Claude 4.7 and later, so source code
    /// falls back to the generic densities. On this Mac's own Claude Code
    /// sessions (2026-12-03) the API counted 1.44 to 1.74 times the estimate for
    /// the five ContextOS results above 800 tokens (18 results in all, median
    /// 1.63 with per-call framing included), and built-in file reads on the
    /// same models averaged 2.3 characters per token (161 results) against the
    /// roughly 3.5 the generic densities assume for code. 1.4 is below every
    /// measured ratio, so a budget is exceeded by a few percent at most instead
    /// of by half. A caller that passes its own `token_scale` replaces it.
    public var measuredToolTextScale: Double {
        self == .modernClaude ? 1.4 : 1
    }

    /// Published English prose ratios. Mixed source and non-Latin text use
    /// multilingual densities outside eligible English spans.
    var englishCharactersPerToken: Double? {
        switch self {
        case .earlyClaude: return 3.5
        case .modernClaude: return 3.5 / 1.3
        case .gemini, .openAIEnglish: return 4
        default: return nil
        }
    }
}
