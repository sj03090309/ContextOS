import Foundation
import Darwin

/// What Claude Code transcripts of the last N days say about skills,
/// claude.ai connectors and tools. Names and counts only: no prompt or tool
/// text is kept, printed or stored.
struct SlimUsage: Equatable, Sendable {
    /// Skills in the most recent full listing of each project folder, with
    /// the skills added to it later in that project.
    var offered: Set<String> = []
    /// Skills whose listed description says only the user starts them
    /// ("Never call it yourself"): their description is what keeps the model
    /// from calling them, so they never become name-only.
    var userOnly: Set<String> = []
    /// Skill tool calls, typed slash commands and skills Claude Code
    /// recorded as invoked.
    var used: Set<String> = []
    /// `mcp__claude_ai_<Server>__*` calls per server ("Google Drive").
    var connectorCalls: [String: Int] = [:]
    /// Calls per tool name, every `tool_use` block of main and subagent
    /// threads ("Bash", "mcp__plugin_design_figma__search").
    var toolCalls: [String: Int] = [:]
    /// `subagent_type` of Agent and Task calls ("design:researcher").
    var agents: Set<String> = []
    /// `server` of MCP resource tool calls ("plugin:design:figma").
    var resourceServers: Set<String> = []
    /// Transcript files read.
    var transcripts = 0
    /// A transcript file modified before the window started was seen: the
    /// history on disk reaches back past the window.
    var olderSeen = false
    /// More transcripts in the window than `maxFiles`: the rest were not
    /// read, so a skill, plugin or tool may look unused when it was used.
    var truncatedFiles = false
    /// More distinct tool names (or agent types and resource servers) than
    /// `maxToolNames`: the rest were not counted.
    var truncatedNames = false
    /// A folder or transcript of the window could not be read, or a line was
    /// too long to: a use may be missing, as with `truncatedFiles`.
    var unread = false
    var truncated: Bool { truncatedFiles || truncatedNames }
}

/// Streams `~/.claude/projects/*/*.jsonl` (main threads) and
/// `*/<session>/subagents/**/*.jsonl` modified within the window. Each file is
/// read in 1 MiB chunks and searched for a few byte patterns. Skill, slash
/// command and tool names are read from the bytes after a hit (any hit counts as a
/// use, so in doubt a skill keeps its text); only skill listings and lines
/// that look like a connector tool call are decoded, and never a line over
/// `maxLine`.
enum SlimUsageScanner {
    static let chunkSize = 1 << 20
    static let maxLine = 8 << 20
    static let maxFiles = 20_000
    static let maxToolNames = 10_000

