import Foundation

/// Edits one JSON value without serializing the rest of the document. Strict
/// JSON and unique keys are required; malformed or JSONC input is left intact.
///
/// Keys are compared scalar by scalar, as JSON does. Swift's `==` treats a
/// composed and a decomposed spelling of one Korean path as equal, and Claude
/// Code's `.claude.json` holds both for a folder opened from Finder and from a
/// shell; taking those for a duplicate key refused every connection change.
struct JSONSettingsEditor {
    private static func same(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }

    private(set) var data: Data
    let file: String

    init(_ data: Data?, file: String) throws {
        self.data = data ?? Data("{}\n".utf8)
        self.file = file
        try validate()
    }

    func value(_ path: [String]) throws -> Data? {
        try value(at: path.map(Step.key))
    }

    mutating func set(_ path: [String], to value: Data?) throws {
        guard let key = path.last else { throw SettingsSafetyError.invalid(file) }
        let parents = Array(path.dropLast())
        for index in parents.indices {
            let prefix = Array(parents.prefix(index + 1))
            if try self.value(prefix) == nil { try set(prefix, to: Data("{}".utf8)) }
        }
        var object = try tree()
        for parent in parents {
            guard let member = object.members?.first(where: { Self.same($0.key, parent) }) else { throw SettingsSafetyError.invalid(file) }
            object = member.value
        }
        guard let members = object.members else { throw SettingsSafetyError.invalid(file) }
        if let index = members.firstIndex(where: { Self.same($0.key, key) }) {
            let member = members[index]
            if let value { data.replaceSubrange(member.value.range, with: value) }
            else {
                let start = index == 0 ? member.keyStart : members[index - 1].value.range.upperBound
                let end = index == 0 && members.count > 1 ? members[1].keyStart : member.value.range.upperBound
                data.removeSubrange(start..<end)
            }
        } else if let value {
            let keyData = try Self.encode(key)
            var insertion = Data((members.isEmpty ? "\n  " : ",\n  ").utf8)
            insertion.append(keyData); insertion.append(Data(": ".utf8)); insertion.append(value)
            insertion.append(Data("\n".utf8))
            data.insert(contentsOf: insertion, at: object.range.upperBound - 1)
        }
        try validate()
    }

    /// Removes a member. One `set` appended last comes off byte for byte.
    mutating func remove(_ path: [String]) throws {
        if let exact = removingAppended(path) { data = exact } else { try set(path, to: nil) }
    }

    /// `data` as it was before `set` appended `path` as the last member of
    /// its object; nil when it no longer has that shape. Proven by appending
    /// it again and getting `data` back.
    func removingAppended(_ path: [String]) -> Data? {
        guard let key = path.last, let name = try? Self.encode(key), let value = try? self.value(path),
              let object = try? self.node(path.dropLast().map(Step.key)) else { return nil }
        let bytes = [UInt8](data), close = object.range.upperBound - 1
        for separator in [",\n  ", "\n  "] {
            let appended = [UInt8](separator.utf8) + [UInt8](name) + [UInt8](": ".utf8) + [UInt8](value) + [10]
            guard close >= appended.count, Array(bytes[(close - appended.count)..<close]) == appended else { continue }
            let candidate = Data(bytes[..<(close - appended.count)] + bytes[close...])
            guard var check = try? JSONSettingsEditor(candidate, file: file), (try? check.value(path)) == .some(nil),
                  (try? check.set(path, to: value)) != nil, check.data == data else { continue }
            return candidate
        }
        return nil
    }

    // MARK: - Array elements

    enum Step { case key(String), index(Int) }

    func value(at steps: [Step]) throws -> Data? { try node(steps).map { data.subdata(in: $0.range) } }

    mutating func replace(at steps: [Step], with value: Data) throws {
        guard let node = try self.node(steps) else { throw SettingsSafetyError.invalid(file) }
        data.replaceSubrange(node.range, with: value)
        try validate()
    }

    /// Takes the element at `index` out of the array at `steps` with one
    /// comma; every other byte stays.
    mutating func removeElement(_ index: Int, of steps: [Step]) throws {
        guard let elements = try node(steps)?.elements, elements.indices.contains(index) else { throw SettingsSafetyError.invalid(file) }
        let start = index == 0 ? elements[0].range.lowerBound : elements[index - 1].range.upperBound
        let end = index == 0 && elements.count > 1 ? elements[1].range.lowerBound : elements[index].range.upperBound
        data.removeSubrange(start..<end)
        try validate()
    }

