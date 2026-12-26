import Foundation

/// Selects the minimal, most-relevant set of files for a query — the core of
/// ContextOS's token savings. Entirely rule-based (no AI):
///
///   1. Lexical scoring: query terms vs symbol names, file names, paths, imports.
///   2. Import-graph expansion: strong hits pull in their neighbours, with decay
///      (this is how "login" reaches auth → jwt → database).
///   3. Greedy selection within a token budget, surfacing what didn't fit.
public struct ContextOptimizer: Sendable {

    public var estimator: TokenEstimator
    /// How many import-graph hops to expand from a matched file.
    public var maxHops: Int
    /// Score multiplier applied per hop during expansion (0–1).
    public var linkDecay: Double

    public init(
        estimator: TokenEstimator = TokenEstimator(),
        maxHops: Int = 2,
        linkDecay: Double = 0.4
    ) {
        self.estimator = estimator
        self.maxHops = maxHops
        self.linkDecay = linkDecay
    }

    // Per-term score by strongest category it matched.
    private static let symbolExactScore = 5.0
    private static let symbolPartialScore = 3.0
    private static let fileNameScore = 3.0
    private static let pathScore = 2.0
    private static let importScore = 1.0
    // Git recency boosts (Smart Context Builder): actively-edited files rise.
    private static let gitChangedBoost = 3.0
    private static let gitRecentBoost = 1.5
    static let testMarkers: Set<String> = ["test", "tests", "spec", "specs"]
    static let maxNamedDefinitions = 3

