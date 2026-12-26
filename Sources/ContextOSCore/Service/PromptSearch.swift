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

    /// Lines the hint shows in full under the list (the named function's
    /// body), so the list points at them instead of repeating their text.
    public struct Block: Equatable, Sendable {
        public let path: String
        public let lines: ClosedRange<Int>

        public init(path: String, lines: ClosedRange<Int>) {
            self.path = path
            self.lines = lines
        }

        func holds(_ hit: Hit) -> Bool { hit.path == path && lines.contains(hit.line) }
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
        /// Project files the index leaves out because they cannot be read as
        /// UTF-8 text: a name defined in one is not absent.
        var unindexed = 0
        /// Per term, lines where a code term is only part of a longer name
        /// (`estimate` in `estimateTokens`): used when `hits` has no code line.
        var partial: [[Hit]] = []
        var partialCounts: [Int] = []

        /// What is listed for a term: its whole-name lines, or — only when
        /// no code file has one — the lines that hold it inside a longer
        /// name, with the documents that have it whole still counted.
        func listed(_ index: Int) -> (hits: [Hit], count: Int, partial: Bool) {
            func inCode(_ hits: [Hit]) -> Bool { hits.contains { !PromptSearch.isDocument($0.path) } }
            if !inCode(hits[index]), partial.indices.contains(index), inCode(partial[index]) {
                return (partial[index] + hits[index], partialCounts[index] + counts[index], true)
            }
            return (hits[index], counts[index], false)
        }
    }

    /// ASCII only: a Hangul particle written against a name (`estimate를`)
    /// does not make it a longer name, so such a line is still listed.
    static func isWord(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }

    /// Whether a code term stands on the line as a whole name, as `grep -w`
    /// asks: the character before its first, and after its last, letter,
    /// digit or underscore is not one. In this repository `estimate` is on
    /// 780 lines as a substring (`estimated`, `estimateTokens`), 101 as a name.
    static func standsAlone(_ term: String, in line: Substring) -> Bool {
        let first = term.first.map(isWord) ?? false, last = term.last.map(isWord) ?? false
        guard first || last else { return true }
        var from = line.startIndex, found = false
        while from < line.endIndex, let at = line.range(of: term, range: from..<line.endIndex) {
            found = true
            let before = at.lowerBound > line.startIndex ? line[line.index(before: at.lowerBound)] : " "
            let after = at.upperBound < line.endIndex ? line[at.upperBound] : " "
            if !(first && isWord(before)), !(last && isWord(after)) { return true }
            from = line.index(after: at.lowerBound)
        }
        return !found
    }

    /// Every line of the given files that contains a term, case-sensitive
    /// like `grep`; a code term's lines are split into whole-name lines and
    /// lines where it is part of a longer name. Reads through
    /// `ProjectFileAccess`, so sensitive files and links are skipped; stops
    /// at `timeLimit` or `maxTotalBytes`.
    static func search(_ terms: [Term], paths: [String], projectRoot: URL, now: () -> Date = Date.init) -> Result {
        var result = Result(hits: Array(repeating: [], count: terms.count), counts: Array(repeating: 0, count: terms.count),
                            searched: 0, total: paths.count,
                            partial: Array(repeating: [], count: terms.count), partialCounts: Array(repeating: 0, count: terms.count))
        guard !terms.isEmpty, let access = try? ProjectFileAccess(root: projectRoot) else { return result }
        let needles = terms.map { Data($0.text.utf8) }
        let deadline = now().addingTimeInterval(timeLimit)
        var bytes = 0
        // Lines kept per term: whole-name and longer-name lines, each counted
        // apart for code and for documents. Under one shared cap a long
        // document that sorts first filled the list, the code after it was
        // never seen, and a name the code uses was reported as used only
        // inside longer names, or as absent.
        var kept = Array(repeating: [0, 0, 0, 0], count: terms.count)
        for path in paths {
            if now() > deadline || bytes > maxTotalBytes { break }
            result.searched += 1
            guard let data = try? access.read(path, maximumBytes: maxFileBytes) else { result.unread += 1; continue }
            bytes += data.count
            let present = needles.indices.filter { data.range(of: needles[$0]) != nil }
            guard !present.isEmpty else { continue }
            let text = String(decoding: data, as: UTF8.self)
            let document = isDocument(path) ? 1 : 0
            // Matched as written, shown masked: a key's body line is only
            // recognised while its `BEGIN` line is still in the text.
            let shown = text.maskedSourceLines()
            for (number, line) in text.sourceLines().enumerated() {
                for index in present where line.contains(terms[index].text) {
                    let whole = !terms[index].isCode || standsAlone(terms[index].text, in: line)
                    if whole { result.counts[index] += 1 } else { result.partialCounts[index] += 1 }
                    let slot = (whole ? 0 : 2) + document
                    guard kept[index][slot] <= maxCodeHits * 2 else { continue }
                    kept[index][slot] += 1
                    let hit = Hit(path: path, line: number + 1, text: String(shown[number]))
                    if whole { result.hits[index].append(hit) } else { result.partial[index].append(hit) }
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

    /// Languages and files where a line that starts with `#` is a comment;
    /// elsewhere it is `#include`, `#if` or `#[derive]`.
    private static let hashComments: Set<String> = ["py", "pyi", "rb", "sh", "bash", "zsh", "yml", "yaml", "toml", "pl", "r",
                                                    "jl", "ex", "exs", "tf", "cmake", "cfg", "ini", "conf", "mk", ""]

    /// A line that is only a comment. For `` `promptContext` `` five of the
    /// six listed lines were comments and the call site was left as `L227`.
    static func isComment(_ line: String, path: String) -> Bool {
        let s = line.drop { $0 == " " || $0 == "\t" }
        if s.hasPrefix("//") || s.hasPrefix("/*") || s.hasPrefix("<!--") { return true }
        let ext = (path as NSString).pathExtension.lowercased()
        if s.hasPrefix("#") { return hashComments.contains(ext) }
        if s.hasPrefix("* ") || s.hasPrefix("*/") || s == "*" { return !hashComments.contains(ext) }
        return s.hasPrefix("--") && ["sql", "lua", "hs"].contains(ext)
    }

    /// The hint: per term, its definition and code lines first (with their
    /// text), then tests, then lines that are only a comment; the remaining
    /// lines grouped by file, imports and documents counted only. A line
    /// inside one of `blocks` (shown in full under the list) is pointed at,
    /// not repeated. A name found nowhere is said to be absent — the search
    /// the agent would otherwise run to learn it is new. `definitions` holds
    /// `path:line` keys where the index defines a term. Listed paths are
    /// written as `agent` can open them; the returned set stays project-relative.
    /// `answered` holds the positions of the terms the text says something about.
    static func text(terms: [Term], result: Result, definitions: Set<String>, blocks: [Block] = [],
                     paths agent: AgentPaths = .atRoot) -> (text: String, paths: Set<String>, answered: [Int])? {
        var out: [String] = [], paths = Set<String>(), answered: [Int] = []
        var full = false, cut = false, names = false, phrases = false
        for (index, term) in terms.enumerated() {
            let label = term.isCode ? "`\(term.text)`" : "\"\(term.text)\""
            let (hits, count, partial) = result.listed(index)
            let code = hits.filter { !isDocument($0.path) }
            guard !code.isEmpty else {
                // Absent is worth saying for a name only; a phrase may live in
                // a file the index does not hold (HTML, YAML).
                if count == 0, term.isCode, isIdentifier(term.text), result.searched == result.total, result.unread == 0 {
                    out.append("\(label): 색인된 파일에 없음" + (result.unindexed > 0 ? "(아래 읽지 못한 파일은 확인하지 못함)" : ""))
                    names = true
                    answered.append(index)
                }
                continue
            }
            if term.isCode { names = true } else { phrases = true }
            let files = Set(hits.map(\.path)).count
            // Said, so the count is not read as uses of the name itself.
            let notes = [files > 1 ? "파일 \(files)개" : nil, partial ? "코드에서는 더 긴 이름의 일부로만" : nil].compactMap { $0 }
            let where_ = notes.isEmpty ? "" : "(\(notes.joined(separator: ", ")))"
            if code.count > maxCodeHits {
                out.append("\(label) \(count)곳\(where_): 너무 흔해 목록 생략")
                answered.append(index)
                continue
            }
            // Past the length cap only the one-line answers above are added:
            // each still replaces a grep, and a later name's "없음" was lost
            // behind an 11-line list.
            if full { cut = true; continue }
            answered.append(index)
            func rank(_ hit: Hit) -> Int {
                if definitions.contains("\(hit.path):\(hit.line)") { return 0 }
                if isComment(hit.text, path: hit.path) { return 3 }
                return isTest(hit.path) ? 2 : 1
            }
            // One pointer per block that holds a hit; the term's other lines
            // there are in the block itself.
            let used = blocks.filter { block in code.contains(where: block.holds) }
            let pointers = used.compactMap { block in code.first(where: block.holds) }
            func inBlock(_ hit: Hit) -> Bool { used.contains { $0.holds(hit) } }
            let listed = Array(code.filter { !isImport($0.text) && !inBlock($0) }
                .sorted { (rank($0), $0.path, $0.line) < (rank($1), $1.path, $1.line) }.prefix(max(0, maxListed - pointers.count)))
            out.append("\(label) \(count)곳\(where_):")
            for hit in pointers {
                out.append("  \(agent.shown(hit.path)):\(hit.line) (아래 본문)")
                paths.insert(hit.path)
            }
            for hit in listed {
                // Masked before the cut: half a token no longer looks like one.
                let line = String(SecretMasker.masked(hit.text.trimmingCharacters(in: .whitespaces)).prefix(lineCharacters))
                out.append("  \(agent.shown(hit.path)):\(hit.line): \(line)")
                paths.insert(hit.path)
            }
            var grouped: [(path: String, lines: [Int])] = []
            var imports = Set<String>()
            // Every code line is kept here (more than `maxCodeHits` was
            // answered above), so the rest of the count is documents, also
            // those past what was kept.
            let documents = count - code.count
            for hit in hits where !listed.contains(hit) && !inBlock(hit) {
                if isDocument(hit.path) { continue }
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
            let onlyImports = imports.subtracting(listed.map(\.path)).subtracting(pointers.map(\.path)).subtracting(grouped.map(\.path))
            if !onlyImports.isEmpty { rest.append("가져오기만 하는 파일 \(onlyImports.count)개") }
            if documents > 0 { rest.append("문서 \(documents)곳") }
            if !rest.isEmpty { out.append("  (그 밖: \(rest.joined(separator: ", ")))") }
            full = out.count > maxLines || out.reduce(0, { $0 + $1.count }) > maxCharacters
        }
        guard !out.isEmpty else { return nil }
        // What the agent would have run: a name is matched as a whole word
        // (`grep -w`), a quoted phrase anywhere in a line.
        let same = names && phrases ? "이름은 grep -rnw, 문구는 grep -rn과 같음" : names ? "grep -rnw와 같음" : "grep -rn과 같음"
        var header = "[ContextOS] 요청에 나온 이름·문구를 색인된 파일 \(result.total)개에서 찾은 결과"
            + (result.unindexed > 0 ? ":" : "(\(same)):")
        if result.searched < result.total {
            header = "[ContextOS] 요청에 나온 이름·문구를 색인된 파일 \(result.total)개 중 \(result.searched)개에서만 찾은 결과(시간 상한, 불완전):"
        }
        if cut { out.append("(길이 상한으로 나머지 이름은 생략)") }
        if result.unindexed > 0 { out.append("(읽지 못한 파일 \(result.unindexed)개는 빼고 찾음: UTF-8이 아니거나 읽을 수 없음)") }
        return (([header] + out).joined(separator: "\n") + "\n", paths, answered)
    }
}

extension ContextService {
    /// `PromptSearch` over this project's index; nil when the prompt wrote no
    /// searchable literal or nothing worth saying was found. `excluding`
    /// holds the `PromptSearch.key`s of terms already searched this session.
    /// `shown` are the lines the hint carries anyway (the named function's
    /// body): the list points at them instead of repeating them. The returned
    /// keys are those of the terms the text answered in full: one left out by
    /// the length cap, or searched only until the time limit, is not among
    /// them and is searched again when a later prompt writes it.
    public func promptSearch(query: String, projectRoot: URL, excluding: Set<String> = [], shown: [PromptSearch.Block] = [],
                             paths agent: AgentPaths = .atRoot)
        throws -> (terms: [String], keys: [String], paths: Set<String>, text: String)? {
        // No literal at all: answer before the index is checked.
        guard !PromptSearch.terms(in: query).isEmpty else { return nil }
        let unindexed = try indexer.index(projectRoot: projectRoot).filesSkipped
        let store = try Indexer.openStore(forProjectRoot: projectRoot)
        let paths = try store.allFiles().map(\.relativePath).sorted()
        let products = Self.productNames(projectRoot: projectRoot, paths: paths)
        let terms = PromptSearch.terms(in: query, productNames: products).filter { !excluding.contains(PromptSearch.key($0.text)) }
        guard !terms.isEmpty else { return nil }
        var result = PromptSearch.search(terms, paths: paths, projectRoot: projectRoot)
        result.unindexed = unindexed
        let hitPaths = Set((0..<terms.count).flatMap { result.listed($0).hits }.map(\.path))
        let symbols = (try? store.symbols(forPaths: Array(hitPaths))) ?? [:]
        var definitions = Set<String>()
        for term in terms where term.isCode {
            for (path, list) in symbols { for symbol in list where symbol.name == term.text { definitions.insert("\(path):\(symbol.line)") } }
        }
        guard let made = PromptSearch.text(terms: terms, result: result, definitions: definitions, blocks: shown,
                                           paths: agent) else { return nil }
        let answered = result.searched == result.total ? made.answered.map { PromptSearch.key(terms[$0].text) } : []
        return (terms.map(\.text), answered, made.paths, made.text)
    }
}
