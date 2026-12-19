import CryptoKit
import Foundation

/// The search an agent starts a task with, run by the prompt hook instead.
///
/// In the 2026-12 on/off runs every request re-sends the whole conversation,
/// so a task's input is mostly "requests × fixed context", and the agent's
/// first request was nearly always a `grep -rn` for the names and the quoted
/// text the prompt wrote (`AI_NUMBERED_MARKERS`, "주문 금액이 부족합니다").
/// The hook runs that same literal search over the indexed files and puts the
/// hits in the prompt, so the agent can open the right place on its first
/// request. Only literal matches are listed, never a ranked guess: a hint that
/// pointed at a similar name in another language once grew a task's input 54%.
public enum PromptSearch {
    /// A literal the prompt wrote: code (`isCode`) or a quoted phrase.
    public struct Term: Equatable, Sendable {
        public let text: String
        public let isCode: Bool
    }

    struct Hit: Equatable {
        let path: String
        let line: Int
        let text: String
    }

    static let maxTerms = 6
    static let minLength = 4, maxLength = 80
    /// Lines listed with their text per term; the rest are grouped by file.
    static let maxListed = 6
    static let maxGroupedFiles = 4
    /// A term found on more code lines than this is too common to list.
    static let maxCodeHits = 120
    static let maxLines = 24
    static let maxCharacters = 1_600
    static let lineCharacters = 100
    /// The indexer's own cap (`FileFilter.maxFileSize`), so every indexed file is read.
    static let maxFileBytes = 2_000_000
    static let maxTotalBytes = 48_000_000
    static let timeLimit: TimeInterval = 1.5

    /// What the hook keeps to skip a term later in the session: a hash, so
    /// the prompt's words are not written to disk.
    public static func key(_ term: String) -> String {
        SHA256.hash(data: Data(term.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Terms

    /// The literals worth searching for, in the order the prompt wrote them:
    /// a backticked span, a quoted phrase (with a non-ASCII letter, or two
    /// words and eight characters, or a code-style name), and a bare name
    /// written as code — `snake_case`, `camelCase`, `name(` — four characters
    /// or more. A bare name that is the project's own (`productNames`) is the
    /// product being talked about, as in `ContextService.promptContext`.
    public static func terms(in prompt: String, productNames: Set<String> = []) -> [Term] {
        let chars = Array(prompt.precomposedStringWithCanonicalMapping)
        var found: [(position: Int, term: Term)] = []
        // One flag per character, not a list of spans to search: a pasted
        // log of many short `names` made that list as long as the prompt.
        var coveredFlags = [Bool](repeating: false, count: chars.count)
        func isCovered(_ i: Int) -> Bool { coveredFlags[i] }
        func cover(_ span: Range<Int>) { for k in span { coveredFlags[k] = true } }
        var seen = Set<String>()
        func add(_ text: String, code: Bool, at position: Int) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard (minLength...maxLength).contains(trimmed.count), seen.insert(trimmed).inserted else { return }
            found.append((position, Term(text: trimmed, isCode: code)))
        }

        // Backticks first: what is inside them is code, quotes included.
        var i = 0
        while i < chars.count {
            if chars[i] == "`", let end = closing("`", in: chars, after: i) {
                add(String(chars[(i + 1)..<end]), code: true, at: i)
                cover(i..<(end + 1))
                i = end + 1
            } else { i += 1 }
        }

        for (open, close) in [("'", "'"), ("\"", "\""), ("‘", "’"), ("“", "”")] as [(Character, Character)] {
            i = 0
            while i < chars.count {
                // An apostrophe inside a word (`don't`) does not open a quote.
                guard chars[i] == open, !isCovered(i),
                      i == 0 || !(chars[i - 1].isASCII && (chars[i - 1].isLetter || chars[i - 1].isNumber)),
                      let end = closing(close, in: chars, after: i) else { i += 1; continue }
                let text = String(chars[(i + 1)..<end]).trimmingCharacters(in: .whitespaces)
                let nonASCII = text.contains { $0.isLetter && !$0.isASCII }
                if nonASCII || (text.contains(" ") && text.count >= 8) || (isIdentifier(text) && isMarked(text)) {
                    add(text, code: isIdentifier(text), at: i)
                    cover(i..<(end + 1))
                }
                i = end + 1
            }
        }

        i = 0
        while i < chars.count {
            let c = chars[i]
            guard c.isASCII, c.isLetter || c == "_" || c == "$", !isCovered(i) else { i += 1; continue }
            var j = i
            while j < chars.count, chars[j].isASCII, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "$" { j += 1 }
            defer { i = j }
            let word = String(chars[i..<j])
            let before: Character? = i > 0 ? chars[i - 1] : nil
            let after: Character? = j < chars.count ? chars[j] : nil
            // Part of a path, a file name or a dotted name (`models.py`,
            // `a.b`): `ContextService.promptContext` handles those.
            if let before, before == "." || before == "/" || before == "\\" || before.isNumber { continue }
            if after == ".", j + 1 < chars.count, chars[j + 1].isLetter { continue }
            // Glued to a non-ASCII word other than a Hangul particle.
            if let before, before.isLetter, !before.isASCII { continue }
            if let after, after.isLetter, !after.isASCII, !isHangul(after) { continue }
            guard word.count >= minLength, isMarked(word) || after == "(" else { continue }
            if !word.contains("_"), productNames.contains(word.lowercased()) { continue }
            add(word, code: true, at: i)
        }
        return found.sorted { $0.position < $1.position }.prefix(maxTerms).map(\.term)
    }

    private static func closing(_ mark: Character, in chars: [Character], after start: Int) -> Int? {
        var j = start + 1
        while j < chars.count, j - start <= maxLength + 1 {
            if chars[j] == "\n" { return nil }
            if chars[j] == mark { return j > start + 1 ? j : nil }
            j += 1
        }
        return nil
    }

    static func isIdentifier(_ text: String) -> Bool {
        guard let first = text.first, first.isASCII, first.isLetter || first == "_" || first == "$" else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }
    }

    /// Written as code: an underscore or a capital inside the word.
    static func isMarked(_ word: String) -> Bool {
        word.contains("_") || zip(word, word.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
    }

    private static func isHangul(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) || (0x3130...0x318F).contains($0.value) }
    }

