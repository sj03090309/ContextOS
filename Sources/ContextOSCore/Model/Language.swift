import Foundation

/// A source language ContextOS knows how to index.
///
/// M1 uses this only for detection + display. The parser layer keys off it to
/// pick a `LanguageParser` implementation.
public enum Language: String, Sendable, CaseIterable {
    case swift
    case python
    case javascript
    case typescript
    case go
    case rust
    case java
    case kotlin
    case c
    case cpp
    case ruby
    case objectiveC
    case csharp
    case php
    case dart
    case scala
    /// Single-file components: only their `<script>` blocks are code.
    case vue
    case svelte
    case unknown

    /// Best-effort detection from a file extension (without the leading dot).
    public static func detect(fromExtension ext: String) -> Language {
        switch ext.lowercased() {
        case "swift": return .swift
        case "py", "pyi": return .python
        case "js", "jsx", "mjs", "cjs": return .javascript
        case "ts", "tsx", "mts", "cts": return .typescript
        case "go": return .go
        case "rs": return .rust
        case "java": return .java
        case "kt", "kts": return .kotlin
        case "c": return .c
        case "h", "hpp", "hh", "cc", "cpp", "cxx": return .cpp
        case "rb": return .ruby
        case "m", "mm": return .objectiveC
        case "cs": return .csharp
        case "php": return .php
        case "dart": return .dart
        case "scala", "sc": return .scala
        case "vue": return .vue
        case "svelte": return .svelte
        default: return .unknown
        }
    }

    /// `.h` is shared by C, C++ and Objective-C, so it is classified from the
    /// already-read source. Every other extension keeps the cheap mapping above.
    public static func detect(fromExtension ext: String, source: String) -> Language {
        ext.lowercased() == "h" ? header(source) : detect(fromExtension: ext)
    }

    private static let objectiveCMarkers = ["@interface", "@protocol", "@implementation", "@class"].map { Array($0.utf8) }
    /// Foundation macros and types a header can use without `@` or `#import`.
    private static let foundationMarkers = ["NS_ENUM", "NS_OPTIONS", "NSString"].map { Array($0.utf8) }
    private static let foundationIncludes = ["<Foundation/", "<UIKit/", "<AppKit/"].map { Array($0.utf8) }
    private static let cppMarkers = ["class ", "namespace ", "template<", "template <", "public:", "nullptr", "constexpr"].map { Array($0.utf8) }

    /// Markers outside comments and literals: Objective-C first (ObjC++ headers
    /// stay Objective-C), then C++, otherwise plain C. One linear byte pass.
    static func header(_ source: String) -> Language {
        let bytes = Array(source.utf8)
        var cpp = false, i = 0, lineStart = true
        func at(_ offset: Int) -> UInt8 { i + offset < bytes.count ? bytes[i + offset] : 0 }
        func word(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 }
        func matches(_ pattern: [UInt8]) -> Bool {
            guard i + pattern.count <= bytes.count, bytes[i..<(i + pattern.count)].elementsEqual(pattern) else { return false }
            return !word(pattern[pattern.count - 1]) || !word(at(pattern.count))
        }
        /// `struct class *cls` is a C tag; `operator+` is a C++ name, `int operator;` a C one.
        func isCTag() -> Bool { i >= 7 && bytes[(i - 7)..<i].elementsEqual("struct ".utf8) }
        func isOperatorName() -> Bool {
            guard matches(Array("operator".utf8)) else { return false }
            let next = at(8) == 32 ? at(9) : at(8)
            return "+-*/%<>!&|^~[(".utf8.contains(next) || (next == 61 && at(8) == 61)
        }
        while i < bytes.count {
            let c = bytes[i]
            if c == 10 { lineStart = true; i += 1; continue }
            if c == 32 || c == 9 || c == 13 { i += 1; continue }
            if c == 47 && at(1) == 47 { while i < bytes.count && bytes[i] != 10 { i += 1 }; continue }
            if c == 47 && at(1) == 42 {
                i += 2
                while i < bytes.count && !(bytes[i] == 42 && at(1) == 47) { i += 1 }
                i += 2; continue
            }
            if c == 34 || c == 39 {
                i += 1
                while i < bytes.count && bytes[i] != c && bytes[i] != 10 { i += bytes[i] == 92 ? 2 : 1 }
                i += 1; lineStart = false; continue
            }
            if c == 35 && lineStart {
                i += 1
                while at(0) == 32 || at(0) == 9 { i += 1 }
                if matches(Array("import".utf8)) { return .objectiveC }
                if matches(Array("include".utf8)) {
                    i += 7
                    while at(0) == 32 || at(0) == 9 { i += 1 }
                    if foundationIncludes.contains(where: matches) { return .objectiveC }
                }
                lineStart = false; continue
            }
            if c == 64 && objectiveCMarkers.contains(where: matches) { return .objectiveC }
            if i == 0 || !word(bytes[i - 1]) {
                if c == 78 && foundationMarkers.contains(where: matches) { return .objectiveC }
                if !cpp && (c == 99 || c == 110 || c == 116 || c == 112) { cpp = cppMarkers.contains(where: matches) && !isCTag() }
                if !cpp && c == 111 { cpp = isOperatorName() }
            }
            if c == 58 && at(1) == 58 { cpp = true }
            lineStart = false
            i += 1
        }
        return cpp ? .cpp : .c
    }

    /// The language whose lexer, parser and import rules read this file's
    /// code. A Vue/Svelte component is read as TypeScript (a superset of the
    /// JavaScript it may hold) over its `<script>` blocks only.
    public var scriptHost: Language {
        switch self {
        case .vue, .svelte: return .typescript
        default: return self
        }
    }

    /// Whether this is source code (denser tokenization) vs prose/markup.
    public var isCode: Bool {
        self != .unknown
    }

    public var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .go: return "Go"
        case .rust: return "Rust"
        case .java: return "Java"
        case .kotlin: return "Kotlin"
        case .c: return "C"
        case .cpp: return "C++"
        case .ruby: return "Ruby"
        case .objectiveC: return "Objective-C"
        case .csharp: return "C#"
        case .php: return "PHP"
        case .dart: return "Dart"
        case .scala: return "Scala"
        case .vue: return "Vue"
        case .svelte: return "Svelte"
        case .unknown: return "Unknown"
        }
    }
}
