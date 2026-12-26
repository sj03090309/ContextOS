import Foundation
import Darwin

/// `.contextos/memory.md` on disk. Reads go through `ProjectFileAccess` (no
/// links followed); writes take an exclusive lock shared by every ContextOS
/// process (Claude Code and Codex can each run an MCP server on one project),
/// write a temporary file beside it and rename it into place, all through
/// directory descriptors opened without following links.
///
/// In a linked git worktree the file is the main worktree's (`LinkedWorktree`),
/// so every worktree of a repository shares one memory and removing a worktree
/// does not remove what was remembered in it. A `memory.md` the worktree kept
/// itself before that is never changed or deleted: `readOwn` reads it, and its
/// notes are shown after the shared ones until a shared note replaces them.
struct ProjectMemoryFile {
    /// Where `memory.md` is read and written.
    let access: ProjectFileAccess
    /// The project itself; differs from `access` in a linked worktree.
    let project: ProjectFileAccess

    init(root: URL) throws {
        project = try ProjectFileAccess(root: root)
        if let main = LinkedWorktree.mainRoot(of: project.root), let shared = try? ProjectFileAccess(root: main) {
            access = shared
        } else {
            access = project
        }
    }

    /// The project root, for the files a note names.
    var root: URL { project.root }
    /// The main worktree's root when this is a linked worktree sharing its memory.
    var sharedRoot: URL? { access.root == project.root ? nil : access.root }

    /// The file's text, or nil when there is none yet.
    func read() throws -> String? {
        try Self.read(in: access)
    }

    /// The worktree's own `memory.md` from before memory was shared, or nil.
    /// Read only; an unreadable one is left out rather than failing the shared file.
    func readOwn() -> String? {
        guard sharedRoot != nil else { return nil }
        return (try? Self.read(in: project)) ?? nil
    }

