import Foundation
import CryptoKit

/// High-level facade over indexing + optimization.
///
/// This is the single seam that both the CLI and the MCP server call, so those
/// stay thin adapters. It handles the "user configures nothing" philosophy:
/// queries auto-index the project on first use.
public struct ContextService: Sendable {

    public let indexer: Indexer
    public let optimizer: ContextOptimizer
    public let git: GitAnalyzer
    public let slicer: CodeSlicer
    public let refiner: QueryRefiner
    /// When true, queries fold in Git recency signals automatically.
    public var useGitSignals: Bool
    /// When true, `optimizedBundle` slices files to only the relevant symbols.
    public var useSlicing: Bool
    /// When true, queries are actively refined (dictionary/typo/index) first.
    public var useRefiner: Bool

    public init(
        indexer: Indexer = Indexer(),
        optimizer: ContextOptimizer = ContextOptimizer(),
        git: GitAnalyzer = GitAnalyzer(),
        slicer: CodeSlicer = CodeSlicer(),
        refiner: QueryRefiner = QueryRefiner(),
        useGitSignals: Bool = true,
        useSlicing: Bool = true,
        useRefiner: Bool = true
    ) {
        self.indexer = indexer
        self.optimizer = optimizer
        self.git = git
        self.slicer = slicer
        self.refiner = refiner
        self.useGitSignals = useGitSignals
        self.useSlicing = useSlicing
        self.useRefiner = useRefiner
    }

    /// Whether `url` looks like a real project root worth indexing — used by
    /// the always-on prompt hook so it never tries to index a home directory or
    /// some huge non-project folder the agent happens to be launched in.
    public static func looksLikeProjectRoot(_ url: URL) -> Bool {
        let markers = [
            ".git", ".hg", ".svn", ".contextos",
            "Package.swift", "package.json", "tsconfig.json", "Cargo.toml",
            "go.mod", "pom.xml", "build.gradle", "build.gradle.kts",
            "pyproject.toml", "requirements.txt", "setup.py", "Gemfile",
            "composer.json", "CMakeLists.txt", "Makefile"
        ]
        let fm = FileManager.default
        return markers.contains { fm.fileExists(atPath: url.appendingPathComponent($0).path) }
    }

    /// Whether a "prompt" was written by the agent's host rather than typed by
    /// a person: a background-task notification, a message from another
    /// session, command output. The prompt hook fires for these too, but they
    /// are not requests for code, and files ranked on their text are noise the
    /// agent then pays for. In this Mac's transcripts 226 of 856 hints had been
    /// attached to such prompts.
    public static func isHostGeneratedPrompt(_ prompt: String) -> Bool {
        let text = prompt.drop { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }
        return hostPromptPrefixes.contains { text.hasPrefix($0) }
    }

    /// The prompt without what a host put in front of the person's words,
    /// which the hook then reads names from:
    /// - `<artifact-view-context artifact="…">` … `</artifact-view-context>`:
    ///   the Claude desktop app's description (JSON) of the artifact on screen;
    /// - `<create-pr-command>` … `</create-pr-command>`: its "create PR"
    ///   button's instructions, with nothing typed after them;
    /// - the one-line header of a conversation moved over from Codex,
    ///   `[Codex에서 옮겨온 대화 · 원래 제목: … · 시작일 … · …]`.
    /// The text after them is still the user's and still counts. In a replay
    /// of the hints the hook gave on this Mac (2026-12-19), 9 of the 35 that
    /// listed files or search hits had one of these in front (6 artifact
    /// views, 2 moved conversations, 1 PR command), and names inside them
    /// (an artifact's file list, a conversation's title) could set one off.
    /// A wrapper with no end leaves nothing: where the person's words begin
    /// is unknown.
    public static func userText(of prompt: String) -> String {
        var rest = Substring(prompt)
        while true {
            let text = rest.drop { $0 == " " || $0 == "\t" || $0.isNewline }
            if let tag = hostWrapperTags.first(where: { tag in
                guard text.hasPrefix("<" + tag), let next = text.dropFirst(tag.count + 1).first else { return false }
                return next == ">" || next == " " || next.isNewline
            }) {
                guard let end = text.range(of: "</" + tag + ">") else { return "" }
                rest = text[end.upperBound...]
            } else if text.hasPrefix(codexImportHeader) {
                let line = text.prefix { !$0.isNewline }
                guard line.hasSuffix("]") else { break }
                rest = text[line.endIndex...]
            } else { break }
        }
        return rest.startIndex == prompt.startIndex ? prompt : String(rest)
    }

