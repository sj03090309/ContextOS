import Foundation
import CryptoKit

/// Whether Codex will run the ContextOS hooks it has registered. Codex runs a
/// hook from `hooks.json` only after the user approves it in `/hooks`; it then
/// stores, in `config.toml`, a hash of the hook under a key naming the file,
/// the event and the hook's position:
///
///     [hooks.state."/Users/me/.codex/hooks.json:user_prompt_submit:2:0"]
///     trusted_hash = "sha256:…"
///
/// A hash that no longer matches (the hook changed) and a missing one both mean
/// Codex skips the hook. The hash is SHA-256 of the hook's normalized identity
/// as compact JSON with sorted keys (Codex 0.172.0,
/// `codex-rs/hooks/src/engine/discovery.rs` `hook_hash` and
/// `codex-rs/config/src/fingerprint.rs` `version_for_toml`), checked on the
/// development Mac against the four hashes Codex had stored for user hooks
/// other than SessionEnd. Read-only: nothing is approved here.
public enum CodexHookApproval: Equatable, Sendable {
    /// Every ContextOS hook is approved and enabled.
    case approved
    /// Events whose hook Codex will skip until approved in `/hooks`, and
    /// whether any of them was approved before and changed since.
    case needsApproval(events: [String], changed: Bool)
    /// Approved, but turned off in `/hooks`.
    case disabled(events: [String])
    /// No ContextOS hook is registered, or the files could not be read.
    case unknown

    /// Codex skips at least one ContextOS hook.
    public var blocksHook: Bool {
        switch self {
        case .needsApproval, .disabled: return true
        case .approved, .unknown: return false
        }
    }
    public var isDisabled: Bool { if case .disabled = self { return true } else { return false } }
}

