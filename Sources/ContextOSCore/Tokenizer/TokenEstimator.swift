import Foundation

/// Local, **approximate** token counter.
///
/// Text profiles use measurements from public tokenizers and disclosed English
/// prose ratios. The original character-count initializer is retained for callers
/// that supply custom divisors or consume historical estimates.
public struct TokenEstimator: Sendable {
    public let profile: TokenCountingProfile?
    public let scale: Double

    /// Average characters per token for source code.
    public var charsPerTokenCode: Double
    /// Average characters per token for prose / markup.
    public var charsPerTokenProse: Double

    public init(charsPerTokenCode: Double = 3.6, charsPerTokenProse: Double = 4.0) {
        profile = nil
        scale = 1
        self.charsPerTokenCode = charsPerTokenCode
        self.charsPerTokenProse = charsPerTokenProse
    }

    public init(profile: TokenCountingProfile, scale: Double = 1) {
        self.profile = profile
        self.scale = scale.isFinite && scale > 0 ? scale : 1
        charsPerTokenCode = 3.6
        charsPerTokenProse = 4
    }

    private func roundedEstimate(_ count: Double) -> Int {
        let scaled = (count * scale).rounded(.up)
        guard scaled.isFinite, scaled < Double(Int.max) else { return Int.max }
        return max(1, Int(scaled))
    }

    private func divisor(for language: Language) -> Double {
        language.isCode ? charsPerTokenCode : charsPerTokenProse
    }

    /// Estimate tokens from full text.
    public func estimate(text: String, language: Language = .unknown) -> Int {
        guard !text.isEmpty else { return 0 }
        if let profile { return roundedEstimate(profile.estimatedTextTokens(text)) }
        return estimate(characterCount: text.count, language: language)
    }

    /// Estimate from a character count. Planning may use indexed byte sizes as
    /// a rough proxy; delivery accounting must count the actual text on both sides.
    public func estimate(characterCount: Int, language: Language) -> Int {
        guard characterCount > 0 else { return 0 }
        let density = divisor(for: language)
        return roundedEstimate(Double(characterCount) / (density.isFinite && density > 0 ? density : 4))
    }

    /// A planning estimate when only the indexed byte length is available.
    public func estimate(byteCount: Int, language: Language) -> Int {
        guard byteCount > 0 else { return 0 }
        guard let profile else { return estimate(characterCount: byteCount, language: language) }
        return roundedEstimate(Double(byteCount) / profile.planningBytesPerToken(for: language))
    }

    /// Abbreviated count with K/M/B suffixes, e.g. `97.6M`.
    public static func abbrev(_ tokens: Int) -> String {
        let t = Double(tokens)
        if t >= 1_000_000_000 { return String(format: "%.1fB", t / 1_000_000_000) }
        if t >= 1_000_000 { return String(format: "%.1fM", t / 1_000_000) }
        if t >= 1_000 { return String(format: "%.1fK", t / 1_000) }
        return "\(tokens)"
    }

    /// Human display for an **estimate**, e.g. `~11.2K`. The `~` signals it is
    /// approximate (used for ContextOS's own token estimates).
    public static func humanReadable(_ tokens: Int) -> String {
        "~" + abbrev(tokens)
    }

    /// Korean-style count using 만/억 units, e.g. `1.2억`, `3.4만`, `8500`.
    public static func korean(_ tokens: Int) -> String {
        func unit(_ v: Double, _ suffix: String) -> String {
            let r = (v * 10).rounded() / 10
            let s = r.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f", r) : String(format: "%.1f", r)
            return s + suffix
        }
        let n = Double(tokens)
        if n >= 100_000_000 { return unit(n / 100_000_000, "억") }
        if n >= 10_000 { return unit(n / 10_000, "만") }
        return tokens.formatted(.number.grouping(.automatic))     // 5,670
    }
}
