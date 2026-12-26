import Foundation

/// Narrow, lossless TOML edits: only command/args inside one ContextOS table.
/// Complex target values and ambiguous/duplicate tables fail closed.
struct CodexSettingsEditor {
    var text: String
    let file = "config.toml"
    private let begin = "# ContextOS:begin"
    private let end = "# ContextOS:end"

    init(_ data: Data?) throws {
        text = try SettingsTransaction.text(data, file: "config.toml")
        _ = try section()
    }

    var data: Data { Data(text.utf8) }
    var hasSection: Bool { get throws { try section() != nil } }
    var hasChildSections: Bool { get throws { try section()?.hasChildren == true } }

    /// Whether the markers do not simply enclose the ContextOS tables: one is
    /// missing, or another table stands between them. Codex itself leaves
    /// files like that (it writes a new table before the closing comment, and
    /// drops the opening one with `mcp add`), so with a management record the
    /// table is judged by its values; without one nothing says whose it is.
    /// A closing marker alone is what `codex mcp remove` leaves.
    var markersAmbiguous: Bool { get throws {
        let scan = try self.scan()
        return try scan.begin != nil && block(scan) == nil
    } }

    /// The marked block, markers included, when it holds only ContextOS tables.
    func ownedSection() throws -> String? {
        let scan = try self.scan()
        return try block(scan).map { scan.lines[$0].joined(separator: "\n") }
    }

    /// Whether the table still runs the program `expected` (a block ContextOS
    /// wrote) names. `codex mcp add` drops an empty `args`; that is the same.
    func runs(_ expected: String) throws -> Bool {
        let recorded = try CodexSettingsEditor(Data(expected.utf8))
        guard let command = try recorded.value("command") else { return false }
        return try runs(command: command, args: recorded.value("args") ?? "[]")
    }

    func runs(command: String, args: String) throws -> Bool {
        guard let current = try value("command"), Self.same(current, command) else { return false }
        let currentArgs = try value("args") ?? "[]"
        return currentArgs == args
    }