    /// Adds an element after the array's last one, on a line of its own when
    /// the first one is; `removeElement` gives the bytes back.
    mutating func appendElement(_ value: Data, to steps: [Step]) throws {
        guard let array = try node(steps), let elements = array.elements else { throw SettingsSafetyError.invalid(file) }
        guard let first = elements.first, let last = elements.last else {
            data.insert(contentsOf: value, at: array.range.lowerBound + 1)
            return try validate()
        }
        let lead = data.subdata(in: array.range.lowerBound + 1..<first.range.lowerBound)
        data.insert(contentsOf: Data(",".utf8) + (lead.contains(10) ? lead : Data(" ".utf8)) + value, at: last.range.upperBound)
        try validate()
    }

    /// The top-level members, each key and value as written.
    func members() throws -> [(key: String, value: Data)] {
        try (tree().members ?? []).map { ($0.key, data.subdata(in: $0.value.range)) }
    }

    /// The node at `steps`; nil when a key or element is missing.
    private func node(_ steps: [Step]) throws -> Node? {
        var node = try tree()
        for step in steps {
            switch step {
            case .key(let key):
                guard let members = node.members else { throw SettingsSafetyError.invalid(file) }
                guard let member = members.first(where: { Self.same($0.key, key) }) else { return nil }
                node = member.value
            case .index(let index):
                guard let elements = node.elements else { throw SettingsSafetyError.invalid(file) }
                guard elements.indices.contains(index) else { return nil }
                node = elements[index]
            }
        }
        return node
    }

    static func encode(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
    }

    static func equal(_ a: Data?, _ b: Data?) -> Bool {
        guard let a, let b else { return a == b }
        guard let x = try? JSONSerialization.jsonObject(with: a, options: .fragmentsAllowed) as? NSObject,
              let y = try? JSONSerialization.jsonObject(with: b, options: .fragmentsAllowed) as? NSObject else { return false }
        return x.isEqual(y)
    }

    private func validate() throws {
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw SettingsSafetyError.invalid(file) }
        _ = try tree()
    }

    private func tree() throws -> Node {
        var parser = Parser(bytes: Array(data), file: file)
        let result = try parser.node()
        parser.whitespace()
        guard parser.index == parser.bytes.count else { throw SettingsSafetyError.invalid(file) }
        return result
    }

    private struct Member { var key: String; var keyStart: Int; var value: Node }
    private struct Node { var range: Range<Int>; var members: [Member]?; var elements: [Node]? = nil }
    private struct Parser {
        let bytes: [UInt8]
        let file: String
        var index = 0
        mutating func whitespace() { while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        mutating func node() throws -> Node {
            whitespace(); let start = index
            guard index < bytes.count else { throw SettingsSafetyError.invalid(file) }
            var members: [Member]?, elements: [Node]?
            if bytes[index] == 123 {
                index += 1; whitespace(); members = []
                var keys = Set<[Unicode.Scalar]>()
                while index < bytes.count, bytes[index] != 125 {
                    whitespace(); let keyStart = index
                    let keyRange = try string()
                    guard let key = try JSONSerialization.jsonObject(with: Data(bytes[keyRange]), options: .fragmentsAllowed) as? String,
                          keys.insert(Array(key.unicodeScalars)).inserted else { throw SettingsSafetyError.invalid(file) }
                    whitespace(); guard index < bytes.count, bytes[index] == 58 else { throw SettingsSafetyError.invalid(file) }
                    index += 1
                    members?.append(Member(key: key, keyStart: keyStart, value: try node()))
                    whitespace()
                    if index < bytes.count, bytes[index] == 44 { index += 1 } else { break }
                }
                guard index < bytes.count, bytes[index] == 125 else { throw SettingsSafetyError.invalid(file) }
                index += 1
            } else if bytes[index] == 91 {
                index += 1; whitespace(); elements = []
                while index < bytes.count, bytes[index] != 93 {
                    elements?.append(try node()); whitespace()
                    if index < bytes.count, bytes[index] == 44 { index += 1 } else { break }
                }
                guard index < bytes.count, bytes[index] == 93 else { throw SettingsSafetyError.invalid(file) }
                index += 1
            } else if bytes[index] == 34 { _ = try string() }
            else { while index < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) { index += 1 } }
            return Node(range: start..<index, members: members, elements: elements)
        }
        mutating func string() throws -> Range<Int> {
            let start = index
            guard index < bytes.count, bytes[index] == 34 else { throw SettingsSafetyError.invalid(file) }
            index += 1
            while index < bytes.count {
                if bytes[index] == 92 { index += 2; continue }
                if bytes[index] == 34 { index += 1; return start..<index }
                index += 1
            }
            throw SettingsSafetyError.invalid(file)
        }
    }
}
