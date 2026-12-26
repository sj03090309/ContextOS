#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
import Foundation
import ContextOSCore

/// These limits describe one tool call. The host owns message framing, other
/// tools, prior turns, reasoning and the effective window of its deployment.
struct MCPContextRequest {
    let model: String?
    let source: SessionModel.Source
    let profile: TokenCountingProfile
    let estimator: TokenEstimator
    let budget: Int

    init(model: String?, source: SessionModel.Source, limit: Int?, remaining: Int?, reserved: Int?, scale: Double?) {
        self.model = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.source = source
        profile = .resolve(model: self.model)
        estimator = TokenEstimator(profile: profile, scale: scale.map { min($0, Self.maximumScale) } ?? profile.measuredToolTextScale)
        let limit = max(0, limit ?? 8000)
        if let remaining {
            budget = min(limit, max(0, remaining - (reserved ?? 0)))
        } else {
            budget = limit
        }
    }

    func result(_ text: String, status: String, estimatedTokens: Int? = nil) -> [String: Any] {
        // Some hosts only expose content to the model. Keep a short, visible
        // status when the normal explanation or even a file heading cannot fit.
        var body = text
        if body.isEmpty && budget > 0 {
            let fallback = status == "incomplete" ? "Incomplete" : status == "no_matches" ? "No matches" : ""
            if estimator.estimate(text: fallback) <= budget { body = fallback }
        }
        let count = body == text ? (estimatedTokens ?? estimator.estimate(text: body)) : estimator.estimate(text: body)
        let unscaled = estimator.scale == 1 ? count : TokenEstimator(profile: profile).estimate(text: body)
        var meta: [String: Any] = [
            "profile": profile.rawValue, "budget": budget, "estimated_tokens": count,
            "unscaled_tokens": unscaled, "token_scale": estimator.scale, "status": status,
            "model_source": source.rawValue
        ]
        // Which model the profile was chosen for, and who named it.
        if let model, !model.isEmpty { meta["model"] = model }
        return [
            "content": [["type": "text", "text": body]], "isError": false,
            "_meta": ["sj03090309.github.io/contextos": meta]
        ]
    }

    func noMatches() -> [String: Any] {
        let message = "No relevant files found."
        return result(estimator.estimate(text: message) <= budget ? message : "", status: "no_matches")
    }

    func plan(_ selection: ContextSelection) -> String {
        var out = ""
        @discardableResult
        func append(_ line: String) -> Bool {
            let next = out.isEmpty ? line : out + "\n" + line
            guard estimator.estimate(text: next) <= budget else { return false }
            out = next
            return true
        }

        if !selection.omissions.isEmpty { append("Required code incomplete:") }
        for file in selection.included {
            let path = "  - \(file.path)"
            let detail = "\(path)  (\(TokenEstimator.humanReadable(file.estimatedTokens)))  — \(file.reasons.first ?? "")"
            if !append(detail) && !append(path) { break }
        }
        for omission in selection.omissions {
            // A single list of dependent symbols can exceed the entire window.
            if !append(omission) { break }
        }
        if !selection.excluded.isEmpty {
            let overBudget = selection.excluded.contains { $0.estimatedTokens > budget - selection.estimatedTokens }
            append((overBudget ? "Additional ranked files outside this delivery budget: " : "Additional ranked files not included: ") +
                selection.excluded.prefix(8).map(\.path).joined(separator: ", "))
        }
        append("Context Score: \(selection.contextScore)/100  |  Budget: ~\(budget)  |  Estimated delivery: ~\(selection.estimatedTokens)")
        if let guidance = ContextOptimizer.scoreGuidance(included: selection.included, excluded: selection.excluded) { append(guidance) }
        return out
    }

    /// The continuation line of a delivery. Small budgets carry none: their
    /// bodies are cheap to resend and the line would crowd out code.
    func receiptLine(_ receipt: String) -> String {
        guard budget >= Self.receiptMinimumBudget else { return "" }
        return "\n// receipt: \(receipt) — pass it as receipt on this conversation's next read_optimized to skip bodies you already have\n"
    }

    static let receiptMinimumBudget = 1000
    /// No tokenizer counts text a thousand times over; past it the counts
    /// written to the usage record no longer mean anything.
    static let maximumScale = 1_000.0
}
#endif