    /// The same TOML value, however its string is quoted.
    static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let x = string(a), let y = string(b) else { return false }
        return x == y
    }

    /// A one-line TOML string's text; nil for any other value.
    static func string(_ value: String) -> String? {
        if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") { return String(value.dropFirst().dropLast()) }
        return (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)) as? String
    }

    func value(_ key: String) throws -> String? {
        guard let section = try section() else { return nil }
        let lines = text.components(separatedBy: "\n")
        let matches = try keyLines(key, in: section)
        guard let index = matches.first else { return nil }
        let line = lines[index]
        let content = Self.withoutComment(line)
        guard let equal = content.firstIndex(of: "=") else { throw SettingsSafetyError.invalid(file) }
        let value = String(content[content.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
        if key == "command" {
            let valid = (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)) is String
                || (value.hasPrefix("'") && value.hasSuffix("'") && !value.hasPrefix("'''"))
            guard valid, !value.hasPrefix("\"\"\"") else { throw SettingsSafetyError.invalid(file) }
        } else {
            // Preserve unknown TOML shapes; do not guess where a multiline value ends.
            guard value.hasPrefix("["), value.hasSuffix("]"), !value.contains("\n") else {
                throw SettingsSafetyError.invalid(file)
            }
        }
        return value
    }

    mutating func set(_ key: String, to value: String?) throws {
        guard let section = try section() else { throw SettingsSafetyError.invalid(file) }
        var lines = text.components(separatedBy: "\n")
        let matches = try keyLines(key, in: section)
        if let index = matches.first {
            _ = try self.value(key)
            let line = lines[index]
            guard let equal = line.firstIndex(of: "=") else { throw SettingsSafetyError.invalid(file) }
            if let value {
                // Already so: the user's spacing and comments stay as they are.
                guard try self.value(key) != value else { return }
                let code = Self.withoutComment(line)
                let comment = String(line.dropFirst(code.count))
                lines[index] = String(line[...equal]) + " " + value + (comment.isEmpty ? "" : " " + comment)
            } else { lines.remove(at: index) }
        } else if let value {
            lines.insert("\(key) = \(value)", at: section.header + 1)
        }
        text = lines.joined(separator: "\n")
        _ = try self.section()
    }

    /// `[features] hooks = false` (or its older name `codex_hooks`): Codex
    /// then runs no hook. Read only, for a preview warning; never changed.
    var hooksDisabled: Bool {
        var table: [String] = []
        for line in text.components(separatedBy: "\n") {
            let code = Self.withoutComment(line).trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("[") {
                let inner = code.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                table = (try? Self.headerPath(inner)) ?? []
            } else if let keys = try? Self.assignmentPath(code),
                      [["features", "hooks"], ["features", "codex_hooks"]].contains(table + keys),
                      code.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) == "false" {
                return true
            }
        }
        return false
    }

    /// Hook events written inline (`[hooks.Stop]`, `[[hooks.Stop]]`), as
    /// opposed to `[hooks.state.…]`, where Codex keeps hook approvals.
    var hasInlineHookEvents: Bool {
        var table: [String] = []
        for line in text.components(separatedBy: "\n") {
            let code = Self.withoutComment(line).trimmingCharacters(in: .whitespaces)
            let path: [String]
            if code.hasPrefix("[") {
                table = (try? Self.headerPath(code.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))) ?? []
                path = table
            } else if let keys = try? Self.assignmentPath(code) {
                path = table + keys
            } else { continue }
            if path.count >= 2, path[0] == "hooks", path[1] != "state" { return true }
        }
        return false
    }

    /// `enabled = false` in the ContextOS table: Codex then skips the server.
    /// Read only, for a preview warning; never changed.
    var serverDisabled: Bool {
        guard let section = try? section(), let lines = try? keyLines("enabled", in: section), let index = lines.first else { return false }
        let line = Self.withoutComment(text.components(separatedBy: "\n")[index])
        return line.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) == "false"
    }

    /// The block as written for `command` (a TOML string).
    func newBlock(command: String) -> String {
        "\(begin)\n[mcp_servers.contextos]\ncommand = \(command)\nargs = []\n\(end)"
    }

    mutating func addSection(command: String) throws {
        guard try section() == nil else { throw SettingsSafetyError.invalid(file) }
        try removeMarkers()
        append(newBlock(command: String(data: try JSONSettingsEditor.encode(command), encoding: .utf8)!))
    }

    private mutating func append(_ block: String) {
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += block + "\n"
    }

    /// Keys Codex writes into a registration itself (turning a server off,
    /// approving its tools). They mean nothing without the registration.
    private static let codexKeys: Set<String> = ["enabled", "default_tools_approval_mode"]

    /// Takes out the table ContextOS wrote as `expected`, wherever Codex has
    /// put other tables since; those stay. What Codex recorded inside the
    /// registration (`tools.*` approvals, `enabled`) goes with it, because
    /// Codex refuses to start on `mcp_servers.contextos` without a command:
    /// true when there was any. Keys only a user adds stop it.
    @discardableResult
    mutating func removeOwnedSection(expected: String) throws -> Bool {
        let scan = try self.scan()
        guard let section = try section() else { try removeMarkers(); return false }
        if !section.hasChildren, let block = try block(scan), scan.lines[block].joined(separator: "\n") == expected {
            var lines = scan.lines
            lines.removeSubrange(block)
            text = lines.joined(separator: "\n")
            return false
        }
        guard try runs(expected) else { throw SettingsSafetyError.edited(file) }
        var drop: Set<Int> = [section.header], codexOwn = false
        drop.formUnion([scan.begin, scan.end].compactMap { $0 })
        for line in section.header + 1..<section.parentEnd where scan.content.contains(line) {
            guard let key = scan.keys[line], key.count == 1 else { throw SettingsSafetyError.userKeys(file) }
            if Self.codexKeys.contains(key[0]) { codexOwn = true }
            else if !["command", "args"].contains(key[0]) { throw SettingsSafetyError.userKeys(file) }
            drop.insert(line)
        }
        for (index, header) in scan.headers.enumerated() where header.path.count > 2 && header.path.starts(with: Self.table) {
            guard header.path[2] == "tools" else { throw SettingsSafetyError.userKeys(file) }
            let next = index + 1 < scan.headers.count ? scan.headers[index + 1].line : scan.lines.count
            drop.formUnion((header.line..<next).filter(scan.content.contains))
            codexOwn = true
        }
        text = scan.lines.enumerated().filter { !drop.contains($0.offset) }.map(\.element).joined(separator: "\n")
        _ = try self.section()
        return codexOwn
    }

    /// The lines, blank ones aside, without what Codex records by itself
    /// while it runs: hook approvals, trusted projects, and tool approvals
    /// and `enabled` inside the ContextOS registration.
    private func linesBesideCodexState() throws -> [String] {
        let scan = try self.scan()
        let headers = Dictionary(uniqueKeysWithValues: scan.headers.map { ($0.line, $0.path) })
        var table: [String] = [], result: [String] = []
        for (index, line) in scan.lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if let path = headers[index] { table = path }
            let state = [["hooks", "state"], ["projects"], Self.table + ["tools"]].contains { table.starts(with: $0) }
                || table == Self.table && scan.keys[index]?.count == 1 && Self.codexKeys.contains(scan.keys[index]![0])
            if !(state && scan.content.contains(index)) { result.append(line) }
        }
        return result
    }

    /// This file with the ContextOS table as `before` has it, when all that
    /// changed since `after` is what Codex records by itself; that stays.
    /// nil when anything else did, or when the result would not be `before`
    /// plus those records.
    func restoring(before: CodexSettingsEditor, after: CodexSettingsEditor) throws -> CodexSettingsEditor? {
        guard try linesBesideCodexState() == after.linesBesideCodexState() else { return nil }
        var result = self
        switch try (before.hasSection, after.hasSection) {
        case (false, false): break
        case (true, true):
            for key in ["command", "args"] { try result.set(key, to: before.value(key)) }
        case (false, true):
            guard let command = try after.value("command") else { return nil }
            try result.removeOwnedSection(expected: after.ownedSection() ?? newBlock(command: command))
        case (true, false):
            guard try !before.hasChildSections, let block = try before.ownedSection() else { return nil }
            try result.removeMarkers()
            result.append(block)
        }
        return try result.linesBesideCodexState() == before.linesBesideCodexState() ? result : nil
    }

    /// Marker lines left without the table they enclosed.
    private mutating func removeMarkers() throws {
        let scan = try self.scan()
        let markers = [scan.begin, scan.end].compactMap { $0 }
        guard !markers.isEmpty else { return }
        text = scan.lines.enumerated().filter { !markers.contains($0.offset) }.map(\.element).joined(separator: "\n")
    }

    private static let table = ["mcp_servers", "contextos"]

    private struct Section {
        var header: Int
        var parentEnd: Int
        var hasChildren: Bool
    }

    /// The file's lines, told apart: table headers, keys (relative to their
    /// table), lines that hold TOML rather than blanks or comments, markers.
    private struct Scan {
        var lines: [String]
        var headers: [(line: Int, path: [String])] = []
        var keys: [Int: [String]] = [:]
        var content: Set<Int> = []
        var begin: Int?
        var end: Int?
    }

    private func scan() throws -> Scan {
        var scan = Scan(lines: text.components(separatedBy: "\n"))
        var multiline: String?
        var beginLines: [Int] = [], endLines: [Int] = []
        for (index, line) in scan.lines.enumerated() {
            if multiline == nil {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == begin { beginLines.append(index) }
                if trimmed == end { endLines.append(index) }
                let code = Self.withoutComment(line).trimmingCharacters(in: .whitespaces)
                if !code.isEmpty { scan.content.insert(index) }
                if code.hasPrefix("[") {
                    let array = code.hasPrefix("[[")
                    guard code.hasSuffix(array ? "]]" : "]") else { throw SettingsSafetyError.invalid(file) }
                    let inner = String(code.dropFirst(array ? 2 : 1).dropLast(array ? 2 : 1))
                    let path = try Self.headerPath(inner)
                    guard !array || !path.starts(with: Self.table) else {
                        throw SettingsSafetyError.invalid(file)
                    }
                    scan.headers.append((index, path))
                } else if let keys = try Self.assignmentPath(code) {
                    scan.keys[index] = keys
                    let path = (scan.headers.last?.path ?? []) + keys
                    // Inline tables and dotted registrations cannot be extended
                    // by appending a new explicit table. Preserve them unchanged.
                    guard path != ["mcp_servers"], path != Self.table,
                          !(keys.count > 1 && path.starts(with: Self.table)) else {
                        throw SettingsSafetyError.invalid(file)
                    }
                }
            } else { scan.content.insert(index) }
            // Triple quoted values can contain fake table headers or markers.
            let bytes = Array(line.utf8)
            var i = 0
            var quote: UInt8?
            while i < bytes.count {
                if let active = multiline {
                    let delimiter = Array(active.utf8)
                    if i + 3 <= bytes.count, Array(bytes[i..<i+3]) == delimiter {
                        multiline = nil; i += 3; continue
                    }
                    if active == "\"\"\"", bytes[i] == 92 { i += 2 } else { i += 1 }
                } else if let q = quote {
                    if q == 34, bytes[i] == 92 { i += 2; continue }
                    if bytes[i] == q { quote = nil }; i += 1
                } else {
                    if bytes[i] == 35 { break }
                    if i + 3 <= bytes.count, bytes[i] == 34 || bytes[i] == 39,
                       bytes[i + 1] == bytes[i], bytes[i + 2] == bytes[i] {
                        multiline = String(repeating: bytes[i] == 34 ? "\"" : "'", count: 3); i += 3
                    } else {
                        if bytes[i] == 34 || bytes[i] == 39 { quote = bytes[i] }
                        i += 1
                    }
                }
            }
            guard quote == nil else { throw SettingsSafetyError.invalid(file) }
        }
        guard multiline == nil, beginLines.count <= 1, endLines.count <= 1 else { throw SettingsSafetyError.invalid(file) }
        scan.begin = beginLines.first
        scan.end = endLines.first
        return scan
    }

    private func section() throws -> Section? {
        let scan = try self.scan()
        let targets = scan.headers.filter { $0.path == Self.table }
        guard targets.count <= 1 else { throw SettingsSafetyError.invalid(file) }
        guard let target = targets.first else {
            // An implicit ContextOS parent with child tables would become an
            // ambiguous registration. Ask for a valid parent rather than append.
            guard !scan.headers.contains(where: { $0.path.starts(with: Self.table) }) else {
                throw SettingsSafetyError.invalid(file)
            }
            return nil
        }
        let next = scan.headers.first(where: { $0.line > target.line })?.line ?? scan.lines.count - (text.hasSuffix("\n") ? 1 : 0)
        let hasChildren = scan.headers.contains { $0.path.count > 2 && $0.path.starts(with: Self.table) }
        return Section(header: target.line, parentEnd: next, hasChildren: hasChildren)
    }

    /// The lines from marker to marker, when both are there around the
    /// ContextOS table and no other table is.
    private func block(_ scan: Scan) throws -> Range<Int>? {
        guard let first = scan.begin, let last = scan.end, let target = try section()?.header, first < target, target <= last else { return nil }
        let enclosed = scan.headers.filter { first < $0.line && $0.line <= last }
        guard enclosed.first?.line == target, enclosed.allSatisfy({ $0.path.starts(with: Self.table) }) else { return nil }
        return first..<last + 1
    }

    private func keyLines(_ key: String, in section: Section) throws -> [Int] {
        let lines = text.components(separatedBy: "\n")
        let pattern = "^\\s*(?:\(key)|\"\(key)\"|'\(key)')\\s*="
        // The marker block can include Codex's tool approval subtables. Only
        // command/args in the parent table belong to this narrow value edit.
        let found = (section.header + 1..<section.parentEnd).filter {
            Self.withoutComment(lines[$0]).range(of: pattern, options: .regularExpression) != nil
        }
        guard found.count <= 1 else { throw SettingsSafetyError.invalid(file) }
        return found
    }

    private static func headerPath(_ text: String) throws -> [String] {
        var parts: [String] = []
        var index = text.startIndex
        func skipWhitespace() {
            while index < text.endIndex, text[index] == " " || text[index] == "\t" {
                index = text.index(after: index)
            }
        }
        while true {
            skipWhitespace()
            guard index < text.endIndex else { throw SettingsSafetyError.invalid("config.toml") }
            var part = ""
            if text[index] == "\"" || text[index] == "'" {
                let quote = text[index]
                index = text.index(after: index)
                while index < text.endIndex, text[index] != quote {
                    // Escaped keys remain outside this narrow editor's supported
                    // grammar; never normalize one into a managed registration.
                    guard text[index] != "\\" else { throw SettingsSafetyError.invalid("config.toml") }
                    part.append(text[index]); index = text.index(after: index)
                }
                guard index < text.endIndex else { throw SettingsSafetyError.invalid("config.toml") }
                index = text.index(after: index)
            } else {
                let start = index
                while index < text.endIndex, text[index] != ".", text[index] != " ", text[index] != "\t" {
                    let c = text[index]
                    guard c.isASCII, c.isLetter || c.isNumber || c == "_" || c == "-" else {
                        throw SettingsSafetyError.invalid("config.toml")
                    }
                    part.append(c); index = text.index(after: index)
                }
                guard index != start else { throw SettingsSafetyError.invalid("config.toml") }
            }
            // Whitespace inside a quoted TOML key is part of its identity.
            parts.append(part)
            skipWhitespace()
            if index == text.endIndex { break }
            guard text[index] == "." else { throw SettingsSafetyError.invalid("config.toml") }
            index = text.index(after: index)
        }
        return parts
    }

    private static func assignmentPath(_ text: String) throws -> [String]? {
        var quote: Character?, escaped = false
        for index in text.indices {
            let c = text[index]
            if escaped { escaped = false; continue }
            if let q = quote {
                if q == "\"", c == "\\" { escaped = true }
                else if c == q { quote = nil }
            } else if c == "=" {
                return try headerPath(String(text[..<index]))
            } else if c == "\"" || c == "'" { quote = c }
        }
        return nil
    }

    private static func withoutComment(_ text: String) -> String {
        var quote: Character?, escaped = false
        for index in text.indices {
            let c = text[index]
            if escaped { escaped = false; continue }
            if let q = quote {
                if q == "\"", c == "\\" { escaped = true }
                else if c == q { quote = nil }
            } else if c == "#" { return String(text[..<index]) }
            else if c == "\"" || c == "'" { quote = c }
        }
        return text
    }
}