    private static let hostWrapperTags = ["artifact-view-context", "create-pr-command"]
    private static let codexImportHeader = "[Codex에서 옮겨온 대화 · "

    private static let hostPromptPrefixes = [
        "<task-notification", "<agent-message", "<cross-session-message", "<system-reminder",
        "<ci-monitor-event", "<side-sessions-event", "<local-command-", "<bash-", "<heartbeat",
        "[Request interrupted", "[SYSTEM NOTIFICATION", "Another Claude session sent a message"
    ]

    /// Actively refine a raw query against a project's symbol vocabulary.
    public func refineQuery(_ query: String, projectRoot: URL) -> RefinedQuery {
        let store = try? Indexer.openStore(forProjectRoot: projectRoot)
        let vocab = ((try? store?.symbolNames()) ?? []) + ((try? store?.allFiles().map(\.relativePath)) ?? [])
        return refiner.refine(query, vocabulary: vocab)
    }

    /// A lightweight snapshot of an index, for stats display.
    public struct ProjectSummary: Sendable {
        public var files: Int
        public var symbols: Int
        public var imports: Int
        public var byLanguage: [Language: Int]
        /// Estimated tokens if the *whole* project were sent as context — the
        /// baseline the optimizer saves against.
        public var estimatedTotalTokens: Int
    }

    /// Ensure `projectRoot` has a **fresh** index. Always runs the incremental
    /// indexer, which checks size, mtime, ctime and file identity. Unchanged
    /// files avoid content reads; copies preserving mtime are still checked.
    /// Files can change during a query, so this is a fresh scan, not an atomic
    /// snapshot of the whole working tree.
    @discardableResult
    public func ensureIndexed(projectRoot: URL, forceReindex: Bool = false) throws -> Bool {
        try indexer.index(projectRoot: projectRoot, force: forceReindex)
        return true
    }

    /// Force a full reparse, including unchanged source (e.g. after a parser update).
    public func reindex(projectRoot: URL) throws -> IndexStats {
        try indexer.index(projectRoot: projectRoot, force: true)
    }

    /// One query's ranking plus the index it was read from, so assembling the
    /// bundle reuses the same connection and file list instead of reopening the
    /// database and reloading every file row for each step.
    private struct RankedContext {
        var selection: ContextSelection
        let index: ContextBundleBuilder.Index
    }

    /// The query with absolute paths under the project made relative to it,
    /// whichever way they are spelled. The longest spelling goes first: one
    /// can be the end of another (`/tmp/app`, `/private/tmp/app`).
    static func relativeToRoot(_ query: String, projectRoot: URL) -> String {
        guard query.contains("/") else { return query }
        return Set(SearchFollowUp.rootPaths(projectRoot)).sorted { $0.count > $1.count }
            .reduce(query) { $0.replacingOccurrences(of: $1 + "/", with: "") }
    }

    /// Rank the most relevant files for a query (auto-indexes if needed).
    private func rankedContext(
        query: String,
        projectRoot: URL,
        tokenBudget: Int,
        maxTerms: Int? = nil
    ) throws -> RankedContext {
        // Git only reads its own state, so ask it while the index is checked
        // instead of after: the two waits overlap instead of adding up.
        let pendingSignals = useGitSignals ? Deferred { [git] in git.signals(projectRoot) } : nil
        try ensureIndexed(projectRoot: projectRoot)
        let store = try Indexer.openStore(forProjectRoot: projectRoot)
        let files = try store.allFiles()

        let vocabulary = try store.symbolNames() + files.map(\.relativePath)
        let relativeQuery = Self.relativeToRoot(query, projectRoot: projectRoot)
        var refined = useRefiner ? refiner.refine(TextTokens.withoutFileReferences(relativeQuery), vocabulary: vocabulary) : nil
        refined?.original = query
        if let maxTerms, let terms = refined?.terms { refined?.terms = Array(terms.prefix(maxTerms)) }
        var snapshot = IndexSnapshot(files: files, symbolsByFile: try store.symbolsByFile(),
                                     importsByFile: try store.importsByFile())
        // Read once: ranking links files through aliases, delivery reuses them.
        let scopes = ModuleScopes.load(projectRoot: projectRoot, files: files)
        snapshot.moduleScopes = scopes
        var selection = optimizer.selectContext(
            query: relativeQuery, from: snapshot, tokenBudget: tokenBudget,
            signals: pendingSignals?.value ?? .empty, overrideTerms: refined?.terms,
            termSources: Dictionary((refined?.expansions ?? []).flatMap { expansion in
                expansion.to.map { ($0, expansion.from) } }, uniquingKeysWith: { first, _ in first })
        )
        selection.query = query
        selection.refinement = refined
        return RankedContext(selection: selection, index: .init(store: store, files: files, moduleScopes: scopes))
    }