    // MARK: Search

    struct Result {
        var hits: [[Hit]]
        var counts: [Int]
        var searched: Int
        var total: Int
        /// Files searched but not readable now (changed, removed, swapped for a link).
        var unread = 0
    }

    /// Every line of the given files that contains a term, case-sensitive
    /// like `grep`. Reads through `ProjectFileAccess`, so sensitive files and
    /// links are skipped; stops at `timeLimit` or `maxTotalBytes`.
    static func search(_ terms: [Term], paths: [String], projectRoot: URL, now: () -> Date = Date.init) -> Result {
        var result = Result(hits: Array(repeating: [], count: terms.count), counts: Array(repeating: 0, count: terms.count),
                            searched: 0, total: paths.count)
        guard !terms.isEmpty, let access = try? ProjectFileAccess(root: projectRoot) else { return result }
        let needles = terms.map { Data($0.text.utf8) }
        let deadline = now().addingTimeInterval(timeLimit)
        var bytes = 0
        for path in paths {
            if now() > deadline || bytes > maxTotalBytes { break }
            result.searched += 1
            guard let data = try? access.read(path, maximumBytes: maxFileBytes) else { result.unread += 1; continue }
            bytes += data.count
            let present = needles.indices.filter { data.range(of: needles[$0]) != nil }
            guard !present.isEmpty else { continue }
            let text = String(decoding: data, as: UTF8.self)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for index in present where line.contains(terms[index].text) {
                    result.counts[index] += 1
                    if result.hits[index].count <= maxCodeHits * 2 {
                        result.hits[index].append(Hit(path: path, line: number + 1, text: String(line)))
                    }
                }
            }
        }
        return result
    }

    // MARK: Text

    static func isDocument(_ path: String) -> Bool {
        ["md", "mdx", "markdown", "txt", "rst", "adoc"].contains((path as NSString).pathExtension.lowercased())
    }

    static func isTest(_ path: String) -> Bool {
        !Set(TextTokens.subwords(of: path)).isDisjoint(with: ContextOptimizer.testMarkers)
    }

    static func isImport(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespaces)
        return s.hasPrefix("import ") || s.hasPrefix("#import ") || s.hasPrefix("#include ") || s.hasPrefix("use ")
            || (s.hasPrefix("from ") && s.contains(" import ")) || (s.hasPrefix("export {") && s.contains(" from "))
            || (s.hasPrefix("const {") && s.contains("require("))
    }

    /// The hint: per term, its definition and code lines first (with their
    /// text), the remaining lines grouped by file, imports and documents
    /// counted only. A name found nowhere is said to be absent — the search
    /// the agent would otherwise run to learn it is new. `definitions` holds
    /// `path:line` keys where the index defines a term. Listed paths are
    /// written as `agent` can open them; the returned set stays project-relative.
    static func text(terms: [Term], result: Result, definitions: Set<String>,
                     paths agent: AgentPaths = .atRoot) -> (text: String, paths: Set<String>)? {
        var out: [String] = [], paths = Set<String>()
        var cut = false
        for (index, term) in terms.enumerated() {
            let label = term.isCode ? "`\(term.text)`" : "\"\(term.text)\""
            let hits = result.hits[index], count = result.counts[index]
            let code = hits.filter { !isDocument($0.path) }
            guard !code.isEmpty else {
                // Absent is worth saying for a name only; a phrase may live in
                // a file the index does not hold (HTML, YAML).
                if count == 0, term.isCode, isIdentifier(term.text), result.searched == result.total, result.unread == 0 {
                    out.append("\(label): 색인된 파일에 없음")
                }
                continue
            }
            let files = Set(hits.map(\.path)).count
            let where_ = files > 1 ? "(파일 \(files)개)" : ""
            if code.count > maxCodeHits {
                out.append("\(label) \(count)곳\(where_): 너무 흔해 목록 생략")
                continue
            }
            func rank(_ hit: Hit) -> Int {
                if definitions.contains("\(hit.path):\(hit.line)") { return 0 }
                return isTest(hit.path) ? 2 : 1
            }
            let listed = Array(code.filter { !isImport($0.text) }
                .sorted { (rank($0), $0.path, $0.line) < (rank($1), $1.path, $1.line) }.prefix(maxListed))
            out.append("\(label) \(count)곳\(where_):")
            for hit in listed {
                let line = SecretMasker.masked(String(hit.text.trimmingCharacters(in: .whitespaces).prefix(lineCharacters)))
                out.append("  \(agent.shown(hit.path)):\(hit.line): \(line)")
                paths.insert(hit.path)
            }
            var grouped: [(path: String, lines: [Int])] = []
            var imports = Set<String>(), documents = 0
            for hit in hits where !listed.contains(hit) {
                if isDocument(hit.path) { documents += 1; continue }
                if isImport(hit.text) { imports.insert(hit.path); continue }
                if let at = grouped.firstIndex(where: { $0.path == hit.path }) { grouped[at].lines.append(hit.line) }
                else { grouped.append((hit.path, [hit.line])) }
            }
            for group in grouped.prefix(maxGroupedFiles) {
                let lines = group.lines.prefix(6).map { "L\($0)" }.joined(separator: " ")
                out.append("  \(agent.shown(group.path)): \(lines)\(group.lines.count > 6 ? " …" : "")")
                paths.insert(group.path)
            }
            var rest: [String] = []
            if grouped.count > maxGroupedFiles { rest.append("파일 \(grouped.count - maxGroupedFiles)개 더") }
            let onlyImports = imports.subtracting(listed.map(\.path)).subtracting(grouped.map(\.path))
            if !onlyImports.isEmpty { rest.append("가져오기만 하는 파일 \(onlyImports.count)개") }
            if documents > 0 { rest.append("문서 \(documents)곳") }
            if !rest.isEmpty { out.append("  (그 밖: \(rest.joined(separator: ", ")))") }
            if out.count > maxLines || out.reduce(0, { $0 + $1.count }) > maxCharacters {
                cut = index < terms.count - 1
                break
            }
        }
        guard !out.isEmpty else { return nil }
        var header = "[ContextOS] 요청에 나온 이름·문구를 색인된 파일 \(result.total)개에서 찾은 결과(grep -rn과 같음):"
        if result.searched < result.total {
            header = "[ContextOS] 요청에 나온 이름·문구를 색인된 파일 \(result.total)개 중 \(result.searched)개에서만 찾은 결과(시간 상한, 불완전):"
        }
        if cut { out.append("(길이 상한으로 나머지 이름은 생략)") }
        return (([header] + out).joined(separator: "\n") + "\n", paths)
    }
}