enum CodexHookTrust {
    /// ContextOS hooks in `hooksData` (the contents of the `hooks.json` at
    /// `hooksPath`), judged against the hook state in `configText`.
    static func approval(hooksData: Data, hooksPath: String, configText: String?,
                         events: [String] = RuntimeContract.codexHookEvents.map(\.event)) -> CodexHookApproval {
        guard let root = try? JSONSerialization.jsonObject(with: hooksData) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any] else { return .unknown }
        let states = self.states(in: configText ?? "")
        var pending: [String] = [], off: [String] = [], changed = false, found = false
        for event in events {
            guard let label = eventLabel(event), let groups = hooks[event] as? [Any] else { continue }
            for (groupIndex, value) in groups.enumerated() {
                guard let group = value as? [String: Any], let handlers = group["hooks"] as? [Any] else { continue }
                for (handlerIndex, handler) in handlers.enumerated() {
                    guard let entry = handler as? [String: Any], ConnectionManager.isContextOSHook(entry),
                          let hash = identityHash(event: event, matcher: group["matcher"] as? String, handler: entry) else { continue }
                    found = true
                    let state = states["\(hooksPath):\(label):\(groupIndex):\(handlerIndex)"]
                    if state?.trustedHash == hash {
                        if state?.enabled == false { off.append(event) }
                    } else {
                        if state?.trustedHash != nil { changed = true }
                        pending.append(event)
                    }
                }
            }
        }
        guard found else { return .unknown }
        if !pending.isEmpty { return .needsApproval(events: pending, changed: changed) }
        return off.isEmpty ? .approved : .disabled(events: off)
    }

    /// `UserPromptSubmit` → `user_prompt_submit`, as Codex names events in keys.
    static func eventLabel(_ event: String) -> String? {
        guard !event.isEmpty, event.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        var label = ""
        for (index, character) in event.enumerated() {
            if character.isUppercase && index > 0 { label.append("_") }
            label.append(character.lowercased())
        }
        return label
    }

    /// The hash Codex stores when a command hook is approved. Nil for a
    /// handler Codex would not run as a command hook. SessionEnd and Interrupt
    /// clamp their timeout differently and are not handled.
    static func identityHash(event: String, matcher: String?, handler: [String: Any]) -> String? {
        guard handler["type"] as? String == "command", let command = handler["command"] as? String,
              let label = eventLabel(event), !["session_end", "interrupt"].contains(label) else { return nil }
        let timeout: Int
        switch handler["timeout"] {
        case nil: timeout = 600
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID() && number.doubleValue == Double(number.intValue):
            timeout = max(1, number.intValue)
        default: return nil
        }
        let async: Bool
        switch handler["async"] {
        case nil: async = false
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): async = number.boolValue
        default: return nil
        }
        // Sorted keys; absent options are left out, as TOML cannot hold them.
        var fields = ["\"async\":\(async)", "\"command\":" + jsonString(command)]
        if let windows = (handler["commandWindows"] ?? handler["command_windows"]) as? String {
            fields.insert("\"commandWindows\":" + jsonString(windows), at: 2)
        }
        if let status = handler["statusMessage"] as? String { fields.append("\"statusMessage\":" + jsonString(status)) }
        fields += ["\"timeout\":\(timeout)", "\"type\":\"command\""]
        if let limit = handler["additionalContextLimit"] as? NSNumber { fields.insert("\"additionalContextLimit\":\(limit.intValue)", at: 0) }
        var identity = "{\"event_name\":" + jsonString(label) + ",\"hooks\":[{" + fields.joined(separator: ",") + "}]"
        if let matcher { identity += ",\"matcher\":" + jsonString(matcher) }
        identity += "}"
        let digest = SHA256.hash(data: Data(identity.utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// serde_json's string form: `"` and `\` escaped, control characters as
    /// short escapes or `\u00XX`, everything else (including `/` and
    /// non-ASCII) as is.
    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    struct State: Equatable {
        var trustedHash: String?
        var enabled: Bool?
    }

    /// `[hooks.state."<key>"]` tables of a Codex `config.toml`, as Codex
    /// writes them: a table header per hook, then `trusted_hash` and
    /// `enabled`. Other TOML layouts are not read and count as no approval.
    static func states(in text: String) -> [String: State] {
        var result: [String: State] = [:]
        var current: String?
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                current = nil
                let range = NSRange(line.startIndex..., in: line)
                guard let match = stateHeader.firstMatch(in: line, range: range),
                      let quoted = Range(match.range(at: 1), in: line).map({ String(line[$0]) }),
                      let key = tomlKey(quoted) else { continue }
                current = key
                result[key] = result[key] ?? State()
                continue
            }
            guard let key = current, let equals = line.firstIndex(of: "=") else { continue }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let comment = value.range(of: " #") { value = String(value[..<comment.lowerBound]) }
            switch name {
            case "trusted_hash": result[key]?.trustedHash = tomlKey(value)
            case "enabled": result[key]?.enabled = value == "true" ? true : value == "false" ? false : nil
            default: break
            }
        }
        return result
    }

    private static let stateHeader = try! NSRegularExpression(
        pattern: #"^\[\s*hooks\s*\.\s*state\s*\.\s*("(?:[^"\\]|\\.)*"|'[^']*')\s*\]\s*(?:#.*)?$"#)

    /// A TOML basic (`"…"`) or literal (`'…'`) string. Basic strings with
    /// escapes other than `\"` and `\\` are not decoded and give nil.
    private static func tomlKey(_ text: String) -> String? {
        if text.count >= 2, text.hasPrefix("'"), text.hasSuffix("'") {
            let inner = String(text.dropFirst().dropLast())
            return inner.contains("'") ? nil : inner
        }
        guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return nil }
        var out = "", escaped = false
        for character in text.dropFirst().dropLast() {
            if escaped {
                guard character == "\"" || character == "\\" else { return nil }
                out.append(character); escaped = false
            } else if character == "\\" { escaped = true }
            else if character == "\"" { return nil }
            else { out.append(character) }
        }
        return escaped ? nil : out
    }
}
