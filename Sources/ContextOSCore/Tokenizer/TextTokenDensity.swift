import Foundation

extension TokenCountingProfile {
    /// Hundredths of one ordinary-text token, in Feature declaration order.
    /// Reproduce with Tests/Fixtures/TokenEstimator/calibrate.py. The generic
    /// row uses column medians across the nine measured public encodings.
    private var weights: [Int] {
        switch self {
        case .o200k: return [10, 18, 36, 43, 129, 57, 60, 52, 75, 21, 189, 209]
        case .cl100k: return [10, 2, 36, 56, 136, 57, 97, 69, 117, 35, 222, 283]
        case .qwenCoder: return [11, 2, 103, 54, 133, 54, 68, 56, 76, 26, 100, 143]
        case .qwen38: return [10, 4, 101, 55, 169, 59, 47, 38, 36, 21, 203, 285]
        case .deepSeek: return [14, 2, 35, 34, 147, 64, 74, 43, 65, 29, 188, 195]
        case .glm47: return [10, 2, 66, 56, 135, 54, 83, 45, 73, 22, 217, 269]
        case .glm53: return [10, 2, 66, 57, 134, 54, 83, 49, 75, 22, 169, 176]
        case .devstral: return [11, 25, 103, 28, 134, 59, 64, 83, 58, 25, 268, 369]
        case .kimi: return [10, 15, 36, 46, 127, 55, 87, 41, 77, 38, 208, 249]
        case .multilingual, .earlyClaude, .modernClaude, .gemini, .openAIEnglish:
            return [10, 2, 66, 54, 134, 57, 74, 49, 75, 25, 203, 249]
        }
    }

    /// Planning has only the indexed UTF-8 byte length. Ratios are measured on
    /// the pinned training sources and README. The actual returned text always
    /// uses the scalar features above.
    func planningBytesPerToken(for language: Language) -> Double {
        let ratio: (code: Double, prose: Double)
        switch self {
        case .o200k: ratio = (4.48, 3.95)
        case .cl100k: ratio = (4.47, 2.90)
        case .qwenCoder: ratio = (4.46, 3.56)
        case .qwen38: ratio = (4.21, 4.13)
        case .deepSeek: ratio = (4.21, 3.49)
        case .glm47, .glm53: ratio = (4.48, 3.23)
        case .devstral: ratio = (4.26, 3.85)
        case .kimi: ratio = (4.47, 3.25)
        case .multilingual, .earlyClaude, .modernClaude, .gemini, .openAIEnglish: ratio = (4.47, 3.49)
        }
        return language.isCode ? ratio.code : ratio.prose
    }

    private enum Feature: Int {
        case letter, wordStart, digit, space, newline, punctuation
        case hangul, han, kana, twoByte, threeByte, supplementary
    }

    func estimatedTextTokens(_ text: String) -> Double {
        let density = weights
        let englishRatio = englishCharactersPerToken
        var english = EnglishRun()
        var englishCorrection = 0.0
        var total = 0
        var previous: UInt32 = 0
        var spaces = 0

        for scalar in text.unicodeScalars {
            let value = scalar.value
            let feature: Feature
            var extra = 0
            switch value {
            case 65...90, 97...122:
                feature = .letter
                if !(65...90).contains(previous) && !(97...122).contains(previous)
                    || (97...122).contains(previous) && value <= 90 {
                    extra = density[Feature.wordStart.rawValue]
                }
            case 48...57: feature = .digit
            case 32, 9:
                feature = .space
                spaces = previous == 32 || previous == 9 ? spaces + 1 : 1
                if spaces % 8 != 1 { extra = -density[Feature.space.rawValue] }
            case 10, 13: feature = .newline
            case 0..<128: feature = .punctuation
            case 0xac00...0xd7a3: feature = .hangul
            case 0x3400...0x4dbf, 0x4e00...0x9fff: feature = .han
            case 0x3040...0x30ff: feature = .kana
            case 0...0x7ff: feature = .twoByte
            case 0...0xffff: feature = .threeByte
            default: feature = .supplementary
            }
            let units = density[feature.rawValue] + extra
            total += units
            if let englishRatio {
                if feature == .letter || (value == 32 && previous != 32) {
                    english.include(value, units: units)
                } else {
                    englishCorrection += english.finish(ratio: englishRatio)
                }
            }
            previous = value
        }
        if let englishRatio { englishCorrection += english.finish(ratio: englishRatio) }
        return Double(total) / 100 + englishCorrection
    }
}

/// Count public prose ratios only within runs of three or more space-separated
/// ASCII words. A code identifier, multi-space indentation, or a Hangul string
/// still contributes its measured features when it occurs in the same message.
private struct EnglishRun {
    var length = 0
    var units = 0
    var words = 0
    var inWord = false
    var mixedCaseIdentifier = false

    mutating func include(_ value: UInt32, units: Int) {
        length += 1
        self.units += units
        if value == 32 {
            inWord = false
        } else {
            if !inWord { words += 1 }
            if inWord && value <= 90 { mixedCaseIdentifier = true }
            inWord = true
        }
    }

    mutating func finish(ratio: Double) -> Double {
        let correction = words >= 3 && !mixedCaseIdentifier
            ? Double(length) / ratio - Double(units) / 100
            : 0
        self = EnglishRun()
        return correction
    }
}
