import Foundation

/// The read an agent makes right after a search, made by the hook instead.
///
/// In 158 runs with ContextOS off, 57% of search calls were followed by
/// another search, three quarters of those for a name the previous output had
/// already shown, and a `grep` was followed by a `sed -n`/`Read` around a hit
/// 0.52 times a run (51 lines at the median). Every request re-sends the whole
/// conversation, so a request saved is worth far more than the lines it reads.
/// After a `grep`/`rg`/`git grep` (or the Grep tool) that searched for a name
/// written as code, the `PostToolUse` hook appends that name's definition, when
/// the index holds exactly one, so the next request can start from it.
///
/// Only names the command's pattern spelled out are used — never a guess from
/// the output — and a pattern with more regex than a word boundary or an
/// opening parenthesis is left alone.
public enum SearchFollowUp {
    /// A finished search: the names its pattern wrote, and what it printed.
    public struct Search: Equatable, Sendable {
        public var names: [String]
        /// The output the agent already has, to skip a body it already shows.
        public var output: String
        /// Non-empty output lines (hit lines, or files from the Grep tool's file list).
        public var hitLines: Int
        /// The command also ran something other than the search (`git status
        /// && grep …`), so its output is not only hits.
        public var compound: Bool = false
        /// The search printed nothing and reported no error. Never for a
        /// compound command, whose silence may be another command's.
        public var isEmpty: Bool { hitLines == 0 && !compound }
    }

    enum Syntax { case basic, extended, fixed }

    static let maxHitLines = 40
    static let maxNames = 2
    static let bodyLines = 40
    static let maxCharacters = 2_000
    static let maxLocationLines = 6
    static let timeLimit: TimeInterval = 0.3
    /// A larger file is not parsed after a search: one parse cannot be stopped
    /// at `timeLimit`, and the agent waits for the hook.
    static let maxFileBytes = 500_000

    /// Declaration words a pattern may put before the name (`func foo`, `def bar`).
    static let declarationWords: Set<String> = [
        "func", "def", "class", "struct", "enum", "protocol", "interface", "type", "fn", "function",
        "const", "let", "var", "extension", "async", "pub", "static", "export", "impl", "trait", "module"
    ]

    /// What the hook reads from a `PostToolUse` event: a search of the
    /// project with at most `maxHitLines` output lines whose pattern wrote a
    /// code-style name. Nil for anything else, before any file is opened.
    /// `projectRoot` bounds the paths the search may name.
    public static func search(toolName: String?, toolInput: [String: Any]?, toolResponse: Any?,
                              projectRoot: URL) -> Search? {
        guard let toolName, let toolInput else { return nil }
        let roots = rootPaths(projectRoot)
        var patterns: [(String, Syntax)] = []
        var compound = false
        var output = ""
        var hits = 0
        switch toolName {
        case "Bash":
            // Started in the background: what it finds is not in this response.
            if toolInput["run_in_background"] as? Bool == true { return nil }
            guard let command = toolInput["command"] as? String, command.count <= 2_000,
                  let parsed = shellSearch(command), parsed.locations.allSatisfy({ inside($0, roots: roots) }) else { return nil }
            patterns = parsed.patterns
            compound = parsed.compound
            if let text = toolResponse as? String {
                output = text
            } else if let response = toolResponse as? [String: Any] {
                if response["interrupted"] as? Bool == true { return nil }
                if let task = response["backgroundTaskId"], !(task is NSNull) { return nil }
                output = (response["stdout"] as? String) ?? (response["output"] as? String) ?? ""
                let stderr = (response["stderr"] as? String) ?? ""
                // An error with no output is not "found nowhere".
                if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            } else { return nil }
            hits = output.sourceLines().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        case "Grep":
            guard let pattern = toolInput["pattern"] as? String,
                  (toolInput["output_mode"] as? String) != "count",
                  let response = toolResponse as? [String: Any] else { return nil }
            if let path = toolInput["path"] as? String, !inside(path, roots: roots) { return nil }
            patterns = [(pattern, .extended)]
            let content = (response["content"] as? String) ?? ""
            let files = (response["filenames"] as? [String]) ?? []
            output = content.isEmpty ? files.joined(separator: "\n") : content
            hits = content.isEmpty ? files.count
                : content.sourceLines().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        default:
            return nil
        }
        guard hits <= maxHitLines else { return nil }
        var names: [String] = []
        for (pattern, syntax) in patterns {
            guard let found = self.names(inPattern: pattern, syntax: syntax) else { continue }
            for name in found where !names.contains(name) { names.append(name) }
        }
        guard !names.isEmpty else { return nil }
        return Search(names: names, output: output, hitLines: hits, compound: compound)
    }