    public func relevantContext(query: String, projectRoot: URL, tokenBudget: Int) throws -> ContextSelection {
        var ranked = try rankedContext(query: query, projectRoot: projectRoot, tokenBudget: Int.max)
        ranked.selection.tokenBudget = max(0, tokenBudget)
        return assembleBundle(ranked.selection, projectRoot: projectRoot, memory: nil, index: ranked.index).selection
    }

    /// The files a prompt pointed at directly, for an editor prompt hook: at
    /// most two, one line each. Returns nil when the prompt names no file or
    /// symbol of this project. Records nothing — the caller decides.
    ///
    /// `shownPaths` are the files this hint lists. `sentPaths` adds the files
    /// in `excluding` the prompt named again: stored and passed as `excluding`
    /// on the session's next prompt, it holds only files that session was
    /// shown, so one that did not fit under `maxFiles` is offered then.
    ///
    /// The hint is paid for again on every turn of the session, and in 376
    /// on/off task runs (docs/AB_ROOT_CAUSE_2026-12-14.md) a hint that named
    /// the wrong file (a similar name in another language) widened the search
    /// instead of shortening it, while no run called a ContextOS tool unasked.
    /// So a file is listed only when
    ///   (a) the prompt wrote its name or path (`ReadOutline.swift`, the stem
    ///       `ReadOutline` written as code, or `Makefile` for a file with no
    ///       extension), or
    ///   (b) the prompt wrote, as code, the whole name of a symbol it defines.
    /// "As code" is `ContextOptimizer.codeIdentifiers`' marking — backticks,
    /// `name(`, `.name`, `_`, inner capitals — plus names like `HTTPClient`;
    /// a plain word (`test`, `optimize`) never counts, nor does a partial
    /// match (`~name`), a translated term, an import link or Git recency.
    /// Nor does the project's own name said in passing ("ContextOS가 느려요").
    ///
    /// The text writes paths as `paths` says the agent can open them; the
    /// returned paths stay project-relative.
    public func promptContext(
        query: String,
        projectRoot: URL,
        maxFiles: Int = 2,
        excluding: Set<String> = [],
        paths: AgentPaths = .atRoot
    ) throws -> (shownPaths: [String], sentPaths: [String], text: String, snippet: String?, snippetName: String?,
                 snippetLines: PromptSearch.Block?)? {
        let (names, marked, written) = Self.promptNames(query)
        let writtenKeys = Set(written.map { $0.lowercased() })
        // Most prompts name nothing. Without a file reference, a word written
        // as code or a capitalised word (a file like `Makefile`), no file can
        // pass the gate below, so answer before the index is checked and
        // loaded. A project with no `.contextos` yet is still indexed: that
        // creates the folder the hook's other once-per-session lines need.
        if !Self.mayNameAFile(query: query, written: written, names: names, marked: marked, projectRoot: projectRoot) {
            return nil
        }
        // Below the root a written path may be meant from where the agent
        // stands (`src/util.py` in `backend`), and the ranking reads paths
        // from the root only, taking a root file of that name as the one
        // meant. The file it names from the agent's folder is asked for as
        // well; which of the two was meant is not guessed, both are listed.
        let fromHere = paths.filesNamedFromHere(in: query, projectRoot: projectRoot)
        // A long paste is ranked on what the gate below can use; the names
        // themselves are still read from the whole prompt.
        let short = Self.rankingQuery(for: query, names: names, marked: marked, projectRoot: projectRoot)
        let asked = short ?? query
        let ranked = try rankedContext(query: fromHere.isEmpty ? asked : asked + "\n" + fromHere.joined(separator: " "),
                                       projectRoot: projectRoot, tokenBudget: Int.max,
                                       maxTerms: short == nil ? nil : Self.maxRankedTerms)
        let namedFromHere = Set(fromHere.map { $0.lowercased() })
        // A CamelCase word that is the project's or a target's name is the
        // product being talked about unless the writer marked it as code.
        let products = Self.productNames(projectRoot: projectRoot, paths: ranked.index.files.map(\.relativePath))
        let code = written.filter { word in
            let key = word.lowercased()
            if names.explicit.contains(key) { return true }
            if !word.contains("_"), products.contains(key) { return false }
            return TextTokens.subwords(of: word).count > 1 || marked.contains(key)
        }
        let codeKeys = Set(code.map { $0.lowercased() })
        // A file with no extension is named by its whole name as written
        // (`Makefile`, `Dockerfile`); an all-lowercase one (`configure`) is
        // an ordinary word unless marked as code, which `codeKeys` covers.
        let bareNames = written.filter { $0.contains(where: \.isUppercase) }
        func isWrittenName(_ path: String) -> Bool {
            let name = path.split(separator: "/").last.map(String.init) ?? path
            return codeKeys.contains(PathResolution.stem(of: path).lowercased()) || (!name.contains(".") && bareNames.contains(name))
        }

        // The ranking already marks most files that could pass; a one-word
        // stem in backticks (`optimizer`) and a file with no extension it does
        // not. The gate below checks each against the index instead of
        // trusting the label.
        func isRequested(_ file: ScoredFile) -> Bool { file.reasons.contains { $0.hasPrefix("requested file ") } }
        let candidates = Array(ranked.selection.included.filter { file in
            isRequested(file) || isWrittenName(file.path)
                || file.reasons.contains { $0.hasPrefix("named implementation ") || $0.hasPrefix("code name ") }
        }.prefix(64))
        guard !candidates.isEmpty else { return nil }
        let symbolsByPath = (try? ranked.index.store.symbols(forPaths: candidates.map(\.path))) ?? [:]

        // A name more than three files answer to is not a pointer: `index.ts`
        // in every package, `viewDidLoad` in every screen.
        var fileNamed: [String: [String]] = [:]
        var definitions: [String: [(path: String, symbol: Symbol)]] = [:]
        for file in candidates {
            if isRequested(file) {
                fileNamed["/" + (file.path.split(separator: "/").last.map { $0.lowercased() } ?? ""), default: []].append(file.path)
            } else if isWrittenName(file.path) {
                fileNamed[PathResolution.stem(of: file.path).lowercased(), default: []].append(file.path)
            }
            for symbol in symbolsByPath[file.path] ?? [] where codeKeys.contains(symbol.name.lowercased()) {
                definitions[symbol.name.lowercased(), default: []].append((file.path, symbol))
            }
        }
        // The file a path names from the agent's folder is one file, however
        // many others share its name.
        let named = Set(fileNamed.values.filter { $0.count <= ContextOptimizer.maxNamedDefinitions }.joined())
            .union(candidates.map(\.path).filter { namedFromHere.contains($0.lowercased()) })
        var namedSymbols: [String: [Symbol]] = [:]
        for found in definitions.values {
            // Where a file spells the name as the prompt does (`formatDuration`),
            // one that differs in case (Go's `FormatDuration`) was not named.
            let sameCase = found.filter { code.contains($0.symbol.name) }
            let kept = sameCase.isEmpty ? found : sameCase
            guard Set(kept.map(\.path)).count <= ContextOptimizer.maxNamedDefinitions else { continue }
            for item in kept { namedSymbols[item.path, default: []].append(item.symbol) }
        }

        func isTest(_ file: ScoredFile) -> Bool {
            !Set(TextTokens.subwords(of: file.path)).isDisjoint(with: ContextOptimizer.testMarkers)
        }
        // Rank order within each group: files named as files, then
        // implementation files defining a named symbol, then tests.
        let passed = candidates.filter { named.contains($0.path) || namedSymbols[$0.path] != nil }
        let others = passed.filter { !named.contains($0.path) }
        // Of several files a name fits, the one the path names from the
        // agent's folder comes first, then those under that folder: the cap
        // below must not keep two from elsewhere and drop the nearest.
        let namedFiles = passed.filter { named.contains($0.path) }
        let nearest = namedFiles.filter { namedFromHere.contains($0.path.lowercased()) }
        let near = namedFiles.filter { !namedFromHere.contains($0.path.lowercased()) && paths.holds($0.path) }
        let far = namedFiles.filter { !namedFromHere.contains($0.path.lowercased()) && !paths.holds($0.path) }
        let ordered = nearest + near + far + others.filter { !isTest($0) } + others.filter(isTest)
        // Drop files already injected on the previous prompt, then cap — so a
        // long session doesn't re-inject the same files every turn.
        let shown = ordered.filter { !excluding.contains($0.path) }.prefix(maxFiles)
        guard !shown.isEmpty else { return nil }   // nothing passed, or nothing new since last time
        let shownPaths = shown.map(\.path)

        var out = "[ContextOS] 요청에 나온 이름이 있는 파일:\n"
        for file in shown {
            // One line: the path, then where the names the prompt wrote are
            // defined in it — the gate's symbols first, then any other symbol
            // whose whole name is a word of the prompt (`claim` in a named file).
            let gate = (namedSymbols[file.path] ?? []).sorted { $0.line < $1.line }
            let extra = (symbolsByPath[file.path] ?? []).filter { symbol in
                let name = symbol.name.lowercased()
                return writtenKeys.contains(name) && !TextTokens.stopwords.contains(name) && !gate.contains(symbol)
            }
            let lines = (gate + extra).prefix(3).map { "L\($0.line) \($0.name)" }.joined(separator: ", ")
            out += "- \(paths.shown(file.path))\(lines.isEmpty ? "" : "  " + lines)\n"
        }
        let snippet = shown.first.flatMap {
            Self.namedSnippet($0, query: query, symbols: symbolsByPath[$0.path] ?? [], projectRoot: projectRoot, paths: paths)
        }
        out += snippet?.text ?? ""
        return (shownPaths, shownPaths + ordered.map(\.path).filter(excluding.contains), out, snippet?.text, snippet?.name,
                snippet.map { PromptSearch.Block(path: $0.path, lines: $0.lines) })
    }

