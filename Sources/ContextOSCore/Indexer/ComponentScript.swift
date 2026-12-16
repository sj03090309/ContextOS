import Foundation

/// The code of a Vue or Svelte single-file component: the bodies of its
/// `<script>` blocks (`<script setup>`, `<script lang="ts">`,
/// `<script context="module">`). Every other byte (template, style, the tags
/// themselves) becomes a space and newlines stay, so byte offsets and line
/// numbers are the original file's and the result lexes as TypeScript.
enum ComponentScript {
    /// Script languages read as code; any other `lang` (e.g. CoffeeScript) is not.
    private static let scriptLanguages: Set<String> = ["", "js", "ts", "jsx", "tsx", "javascript", "typescript"]
    /// `type` values of a classic or module script. Templates kept in a
    /// `<script type="text/x-template">` are markup, not code.
    private static let scriptTypes: Set<String> = ["", "module", "text/javascript", "application/javascript", "text/typescript", "application/typescript"]

    static func blankingNonScript(_ bytes: [UInt8]) -> [UInt8] {
        var output = bytes.map { $0 == 10 || $0 == 13 ? $0 : 32 }
        var i = 0
        func lower(_ c: UInt8) -> UInt8 { (65...90).contains(c) ? c + 32 : c }
        func starts(_ pattern: String, at index: Int) -> Bool {
            let p = Array(pattern.utf8)
            guard index + p.count <= bytes.count else { return false }
            for k in 0..<p.count where lower(bytes[index + k]) != p[k] { return false }
            return true
        }
        while i < bytes.count {
            guard bytes[i] == 60 else { i += 1; continue } // <
            if starts("<!--", at: i) {
                i += 4
                while i < bytes.count && !starts("-->", at: i) { i += 1 }
                i += 3
                continue
            }
            guard starts("<script", at: i), i + 7 < bytes.count,
                  [32, 9, 10, 13, 62, 47].contains(bytes[i + 7]) else { i += 1; continue }
            // The open tag ends at the first `>` outside a quoted attribute.
            var j = i + 7, quote: UInt8 = 0
            while j < bytes.count {
                let c = bytes[j]
                if quote != 0 { if c == quote { quote = 0 } }
                else if c == 34 || c == 39 { quote = c }
                else if c == 62 { break }
                j += 1
            }
            guard j < bytes.count else { break }
            let tag = String(decoding: bytes[(i + 7)..<j], as: UTF8.self)
            let selfClosing = j > i && bytes[j - 1] == 47
            var end = j + 1
            while end < bytes.count && !starts("</script", at: end) { end += 1 }
            if !selfClosing && scriptLanguages.contains(attribute("lang", in: tag)) && scriptTypes.contains(attribute("type", in: tag)) {
                for k in (j + 1)..<end { output[k] = bytes[k] }
            }
            i = end
        }
        return output
    }

    /// The lowercased value of `name="…"`/`name='…'`/`name=…` in an open tag, "" when absent.
    private static func attribute(_ name: String, in tag: String) -> String {
        let pattern = #"(?:^|\s)"# + name + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>/]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return "" }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: tag) { return tag[range].trimmingCharacters(in: .whitespaces).lowercased() }
        }
        return ""
    }
}
