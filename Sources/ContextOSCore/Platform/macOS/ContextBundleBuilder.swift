import Foundation
import CryptoKit

/// One query's bounded working set. Required implementations are assembled as
/// a group before optional ranked files or outlines can spend their budget.
final class ContextBundleBuilder {
    struct Request: Equatable {
        var names: Set<String> = []
        var primary = false
        mutating func merge(_ other: Request) { names.formUnion(other.names); primary = primary || other.primary }
    }
    struct Entry {
        var file: ScoredFile
        var section: String
        var hash: String?
        var dedup: Bool
    }
    struct Plan {
        var requests: [String: Request] = [:]
        var entries: [String: Entry] = [:]
        var order: [String] = []
        var issues: [String] = []
        var text: String { order.compactMap { entries[$0]?.section }.joined() }
    }

    let service: ContextService
    let selection: ContextSelection
    let access: ProjectFileAccess
    let store: IndexStore
    let resolver: SourceDependencyResolver
    let memory: SessionMemory?
    let queryNames: Set<String>
    let ranked: [String: ScoredFile]
    let roots: [ScoredFile]
    var documents: [String: CodeSlicer.PreparedSource] = [:]
    /// Sources of rejected candidates, set aside with their byte counts until
    /// the query ends. Every one of them was charged to `readBytes` when it
    /// was read, so together they stay within `maximumReadBytes`.
    private var retired: [String: (document: CodeSlicer.PreparedSource, bytes: Int)] = [:]
    private var documentBytes: [String: Int] = [:]
    var implementationNames: [String: Set<String>] = [:]
    var readBytes = 0
    // Bounds apply per delivery, not per imported file. Index and file-access
    // policy remain authoritative for all dependency reads.
    let maximumReadBytes = 4 * 1024 * 1024
    let maximumFiles = 32

    /// The index a query already opened and listed while ranking.
    struct Index {
        let store: IndexStore
        let files: [IndexedFile]
        var moduleScopes: ModuleScopes?
    }

