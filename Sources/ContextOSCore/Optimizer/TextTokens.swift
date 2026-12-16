import Foundation

/// Turns free text and identifiers into comparable lowercased subword tokens.
///
/// This is what lets `"로그인 수정"` / `"fix login"` match `LoginService`,
/// `login_service.py`, and `auth/login.swift` — camelCase, snake_case, and path
/// separators are all normalized to the same subword set.
enum TextTokens {
    // The extension is ASCII, so a Korean particle written against the name
    // (`models.py를`, `README.md에서`) stays outside the reference.
    private static let fileReferencePattern = try? NSRegularExpression(pattern: #"[\p{L}\p{N}_./-]+\.[A-Za-z0-9_+-]+"#)

    /// Common words that carry no selection signal (EN + a few KO imperatives).
    static let stopwords: Set<String> = [
        "the", "a", "an", "to", "of", "in", "on", "for", "and", "or", "is",
        "fix", "update", "change", "add", "remove", "make", "please", "code",
        "file", "files", "function", "method", "class", "this", "that", "with",
        "it", "its", "them", "they", "me", "my", "you", "your", "we", "our",
        "수정", "변경", "추가", "삭제", "고쳐", "고쳐줘", "해줘", "관련", "기능"
    ]

    /// Extract meaningful query terms (deduped, stopwords removed, length ≥ 2).
    static func queryTerms(_ text: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for token in subwords(of: text) where token.count >= 2 && !stopwords.contains(token) {
            if seen.insert(token).inserted { result.append(token) }
        }
        return result
    }

    /// Keep explicit file references intact instead of letting extensions such
    /// as `swift` match every source file. Also accepts quoted relative paths.
    static func fileReferences(in text: String) -> [String] {
        fileReferenceRanges(in: text).map { String(text[$0]) }
    }

    /// Longer stretches are not searched: no path written in a prompt is that
    /// long (`PATH_MAX` is 1024), and the pattern backtracks over a stretch
    /// with no extension in time that grows with its length squared — a
    /// 40,000-character paste once held the prompt hook for tens of seconds.
    static let maximumReferenceStretch = 512

    /// The stretches a reference can lie in: runs of letters, numbers, marks
    /// and `_./+-` (a superset of the pattern's characters, so no match is
    /// split) that contain a "." and are not too long. As UTF-16 ranges.
    private static func referenceStretches(in text: String) -> [NSRange] {
        var stretches: [NSRange] = []
        var start = 0, offset = 0, hasDot = false
        func close() {
            let length = offset - start
            if hasDot, length > 0, length <= maximumReferenceStretch { stretches.append(NSRange(location: start, length: length)) }
        }
        for scalar in text.unicodeScalars {
            let inside: Bool
            switch scalar {
            case "_", ".", "/", "+", "-": inside = true
            default:
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark:
                    inside = true
                default: inside = false
                }
            }
            if inside {
                if scalar == "." { hasDot = true }
            } else {
                close()
                start = offset + scalar.utf16.count
                hasDot = false
            }
            offset += scalar.utf16.count
        }
        close()
        return stretches
    }

    private static func fileReferenceRanges(in text: String) -> [Range<String.Index>] {
        guard let regex = fileReferencePattern else { return [] }
        return referenceStretches(in: text).flatMap { regex.matches(in: text, range: $0) }.compactMap {
            guard let range = Range($0.range, in: text) else { return nil }
            let reference = String(text[range])
            let ext = (reference as NSString).pathExtension.lowercased()
            // Dotted symbol names (e.g. SessionMemory.isUnchanged) aren't file
            // paths. Keep those terms available to ordinary symbol matching.
            guard reference.contains("/") || Language.detect(fromExtension: ext) != .unknown
                    || ["md", "txt", "json", "yaml", "yml", "toml", "xml", "html", "css", "sql", "sh"].contains(ext)
            else { return nil }
            return range
        }
    }

