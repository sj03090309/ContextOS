import Foundation
import CryptoKit

/// Orchestrates a full index build: scan → read → parse → persist.
///
/// This is the entry point the CLI (and later the MCP server) calls. It owns the
/// pipeline wiring but delegates each concern to a focused type, so pieces can be
/// swapped independently (e.g. `HeuristicParser` → a Tree-sitter parser).
public struct Indexer: Sendable {

    public let scanner: ProjectScanner
    public let parser: LanguageParser

    public init(
        scanner: ProjectScanner = ProjectScanner(),
        parser: LanguageParser = HeuristicParser()
    ) {
        self.scanner = scanner
        self.parser = parser
    }

    /// Where the index database lives for a given project root.
    public static func databaseURL(forProjectRoot root: URL) -> URL {
        root.appendingPathComponent(".contextos", isDirectory: true)
            .appendingPathComponent("index.sqlite")
    }

    /// Build (or rebuild) the index for `projectRoot`.
    ///
    /// Incremental: files whose size, mtime and change stamp are unchanged are left as-is; only
    /// new or modified files are re-read/parsed, and files removed from disk are
    /// dropped. The `contentHash` guards against mtime-only touches. This makes
    /// the watcher's per-save re-index cheap on large projects.
    @discardableResult
    public func index(projectRoot: URL, force: Bool = false) throws -> IndexStats {
        let start = Date()
        let access = try ProjectFileAccess(root: projectRoot)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: projectRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        let dbURL = try access.indexURL()
        let indexDir = dbURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        // Make the index self-ignoring so it never pollutes the host project's
        // `git status`. ContextOS now indexes every project the agent touches,
        // so a stray `.contextos/` (+ its -wal/-shm files) would show up as
        // untracked in each one. A `.gitignore` of "*" inside the dir hides it.
        let ignore = indexDir.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: ignore.path) {
            try? "*\n".write(to: ignore, atomically: true, encoding: .utf8)
        }