    private typealias CodeNames = (all: Set<String>, single: Set<String>, weak: Set<String>, explicit: Set<String>)

    /// The names `promptContext`'s gate reads from a prompt: its code names,
    /// those marked as code, and its ASCII words as written (four characters
    /// or more) that are among the names.
    private static func promptNames(_ query: String) -> (names: CodeNames, marked: Set<String>, written: Set<String>) {
        let text = TextTokens.withoutFileReferences(query)
        let names = ContextOptimizer.codeIdentifiers(in: text)
        let marked = names.single.subtracting(names.weak)
        let written = Set(text.split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$")) }
            .map(String.init).filter { $0.count >= 4 && names.all.contains($0.lowercased()) })
        return (names, marked, written)
    }

    /// The ranking compares every term with every file and symbol, so its time
    /// grows with the prompt: a 10,000-character paste took 18 seconds in a
    /// project of 3,000 files, and the hook is ended at 20.
    static let maxRankedTerms = 64
    static let maxRankedReferences = 32
    static let maxRankedNames = 24
    static let maxRankedLead = 300

    /// What a long prompt is ranked on: the files it names, the names it wrote
    /// as code (marked again as it marked them) and its opening words. Nil for
    /// a prompt short enough to be ranked as it is.
    private static func rankingQuery(for query: String, names: CodeNames, marked: Set<String>, projectRoot: URL) -> String? {
        let relative = Self.relativeToRoot(query, projectRoot: projectRoot)
        let text = TextTokens.withoutFileReferences(relative)
        var seen = Set<String>()
        let references = TextTokens.fileReferences(in: relative).filter { seen.insert($0.lowercased()).inserted }
        guard TextTokens.queryTerms(text).count > maxRankedTerms || references.count > maxRankedReferences else { return nil }
        // Names marked as code first, then capitalised words, which can name
        // a file with no extension (`Makefile`); each in the order written.
        seen = []
        var code: [String] = [], capitalised: [String] = []
        for word in text.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$")) }) {
            guard code.count < maxRankedNames else { break }
            let key = word.lowercased()
            guard word.count >= 4, names.all.contains(key), seen.insert(key).inserted else { continue }
            if names.explicit.contains(key) { code.append("`\(word)`") }
            else if marked.contains(key) || TextTokens.subwords(of: String(word)).count > 1 { code.append(String(word)) }
            else if word.contains(where: \.isUppercase) { capitalised.append(String(word)) }
        }
        // Cut between words, and without backticks: an open one would mark
        // everything after it as code.
        var lead = String(text.prefix(maxRankedLead))
        if lead.count == maxRankedLead, let space = lead.lastIndex(where: \.isWhitespace) { lead = String(lead[..<space]) }
        return (references.prefix(maxRankedReferences) + (code + capitalised).prefix(maxRankedNames)
            + [lead.replacingOccurrences(of: "`", with: " ")]).joined(separator: " ")
    }

    /// Whether `promptContext` or `promptSearch` could say anything about this
    /// prompt once the project is indexed: it names a file, writes a name as
    /// code or quotes a phrase. The prompt hook waits for a first index only
    /// then. Reads no file and opens no index.
    public static func promptMayUseIndex(query: String, projectRoot: URL) -> Bool {
        if !PromptSearch.terms(in: query).isEmpty { return true }
        let (names, marked, written) = promptNames(query)
        return mayNameAFile(query: query, written: written, names: names, marked: marked, projectRoot: projectRoot,
                            unlessIndexed: false)
    }

    /// False only when `promptContext`'s gate cannot pass any file for this
    /// prompt, whatever the index holds, and (with `unlessIndexed`) the
    /// project already has its `.contextos` folder. Reads no file and opens no index.
    private static func mayNameAFile(
        query: String, written: Set<String>, names: CodeNames,
        marked: Set<String>, projectRoot: URL, unlessIndexed: Bool = true
    ) -> Bool {
        // The same three ways a file passes: named as a file (the ranking's
        // references, read from the query as `rankedContext` rewrites it), a
        // name written as code — before product names are taken out, which
        // only removes some — or a capitalised word for an extensionless file.
        let relativeQuery = Self.relativeToRoot(query, projectRoot: projectRoot)
        if !TextTokens.fileReferences(in: relativeQuery).isEmpty { return true }
        if written.contains(where: { word in
            let key = word.lowercased()
            return names.explicit.contains(key) || marked.contains(key)
                || TextTokens.subwords(of: word).count > 1 || word.contains(where: \.isUppercase)
        }) { return true }
        guard unlessIndexed else { return false }
        var isDirectory: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent(".contextos").path,
                                                isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    /// Folders whose children are a project's targets or packages.
    private static let targetContainers: Set<String> = ["sources", "source", "src", "tests", "packages", "apps", "cmd", "crates", "lib"]

    /// Lowercased names a prompt may use for the product itself: the root
    /// folder, the top-level folders, and the folders directly under a source
    /// container (`Sources/ContextOSCore`, `packages/web`). From indexed
    /// paths only; nothing is read.
    static func productNames(projectRoot: URL, paths: [String]) -> Set<String> {
        var names: Set<String> = [projectRoot.standardizedFileURL.lastPathComponent.lowercased()]
        for path in paths {
            let parts = path.split(separator: "/", maxSplits: 2)
            guard parts.count > 1 else { continue }
            names.insert(parts[0].lowercased())
            if parts.count > 2, targetContainers.contains(parts[0].lowercased()) { names.insert(parts[1].lowercased()) }
        }
        return names
    }

    /// Lines of a named function shown in the hint, at most.
    static let snippetMaxLines = 60
    static let snippetMaxCharacters = 3_000

    /// The body of the function the prompt named, with line numbers, so the
    /// agent can start from it instead of searching. Only when the first file
    /// defines a name the prompt wrote as code (backticks, `name(`, `a.b`,
    /// snake_case, camelCase) — an English word in a Korean sentence is not
    /// enough — never for a sensitive path; secrets are masked as in read_optimized.
    /// Among several such functions the shortest block wins.
    static func namedSnippet(_ file: ScoredFile, query: String, symbols: [Symbol], projectRoot: URL,
                             paths: AgentPaths = .atRoot)
        -> (text: String, name: String, path: String, lines: ClosedRange<Int>)? {
        // Not only the first reason: a file the prompt also names (`orders.py`
        // 의 `place_order`) has "requested file" in front of it.
        guard file.reasons.contains(where: { $0.hasPrefix("named implementation ") || $0.hasPrefix("code name ") }),
              !SensitiveFilePolicy.isSensitivePath(file.path),
              Set(TextTokens.subwords(of: file.path)).isDisjoint(with: ContextOptimizer.testMarkers) else { return nil }
        let names = ContextOptimizer.codeIdentifiers(in: TextTokens.withoutFileReferences(query))
        // Five or more characters: `null` or `Half` in a prompt is rarely the function meant.
        let marked = names.single.subtracting(names.weak).filter { $0.count >= 5 }
        // Functions and methods only: the first lines of a 500-line class rarely hold what was asked.
        func wanted(_ symbol: Symbol) -> Bool { (symbol.kind == .function || symbol.kind == .method) && marked.contains(symbol.name.lowercased()) }
        guard symbols.contains(where: wanted),
              let access = try? ProjectFileAccess(root: projectRoot),
              let data = try? access.read(file.path, maximumBytes: 2_000_000),
              let source = String(data: data, encoding: .utf8) else { return nil }
        // The index keeps start lines only; parse this one file for block ends.
        let candidates = HeuristicParser().parse(source: source, language: file.language).symbols
            .filter(wanted)
        guard let symbol = candidates.min(by: { $0.endLine - $0.line < $1.endLine - $1.line }) else { return nil }
        let name = symbol.name
        // Masked before the line numbers go in front; the mask below is a second pass.
        let lines = source.maskedSourceLines()
        let start = symbol.line, end = min(symbol.endLine, lines.count)
        guard start >= 1, start <= end else { return nil }
        var body = "", shownEnd = start - 1
        for number in start...min(end, start + snippetMaxLines - 1) {
            let line = "\(number): \(lines[number - 1])\n"
            if body.count + line.count > snippetMaxCharacters { break }
            body += line
            shownEnd = number
        }
        guard shownEnd >= start else { return nil }
        let masked = SecretMasker.mask(body)
        let more = shownEnd < end ? " (\(end - start + 1)줄 중 \(shownEnd - start + 1)줄)" : ""
        return ("\n\(paths.shown(file.path)) L\(start)-\(end) `\(name)`\(more):\n" + masked.text, name, file.path, start...shownEnd)
    }

    /// The selection plus a ready-to-send bundle of the included files' contents.
    ///
    /// This is what `read_optimized` returns: the minimal context the agent
    /// should actually see, already inside the token budget. Two extra token
    /// levers on top of selection + slicing:
    ///   - `memory`: bodies already delivered this session are skipped with a
    ///     one-line marker instead of resent.
    ///   - relevant-but-over-budget files are appended as a signatures-only
    ///     outline (from the index, no file reads) so the agent still sees the
    ///     surrounding structure for a handful of tokens.
    public func optimizedBundle(
        query: String,
        projectRoot: URL,
        tokenBudget: Int,
        memory: SessionMemory? = nil
    ) throws -> (selection: ContextSelection, bundle: String, skippedUnchanged: Int,
                 deliveredFullTokens: Int, deliveredTokens: Int) {
        // Rank first, then charge for what we actually send. Charging for whole
        // files here excluded large files before their small slices could fit.
        var ranked = try rankedContext(
            query: query, projectRoot: projectRoot, tokenBudget: Int.max
        )
        ranked.selection.tokenBudget = max(0, tokenBudget)
        let assembled = assembleBundle(ranked.selection, projectRoot: projectRoot, memory: memory,
                                       measureFullText: true, index: ranked.index)
        return (assembled.selection, assembled.bundle, assembled.skipped,
                assembled.deliveredFull, assembled.selection.estimatedTokens)
    }

    /// Proactively build context from the files you're **currently editing**
    /// (uncommitted Git changes) — no query needed. Returns nil if the working
    /// tree is clean. This powers the "we prepared context for you" experience.
    public func proactiveContext(
        projectRoot: URL,
        tokenBudget: Int = 8000
    ) throws -> (selection: ContextSelection, bundle: String)? {
        let signals = git.signals(projectRoot)
        guard !signals.changedPaths.isEmpty else { return nil }
        try ensureIndexed(projectRoot: projectRoot)
        let store = try Indexer.openStore(forProjectRoot: projectRoot)
        let files = try store.allFiles()
        var snapshot = IndexSnapshot(files: files, symbolsByFile: try store.symbolsByFile(),
                                     importsByFile: try store.importsByFile())
        let scopes = ModuleScopes.load(projectRoot: projectRoot, files: files)
        snapshot.moduleScopes = scopes
        var selection = optimizer.selectContext(query: "", from: snapshot, tokenBudget: Int.max, signals: signals)
        guard !selection.included.isEmpty else { return nil }
        selection.tokenBudget = max(0, tokenBudget)
        let assembled = assembleBundle(selection, projectRoot: projectRoot, memory: nil,
                                       index: .init(store: store, files: files, moduleScopes: scopes))
        return (assembled.selection, assembled.bundle)
    }

    /// Concatenate the included files (sliced when a query narrowed them).
    /// With a `memory`, bodies identical to ones already delivered this session
    /// are replaced by a one-line marker. Also returns `deliveredFull`: the full
    /// token size of the files actually delivered this call (excluding deduped
    /// ones) — the honest baseline for "what you'd have read without ContextOS".
    private func assembleBundle(
        _ selection: ContextSelection,
        projectRoot: URL,
        memory: SessionMemory?,
        measureFullText: Bool = false,
        index: ContextBundleBuilder.Index? = nil
    ) -> (selection: ContextSelection, bundle: String, skipped: Int, deliveredFull: Int) {
        guard let builder = try? ContextBundleBuilder(service: self, selection: selection, projectRoot: projectRoot,
                                                      memory: memory, index: index) else {
            var failed = selection
            failed.excluded = selection.included + selection.excluded
            failed.included = []
            failed.estimatedTokens = 0
            failed.omissions = ["프로젝트 코드 접근 실패"]
            return (failed, "", 0, 0)
        }
        return builder.build(measureFullText: measureFullText)
    }

    /// A signatures-only outline of relevant files that didn't fit the budget,
    /// built from the index (no file reads). A few tokens buy the agent the
    /// structure of what else exists, and the line numbers to ask for it.
    func appendingSignatureOutline(to body: String, for excluded: [ScoredFile], projectRoot: URL, tokenBudget: Int,
                                   store openStore: IndexStore? = nil) -> String {
        guard !excluded.isEmpty, tokenBudget > 0 else { return body }
        let estimator = optimizer.estimator
        let remaining = tokenBudget - estimator.estimate(text: body)
        guard remaining > 0 else { return body }
        let shown = Array(excluded.prefix(5))
        guard let store = openStore ?? (try? Indexer.openStore(forProjectRoot: projectRoot)),
              // Targeted: only the shown files' symbols, not the whole table.
              let symbolsByPath = try? store.symbols(forPaths: shown.map(\.path))
        else { return body }

        // A file can also be left out as an alternative to one that was sent;
        // the budget is named only when a body would not have fitted.
        var out = shown.contains { $0.estimatedTokens > remaining } ? "// 시그니처 목차 (본문 예산 초과)\n" : "// 시그니처 목차 (본문 생략)\n"
        var hasFile = false
        for file in shown {
            let heading = "// \(file.path)\n"
            guard estimator.estimate(text: out + heading) <= remaining else { break }
            out += heading
            hasFile = true
            guard let symbols = symbolsByPath[file.path], !symbols.isEmpty else { continue }
            for sym in symbols.prefix(12) {
                let line = "//   L\(sym.line)  \(sym.kind.rawValue) \(sym.name)\n"
                guard estimator.estimate(text: out + line) <= remaining else { break }
                out += line
            }
        }
        // Don't spend the last tokens on an empty outline heading.
        guard hasFile else { return body }
        let combined = body + out
        return estimator.estimate(text: combined) <= tokenBudget ? combined : body
    }

    /// The **delivery** saving to record: the full-file size of what ContextOS
    /// actually delivered this call vs the complete response, outlines included. This
    /// is the honest measure — "you were going to read these files (fullTokens);
    /// ContextOS gave you deliveredTokens instead" — recorded once, at the
    /// read_optimized delivery point (not on planning calls or the hint hook, so
    /// nothing is double-counted or inflated by a whole-project baseline).
    ///
    /// Returned, not written: the server stores it after its reply, because the
    /// shared database can be locked for seconds.
    public static func deliveryEvent(
        query: String,
        projectRoot: URL,
        fullTokens: Int,
        deliveredTokens: Int,
        contextScore: Int,
        fileCount: Int,
        omitted: Int = 0
    ) -> UsageEvent? {
        guard fullTokens > deliveredTokens else { return nil }   // nothing saved (e.g. all deduped)
        return UsageEvent(
            project: projectRoot.path,
            query: query,
            selectedTokens: deliveredTokens,
            fullTokens: fullTokens,
            contextScore: contextScore,
            fileCount: fileCount,
            omitted: omitted
        )
    }

    /// Summary stats for an already-indexed project.
    public func summary(projectRoot: URL) throws -> ProjectSummary {
        let store = try Indexer.openStore(forProjectRoot: projectRoot)
        let total = try store.allFiles().reduce(0) { sum, file in
            sum + optimizer.estimator.estimate(byteCount: file.byteSize, language: file.language)
        }
        return ProjectSummary(
            files: try store.fileCount(),
            symbols: try store.symbolCount(),
            imports: try store.importCount(),
            byLanguage: try store.fileCountByLanguage(),
            estimatedTotalTokens: total
        )
    }
}

/// A value computed on another thread while the caller keeps working; reading
/// `value` waits for it.
private final class Deferred<Value: Sendable>: @unchecked Sendable {
    private var result: Value?
    private let done = DispatchSemaphore(value: 0)

    init(_ work: @escaping @Sendable () -> Value) {
        DispatchQueue.global(qos: .userInitiated).async {
            self.result = work()
            self.done.signal()
        }
    }

    /// Read once, from the thread that created it.
    var value: Value {
        done.wait()
        done.signal()
        return result!
    }
}

private extension ScoredFile {
    /// The stored path is already project-relative; kept as a named accessor so
    /// the read-side intent is explicit.
    var relativePathForRead: String { path }
}