    enum Pattern: CaseIterable {
        case listing, invoked, skill, command, connector, toolUse
        var bytes: [UInt8] {
            switch self {
            case .listing: Array(#""type":"skill_listing""#.utf8)
            case .invoked: Array(#""type":"invoked_skills""#.utf8)
            case .skill: Array(#""name":"Skill""#.utf8)
            case .command: Array("<command-name>".utf8)
            case .connector: Array(#""name":"mcp__claude_ai_"#.utf8)
            case .toolUse: Array(#""type":"tool_use""#.utf8)
            }
        }
        /// A byte of the pattern that is rare in transcripts: `memchr` finds
        /// it at memory speed, where `memmem` stops at every quote.
        var anchor: Int {
            switch self {
            case .listing, .invoked, .connector, .toolUse: bytes.firstIndex(of: 95)!  // _
            case .skill: 6  // :
            case .command: 0  // <
            }
        }
    }

    /// The first `pattern` in `base[from..<to]`.
    static func find(_ pattern: Pattern, _ base: UnsafePointer<UInt8>, _ from: Int, _ to: Int) -> Int? {
        let needle = pattern.bytes, anchor = pattern.anchor
        var index = from + anchor
        let last = to - needle.count + anchor  // the anchor's last possible place
        while index <= last {
            guard let found = memchr(base + index, Int32(needle[anchor]), last + 1 - index) else { return nil }
            let at = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found)) - anchor
            if needle.withUnsafeBufferPointer({ memcmp(base + at, $0.baseAddress, needle.count) }) == 0 { return at }
            index = at + anchor + 1
        }
        return nil
    }

    /// A subagent's own listing is a subset; its calls still count.
    private static let subagentPatterns = Pattern.allCases.filter { $0 != .listing }

    static func scan(home: URL, days: Int, now: Date, maxFiles: Int = maxFiles) -> SlimUsage {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var usage = SlimUsage()
        var seenCalls: Set<String> = []
        var latest: [String: Listings] = [:]
        var found = Found(budget: maxFiles)
        transcripts(home.appendingPathComponent(".claude/projects"), cutoff: cutoff, into: &found)
        usage.truncatedFiles = found.truncated
        usage.olderSeen = found.olderSeen
        usage.unread = found.unread
        for (file, project) in found.files {
            let read = scanFile(file, patterns: project == nil ? subagentPatterns : Pattern.allCases,
                                names: { usage.used.insert($0) },
                                tools: { name in
                                    if usage.toolCalls[name] == nil, usage.toolCalls.count >= maxToolNames { usage.truncatedNames = true }
                                    else { usage.toolCalls[name, default: 0] += 1 }
                                },
                                refs: { tool, value in
                                    let agent = agentTools.contains(tool)
                                    guard !(agent ? usage.agents : usage.resourceServers).contains(value) else { return }
                                    if usage.agents.count + usage.resourceServers.count >= maxToolNames { usage.truncatedNames = true }
                                    else if agent { usage.agents.insert(value) } else { usage.resourceServers.insert(value) }
                                },
                                lines: { record($0, project: project, cutoff: cutoff, usage: &usage, latest: &latest, seenCalls: &seenCalls) },
                                unread: { usage.unread = true })
            if read { usage.transcripts += 1 } else { usage.unread = true }
        }
        usage.offered = Set(latest.values.flatMap(\.offered))
        return usage
    }

    /// One project's listings: the most recent full one (`isInitial`) and
    /// the additions Claude Code listed after it.
    struct Listings {
        var stamp: String?
        var names: [String] = []
        var added: [(stamp: String, names: [String])] = []
        var offered: [String] {
            guard let stamp else { return names + added.flatMap(\.names) }
            return names + added.filter { $0.stamp >= stamp }.flatMap(\.names)
        }
    }

    // MARK: - Files

    private static let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]

    /// What `folder` holds; nothing when it does not exist. `unread` once it
    /// or an entry is there and could not be looked at.
    private static func children(_ folder: URL, unread: inout Bool) -> [(url: URL, values: URLResourceValues)] {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch {
            if (error as? CocoaError)?.code != .fileReadNoSuchFile { unread = true }
            return []
        }
        var found: [(url: URL, values: URLResourceValues)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { unread = true; continue }
            if values.isSymbolicLink != true { found.append((url, values)) }
        }
        return found
    }

    private static func recentTranscript(_ values: URLResourceValues, _ url: URL, cutoff: Date) -> Bool {
        values.isRegularFile == true && url.pathExtension == "jsonl" && (values.contentModificationDate ?? .distantPast) >= cutoff
    }

    private static func olderTranscript(_ values: URLResourceValues, _ url: URL, cutoff: Date) -> Bool {
        guard values.isRegularFile == true, url.pathExtension == "jsonl", let date = values.contentModificationDate else { return false }
        return date < cutoff
    }

    /// Transcripts to read, at most `budget` of them. `truncated` once one
    /// more was found: the walk stops there.
    struct Found {
        var files: [(URL, String?)] = []
        var budget: Int
        var truncated = false
        /// A transcript older than the window was passed over.
        var olderSeen = false
        /// A folder could not be listed.
        var unread = false
        /// False when the file did not fit (and the walk should stop).
        mutating func add(_ url: URL, _ project: String?) -> Bool {
            guard budget > 0 else { truncated = true; return false }
            files.append((url, project)); budget -= 1
            return true
        }
    }

    /// Main transcripts carry their project folder's name; subagents nil.
    static func transcripts(_ projects: URL, cutoff: Date, into found: inout Found) {
        for (folder, values) in children(projects, unread: &found.unread) where values.isDirectory == true {
            for (entry, values) in children(folder, unread: &found.unread) {
                if recentTranscript(values, entry, cutoff: cutoff) {
                    guard found.add(entry, folder.lastPathComponent) else { return }
                } else if values.isDirectory == true {
                    subagents(entry.appendingPathComponent("subagents"), depth: 3, cutoff: cutoff, into: &found)
                } else if olderTranscript(values, entry, cutoff: cutoff) {
                    found.olderSeen = true
                }
                if found.truncated { return }
            }
        }
    }

    private static func subagents(_ folder: URL, depth: Int, cutoff: Date, into found: inout Found) {
        guard depth > 0 else { return }
        for (entry, values) in children(folder, unread: &found.unread) {
            if recentTranscript(values, entry, cutoff: cutoff) {
                guard found.add(entry, nil) else { return }
            } else if values.isDirectory == true {
                subagents(entry, depth: depth - 1, cutoff: cutoff, into: &found)
                if found.truncated { return }
            } else if olderTranscript(values, entry, cutoff: cutoff) {
                found.olderSeen = true
            }
        }
    }

    /// Reads `url` chunk by chunk: `names` gets skill and command names
    /// found after a hit, `tools` the name of each tool_use block, `refs` the
    /// tool and the input value that names a plugin (`refKeys`), `lines`
    /// each line to decode (once per line). False when the file could not be
    /// opened; `unread` when part of it was not read.
    static func scanFile(_ url: URL, patterns: [Pattern], names: (String) -> Void, tools: (String) -> Void = { _ in },
                         refs: (String, String) -> Void = { _, _ in }, lines: (Data) -> Void,
                         unread: () -> Void = {}) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        var pending: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        // Inside a line too long to decode: drop bytes up to its end.
        var skipping = false
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, chunkSize) }
            if count < 0 {
                if errno == EINTR { continue }
                unread()
                break
            }
            if count > 0 { pending.append(contentsOf: chunk[0..<count]) } else if !pending.isEmpty { pending.append(10) }
            if let last = pending.lastIndex(of: 10) {
                var start = 0
                if skipping, let end = pending.firstIndex(of: 10) { start = end + 1; skipping = false }
                if start <= last { search(pending, start..<(last + 1), patterns, names: names, tools: tools, refs: refs, lines: lines, unread: unread) }
                pending.removeSubrange(0...last)
            } else if pending.count > maxLine {
                pending.removeAll(keepingCapacity: true)
                skipping = true
                unread()
            }
            if count == 0 { break }
        }
        return true
    }

    private static func search(_ bytes: [UInt8], _ region: Range<Int>, _ patterns: [Pattern],
                               names: (String) -> Void, tools: (String) -> Void, refs: (String, String) -> Void,
                               lines: (Data) -> Void, unread: () -> Void) {
        var decode = Set<Range<Int>>()
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let start = UnsafeRawPointer(base)
            for pattern in patterns {
                let needle = pattern.bytes
                var from = region.lowerBound
                while from < region.upperBound {
                    guard let offset = find(pattern, base, from, region.upperBound) else { break }
                    var lineEnd = region.upperBound
                    if let newline = memchr(start + offset, 10, region.upperBound - offset) {
                        lineEnd = start.distance(to: UnsafeRawPointer(newline))
                    }
                    let after = offset + needle.count
                    switch pattern {
                    case .skill:
                        if let name = skillName(buffer, after..<lineEnd) { names(name) }
                    case .command:
                        if let name = commandName(buffer, after..<min(lineEnd, after + 600)) { names(name) }
                    case .connector:
                        // A tool_use block names its type just before its id and name.
                        let window = max(region.lowerBound, offset - 120)..<offset
                        if contains(buffer, window, Array(#""type":"tool_use""#.utf8)) { decode.insert(lineRange(base, region, offset, lineEnd)) }
                    case .toolUse:
                        if let name = toolName(buffer, after..<min(lineEnd, after + 400)) {
                            tools(name)
                            if let key = refKeys[name], let value = inputString(buffer, key: key, after..<lineEnd) { refs(name, value) }
                        }
                    case .listing, .invoked:
                        decode.insert(lineRange(base, region, offset, lineEnd))
                    }
                    from = [.skill, .command, .toolUse].contains(pattern) ? after : lineEnd + 1
                }
            }
        }
        for line in decode.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard line.count <= maxLine else { unread(); continue }
            lines(Data(bytes[line]))
        }
    }

    private static func lineRange(_ base: UnsafePointer<UInt8>, _ region: Range<Int>, _ offset: Int, _ end: Int) -> Range<Int> {
        var lineStart = offset
        while lineStart > region.lowerBound, base[lineStart - 1] != 10 { lineStart -= 1 }
        return lineStart..<end
    }

    private static func contains(_ buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, _ needle: [UInt8]) -> Bool {
        guard range.count >= needle.count, let base = buffer.baseAddress else { return false }
        return needle.withUnsafeBufferPointer { memmem(base + range.lowerBound, range.count, $0.baseAddress, $0.count) } != nil
    }

    /// The `skill` of a Skill call, whose name ends at `range.lowerBound`,
    /// wherever in its input it stands.
    static func skillName(_ buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String? {
        inputString(buffer, key: "skill", range).flatMap(name)
    }

    /// `"name":"<tool>"` within `range`, right after a block's
    /// `"type":"tool_use"` (its id comes between) and before its `"input"`.
    /// Up to 200 bytes, stopped at an escape: only the name is kept.
    static func toolName(_ buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String? {
        let key = Array(#""name":""#.utf8), input = Array(#""input":"#.utf8)
        guard let base = buffer.baseAddress else { return nil }
        var range = range
        if range.count >= input.count,
           let stop = input.withUnsafeBufferPointer({ memmem(base + range.lowerBound, range.count, $0.baseAddress, $0.count) }) {
            range = range.lowerBound..<UnsafeRawPointer(base).distance(to: UnsafeRawPointer(stop))
        }
        guard range.count > key.count,
              let hit = key.withUnsafeBufferPointer({ memmem(base + range.lowerBound, range.count, $0.baseAddress, $0.count) }) else { return nil }
        let begin = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit)) + key.count
        var end = begin
        while end < range.upperBound, end - begin < 200, buffer[end] != 34, buffer[end] != 92, buffer[end] >= 32 { end += 1 }
        guard end > begin else { return nil }
        return String(decoding: UnsafeBufferPointer(rebasing: buffer[begin..<end]), as: UTF8.self)
    }

    /// Tools whose input names what a plugin brings: the agent type
    /// (`"design:researcher"`) and the MCP server (`"plugin:design:figma"`).
    static let agentTools: Set<String> = ["Agent", "Task"]
    static let refKeys = ["Agent": "subagent_type", "Task": "subagent_type",
                          "ReadMcpResourceTool": "server", "ReadMcpResourceDirTool": "server",
                          "ListMcpResourcesTool": "server"]
    /// How far into one call's input the value is looked for.
    static let maxInput = 1 << 20

    /// `"<key>":"<value>"` inside the `input` object of the tool_use block
    /// whose name ends at `range.lowerBound`: the object is followed to its
    /// closing brace (strings and escapes skipped), at most `maxInput` bytes,
    /// and nothing past it is read. Up to 200 bytes of the value, its escapes
    /// decoded. A key's raw bytes cannot occur inside a JSON string, so a
    /// hit is a real key.
    static func inputString(_ buffer: UnsafeBufferPointer<UInt8>, key: String, _ range: Range<Int>) -> String? {
        let input = Array(#""input":"#.utf8), needle = Array(("\"" + key + "\":\"").utf8)
        guard let base = buffer.baseAddress else { return nil }
        let head = range.lowerBound..<min(range.upperBound, range.lowerBound + 400)
        guard head.count >= input.count,
              let hit = input.withUnsafeBufferPointer({ memmem(base + head.lowerBound, head.count, $0.baseAddress, $0.count) }) else { return nil }
        var open = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit)) + input.count
        while open < range.upperBound, [9, 10, 13, 32].contains(buffer[open]) { open += 1 }
        guard open < range.upperBound, buffer[open] == 123 else { return nil }
        let limit = min(range.upperBound, open + maxInput)
        var end = open, depth = 0, inString = false
        while end < limit {
            let byte = buffer[end]
            end += 1
            if inString {
                if byte == 92 { end += 1 } else if byte == 34 { inString = false }
            } else if byte == 34 { inString = true }
            else if byte == 123 || byte == 91 { depth += 1 }
            else if byte == 125 || byte == 93 { depth -= 1; if depth == 0 { break } }
        }
        end = min(end, limit)
        guard end - open > needle.count,
              let found = needle.withUnsafeBufferPointer({ memmem(base + open, end - open, $0.baseAddress, $0.count) }) else { return nil }
        let begin = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found)) + needle.count
        var stop = begin
        var escaped = false
        while stop < end, stop - begin < 200, buffer[stop] != 34, buffer[stop] >= 32 {
            if buffer[stop] == 92 { escaped = true; stop += 1 }
            stop += 1
        }
        stop = min(stop, end)
        guard stop > begin else { return nil }
        let raw = UnsafeBufferPointer(rebasing: buffer[begin..<stop])
        if escaped, let text = (try? JSONSerialization.jsonObject(with: Data([34] + raw + [34]), options: .fragmentsAllowed)) as? String { return text }
        return String(decoding: raw, as: UTF8.self)
    }

    /// The name before `</command-name>` within `range`.
    static func commandName(_ buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String? {
        let close = Array("</command-name>".utf8)
        guard let base = buffer.baseAddress, range.count >= close.count,
              let hit = close.withUnsafeBufferPointer({ memmem(base + range.lowerBound, range.count, $0.baseAddress, $0.count) }) else { return nil }
        let end = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
        return commandLike(String(decoding: UnsafeBufferPointer(rebasing: buffer[range.lowerBound..<end]), as: UTF8.self))
    }

    /// A skill or command name without its slash: one line of at most 128
    /// characters. Skill folders may be named anything ("r&d", "my skill"),
    /// and a name taken for no name would make a used skill look unused.
    static func name(_ text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("/") { name.removeFirst() }
        guard (1...128).contains(name.count),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "<" || $0 == ">" }) else { return nil }
        return name
    }

    /// A typed command's name: one word, as what follows it is its argument.
    static func commandLike(_ text: String) -> String? {
        name(text).flatMap { $0.contains(where: \.isWhitespace) ? nil : $0 }
    }

    // MARK: - Records

    /// `seenCalls`: ids and names of connector calls counted, since a resumed session
    /// copies earlier lines into its own file.
    static func record(_ line: Data, project: String?, cutoff: Date, usage: inout SlimUsage,
                       latest: inout [String: Listings], seenCalls: inout Set<String>) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        switch object["type"] as? String {
        case "attachment":
            guard let attachment = object["attachment"] as? [String: Any] else { return }
            switch attachment["type"] as? String {
            case "skill_listing":
                guard let project, let names = attachment["names"] as? [String] else { return }
                usage.userOnly.formUnion(userOnly(attachment["content"] as? String, names: names))
                let stamp = object["timestamp"] as? String ?? ""
                var listings = latest[project] ?? Listings()
                // A listing in the middle of a session holds only what was added.
                if attachment["isInitial"] as? Bool == false {
                    listings.added.append((stamp, names))
                } else if stamp >= listings.stamp ?? "" {
                    listings.stamp = stamp
                    listings.names = names
                }
                latest[project] = listings
            case "invoked_skills":
                for skill in attachment["skills"] as? [[String: Any]] ?? [] {
                    if let name = skill["name"] as? String { usage.used.insert(name) }
                }
            default: break
            }
        case "assistant":
            guard let message = object["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { return }
            // The file is recent; a line in it may still be older than the window.
            let inWindow = (object["timestamp"] as? String).flatMap(date).map { $0 >= cutoff } ?? true
            for block in blocks where block["type"] as? String == "tool_use" {
                guard let name = block["name"] as? String else { continue }
                if name == "Skill", let skill = (block["input"] as? [String: Any])?["skill"] as? String {
                    usage.used.insert(skill)
                } else if inWindow, let server = connectorServer(name) {
                    if let id = block["id"] as? String, !seenCalls.insert(id + " " + name).inserted { continue }
                    usage.connectorCalls[server, default: 0] += 1
                }
            }
        default: break
        }
    }

    /// A transcript line's `timestamp`.
    static func date(_ stamp: String) -> Date? {
        (try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(stamp, strategy: .iso8601))
    }

    /// Names in `names` whose entry in a listing's `content`
    /// ("- name: description" or "- name (alias): description", up to the
    /// next name's) says only a line the user types starts the skill.
    /// Nothing else of the text is kept.
    static func userOnly(_ content: String?, names: [String]) -> Set<String> {
        guard let content else { return [] }
        let listed = Set(names)
        var found: Set<String> = []
        var name: String?, words: [Substring] = []
        func close() {
            guard let name else { return }
            // One space between words: the sentence may be broken over lines.
            let text = words.joined(separator: " ")
            if text.range(of: "never call it yourself", options: .caseInsensitive) != nil
                || text.range(of: "only a line that the user types", options: .caseInsensitive) != nil { found.insert(name) }
        }
        for line in content.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("- ") {
                let entry = line.dropFirst(2)
                let ends = [entry.range(of: ": ")?.lowerBound, entry.range(of: " (")?.lowerBound].compactMap { $0 }
                var start = ends.min().map { entry[..<$0] } ?? entry
                if ends.isEmpty, start.hasSuffix(":") { start.removeLast() }
                if listed.contains(String(start)) { close(); name = String(start); words = [] }
            }
            words += line.split(whereSeparator: \.isWhitespace)
        }
        close()
        return found
    }

    /// "mcp__claude_ai_Google_Drive__search_files" → "Google Drive".
    static func connectorServer(_ tool: String) -> String? {
        let prefix = "mcp__claude_ai_"
        guard tool.hasPrefix(prefix) else { return nil }
        let rest = tool.dropFirst(prefix.count)
        let server = rest.range(of: "__").map { rest[..<$0.lowerBound] } ?? rest
        guard !server.isEmpty else { return nil }
        return server.replacingOccurrences(of: "_", with: " ")
    }
}