        let maintenance = try IndexMaintenance(directory: indexDir)
        return try withExtendedLifetime(maintenance) {
            do {
                // A query met a damaged page the scan below would not touch.
                if maintenance.hasDamageNote {
                    if try IndexStore(path: access.indexURL().path).isDamaged() { try maintenance.quarantine() }
                    maintenance.clearDamageNote()
                }
                return try indexContents(projectRoot: projectRoot, access: access, force: force, start: start)
            } catch let error as IndexStoreError where error.isCorruption {
                // Never reset on permission, disk-full, busy or schema errors.
                // Quarantine preserves the original bytes for inspection/recovery.
                _ = try access.indexURL()
                try maintenance.quarantine()
                return try indexContents(projectRoot: projectRoot, access: access, force: true, start: start)
            }
        }
    }

    private func indexContents(projectRoot: URL, access: ProjectFileAccess, force: Bool, start: Date) throws -> IndexStats {
        // Validate again after acquiring the cross-process maintenance lock.
        let store = try IndexStore(path: access.indexURL().path)

        // Acquire the writer lock before reading the snapshot. Two MCP/hook
        // processes must not both decide to insert the same new path from a
        // snapshot taken before the other writer committed.
        try store.beginImmediateTransaction()
        var committed = false
        defer { if !committed { try? store.rollback() } }
        try store.prepareForIndexing()
        let revision = parser is HeuristicParser ? HeuristicParser.cacheRevision : String(reflecting: type(of: parser))
        let previousRevision = try store.parserRevision()
        // Every row is parsed again. Rows finished by an earlier run that was
        // cut off are marked, so a refresh longer than its caller's time limit
        // still ends after a few of them.
        let refreshing = previousRevision != revision
        let alreadyParsed = refreshing && !force ? try store.files(parsedBy: revision) : []

        // Snapshot of what's already indexed, keyed by path.
        var existing: [String: IndexedFile] = [:]
        for f in try store.allFiles() {
            // Two rows can name one path only in an index this code did not
            // write (or in two Unicode spellings): keep one.
            if let twin = existing.updateValue(f, forKey: f.relativePath), let id = twin.id, id != f.id { try store.deleteFile(id: id) }
        }
        let stamps = try store.changeStamps()

        let files = try scanner.scan(root: projectRoot)
        var seenPaths = Set<String>()

        var stats = IndexStats()
        var lastCommit = Date()

        for scanned in files {
            seenPaths.insert(scanned.relativePath)
            stats.filesIndexed += 1

            // Each file's rows change together, so what is done so far is a
            // valid index of its own and survives if this process is ended.
            // The index lock is held throughout; no other writer gets between.
            if Date().timeIntervalSince(lastCommit) >= Self.commitInterval {
                try store.commit()
                committed = true
                try store.beginImmediateTransaction()
                committed = false
                lastCommit = Date()
            }
            let prior = existing[scanned.relativePath]
            let isParsed = !force && (!refreshing || prior?.id.map(alreadyParsed.contains) == true)

            // A path indexed under another Unicode spelling of the same name
            // (indexes written before 2026-12-03 used the decomposed form)
            // compares equal as text; its row is rewritten once below.
            let respelled = prior.map {
                !$0.relativePath.utf8.elementsEqual(scanned.relativePath.utf8)
            } ?? false

            // ctime and file identity catch copies/restores that preserve size
            // and mtime. A legacy/missing stamp forces one content check.
            if isParsed, !respelled, let prior,
               prior.byteSize == scanned.byteSize,
               prior.modifiedAt == scanned.modifiedAt,
               let id = prior.id, let stamp = scanned.changeStamp, stamps[id] == stamp {
                stats.byLanguage[prior.language, default: 0] += 1 // content-derived for `.h`
                continue
            }

            guard let data = try? access.read(scanned.relativePath, maximumBytes: scanner.filter.maxFileSize),
                  let source = String(data: data, encoding: .utf8)
            else {
                stats.filesSkipped += 1
                stats.filesIndexed -= 1
                if let id = prior?.id {
                    try store.deleteFile(id: id) // became unreadable/binary
                }
                continue
            }

            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let language = Language.detect(fromExtension: scanned.absoluteURL.pathExtension, source: source)
            stats.byLanguage[language, default: 0] += 1

            // Content identical (mtime-only touch): just refresh metadata.
            if isParsed, !respelled, let prior, prior.contentHash == hash, let id = prior.id {
                try store.updateFileMeta(id: id, byteSize: scanned.byteSize, modifiedAt: scanned.modifiedAt)
                try store.setChangeStamp(scanned.changeStamp, fileID: id)
                continue
            }

            // New or genuinely changed: replace the file's row + symbols.
            if let id = prior?.id { try store.deleteFile(id: id) }

            // Bytes: "\r\n" is a single Character, so counting those gave 1.
            let lineCount = source.utf8.reduce(into: 1) { count, byte in if byte == 10 { count += 1 } }
            let fileID = try store.insertFile(IndexedFile(
                relativePath: scanned.relativePath, language: language,
                byteSize: scanned.byteSize, lineCount: lineCount,
                contentHash: hash, modifiedAt: scanned.modifiedAt))
            try store.setChangeStamp(scanned.changeStamp, fileID: fileID)
            if refreshing { try store.markParsed(fileID: fileID, by: revision) }

            guard parser.supports(language) else { continue }
            let parsed = parser.parse(source: source, language: language)
            for symbol in parsed.symbols {
                try store.insertSymbol(symbol, fileID: fileID)
                stats.symbolsIndexed += 1
            }
            for edge in parsed.imports {
                try store.insertImport(edge, fileID: fileID)
                stats.importsIndexed += 1
            }
        }

        // Files that vanished from disk.
        for (path, prior) in existing where !seenPaths.contains(path) {
            if let id = prior.id { try store.deleteFile(id: id) }
        }

        if refreshing {
            try store.setParserRevision(revision)
            try store.clearParsedMarks()
        }
        try store.commit()
        committed = true
        stats.duration = Date().timeIntervalSince(start)
        return stats
    }

    /// How long finished work may stay uncommitted.
    static let commitInterval: TimeInterval = 1

    /// Open the store for an already-indexed project (for `stats`, later queries).
    public static func openStore(forProjectRoot root: URL) throws -> IndexStore {
        let dbURL = try ProjectFileAccess(root: root).indexURL()
        return try IndexStore(path: dbURL.path)
    }
}