    // MARK: Command

    /// `redirected`: the command before it sends its output elsewhere.
    enum Token: Equatable { case word(String), op(String), redirected }

    /// Shell words and control operators, quotes removed. Nil for anything
    /// that expands or nests (`$`, backticks, `(`), which is not guessed at.
    /// Redirections (`2>/dev/null`, `2>&1`) are dropped with their target;
    /// one of the output itself (`> hits.txt`) leaves a `redirected` mark.
    static func tokens(_ command: String) -> [Token]? {
        let chars = Array(command)
        var tokens: [Token] = [], current = "", inWord = false
        func flush() {
            if inWord { tokens.append(.word(current)) }
            current = ""; inWord = false
        }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "'":
                guard let end = chars[(i + 1)...].firstIndex(of: "'") else { return nil }
                current += String(chars[(i + 1)..<end]); inWord = true; i = end + 1
            case "\"":
                var j = i + 1, closed = false
                while j < chars.count {
                    let d = chars[j]
                    if d == "\"" { closed = true; break }
                    if d == "$" || d == "`" { return nil }
                    if d == "\\", j + 1 < chars.count, "\"\\$`".contains(chars[j + 1]) { current.append(chars[j + 1]); j += 2; continue }
                    current.append(d); j += 1
                }
                guard closed else { return nil }
                inWord = true; i = j + 1
            case "\\":
                if i + 1 < chars.count, chars[i + 1] != "\n" { current.append(chars[i + 1]); inWord = true }
                i += 2
            case " ", "\t":
                flush(); i += 1
            case "\n", ";":
                flush(); tokens.append(.op(";")); i += 1
            case "|", "&":
                flush()
                if i + 1 < chars.count, chars[i + 1] == c { tokens.append(.op(String([c, c]))); i += 2 }
                else { tokens.append(.op(String(c))); i += 1 }
            case "<", ">":
                // A file descriptor number right before belongs to the redirection.
                var source = "1"
                if inWord, !current.isEmpty, current.allSatisfy(\.isNumber) { source = current; current = ""; inWord = false } else { flush() }
                if c == ">", source == "1" { tokens.append(.redirected) }
                i += 1
                while i < chars.count, chars[i] == ">" || chars[i] == "&" || chars[i] == "<" { i += 1 }
                while i < chars.count, chars[i] == " " { i += 1 }
                while i < chars.count, !" \t\n;|&<>".contains(chars[i]) {
                    if "'\"$`()".contains(chars[i]) { return nil }
                    i += 1
                }
            case "$", "`", "(", ")":
                return nil
            default:
                current.append(c); inWord = true; i += 1
            }
        }
        flush()
        return tokens
    }

    /// Commands a search's output may pass through and still be its hits.
    static let filters: Set<String> = ["head", "tail", "sort", "uniq", "cut", "grep", "egrep", "rg"]

    /// The patterns (with their regex syntax) and searched locations of a
    /// shell command that runs at least one `grep`, `rg` or `git grep`.
    /// Agents chain commands (`git status && grep -rn fooBar src; sed -n …`),
    /// so every pipeline joined by `&&`, `||` or `;` is read: a search may
    /// pass its output only through filters, any other pipeline is allowed
    /// and makes the command `compound`. A leading `cd dir &&` or `cd dir;`
    /// sets where relative paths are read from; a `cd` later on is not
    /// followed.
    static func shellSearch(_ command: String) -> (patterns: [(String, Syntax)], locations: [String], compound: Bool)? {
        guard let tokens = tokens(command) else { return nil }
        var segments: [[String]] = [[]], ops: [String] = [], redirected = Set<Int>()
        for token in tokens {
            switch token {
            case .word(let word): segments[segments.count - 1].append(word)
            case .op(let op): ops.append(op); segments.append([])
            case .redirected: redirected.insert(segments.count - 1)
            }
        }
        // A trailing newline or `;` ends the command; it starts no other.
        while segments.count > 1, segments.last?.isEmpty == true, ops.last == ";" {
            segments.removeLast(); ops.removeLast()
        }
        var index = 0, directories: [String] = [], unconditional = false
        // `cd dir;` as well as `cd dir &&`: in replayed runs with ContextOS on,
        // 116 of 581 search calls stopped here for beginning `cd <project>;`,
        // a spelling five times as common there as `&&` (124 calls to 25).
        while index < segments.count, segments[index].first == "cd" {
            guard segments[index].count == 2, index < ops.count, ops[index] == "&&" || ops[index] == ";" else { return nil }
            // `cd -` goes back to a folder this hook was never told about.
            if segments[index][1].hasPrefix("-") { return nil }
            if ops[index] == ";" { unconditional = true }
            directories.append(segments[index][1])
            index += 1
        }
        var patterns: [(String, Syntax)] = [], locations: [String] = []
        var searched = false, others = false
        while index < segments.count {
            // One pipeline: segments joined by `|`.
            var end = index
            while end < ops.count, end + 1 < segments.count, ops[end] == "|" { end += 1 }
            let head = segments[index]
            guard let program = head.first else { return nil }
            // A folder change this hook does not follow: where the search ran is not known.
            if ["cd", "pushd", "popd"].contains(program) { return nil }
            if (index...end).contains(where: redirected.contains), searchCommand(head) != nil {
                // Its hits went to a file: nothing printed says nothing.
                others = true
            } else if let parsed = searchCommand(head) {
                for next in index + 1 ..< max(index + 1, end + 1) {
                    guard let name = segments[next].first, filters.contains(name) else { return nil }
                }
                patterns += parsed.patterns.map { ($0, parsed.syntax) }
                locations += parsed.locations
                searched = true
            } else if !(head == ["true"] || head == [":"]) {
                others = true
            }
            if end < ops.count, !["&&", "||", ";"].contains(ops[end]) { return nil }
            index = end + 1
        }
        guard searched else { return nil }
        // A directory changed to is where relative paths are read from.
        var base = ""
        for directory in directories {
            base = directory.hasPrefix("/") || directory.hasPrefix("~") ? directory : (base.isEmpty ? directory : base + "/" + directory)
        }
        let named = locations
        locations = (directories.isEmpty ? [] : [base]) + named.map { path in
            path.hasPrefix("/") || path.hasPrefix("~") || base.isEmpty ? path : base + "/" + path
        }
        // After `cd dir;` the search runs even when the `cd` failed, from
        // where the shell was: its paths must stay in the project from there too.
        if unconditional { locations += named }
        return (patterns, locations, others)
    }

    private static let grepArgumentShort: Set<Character> = ["e", "f", "A", "B", "C", "m", "d", "D"]
    private static let grepArgumentLong: Set<String> = [
        "regexp", "file", "include", "exclude", "exclude-dir", "exclude-from", "after-context", "before-context",
        "context", "max-count", "label", "binary-files", "devices", "directories", "max-depth", "threads"]
    private static let rgArgumentShort: Set<Character> = ["e", "f", "g", "t", "T", "A", "B", "C", "m", "M", "j", "r", "E"]
    private static let rgArgumentLong: Set<String> = [
        "regexp", "file", "glob", "iglob", "type", "type-not", "type-add", "type-clear", "after-context", "before-context",
        "context", "max-count", "max-columns", "threads", "replace", "encoding", "max-depth", "max-filesize", "sort",
        "sortr", "color", "colors", "context-separator", "field-match-separator", "field-context-separator",
        "path-separator", "pre", "pre-glob", "engine", "ignore-file", "dfa-size-limit", "regex-size-limit"]
    /// Options that change what the output means: inverted, counted, quiet,
    /// files without a match, patterns from a file, rewritten matches, a pager.
    /// A file list (`-l`) asks where a name is used, not what it is: of the 13
    /// bodies replayed runs got for a name only such a search wrote, the next
    /// call read none.
    private static let grepRejectedShort: Set<Character> = ["v", "c", "l", "L", "q", "f", "O", "z"]
    private static let rgRejectedShort: Set<Character> = ["v", "c", "l", "q", "f", "r"]
    private static let rejectedLong: Set<String> = [
        "invert-match", "count", "count-matches", "files-with-matches", "name-only", "files-without-match", "quiet",
        "silent", "file", "files", "replace", "json", "and", "or", "not", "null-data", "open-files-in-pager", "type-list"]

    /// One `grep`/`egrep`/`fgrep`/`rg`/`git grep` command's patterns.
    static func searchCommand(_ words: [String]) -> (patterns: [String], syntax: Syntax, locations: [String])? {
        guard let first = words.first else { return nil }
        let program = (first as NSString).lastPathComponent
        var rest = Array(words.dropFirst())
        var syntax = Syntax.basic
        let isRipgrep: Bool
        switch program {
        case "grep": isRipgrep = false
        case "egrep": isRipgrep = false; syntax = .extended
        case "fgrep": isRipgrep = false; syntax = .fixed
        case "rg": isRipgrep = true; syntax = .extended
        case "git":
            if rest.first == "--no-pager" { rest.removeFirst() }
            guard rest.first == "grep" else { return nil }
            rest.removeFirst()
            isRipgrep = false
        default: return nil
        }
        let shortArgs = isRipgrep ? rgArgumentShort : grepArgumentShort
        let longArgs = isRipgrep ? rgArgumentLong : grepArgumentLong
        let rejectedShort = isRipgrep ? rgRejectedShort : grepRejectedShort
        var patterns: [String] = [], positionals: [String] = []
        var i = 0, optionsEnded = false
        while i < rest.count {
            let word = rest[i]
            i += 1
            if optionsEnded || !word.hasPrefix("-") || word == "-" {
                positionals.append(word); continue
            }
            if word == "--" { optionsEnded = true; continue }
            if word.hasPrefix("--") {
                let body = word.dropFirst(2)
                let name = String(body.split(separator: "=", maxSplits: 1).first ?? "")
                let inline = body.contains("=") ? String(body.split(separator: "=", maxSplits: 1).last ?? "") : nil
                if rejectedLong.contains(name) { return nil }
                switch name {
                case "extended-regexp": syntax = .extended
                case "fixed-strings": syntax = .fixed
                case "basic-regexp": syntax = .basic
                case "perl-regexp": syntax = .extended
                default: break
                }
                var value = inline
                if value == nil, longArgs.contains(name) {
                    guard i < rest.count else { return nil }
                    value = rest[i]; i += 1
                }
                if name == "regexp", let value { patterns.append(value) }
                continue
            }
            // A cluster of short options: `-rnw`, `-A3`, `-e pattern`, `-5`.
            let letters = Array(word.dropFirst())
            var k = 0
            while k < letters.count {
                let letter = letters[k]
                k += 1
                if letter.isNumber { continue }
                if rejectedShort.contains(letter) { return nil }
                switch letter {
                case "E": if !isRipgrep { syntax = .extended }   // rg -E is --encoding
                case "P": syntax = .extended
                case "F": syntax = .fixed
                case "G": if !isRipgrep { syntax = .basic }
                default: break
                }
                if shortArgs.contains(letter) {
                    let value: String
                    if k < letters.count { value = String(letters[k...]) }
                    else { guard i < rest.count else { return nil }; value = rest[i]; i += 1 }
                    if letter == "e" { patterns.append(value) }
                    break
                }
            }
        }
        if patterns.isEmpty {
            guard !positionals.isEmpty else { return nil }
            patterns = [positionals.removeFirst()]
        }
        return (patterns, syntax, positionals)
    }

    // MARK: Pattern

    /// The code-style names a pattern wrote, one per alternative. An
    /// alternative that is more than a name with simple anchors around it is
    /// skipped (`fooBar|session.*file` gives `fooBar`); nil when none is left.
    static func names(inPattern pattern: String, syntax: Syntax) -> [String]? {
        let alternatives: [String]
        switch syntax {
        case .fixed: alternatives = pattern.components(separatedBy: "\n")
        case .basic: alternatives = pattern.components(separatedBy: "\\|")
        case .extended:
            guard !pattern.contains("\\|") else { return nil }
            alternatives = pattern.components(separatedBy: "|")
        }
        var names: [String] = []
        for alternative in alternatives {
            guard let found = name(inAlternative: alternative, syntax: syntax) else { continue }
            if let found, !names.contains(found) { names.append(found) }
        }
        return names.isEmpty ? nil : names
    }

    /// `.some(nil)` for a plain word that is not code-style (searched, but
    /// not a name to follow); nil for anything that is not that simple.
    private static func name(inAlternative alternative: String, syntax: Syntax) -> String?? {
        var text = alternative
        if syntax != .fixed {
            if text.hasPrefix("^") { text.removeFirst() }
            if text.hasSuffix("$"), !text.hasSuffix("\\$") { text.removeLast() }
            text = text.replacingOccurrences(of: "\\s+", with: " ").replacingOccurrences(of: "\\s*", with: " ")
                .replacingOccurrences(of: "\\s", with: " ")
            var changed = true
            while changed {
                changed = false
                for prefix in ["\\b", "\\<", "\\.", "\\W"] where text.hasPrefix(prefix) {
                    text.removeFirst(prefix.count); changed = true
                }
                for suffix in ["\\b", "\\>", "\\(", "\\W"] where text.hasSuffix(suffix) {
                    text.removeLast(suffix.count); changed = true
                }
                // ERE `(` alone opens a group; in BRE it is a literal parenthesis.
                if syntax == .basic, text.hasSuffix("(") { text.removeLast(); changed = true }
                if text.hasSuffix(" ") { text.removeLast(); changed = true }
            }
        } else if text.hasSuffix("(") {
            text.removeLast()
        }
        var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let last = words.popLast(), words.allSatisfy(declarationWords.contains) else { return nil }
        guard !last.isEmpty, last.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
              last.first.map({ $0.isLetter || $0 == "_" }) == true else { return nil }
        guard last.count >= 4, PromptSearch.isMarked(last) || TextTokens.subwords(of: last).count > 1 else { return .some(nil) }
        return .some(last)
    }

    // MARK: Paths

    /// The spellings an absolute path under the project may begin with: `/tmp`
    /// and `/private/tmp` name the same folder.
    static func rootPaths(_ root: URL) -> [String] {
        var paths = [root.standardizedFileURL.path]
        if let real = Darwin.realpath(root.path, nil) {
            paths.append(String(cString: real))
            free(real)
        }
        return paths
    }

    /// Whether a path the search names stays inside the project: relative
    /// without `..` leaving it, or absolute under the root.
    static func inside(_ path: String, roots: [String]) -> Bool {
        if path.hasPrefix("~") { return false }
        if path.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            return roots.contains { standardized == $0 || standardized.hasPrefix($0 + "/") }
        }
        var depth = 0
        for part in path.split(separator: "/") {
            if part == ".." { depth -= 1 } else if part != "." { depth += 1 }
            if depth < 0 { return false }
        }
        return true
    }

    /// What the hook keeps per session: the hash `PromptSearch.key` makes, so
    /// names are not written to disk. Locations use their own namespace.
    public static func bodyKey(_ name: String) -> String { PromptSearch.key("body:" + name) }
    public static func locationKey(_ name: String) -> String { PromptSearch.key("where:" + name) }
}