extension ContextService {
    /// `PromptSearch` over this project's index; nil when the prompt wrote no
    /// searchable literal or nothing worth saying was found. `excluding`
    /// holds the `PromptSearch.key`s of terms already searched this session.
    public func promptSearch(query: String, projectRoot: URL, excluding: Set<String> = [], paths agent: AgentPaths = .atRoot)
        throws -> (terms: [String], keys: [String], paths: Set<String>, text: String)? {
        // No literal at all: answer before the index is checked.
        guard !PromptSearch.terms(in: query).isEmpty else { return nil }
        _ = try ensureIndexed(projectRoot: projectRoot)
        let store = try Indexer.openStore(forProjectRoot: projectRoot)
        let paths = try store.allFiles().map(\.relativePath).sorted()
        let products = Self.productNames(projectRoot: projectRoot, paths: paths)
        let terms = PromptSearch.terms(in: query, productNames: products).filter { !excluding.contains(PromptSearch.key($0.text)) }
        guard !terms.isEmpty else { return nil }
        let result = PromptSearch.search(terms, paths: paths, projectRoot: projectRoot)
        let hitPaths = Set(result.hits.joined().map(\.path))
        let symbols = (try? store.symbols(forPaths: Array(hitPaths))) ?? [:]
        var definitions = Set<String>()
        for term in terms where term.isCode {
            for (path, list) in symbols { for symbol in list where symbol.name == term.text { definitions.insert("\(path):\(symbol.line)") } }
        }
        guard let made = PromptSearch.text(terms: terms, result: result, definitions: definitions, paths: agent) else { return nil }
        return (terms.map(\.text), terms.map { PromptSearch.key($0.text) }, made.paths, made.text)
    }
}
