import Foundation
import Testing
@testable import ContextOSCore

@Suite struct ModelTokenEstimatorTests {
    @Test func modelIdentityAndNamespaces() {
        let examples: [(String?, TokenCountingProfile)] = [
            ("openai/gpt-5.3-codex", .o200k), ("gpt-4o-2024-08-06", .o200k),
            ("gpt-4", .cl100k), ("gpt-4-turbo-2024-04-09", .cl100k),
            ("claude-sonnet-4-5-20250929", .earlyClaude), ("anthropic/claude-opus-4-8[1m]", .modernClaude),
            ("claude-mythos-5-2", .modernClaude), ("claude-fable-5-2", .modernClaude), ("gemini-3.1-pro-preview", .gemini),
            ("Qwen/Qwen3-Coder-Next", .qwenCoder), ("Qwen/Qwen3.8-27B", .qwen38),
            ("deepseek-flash", .multilingual), ("DeepSeek-V4.1-Flash", .deepSeek), ("zai-org/GLM-5.3", .glm53),
            ("moonshotai/Kimi-K3", .kimi), ("mistralai/Devstral-Small-2-24B-Instruct-2512", .devstral),
            ("openai/claude-opus-4-8", .multilingual), ("other/Qwen3-Coder-Next", .multilingual),
            ("us.anthropic.claude-sonnet-4-5-20250929-v1:0", .earlyClaude),
            ("global.anthropic.claude-fable-5-2", .modernClaude), ("gpt-5-future-model", .multilingual),
            ("gpt-6.2-sol", .openAIEnglish), ("gpt-6.1-terra", .openAIEnglish), ("gpt-6.3-sol", .multilingual), ("opus", .multilingual), ("Codex", .multilingual),
            ("Cursor", .multilingual), ("unknown-future-v7", .multilingual), (nil, .multilingual),
        ]
        for (model, expected) in examples {
            #expect(TokenCountingProfile.resolve(model: model) == expected)
        }
    }

    @Test func publicProseGuidesApplyInsideMixedText() {
        let english = "Read only the code required for the current change"
        let korean = "안녕하세요👩🏾‍💻"
        for (profile, ratio) in [(TokenCountingProfile.earlyClaude, 3.5), (.modernClaude, 3.5 / 1.3), (.gemini, 4), (.openAIEnglish, 4)] {
            let estimator = TokenEstimator(profile: profile)
            #expect(estimator.estimate(text: english) == Int(ceil(Double(english.count) / ratio)))
            #expect(estimator.estimate(text: korean) == TokenEstimator(profile: .multilingual).estimate(text: korean))
        }
        let mixed = korean + "\n// " + english
        #expect(TokenEstimator(profile: .modernClaude).estimate(text: mixed) > TokenEstimator(profile: .earlyClaude).estimate(text: mixed))
    }

    @Test func onlyCurrentClaudeModelsCarryAMeasuredToolTextScale() {
        #expect(TokenCountingProfile.modernClaude.measuredToolTextScale == 1.4)
        for profile in TokenCountingProfile.allCases where profile != .modernClaude {
            #expect(profile.measuredToolTextScale == 1)
        }
        #expect(TokenCountingProfile.resolve(model: "claude-fable-5-2").measuredToolTextScale == 1.4)
        #expect(TokenCountingProfile.resolve(model: "anthropic/claude-opus-4-8[1m]").measuredToolTextScale == 1.4)
        #expect(TokenCountingProfile.resolve(model: "claude-sonnet-4-6").measuredToolTextScale == 1)
        #expect(TokenCountingProfile.resolve(model: nil).measuredToolTextScale == 1)
        // The profile itself still estimates unscaled; the scale is the caller's to apply.
        let text: String = "func loginUser() -> Bool { return true }"
        let unscaled: Int = TokenEstimator(profile: .modernClaude).estimate(text: text)
        let scaled: Int = TokenEstimator(profile: .modernClaude, scale: TokenCountingProfile.modernClaude.measuredToolTextScale).estimate(text: text)
        #expect(scaled > unscaled)
        #expect(scaled <= Int((Double(unscaled) * 1.4).rounded(.up)) + 1)
    }

    @Test func scalingIsAppliedOnceAndSaturates() {
        let text = "compactMap(\\.fileID)"
        let estimator = TokenEstimator(profile: .o200k, scale: 2)
        let unrounded = TokenCountingProfile.o200k.estimatedTextTokens(text)
        #expect(estimator.estimate(text: text) == Int(ceil(unrounded * 2)))
        #expect(estimator.estimate(characterCount: 360, language: .swift) == 200)
        #expect(estimator.estimate(byteCount: 448, language: .swift) == 200)
        #expect(TokenEstimator(profile: .cl100k).estimate(byteCount: 290, language: .unknown) == 100)
        #expect(TokenEstimator(profile: .glm53, scale: .infinity).scale == 1)
        #expect(TokenEstimator(profile: .glm53, scale: -1).scale == 1)
        let oversized = TokenEstimator(profile: .multilingual, scale: .greatestFiniteMagnitude)
        #expect(oversized.estimate(text: "123456789") == Int.max)
        #expect(oversized.estimate(text: "") == 0)
        #expect(oversized.estimate(characterCount: Int.max, language: .unknown) == Int.max)
        #expect(TokenEstimator(charsPerTokenCode: 2).estimate(characterCount: 24, language: .swift) == 12)
    }

    @Test func heldOutTokenizerCounts() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/TokenEstimator")
        let texts = try JSONDecoder().decode([String].self, from: Data(contentsOf: directory.appendingPathComponent("held-out.json")))
        let counts = try JSONDecoder().decode([String: [Int]].self, from: Data(contentsOf: directory.appendingPathComponent("reference-counts.json")))
        #expect(counts.count == 9)
        for (name, observed) in counts {
            let profile = try #require(TokenCountingProfile(rawValue: name))
            let estimator = TokenEstimator(profile: profile)
            #expect(observed.count == texts.count)
            var legacyError = 0
            var profileError = 0
            for (text, actual) in zip(texts, observed) {
                legacyError += abs(actual - TokenEstimator().estimate(text: text))
                profileError += abs(actual - estimator.estimate(text: text))
            }
            #expect(profileError * 2 < legacyError, "Held-out absolute error for \(name)")
        }
        let emoji = "👨‍👩‍👧‍👦"
        #expect(emoji.count == 1)
        #expect(TokenEstimator(profile: .multilingual).estimate(text: emoji) > 5)
    }
}