    /// The text with each file reference blanked, along with a Hangul particle
    /// written against it: the `에서` of `models.py에서` is not a query term.
    static func withoutFileReferences(_ text: String) -> String {
        var result = "", position = text.startIndex
        // A reference can begin inside the particle skipped after the one
        // before it (`a.c++을b.cpp로`: the second match starts at `을`). That
        // one is left in the text; a range from `position` back to it traps.
        for range in fileReferenceRanges(in: text) where range.lowerBound >= position {
            result += text[position..<range.lowerBound] + " "
            position = range.upperBound
            while position < text.endIndex, text[position].unicodeScalars.allSatisfy({
                (0xAC00...0xD7A3).contains($0.value) || (0x1100...0x11FF).contains($0.value) || (0x3130...0x318F).contains($0.value)
            }) { position = text.index(after: position) }
        }
        return result + text[position...]
    }

    /// `haystack.contains(needle)`, comparing bytes when both are ASCII (where
    /// that is the same answer) instead of Foundation's Unicode-aware search,
    /// which dominated ranking time on large projects.
    static func contains(_ haystack: String, _ needle: String) -> Bool {
        var haystack = haystack, needle = needle
        let fast: Bool? = haystack.withUTF8 { h in needle.withUTF8 { n -> Bool? in
            guard !n.isEmpty, h.allSatisfy({ $0 < 128 }), n.allSatisfy({ $0 < 128 }) else { return nil }
            guard n.count <= h.count else { return false }
            let first = n[0]
            for start in 0...(h.count - n.count) where h[start] == first {
                var i = 1
                while i < n.count && h[start + i] == n[i] { i += 1 }
                if i == n.count { return true }
            }
            return false
        } }
        return fast ?? haystack.contains(needle)
    }

    /// Split any identifier / path / phrase into lowercased subwords.
    ///
    /// `"LoginService"` → `["login", "service"]`,
    /// `"auth/jwt_helper.py"` → `["auth", "jwt", "helper", "py"]`.
    static func subwords(of text: String) -> [String] {
        // Identifiers are overwhelmingly ASCII. Avoid allocating Characters and
        // asking Unicode character properties for every symbol on every query.
        // Keep the original Unicode path for Korean, accented names and emoji.
        let bytes = Array(text.utf8)
        if bytes.allSatisfy({ $0 < 128 }) { return asciiSubwords(bytes) }

        var tokens: [String] = []
        var current = ""

        func flush() {
            if !current.isEmpty { tokens.append(current.lowercased()); current = "" }
        }

        let characters = Array(text)
        var previous: Character? = nil
        for (index, ch) in characters.enumerated() {
            if ch.isLetter || ch.isNumber {
                // Split both loginService and HTTPClient, retaining HTTP as
                // one term instead of silently turning it into "httpclient".
                let nextIsLower = index + 1 < characters.count && characters[index + 1].isLowercase
                if let prev = previous, ch.isUppercase,
                   prev.isLowercase || (prev.isUppercase && nextIsLower) {
                    flush()
                }
                current.append(ch)
            } else {
                flush() // separators: space, /, _, ., -, etc.
            }
            previous = ch
        }
        flush()
        return tokens
    }

    private static func asciiSubwords(_ bytes: [UInt8]) -> [String] {
        var tokens: [String] = []
        var start = 0
        func upper(_ c: UInt8) -> Bool { c >= 65 && c <= 90 }
        func lower(_ c: UInt8) -> Bool { c >= 97 && c <= 122 }
        func emit(_ end: Int) {
            if start < end { tokens.append(String(decoding: bytes[start..<end], as: UTF8.self).lowercased()) }
        }
        for i in bytes.indices {
            let c = bytes[i]
            if upper(c) || lower(c) || (c >= 48 && c <= 57) {
                if i > start, upper(c), lower(bytes[i - 1])
                    || (upper(bytes[i - 1]) && i + 1 < bytes.count && lower(bytes[i + 1])) {
                    emit(i)
                    start = i
                }
            } else {
                emit(i)
                start = i + 1
            }
        }
        emit(bytes.count)
        return tokens
    }
}