    /// ASCII identifiers in a query. `single` holds 4+ character words written as
    /// code — in backticks, followed by `(`, after `.`, with `_` or inner capitals —
    /// or (weaker evidence, kept in `weak` too) any ASCII word inside a sentence
    /// in another script, as in "naturaltime을 고쳐 주세요". `explicit` holds the
    /// words the writer marked on purpose: backticks, `name(`, `.name`.
    private static func isHangul(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) || (0x1100...0x11FF).contains($0.value) || (0x3130...0x318F).contains($0.value) }
    }

    static func codeIdentifiers(in query: String) -> (all: Set<String>, single: Set<String>, weak: Set<String>, explicit: Set<String>) {
        let chars = Array(query)
        let foreignText = chars.contains { $0.isLetter && !$0.isASCII }
        var backticked = false
        var all = Set<String>(), single = Set<String>(), strong = Set<String>(), explicit = Set<String>()
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "`" { backticked.toggle(); i += 1; continue }
            guard c.isASCII, c.isLetter || c == "_" || c == "$" else { i += 1; continue }

            var j = i
            while j < chars.count, chars[j].isASCII, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "$" { j += 1 }
            // A piece of a word with non-ASCII letters ("naïve_x") is not an
            // identifier; a Korean particle after it ("naturaltime을") is fine.
            let gluedBefore = i > 0 && chars[i - 1].isLetter && !chars[i - 1].isASCII
            let gluedAfter = j < chars.count && chars[j].isLetter && !chars[j].isASCII && !Self.isHangul(chars[j])
            if gluedBefore || gluedAfter {
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { j += 1 }
                i = j; continue
            }
            let word = String(chars[i..<j])
            let lower = word.lowercased()
            all.insert(lower)
            let innerCapital = zip(word, word.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
            let deliberate = backticked || (j < chars.count && chars[j] == "(") || (i > 0 && chars[i - 1] == ".")
            if deliberate { explicit.insert(lower) }
            let marked = deliberate || word.contains("_") || innerCapital
            if lower.count >= 4 && (marked || foreignText) { single.insert(lower) }
            if lower.count >= 4 && marked { strong.insert(lower) }
            i = j
        }
        return (all, single, single.subtracting(strong), explicit)
    }

    public func selectContext(
        query: String,
        from snapshot: IndexSnapshot,
        tokenBudget: Int,
        signals: GitSignals = .empty,
        overrideTerms: [String]? = nil,
        // Expanded term → the query word it came from ("시간" gives "time"
        // and "date"), so one word cannot count as two topics.
        termSources: [String: String] = [:]
    ) -> ContextSelection {
        // Use actively-refined terms when provided, else derive from the query.
        let rawQuery = TextTokens.withoutFileReferences(query)
        let codeNames = Self.codeIdentifiers(in: rawQuery)
        let terms = Self.bounded(overrideTerms ?? TextTokens.queryTerms(rawQuery), codeNames: codeNames.single)
        // ASCII runs are split from Hangul so "naturaltime을" still names `naturaltime`.
        let identifiers = Set(rawQuery.split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "$" }.map { $0.lowercased() })
            .union(codeNames.all)
        let identifierLengths = Set(identifiers.map { $0.utf8.count })
        let wantsTests = !Set(terms).isDisjoint(with: ["test", "tests", "testing", "spec", "specs", "테스트"])
        let files = snapshot.files
        let references = TextTokens.fileReferences(in: query).map {
            $0.hasPrefix("./") ? String($0.dropFirst(2)).lowercased() : $0.lowercased()
        }
        let indexedPaths = Set(files.map { $0.relativePath.lowercased() })
        let exactReferences = Set(references).intersection(indexedPaths)
        let explicitPaths = Set(files.filter { file in
            let path = file.relativePath.lowercased()
            return references.contains { reference in
                if exactReferences.contains(reference) { return path == reference }
                return reference.contains("/")
                    ? path.hasSuffix("/" + reference)
                    : path.split(separator: "/").last.map(String.init) == reference
            }
        }.map(\.relativePath))
        let symbolsByFile = snapshot.symbolsByFile
        let importsByFile = snapshot.importsByFile

        // Proceed if there's *any* signal: query terms or Git recency.
        guard !files.isEmpty, !terms.isEmpty || !signals.isEmpty || !explicitPaths.isEmpty || !codeNames.single.isEmpty else {
            return ContextSelection(
                query: query, terms: terms, included: [], excluded: [],
                tokenBudget: tokenBudget, estimatedTokens: 0, contextScore: 0
            )
        }

        var byID: [Int64: IndexedFile] = [:]
        for f in files { if let id = f.id { byID[id] = f } }

        // Inverse document frequency: a term that matches a *distinctive* symbol
        // (appears in few files) is a much stronger signal than one that matches
        // a ubiquitous name. Rare matches get boosted, common ones stay ~1.
        let fileCount = files.count
        // Global document frequency across every matchable surface — symbol
        // names, file-name stems, and path components — so a term that's common
        // *anywhere* (e.g. "file", "view", "test") is recognised as low-signal,
        // not just one that happens to be a common symbol. This is what stops a
        // broad dictionary expansion like 파일→"file" from flooding the results.
        // Tokenize each surface once per query. Repeating camel-case splitting
        // inside every term × symbol pair dominated large-project ranking.
        struct LexicalFile {
            var stem: String
            var stemWords: Set<String>
            var pathWords: Set<String>
            var symbols: [(name: String, words: [String])]
            var importWords: Set<String>
        }
        var lexicalByID: [Int64: LexicalFile] = [:]
        lexicalByID.reserveCapacity(files.count)
        var termDF: [String: Int] = [:]
        // Files defining each exact symbol name: a one-word name only counts as
        // named when few files define it (`rsolve`, not `get`).
        var nameDF: [String: Int] = [:]
        for file in files {
            guard let id = file.id else { continue }
            let stem = PathResolution.stem(of: file.relativePath)
            let pathWords = Set(TextTokens.subwords(of: file.relativePath))
            let stemWords = Set(TextTokens.subwords(of: stem))
            let symbolWords = (symbolsByFile[id] ?? []).map { (name: $0.name, words: TextTokens.subwords(of: $0.name)) }
            var words = pathWords.union(stemWords)
            for symbol in symbolWords { words.formUnion(symbol.words) }
            for w in words { termDF[w, default: 0] += 1 }
            if !codeNames.single.isEmpty {
                for name in Set(symbolWords.map { $0.name.lowercased() }) where codeNames.single.contains(name) {
                    nameDF[name, default: 0] += 1
                }
            }
            lexicalByID[id] = LexicalFile(stem: stem, stemWords: stemWords, pathWords: pathWords, symbols: symbolWords,
                                         importWords: Set((importsByFile[id] ?? []).flatMap { TextTokens.subwords(of: $0.module) }))
        }
        func idf(_ term: String) -> Double {
            let df = termDF[term] ?? 0
            let coverage = fileCount > 0 ? Double(df) / Double(fileCount) : 0
            // Rare terms boosted toward 2.6; terms spread across the codebase
            // actively suppressed toward ~0.1 (not merely floored at 1).
            let rarity = 1.0 + log2(Double(fileCount + 1) / Double(df + 1)) * 0.4
            let penalty = max(0.12, 1.0 - coverage * 1.8)
            return min(2.6, max(0.12, rarity * penalty))
        }

        // 1. Base lexical scoring.
        var scores: [Int64: Double] = [:]
        var reasons: [Int64: [String]] = [:]
        var namedFilePaths = Set<String>()
        var focusedFilePaths = Set<String>()

        for file in files {
            guard let id = file.id, let lexical = lexicalByID[id] else { continue }

            var fileScore = 0.0
            var fileReasons: [String] = []
            var matchedTerms = 0

            for term in terms {
                var best = 0.0
                var reason: String? = nil
                let partial = term.count >= 3

                // Symbol matches (strongest signal).
                for symbol in lexical.symbols {
                    let words = symbol.words
                    if words.contains(term) {
                        if Self.symbolExactScore > best {
                            best = Self.symbolExactScore
                            reason = "symbol \(symbol.name)"
                        }
                        break // No later symbol can beat an exact match.
                    } else if partial, best < Self.symbolPartialScore, // a later partial cannot change the result
                              words.contains(where: { TextTokens.contains($0, term) }) {
                        if Self.symbolPartialScore > best {
                            best = Self.symbolPartialScore
                            reason = "symbol ~\(symbol.name)"
                        }
                    }
                }

                // File name.
                if lexical.stemWords.contains(term), Self.fileNameScore > best {
                    best = Self.fileNameScore
                    reason = "filename \(lexical.stem)"
                }
                // Path component.
                if best < Self.pathScore, lexical.pathWords.contains(term) {
                    best = Self.pathScore
                    reason = "path"
                }
                // Import module.
                if best < Self.importScore, lexical.importWords.contains(term) {
                    best = Self.importScore
                    reason = "import \(term)"
                }

                if best > 0 {
                    matchedTerms += 1
                    fileScore += best * idf(term)
                    if let reason { fileReasons.append("‘\(term)’ → \(reason)") }
                }
            }

            // A named implementation is stronger evidence than several
            // incidental words in a long test name. Restrict this bonus to
            // composite identifiers so ordinary "login" queries retain
            // their lexical/graph behavior. A one-word name qualifies only
            // when written as code (backticks, `name(`, ASCII inside a Korean
            // sentence) and defined in at most three files.
            let namedSymbols = lexical.symbols.filter {
                guard identifierLengths.contains($0.name.utf8.count) else { return false }
                let name = $0.name.lowercased()
                if $0.words.count > 1 { return identifiers.contains(name) }
                return codeNames.single.contains(name) && (nameDF[name] ?? 0) <= Self.maxNamedDefinitions
            }
            // `addFile` consists of words too common to search for, but the
            // whole name, marked as code, is the most exact match there is.
            if fileScore == 0, namedSymbols.contains(where: { codeNames.single.contains($0.name.lowercased()) }) {
                fileScore = Self.symbolExactScore
            }

            if fileScore > 0 {
                // Reward files central to the query (matched several distinct
                // terms) over ones caught by a single broad term.
                let coverageBoost = 1.0 + 0.2 * Double(max(0, matchedTerms - 1))
                var score = fileScore * coverageBoost
                let namedFile = lexical.stemWords.count > 1 && identifiers.contains(lexical.stem.lowercased())
                if namedFile { namedFilePaths.insert(file.relativePath) }
                if !namedSymbols.isEmpty || namedFile {
                    score += 24 * Double(namedSymbols.count + (namedFile ? 1 : 0))
                    // An unmarked English word in a Korean sentence ("login 화면") may be
                    // prose, not a name: it ranks the file but does not become a
                    // read_optimized root the way a marked name or file stem does.
                    let weakOnly = !namedFile && namedSymbols.allSatisfy { codeNames.weak.contains($0.name.lowercased()) }
                    let name = namedSymbols.first?.name ?? lexical.stem
                    fileReasons.insert(weakOnly ? "code name \(name)" : "named implementation \(name)", at: 0)
                }
                let testPath = lexical.pathWords.contains("tests") || lexical.pathWords.contains("test")
                    || lexical.stemWords.contains("spec") || lexical.stemWords.contains("specs")
                if testPath && !wantsTests && references.isEmpty { score *= 0.55 }
                // "test" in a test file's name marks it as a test, not its
                // topic: "테스트를 돌려" must not make test_filter.py the focus
                // of a request about a template filter.
                let stemMatches = lexical.stemWords.intersection(terms).subtracting(Self.testMarkers)
                if Set(stemMatches.map { termSources[$0] ?? $0 }).count >= 2 && stemMatches.contains(where: { idf($0) >= 1 }) && (!testPath || wantsTests) {
                    focusedFilePaths.insert(file.relativePath)
                    fileReasons.insert("query focus \(lexical.stem)", at: 0)
                }
                scores[id] = score
                reasons[id] = fileReasons
            }
            if explicitPaths.contains(file.relativePath) {
                scores[id] = max(scores[id] ?? 0, Self.symbolExactScore)
                reasons[id, default: []].insert("requested file \(file.relativePath)", at: 0)
            }
        }

        // 1b. Git recency: files you're editing (or recently committed) rise, and
        // become seeds for graph expansion below — the "Smart Context Builder".
        // An explicit file request must not be padded with unrelated recent
        // edits. Query-free proactive context still uses all Git signals.
        if !signals.isEmpty && references.isEmpty {
            var idByPath: [String: Int64] = [:]
            for f in files { if let id = f.id { idByPath[f.relativePath] = id } }
            for path in signals.changedPaths {
                if let id = idByPath[path] {
                    scores[id, default: 0] += Self.gitChangedBoost
                    reasons[id, default: []].append("git: 커밋 안 된 변경")
                }
            }
            for path in signals.recentPaths {
                if let id = idByPath[path] {
                    scores[id, default: 0] += Self.gitRecentBoost
                    reasons[id, default: []].append("git: 최근 수정됨")
                }
            }
        }

        // 2. Import-graph expansion from the seed hits.
        let adjacency = buildAdjacency(files: files, importsByFile: importsByFile, scopes: snapshot.moduleScopes)
        // A neighbour keeps only its strongest link. Summing every link let hub
        // files imported by many weak matches (exceptions.py, numbers.py)
        // outrank the file that matched the request. The two strongest seeds
        // reaching each file are passed on per hop, two because a file is no
        // link to itself; walking out from every seed took quadratic time (and
        // one reason each) around a file that everything imports.
        typealias Seed = (id: Int64, base: Double, path: String)
        func strongest(_ seeds: [Seed]) -> [Seed] {
            var top: [Seed] = []
            for seed in seeds where !top.contains(where: { $0.id == seed.id }) {
                let index = top.firstIndex { (seed.base, $0.path) > ($0.base, seed.path) } ?? top.count
                top.insert(seed, at: index)
                if top.count > 2 { top.removeLast() }
            }
            return top
        }
        var reaching = scores.reduce(into: [Int64: [Seed]]()) { $0[$1.key] = [($1.key, $1.value, byID[$1.key]?.relativePath ?? "?")] }
        var links: [Int64: [(boost: Double, seed: Seed)]] = [:]
        for hop in stride(from: 1, through: maxHops, by: 1) {
            var next: [Int64: [Seed]] = [:]
            for (node, neighbours) in adjacency {
                let top = strongest(neighbours.flatMap { reaching[$0] ?? [] })
                guard !top.isEmpty else { continue }
                next[node] = top
                for seed in top where seed.id != node && links[node]?.contains(where: { $0.seed.id == seed.id }) != true {
                    links[node, default: []].append((seed.base * pow(linkDecay, Double(hop)), seed))
                }
            }
            reaching = next
        }

        for (id, found) in links {
            let strongest = found.sorted { ($0.boost, $1.seed.path) > ($1.boost, $0.seed.path) }.prefix(2)
            scores[id, default: 0] += strongest.first?.boost ?? 0
            reasons[id, default: []] += strongest.map { "linked via \($0.seed.path)" }
        }

        // 3. Rank + greedily fill the budget.
        let candidates: [ScoredFile] = scores.compactMap { id, score in
            guard let file = byID[id] else { return nil }
            let tokens = estimator.estimate(byteCount: file.byteSize, language: file.language)
            return ScoredFile(
                path: file.relativePath,
                language: file.language,
                score: (score * 100).rounded() / 100,
                estimatedTokens: tokens,
                reasons: dedupe(reasons[id] ?? [])
            )
        }
        .sorted { lhs, rhs in
            let leftExplicit = explicitPaths.contains(lhs.path)
            let rightExplicit = explicitPaths.contains(rhs.path)
            if leftExplicit != rightExplicit { return leftExplicit }
            if !namedFilePaths.isEmpty {
                let leftNamedFile = namedFilePaths.contains(lhs.path), rightNamedFile = namedFilePaths.contains(rhs.path)
                if leftNamedFile != rightNamedFile { return leftNamedFile }
            }
            if !focusedFilePaths.isEmpty {
                let leftFocused = focusedFilePaths.contains(lhs.path), rightFocused = focusedFilePaths.contains(rhs.path)
                if leftFocused != rightFocused { return leftFocused }
            }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.estimatedTokens != rhs.estimatedTokens { return lhs.estimatedTokens < rhs.estimatedTokens }
            return lhs.path < rhs.path
        }

        var included: [ScoredFile] = []
        var excluded: [ScoredFile] = []
        var runningTokens = 0
        for candidate in candidates {
            if runningTokens <= tokenBudget && candidate.estimatedTokens <= tokenBudget - runningTokens {
                included.append(candidate)
                runningTokens += candidate.estimatedTokens
            } else {
                excluded.append(candidate)
            }
        }

        return ContextSelection(
            query: query,
            terms: terms,
            included: included,
            excluded: excluded,
            tokenBudget: tokenBudget,
            estimatedTokens: runningTokens,
            contextScore: Self.contextScore(included: included, excluded: excluded)
        )
    }

    // MARK: - Import graph

    /// Undirected adjacency from resolved import edges, resolved by the same
    /// rules as delivery: relative paths, tsconfig/jsconfig aliases, workspace
    /// packages and go.mod module paths.
    private func buildAdjacency(
        files: [IndexedFile],
        importsByFile: [Int64: [ImportEdge]],
        scopes: ModuleScopes
    ) -> [Int64: Set<Int64>] {
        let modules = ProjectModuleResolver(paths: files.map(\.relativePath), scopes: scopes)
        // An index file can come with a repository, so its paths may repeat.
        let ids = Dictionary(files.compactMap { file in file.id.map { (file.relativePath, $0) } }, uniquingKeysWith: { first, _ in first })
        var adjacency: [Int64: Set<Int64>] = [:]
        for file in files {
            guard let id = file.id else { continue }
            for edge in importsByFile[id] ?? [] {
                guard let path = modules.resolve(edge.module, from: file.relativePath, language: file.language),
                      let target = ids[path], target != id else { continue }
                adjacency[id, default: []].insert(target)
                adjacency[target, default: []].insert(id)
            }
        }
        return adjacency
    }

    // MARK: - Context score (0–100)

    /// Marks a file left out because the delivered ones already answer the
    /// same words, not because it did not fit: a larger budget changes nothing.
    static let alternativeReason = "same words as a delivered file"

    /// `completeness` is the delivered share of the code the request requires.
    static func contextScore(included: [ScoredFile], excluded: [ScoredFile], completeness: Double = 1) -> Int {
        guard let top = included.first else { return 0 }
        let includedMass = included.reduce(0) { $0 + $1.score }
        let excludedMass = missedMass(excluded)
        let totalMass = includedMass + excludedMass
        // Coverage: did the relevant mass fit the budget?
        let coverage = (totalMass > 0 ? includedMass / totalMass : 1) * completeness
        // Concentration: is the top hit a strong, confident match?
        let concentration = min(1, top.score / symbolExactScore)
        return Int((100 * (0.6 * coverage + 0.4 * concentration)).rounded())
    }

    private static func missedMass(_ excluded: [ScoredFile]) -> Double {
        excluded.reduce(0) { $1.reasons.contains(alternativeReason) ? $0 : $0 + $1.score }
    }

    /// What the agent should do when either half of the score is weak. The
    /// score itself is only a selection heuristic, so the advice is the action.
    public static func scoreGuidance(included: [ScoredFile], excluded: [ScoredFile]) -> String? {
        guard let top = included.first else { return nil }
        let includedMass = included.reduce(0) { $0 + $1.score }
        let totalMass = includedMass + missedMass(excluded)
        var advice: [String] = []
        if totalMass > 0, includedMass / totalMass < 0.5 {
            advice.append("most ranked relevance did not fit: raise token_budget or name the function/file")
        }
        if top.score / symbolExactScore < 0.5 {
            advice.append("no exact symbol or file match: name the function, type or file before relying on this selection")
        }
        return advice.isEmpty ? nil : "Low selection score — " + advice.joined(separator: "; ") + "."
    }

    // MARK: - Helpers

    /// Every term is compared with every symbol, so a pasted log took many
    /// seconds. Past the limit, words of names written as code come first.
    static let maxTerms = 64

    private static func bounded(_ terms: [String], codeNames: Set<String>) -> [String] {
        guard terms.count > maxTerms else { return terms }
        let named = terms.filter { term in codeNames.contains { $0.contains(term) } }.prefix(maxTerms)
        let kept = Set(named).union(terms.filter { !named.contains($0) }.prefix(maxTerms - named.count))
        return terms.filter(kept.contains)
    }

    private func dedupe(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }
}