    init(service: ContextService, selection: ContextSelection, projectRoot: URL, memory: SessionMemory?,
         index: Index? = nil) throws {
        self.service = service; self.selection = selection; self.memory = memory
        access = try ProjectFileAccess(root: projectRoot)
        store = try index?.store ?? Indexer.openStore(forProjectRoot: projectRoot)
        // An index file can come with a repository, so its paths may repeat.
        let files = Dictionary(try (index?.files ?? store.allFiles()).map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        resolver = SourceDependencyResolver(files: files, store: store, access: access, moduleScopes: index?.moduleScopes,
            wantsTests: !Set(selection.terms).isDisjoint(with: ["test", "tests", "testing", "spec", "specs", "테스트"]))
        let rawQuery = TextTokens.withoutFileReferences(selection.query)
        queryNames = Set(rawQuery.split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "$" }.map { $0.lowercased() })
            .union(ContextOptimizer.codeIdentifiers(in: rawQuery).all)
        let candidates = selection.included + selection.excluded
        ranked = Dictionary(candidates.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let explicit = candidates.filter { $0.reasons.contains { $0.hasPrefix("requested file ") } }
        let named = candidates.filter { $0.reasons.contains { $0.hasPrefix("named implementation ") } }
        // A concrete scope is authoritative. The resolver adds its dependencies;
        // incidental lexical matches must not fill the rest of the budget.
        roots = !explicit.isEmpty ? explicit : !named.isEmpty ? named : candidates
    }

    private func document(_ path: String) -> CodeSlicer.PreparedSource? {
        if let cached = documents[path] { return cached }
        guard let file = resolver.files[path], !SensitiveFilePolicy.isSensitivePath(path),
              file.byteSize <= maximumReadBytes - readBytes else { return nil }
        let limit = min(service.indexer.scanner.filter.maxFileSize, maximumReadBytes - readBytes)
        if let kept = retired[path] {
            // A later candidate needs a source an earlier one already read.
            // Charge it and refuse it exactly as reading it again would, but
            // do not read and analyse the same text a second time.
            guard limit > 0, kept.bytes <= limit else { return nil }
            readBytes += kept.bytes
            documents[path] = kept.document
            return kept.document
        }
        guard let data = try? access.read(path, maximumBytes: limit),
              let source = String(data: data, encoding: .utf8) else { return nil }
        readBytes += data.count
        let prepared = service.slicer.prepare(source: source, language: file.language)
        documents[path] = prepared
        documentBytes[path] = data.count
        return prepared
    }

    private static let defaultExport = try! NSRegularExpression(pattern: #"\bexport\s+default\s+(?:async\s+)?(?:function\s+)?([A-Za-z_$][A-Za-z0-9_$]*)"#)

    private func slice(_ document: CodeSlicer.PreparedSource, request: Request, compact: Bool, includeLocalHelpers: Bool = true) -> CodeSlicer.SliceResult {
        var names = Set(request.names.map { $0.lowercased() })
        if request.primary { names.formUnion(queryNames) }
        if names.remove("default") != nil {
            let code = document.lexicon.codeLines.joined(separator: "\n")
            let string = code as NSString
            if let match = Self.defaultExport.firstMatch(in: code, range: NSRange(location: 0, length: string.length)) {
                names.insert(string.substring(with: match.range(at: 1)).lowercased())
            }
        }
        if !service.useSlicing || (selection.terms.isEmpty && names.isEmpty) || request.names.contains("*") {
            var result = CodeSlicer.SliceResult(content: document.source, sliced: false,
                                               keptLines: document.lexicon.lines.count, totalLines: document.lexicon.lines.count)
            if !selection.query.isEmpty { result.dependencyCode = document.lexicon.codeLines.joined(separator: "\n") }
            return result
        }
        return service.slicer.slice(document, terms: request.primary ? selection.terms : [], exactNames: names,
                                    compact: compact, collectReferences: true, includeLocalHelpers: includeLocalHelpers,
                                    requireAllNames: !request.names.isEmpty)
    }

    /// A path as one line of a heading: a file name may hold a line break.
    private static func shown(_ path: String) -> String {
        guard path.unicodeScalars.contains(where: isBreaking) else { return path }
        return path.unicodeScalars.map { isBreaking($0) ? String(format: "\\u{%X}", $0.value) : String($0) }.joined()
    }

    private static func isBreaking(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control || scalar.value == 0x2028 || scalar.value == 0x2029
    }

    private func section(path: String, body: String, note: String = "") -> String {
        "// ===== FILE: \(Self.shown(path))\(note) =====\n" + body + (body.hasSuffix("\n") ? "\n" : "\n\n")
    }

    private func entry(path: String, document: CodeSlicer.PreparedSource, slice: CodeSlicer.SliceResult,
                       compact: Bool, caller: String) -> Entry {
        // Mask before estimation and hashing so budgets and dedup see the sent text.
        let masked = SecretMasker.mask(slice.content)
        let body = masked.count == 0 ? masked.text : SecretMasker.notice(count: masked.count) + masked.text
        var note = ""
        if slice.sliced && !compact { note = "  (\(slice.totalLines)줄 중 \(slice.keptLines)줄, 관련 심볼만)" }
        if !slice.omittedLocalNames.isEmpty { note = "  (부분 코드; 필수 본문 미포함)" }
        let hash = memory.map { _ in SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined() }
        let marker = "// FILE: \(Self.shown(path)) (이미 전달됨; fresh=true로 재요청)\n\n"
        let fullSection = section(path: path, body: body, note: note)
        let estimator = service.optimizer.estimator
        let fullCost = estimator.estimate(text: fullSection)
        let dedup = hash.map { memory?.isUnchanged(project: access.root.path, path: path, bodyHash: $0) == true } == true
            && estimator.estimate(text: marker) < fullCost
        var file = ranked[path] ?? ScoredFile(path: path, language: document.language,
            score: (ranked[caller]?.score ?? 1) * service.optimizer.linkDecay,
            estimatedTokens: 0, reasons: [])
        if path != caller { file.reasons.insert("required implementation from \(caller)", at: 0) }
        let output = dedup ? marker : fullSection
        file.estimatedTokens = dedup ? estimator.estimate(text: marker) : fullCost
        return Entry(file: file, section: output, hash: hash, dedup: dedup)
    }

    private func expand(_ committed: Plan, root: ScoredFile, compact: Bool) -> Plan {
        var plan = committed
        plan.issues = []
        var pending = [(root.path, Request(primary: true), root.path)]
        if committed.entries.isEmpty {
            // Explicitly named implementations belong to the same required
            // group. A second named file must not be treated as optional fill.
            for candidate in roots where candidate.path != root.path {
                if candidate.reasons.contains(where: { $0.hasPrefix("requested file ") || $0.hasPrefix("named implementation ") }) {
                    pending.append((candidate.path, Request(primary: true), candidate.path)) // asked for, not required by root
                }
            }
        }
        var expanded = committed.requests
        while !pending.isEmpty {
            let (path, request, caller) = pending.removeFirst()
            var merged = plan.requests[path] ?? Request()
            merged.merge(request)
            if expanded[path] == merged { continue }
            guard plan.order.contains(path) || plan.order.count < maximumFiles else {
                plan.issues.append("의존 파일 수 한도: \(path)"); continue
            }
            guard let document = document(path) else {
                plan.issues.append("의존 코드 읽기 불가/한도: \(path)"); continue
            }
            if document.lexicon.uncertain { plan.issues.append("문법 경계/의존 코드 확인 필요: \(path)") }
            plan.requests[path] = merged; expanded[path] = merged
            if !plan.order.contains(path) { plan.order.append(path) }
            let sliced = slice(document, request: merged, compact: compact)
            plan.entries[path] = entry(path: path, document: document, slice: sliced, compact: compact, caller: caller)
            do {
                var unavailable = Set<String>()
                let dependencies = try resolver.resolve(path: path, document: document, code: sliced.dependencyCode, requested: merged.names,
                                                        sources: { self.document($0) }) { target in
                    if let cached = implementationNames[target] { return cached }
                    guard let source = self.document(target) else { unavailable.insert(target); return [] }
                    let names = service.slicer.implementationNames(source)
                    implementationNames[target] = names
                    return names
                }
                plan.issues += dependencies.issues
                plan.issues += unavailable.sorted().map { "의존 코드 확인 불가/한도: " + $0 }
                for target in dependencies.files.keys.sorted() {
                    pending.append((target, Request(names: dependencies.files[target] ?? []), path))
                }
            } catch { plan.issues.append("의존 이름 조회 실패: \(path)") }
        }
        return plan
    }

    func build(measureFullText: Bool) -> (selection: ContextSelection, bundle: String, skipped: Int, deliveredFull: Int) {
        let estimator = service.optimizer.estimator
        let candidates = roots
        var plan = Plan()
        var requiredFailure: [String] = []
        var requiredPaths = Set<String>()
        var failureNotice: [String] = [] // the first that fits is sent
        var completeness = 1.0
        var alternatives = Set<String>()
        var optionalMisses = 0
        var coveredTerms = Set<String>()
        func directTerms(_ file: ScoredFile) -> Set<String> {
            Set(file.reasons.compactMap { reason in
                guard reason.contains(" → symbol ") || reason.contains(" → filename "),
                      let end = reason.firstIndex(of: "’") else { return nil }
                return String(reason[reason.index(after: reason.startIndex)..<end])
            })
        }
        var considered = Set(candidates.filter { file in
            file.reasons.contains { $0.hasPrefix("requested file ") || $0.hasPrefix("named implementation ") }
        }.map(\.path))
        for root in candidates {
            if plan.requests[root.path]?.primary == true { continue }
            if !plan.entries.isEmpty && !selection.query.isEmpty && !root.reasons.contains(where: {
                $0.hasPrefix("requested file ") || $0.hasPrefix("named implementation ") || $0.contains(" → ")
            }) { continue }
            let explicit = root.reasons.contains { $0.hasPrefix("requested file ") || $0.hasPrefix("named implementation ") }
            let terms = directTerms(root)
            if !plan.entries.isEmpty && !selection.query.isEmpty && !explicit && terms.isSubset(of: coveredTerms) {
                // Keep close alternative implementations discoverable without
                // delivering every body that repeats the same query words.
                if !terms.isEmpty && root.score >= (candidates.first?.score ?? 0) * 0.8 { considered.insert(root.path); alternatives.insert(root.path) }
                continue
            }
            considered.insert(root.path)
            let framing = "// ===== FILE: \(Self.shown(root.path)) =====\n\n"
            if estimator.estimate(text: plan.text + framing) > selection.tokenBudget {
                if plan.entries.isEmpty {
                    requiredFailure = ["필수 코드 예산 부족: \(root.path)"]
                    failureNotice = ["// 필수 코드 예산 부족: \(Self.shown(root.path))\n"]
                    break
                }
                continue
            }
            let normal = expand(plan, root: root, compact: false)
            var proposed = normal
            if !proposed.issues.isEmpty || estimator.estimate(text: proposed.text) > selection.tokenBudget {
                proposed = expand(plan, root: root, compact: true)
            }
            if proposed.issues.isEmpty && estimator.estimate(text: proposed.text) <= selection.tokenBudget {
                plan = proposed
                for entry in plan.entries.values { coveredTerms.formUnion(directTerms(entry.file)) }
                optionalMisses = 0
            } else if plan.entries.isEmpty {
                requiredPaths.formUnion(proposed.order)
                requiredFailure = proposed.issues
                let needed = estimator.estimate(text: proposed.text)
                if needed > selection.tokenBudget {
                    let names = proposed.order.map { path in
                        let symbols = proposed.requests[path]?.names.sorted().joined(separator: ",") ?? ""
                        return path + (symbols.isEmpty ? "" : "#" + symbols)
                    }.joined(separator: ", ")
                    requiredFailure.append("필수 코드 예산 부족 (약 \(needed) 필요): \(names)")
                }
                // Keep complete units that fit, with an explicit missing-code
                // notice. Optional files cannot displace a required helper.
                let status = needed > selection.tokenBudget ? "예산 부족" : "탐색 미완료"
                let title = "// 필수 코드 \(status)" + (needed > selection.tokenBudget ? " (약 \(needed) 토큰 필요): " : ": ")
                var missing: [String] = []
                func notice(_ items: [String]) -> String { title + items.map(Self.shown).joined(separator: ", ") + "\n" }
                // Room kept for it while the units that fit are chosen.
                let reserved = notice(Array((proposed.order + proposed.issues).prefix(3)))
                if let source = documents[root.path], let request = proposed.requests[root.path],
                   let original = proposed.entries[root.path], estimator.estimate(text: original.section + reserved) > selection.tokenBudget {
                    let minimal = slice(source, request: request, compact: true, includeLocalHelpers: false)
                    proposed.entries[root.path] = entry(path: root.path, document: source, slice: minimal, compact: true, caller: root.path)
                    if !minimal.omittedLocalNames.isEmpty {
                        let omitted = "\(root.path)#" + minimal.omittedLocalNames.sorted().joined(separator: ",")
                        requiredFailure.append("같은 파일의 미포함 구현: " + omitted)
                        missing.append(omitted)
                    }
                }
                for path in proposed.order {
                    guard let entry = proposed.entries[path], estimator.estimate(text: plan.text + entry.section + reserved) <= selection.tokenBudget else { continue }
                    plan.order.append(path); plan.entries[path] = entry; plan.requests[path] = proposed.requests[path]
                }
                // What is missing, not what was just delivered above: files
                // first, then the names that could not be settled.
                missing += proposed.order.filter { plan.entries[$0] == nil }
                for issue in proposed.issues where !missing.contains(issue) { missing.append(issue) }
                completeness = Double(plan.order.count) / Double(max(1, plan.order.count + missing.count))
                failureNotice = [3, 1].map { notice(Array(missing.prefix($0))) }
                break
            } else {
                optionalMisses += 1
                // Do not scan hundreds of weaker candidates after the useful
                // implementation group already consumed the available budget.
                if optionalMisses >= 8 { break }
            }
            // Rejected sources leave the working set, so later candidates are
            // charged for them again; `document` hands them back from `retired`.
            for (path, document) in documents where plan.entries[path] == nil {
                retired[path] = (document, documentBytes[path] ?? document.source.utf8.count)
            }
            documents = documents.filter { plan.entries[$0.key] != nil }
            implementationNames = implementationNames.filter { documents[$0.key] != nil }
        }
        var result = selection
        result.included = plan.order.compactMap { plan.entries[$0]?.file }
        result.excluded = candidates.filter { considered.contains($0.path) && plan.entries[$0.path] == nil }
            .map { file in
                var file = file
                if alternatives.contains(file.path) { file.reasons.append(ContextOptimizer.alternativeReason) }
                return file
            }
        for path in requiredPaths.sorted() where plan.entries[path] == nil && !result.excluded.contains(where: { $0.path == path }) {
            if let file = resolver.files[path] {
                result.excluded.append(ScoredFile(path: path, language: file.language, score: 0, estimatedTokens: 0, reasons: ["required implementation did not fit"]))
            }
        }
        result.omissions = requiredFailure
        var bundle = plan.text
        if !requiredFailure.isEmpty {
            let notices = failureNotice + ["// 필수 코드 누락: 예산/탐색 한도\n"]
            if let notice = notices.first(where: { estimator.estimate(text: bundle + $0) <= selection.tokenBudget }) { bundle += notice }
        }
        bundle = service.appendingSignatureOutline(to: bundle, for: result.excluded, projectRoot: access.root,
            tokenBudget: selection.tokenBudget, store: store)
        var fullText = "", skipped = 0
        for path in plan.order {
            guard let entry = plan.entries[path] else { continue }
            if entry.dedup { skipped += 1 }
            else {
                if measureFullText, requiredFailure.isEmpty, let source = documents[path]?.source {
                    fullText += section(path: path, body: source)
                }
                if let hash = entry.hash { memory?.markServed(project: access.root.path, path: path, bodyHash: hash) }
            }
        }
        result.estimatedTokens = estimator.estimate(text: bundle)
        result.contextScore = ContextOptimizer.contextScore(included: result.included, excluded: result.excluded, completeness: completeness)
        // Missing required code is not a successful token saving.
        let baseline = estimator.estimate(text: fullText)
        return (result, bundle, skipped, baseline)
    }
}