    private static func read(in access: ProjectFileAccess) throws -> String? {
        var info = stat()
        guard lstat(access.root.appendingPathComponent(MemoryNotes.relativePath).path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        let data = try access.read(MemoryNotes.relativePath, maximumBytes: MemoryNotes.maximumFileBytes)
        // Never decode lossily: a write would then replace the user's bytes
        // with U+FFFD for good.
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    /// Runs `change` on the current text under the lock and writes the text it
    /// returns, if any. Nothing is created when it returns no text.
    func update<Result>(_ change: (String?) throws -> (text: String?, result: Result)) throws -> Result {
        let directory = try openDirectory()
        defer { Darwin.close(directory) }
        // Writers creating the lock file at the same instant can see ENOENT
        // from O_CREAT on APFS; the file exists a moment later.
        var lock: Int32 = -1
        for attempt in 0..<20 {
            lock = Darwin.openat(directory, "memory.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock < 0, errno == ENOENT || errno == EINTR, attempt < 19 else { break }
            usleep(2_000)
        }
        guard lock >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(lock) } // closing releases the lock
        try acquire(lock)
        let (text, result) = try change(try read())
        if let text {
            guard text.utf8.count <= MemoryNotes.maximumFileBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try write(text, in: directory)
        }
        return result
    }

    /// `.contextos` as a real directory (created when missing, with the same
    /// self-ignoring `.gitignore` the index writes).
    private func openDirectory() throws -> Int32 {
        let root = Darwin.open(access.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(root) }
        var directory = Darwin.openat(root, ".contextos", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0, errno == ENOENT {
            guard Darwin.mkdirat(root, ".contextos", 0o755) == 0 || errno == EEXIST else {
                throw CocoaError(.fileWriteNoPermission)
            }
            directory = Darwin.openat(root, ".contextos", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard directory >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let ignore = Darwin.openat(directory, ".gitignore", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if ignore >= 0 {
            _ = "*\n".withCString { Darwin.write(ignore, $0, 2) }
            Darwin.close(ignore)
        }
        return directory
    }

    /// Waits up to two seconds for another process's write to finish.
    private func acquire(_ lock: Int32) throws {
        for _ in 0..<40 {
            if flock(lock, LOCK_EX | LOCK_NB) == 0 { return }
            guard errno == EWOULDBLOCK || errno == EINTR else { break }
            usleep(50_000)
        }
        throw CocoaError(.fileLocking)
    }

    private func write(_ text: String, in directory: Int32) throws {
        let temporary = ".memory-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).tmp"
        let out = Darwin.openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard out >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var written = 0
        let bytes = Array(text.utf8)
        let ok = bytes.withUnsafeBytes { buffer -> Bool in
            while written < buffer.count {
                let count = Darwin.write(out, buffer.baseAddress! + written, buffer.count - written)
                if count < 0 { if errno == EINTR { continue }; return false }
                written += count
            }
            return true
        }
        // The rename below is the commit point; flush first so it never
        // publishes a file whose bytes are not on disk yet.
        let synced = ok && fsync(out) == 0
        Darwin.close(out)
        guard synced, Darwin.renameat(directory, temporary, directory, "memory.md") == 0 else {
            Darwin.unlinkat(directory, temporary, 0)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// The `remember` and `recall` tools and the places notes are handed over
/// without a call: the prompt hook, `restore_session` and context results for
/// files a note names. Every delivery starts with `MemoryNotes.preface`.
public enum ProjectMemory {
    public struct Reply: Equatable, Sendable {
        public var text: String
        public var isError: Bool
        /// The id `remember` stored the note under; nil when nothing was stored.
        public var savedID: String? = nil
    }

    /// Passive deliveries are shortened: the full note is one `recall` away.
    static let passiveTextLimit = 200

    public static func remember(text raw: String, kind rawKind: String?, files rawFiles: String?, replaces: String?,
                                projectRoot: URL, now: Date = Date()) -> Reply {
        let text: String
        switch MemoryNotes.cleanedText(raw) {
        case .success(let value): text = value
        case .failure(let problem): return Reply(text: problem.message, isError: true)
        }
        var kind = MemoryKind.decision
        if let rawKind, !rawKind.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let parsed = MemoryKind(word: rawKind) else {
                return Reply(text: "kind는 decision(결정), rule(규칙), lesson(교훈) 중 하나입니다.", isError: true)
            }
            kind = parsed
        }
        let (files, dropped) = MemoryNotes.cleanedFiles(rawFiles)
        let replaces = replaces?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        let day = TimeKeys.localDay(now.timeIntervalSince1970)

        do {
            let file = try ProjectMemoryFile(root: projectRoot)
            let own = file.readOwn().map(MemoryNotes.parse) ?? []
            return try file.update { current -> (text: String?, result: Reply) in
                let notes = MemoryNotes.parse(current ?? "")
                // The worktree's own earlier notes count for duplicates and
                // can be replaced; the new note goes to the shared file and
                // hides the one it replaces, whose file is left as it is.
                let earlier = MemoryNotes.merged(notes, own: own)
                var old: MemoryNote?
                if let replaces {
                    guard let found = earlier.first(where: { $0.id == replaces }) else {
                        return (nil, Reply(text: "replaces로 준 \(replaces)가 없습니다. recall로 id를 확인하세요.", isError: true))
                    }
                    old = found
                }
                // This reply is a delivery too: a note `recall` would withhold
                // is not quoted here, and does not count as already saved.
                let deliverable = earlier.filter(MemoryNotes.isSafeToDeliver(_:))
                let key = MemoryNotes.duplicateKey(text)
                if let same = deliverable.first(where: { $0.id != old?.id && MemoryNotes.duplicateKey($0.text) == key }) {
                    return (nil, Reply(text: "이미 같은 기억이 있어 저장하지 않았습니다: \(same.id)", isError: false))
                }
                guard old != nil || notes.count < MemoryNotes.maximumNotes else {
                    return (nil, Reply(text: "기억이 \(MemoryNotes.maximumNotes)개라 더 저장하지 않았습니다. 겹치는 기억을 replaces로 합치거나 \(MemoryNotes.relativePath)를 정리하세요.", isError: true))
                }
                let note = MemoryNote(id: MemoryNotes.newID(text: text, day: day, taken: Set(earlier.map(\.id))),
                                      kind: kind, day: day, text: text, files: files,
                                      replaced: old.map(MemoryNotes.replacing))
                // Lines are removed only from the file the old note came from.
                let removing = old.flatMap { old in notes.first { $0.id == old.id } }
                let updated = MemoryNotes.appending(note, to: current, removing: removing)
                let others = earlier.filter { $0.id != old?.id }

                var lines = ["기억했습니다: \(note.id) · \(kind.label)"]
                var framed = false
                /// Stored text goes out behind the preface, here as elsewhere.
                func quote(_ stored: [String]) {
                    if !framed { lines.append(MemoryNotes.preface); framed = true }
                    lines += stored
                }
                if let old {
                    if MemoryNotes.isSafeToDeliver(old) {
                        lines.append("\(old.id)를 대체했습니다.")
                        quote(["이전 내용: \(MemoryNotes.shortened(old.text, limit: MemoryNotes.maximumTextLength))"])
                    } else {
                        lines.append("\(old.id)를 대체했습니다. 이전 내용은 안전 검사에 걸려 보여 드리지 않습니다.")
                    }
                }
                if !dropped.isEmpty {
                    lines.append("빼고 저장한 경로: \(dropped.joined(separator: ", ")) (프로젝트 밖·민감 파일이거나 \(MemoryNotes.maximumFiles)개 초과)")
                }
                let missing = files.filter { !exists($0, in: file.root) }
                if !missing.isEmpty { lines.append("아직 없는 파일(그대로 저장): \(missing.joined(separator: ", "))") }
                let similar = MemoryNotes.similar(to: text, files: files, in: deliverable.filter { $0.id != old?.id })
                if !similar.isEmpty {
                    lines.append("비슷한 기억이 있습니다. 같은 내용을 고친 것이면 replaces로 하나만 남기세요:")
                    quote(similar.map { MemoryNotes.line($0, limit: passiveTextLimit) })
                }
                if let shared = file.sharedRoot {
                    lines.append("이 프로젝트의 기억: \(others.count + 1)개 (git 워크트리가 함께 쓰는 주 워크트리의 \(MemoryNotes.relativePath): \(shared.path))")
                } else {
                    lines.append("이 프로젝트의 기억: \(others.count + 1)개 (\(MemoryNotes.relativePath))")
                }
                return (updated, Reply(text: lines.joined(separator: "\n"), isError: false, savedID: note.id))
            }
        } catch let error as CocoaError where error.code == .fileLocking {
            return Reply(text: "다른 ContextOS 프로세스가 기억 파일을 쓰는 중입니다. 잠시 뒤 다시 시도하세요.", isError: true)
        } catch let error as CocoaError where error.code == .fileReadInapplicableStringEncoding {
            return Reply(text: notUTF8, isError: true)
        } catch {
            return Reply(text: "기억 파일(\(MemoryNotes.relativePath))을 읽거나 쓸 수 없습니다. 링크·권한·크기(\(MemoryNotes.maximumFileBytes / 1024)KB)를 확인하세요.", isError: true)
        }
    }

    /// What follows `기억해:`, `기억:` or `remember this:` (any case, after leading
    /// blanks, `：` too) at the very start of a prompt: its first non-empty
    /// line, so a request written on the next lines is not stored with it.
    /// Nil when the prompt does not start that way.
    public static func promptNote(_ prompt: String) -> String? {
        let text = prompt.drop { $0.isWhitespace }
        // Plain `remember:` is left out: English prompts use it as an instruction
        // to the agent ("Remember: tests must pass. Now …"), not a note to keep.
        for word in ["기억해", "기억", "remember this"] {
            guard text.prefix(word.count + 1).count > word.count, text.prefix(word.count).lowercased() == word else { continue }
            let rest = text.dropFirst(word.count)
            guard let colon = rest.first, colon == ":" || colon == "：" else { continue }
            let body = rest.dropFirst().drop { $0.isWhitespace }
            return String(body.prefix { !$0.isNewline }).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// `remember` for a prompt that starts with `promptNote`'s prefix, with
    /// the same checks and file, and the line the prompt hook hands the agent
    /// so it can tell the user. Nil when the prompt does not start that way.
    /// The rejected text is never repeated back: it may be a secret.
    public static func rememberFromPrompt(_ prompt: String, projectRoot: URL, now: Date = Date())
        -> (text: String, reply: Reply)? {
        guard let note = promptNote(prompt) else { return nil }
        let reply = remember(text: note, kind: nil, files: nil, replaces: nil, projectRoot: projectRoot, now: now)
        let text: String
        if let id = reply.savedID, case .success(let stored) = MemoryNotes.cleanedText(note) {
            text = "[ContextOS] 사용자가 요청한 대로 ContextOS 기억에 저장했어요: \(stored) (\(id)). remember를 다시 부르지 말고, 저장했다고 사용자에게 짧게 알려 주세요."
        } else if !reply.isError {
            let existing = reply.text.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            text = "[ContextOS] ContextOS 기억에 같은 내용이 이미 있어 새로 저장하지 않았어요(\(existing)). 사용자에게 짧게 알려 주세요."
        } else {
            text = "[ContextOS] ContextOS 기억에 저장하지 못했어요. 이유: \(reply.text) 사용자에게 이 이유를 알려 주세요."
        }
        return (text + "\n", reply)
    }

    private static let notUTF8 = "기억 파일(\(MemoryNotes.relativePath))이 UTF-8이 아니어서 읽거나 고치지 않았습니다. UTF-8로 다시 저장하세요."

    public static func recall(query: String?, limit: Int?, projectRoot: URL) -> Reply {
        let notes: [MemoryNote]
        let excluded: Int
        do {
            (notes, excluded) = try loadDeliverable(projectRoot)
        } catch let error as CocoaError where error.code == .fileReadInapplicableStringEncoding {
            return Reply(text: notUTF8, isError: true)
        } catch {
            return Reply(text: "기억 파일(\(MemoryNotes.relativePath))을 읽을 수 없습니다. 링크·권한·크기(\(MemoryNotes.maximumFileBytes / 1024)KB)를 확인하세요.", isError: true)
        }
        let skipped = excluded > 0 ? "안전 검사에 걸려 \(excluded)개를 제외했습니다." : nil
        guard !notes.isEmpty else {
            if let skipped { return Reply(text: "전달할 수 있는 기억이 없습니다. " + skipped, isError: false) }
            return Reply(text: "이 프로젝트에 저장된 기억이 없습니다. 사용자가 정한 결정·규칙이나 실수에서 얻은 교훈이 생기면 remember로 저장하세요.", isError: false)
        }
        let limit = min(MemoryNotes.maximumRecallLimit, max(1, limit ?? MemoryNotes.defaultRecallLimit))
        let query = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var lines = [MemoryNotes.preface]
        var shown: [MemoryNote]
        if query.isEmpty {
            shown = MemoryNotes.recent(notes, limit: limit)
            lines.append("기억 \(notes.count)개 중 최근 \(shown.count)개:")
        } else {
            shown = MemoryNotes.rank(notes, query: query).prefix(limit).map(\.note)
            if shown.isEmpty {
                shown = MemoryNotes.recent(notes, limit: min(3, limit))
                lines.append("질의와 맞는 기억이 없습니다. 기억 \(notes.count)개 중 최근 \(shown.count)개:")
            } else {
                lines.append("기억 \(notes.count)개 중 질의와 관련된 \(shown.count)개:")
            }
        }
        let root = (try? ProjectFileAccess(root: projectRoot).root) ?? projectRoot
        for note in shown {
            let missing = note.files.filter { !exists($0, in: root) }
            var extra = missing.isEmpty ? "" : " ⚠ 지금 없는 파일: \(missing.joined(separator: ", "))"
            if MemoryNotes.shortened(note.text, limit: MemoryNotes.recallTextLimit) != note.text {
                extra += " (길어서 줄임, 전체는 \(MemoryNotes.relativePath))"
            }
            lines.append(MemoryNotes.line(note, limit: MemoryNotes.recallTextLimit, notes: extra))
        }
        if let skipped { lines.append(skipped) }
        return Reply(text: lines.joined(separator: "\n"), isError: false)
    }

    /// Up to `limit` notes for an editor prompt, skipping `excluding` (shown
    /// earlier this session). Strict, as it runs on every prompt: a note needs
    /// two matched terms or a file the prompt names. A note's files are
    /// written as `paths` says the agent can open them.
    public static func promptHint(prompt: String, projectRoot: URL, excluding: Set<String>,
                                  limit: Int = 2, paths: AgentPaths = .atRoot) -> (ids: [String], text: String)? {
        guard let notes = try? loadDeliverable(projectRoot).notes, !notes.isEmpty else { return nil }
        let picked = MemoryNotes.rank(notes, query: prompt)
            .filter { ($0.matchedTerms >= 2 || $0.fileMatch) && !excluding.contains($0.note.id) }
            .prefix(limit).map(\.note)
        guard !picked.isEmpty else { return nil }
        let lines = [MemoryNotes.preface + " 전체는 recall."] + picked.map { note in
            var shown = note
            shown.files = note.files.map(paths.shown)
            return MemoryNotes.line(shown, limit: passiveTextLimit)
        }
        return (picked.map(\.id), lines.joined(separator: "\n") + "\n")
    }

    /// Notes about files a context result included, as comment lines placed
    /// after the code. Empty when none.
    public static func linkedLines(paths: [String], projectRoot: URL, limit: Int = 3) -> [String] {
        guard !paths.isEmpty, let notes = try? loadDeliverable(projectRoot).notes, !notes.isEmpty else { return [] }
        let linked = MemoryNotes.linked(notes, to: paths, limit: limit)
        guard !linked.isEmpty else { return [] }
        return ["// " + MemoryNotes.preface] + linked.map { "// " + MemoryNotes.line($0, limit: passiveTextLimit) }
    }

    /// The newest notes for `restore_session`. Empty when none.
    public static func summaryLines(projectRoot: URL, limit: Int = 5) -> [String] {
        guard let notes = try? loadDeliverable(projectRoot).notes, !notes.isEmpty else { return [] }
        let recent = MemoryNotes.recent(notes, limit: limit)
        var lines = ["Project memory (\(notes.count) in \(MemoryNotes.relativePath); recall finds more):",
                     "  " + MemoryNotes.preface]
        lines += recent.map { "  " + MemoryNotes.line($0, limit: 160) }
        return lines
    }

    static func load(_ projectRoot: URL) throws -> [MemoryNote] {
        let file = try ProjectMemoryFile(root: projectRoot)
        let shared = MemoryNotes.parse(try file.read() ?? "")
        return MemoryNotes.merged(shared, own: file.readOwn().map(MemoryNotes.parse) ?? [])
    }

    /// Notes safe to hand to an agent, and how many were left out. A note
    /// written by hand skips the checks `remember` applies, so every delivery
    /// path filters here; the file is never changed.
    static func loadDeliverable(_ projectRoot: URL) throws -> (notes: [MemoryNote], excluded: Int) {
        let all = try load(projectRoot)
        let safe = all.filter(MemoryNotes.isSafeToDeliver(_:))
        return (safe, all.count - safe.count)
    }

    private static func exists(_ path: String, in root: URL) -> Bool {
        var info = stat()
        return lstat(root.appendingPathComponent(path).path, &info) == 0
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