extension ContextService {
    /// The follow-up for a finished search: the definition body of each name
    /// the index defines exactly once (at most two), or, when the search
    /// found nothing, where the index defines those names. Nil when the
    /// project has no index yet — none is built here — or nothing new is
    /// worth saying. `excluding` holds `SearchFollowUp` keys already shown
    /// this session; the returned keys are the ones this text adds. Paths
    /// are written as `paths` says the agent can open them.
    public func searchFollowUp(_ search: SearchFollowUp.Search, projectRoot: URL, excluding: Set<String> = [],
                               paths: AgentPaths = .atRoot,
                               now: () -> Date = Date.init) -> (keys: [String], text: String)? {
        let deadline = now().addingTimeInterval(SearchFollowUp.timeLimit)
        var info = stat()
        let database = projectRoot.appendingPathComponent(".contextos/index.sqlite").path
        guard lstat(database, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let keyOf = search.isEmpty ? SearchFollowUp.locationKey : SearchFollowUp.bodyKey
        let names = search.names.filter { !excluding.contains(keyOf($0)) }
        guard !names.isEmpty, let store = try? Indexer.openStore(forProjectRoot: projectRoot),
              let sites = try? store.definitionSites(named: Set(names)) else { return nil }

        if search.isEmpty {
            guard let access = try? ProjectFileAccess(root: projectRoot) else { return nil }
            var lines: [String] = [], keys: [String] = [], parsed: [String: [Symbol]] = [:]
            // The index can be older than the files: after a rename the empty
            // result is right, so each place is read again before it is named.
            func current(_ path: String) -> [Symbol] {
                if let known = parsed[path] { return known }
                var symbols: [Symbol] = []
                if now() < deadline, !SensitiveFilePolicy.isSensitivePath(path),
                   let data = try? access.read(path, maximumBytes: SearchFollowUp.maxFileBytes),
                   let source = String(data: data, encoding: .utf8) {
                    let language = Language.detect(fromExtension: (path as NSString).pathExtension, source: source)
                    symbols = HeuristicParser().parse(source: source, language: language).symbols
                }
                parsed[path] = symbols
                return symbols
            }
            for name in names {
                var seen = Set<String>()
                let files = sites.filter { $0.name == name && seen.insert($0.path).inserted }.map(\.path)
                let before = lines.count
                for path in files {
                    for symbol in current(path) where symbol.name == name && lines.count < SearchFollowUp.maxLocationLines {
                        lines.append("  \(paths.shown(path)):\(symbol.line) \(symbol.kind.rawValue) `\(name)`")
                    }
                }
                if lines.count > before { keys.append(SearchFollowUp.locationKey(name)) }
            }
            guard !lines.isEmpty else { return nil }
            let text = "[ContextOS] 검색 결과는 0건이지만 색인에는 이 이름의 정의가 있습니다(검색 조건을 확인하세요):\n"
                + lines.joined(separator: "\n") + "\n"
            return (keys, text)
        }

        guard let access = try? ProjectFileAccess(root: projectRoot) else { return nil }
        var blocks: [String] = [], keys: [String] = [], used = 0
        for name in names {
            guard blocks.count < SearchFollowUp.maxNames, now() < deadline else { break }
            let found = sites.filter { $0.name == name }
            guard found.count == 1, let site = found.first, !SensitiveFilePolicy.isSensitivePath(site.path),
                  let data = try? access.read(site.path, maximumBytes: SearchFollowUp.maxFileBytes),
                  let source = String(data: data, encoding: .utf8) else { continue }
            // The index keeps start lines only, and may be older than the
            // file: parse this one file for where the block starts and ends.
            let language = Language.detect(fromExtension: (site.path as NSString).pathExtension, source: source)
            let parsed = HeuristicParser().parse(source: source, language: language).symbols.filter { $0.name == name }
            guard let symbol = parsed.first(where: { $0.line == site.line }) ?? (parsed.count == 1 ? parsed.first : nil) else { continue }
            let lines = source.sourceLines()
            let start = symbol.line, end = min(max(symbol.endLine, symbol.line), lines.count)
            guard start >= 1, start <= end else { continue }
            let wanted = Array(lines[(start - 1)..<min(end, start + SearchFollowUp.bodyLines - 1)])
            // Lines with something to read; most already in the output means
            // the search printed the body (`-A`, `-C`) and this adds nothing.
            // The declaration line is left out: a search for a name shows it.
            let readable = wanted.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 4 }
            let meaningful = readable.count > 1 ? Array(readable.dropFirst()) : readable
            let shown = meaningful.filter { search.output.contains($0) }.count
            if !meaningful.isEmpty, shown * 2 >= meaningful.count { continue }
            let header = "[ContextOS] 정의: \(paths.shown(site.path)):\(start) `\(name)`\n"
            var block = header, last = start - 1
            // Compared as written above, sent masked: with a line number in
            // front, a key's body no longer looks like one.
            let safe = source.maskedSourceLines()[(start - 1)..<(start - 1 + wanted.count)]
            for (offset, line) in safe.enumerated() {
                let text = "\(start + offset): \(line)\n"
                if used + block.count + text.count > SearchFollowUp.maxCharacters - 16 { break }
                block += text
                last = start + offset
            }
            guard last >= start else { break }
            if last < end { block += "…(L\(end)까지)\n" }
            block = SecretMasker.mask(block).text
            used += block.count
            blocks.append(block)
            keys.append(SearchFollowUp.bodyKey(name))
        }
        guard !blocks.isEmpty else { return nil }
        return (keys, blocks.joined())
    }
}
