import Foundation
import Testing
@testable import ContextOSCore

/// Codex runs a hooks.json hook only after `/hooks` approval, recorded in
/// config.toml as a hash under `<hooks.json path>:<event>:<group>:<handler>`.
/// The expected hashes were computed by the rule that reproduced every hash
/// Codex 0.172.0 had stored on the development Mac.
@Suite("Codex hook approval")
struct CodexHookTrustTests {
    private let command = "/Applications/ContextOS.app/Contents/MacOS/contextos hook"
    private let path = "/Users/dev/.codex/hooks.json"
    private let promptHash = "sha256:89de8214463cd185e3ea89d7d33dd89afd242407a07f9d328c6309735eed3727"
    private let stopHash = "sha256:e0ad40e874e424c1fa90507e94f50ccab6b2f37e591bc3771eb25a4abe6e6b7e"

    private func hooks(otherFirst: Bool = true) -> Data {
        let ours: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": 20]]]
        let other: [String: Any] = ["hooks": [["type": "command", "command": "agentcat hook", "timeout": 5]]]
        let groups = otherFirst ? [other, ours] : [ours]
        return try! JSONSerialization.data(withJSONObject: ["hooks": ["UserPromptSubmit": groups, "Stop": groups]])
    }
    private func state(_ key: String, _ hash: String, enabled: Bool? = nil) -> String {
        "[hooks.state.\"\(path):\(key)\"]\ntrusted_hash = \"\(hash)\"\n" + (enabled.map { "enabled = \($0)\n" } ?? "") + "\n"
    }

    @Test("the identity hash matches Codex's for ContextOS's hooks and for escapes, matcher and options")
    func identityHash() {
        let entry: [String: Any] = ["type": "command", "command": command, "timeout": 20]
        #expect(CodexHookTrust.identityHash(event: "UserPromptSubmit", matcher: nil, handler: entry) == promptHash)
        #expect(CodexHookTrust.identityHash(event: "Stop", matcher: nil, handler: entry) == stopHash)
        let unusual: [String: Any] = ["type": "command", "command": "'/Users/최 상준/bin/x' \"a\\b\"\t\u{01}/z",
                                      "async": true, "statusMessage": "검사 중"]
        #expect(CodexHookTrust.identityHash(event: "PreToolUse", matcher: "Bash", handler: unusual)
                == "sha256:2be65840cb217964bbfd4013ba28a9ad853117024c037246613b95efc6ffc8ab")
        // Not a command hook, or a timeout Codex would not read as one.
        #expect(CodexHookTrust.identityHash(event: "Stop", matcher: nil, handler: ["type": "prompt"]) == nil)
        #expect(CodexHookTrust.identityHash(event: "Stop", matcher: nil, handler: ["type": "command", "command": "x", "timeout": "20"]) == nil)
        #expect(CodexHookTrust.eventLabel("UserPromptSubmit") == "user_prompt_submit")
    }

    @Test("no stored hash: Codex skips the hooks until they are approved")
    func unapproved() {
        let config = state("user_prompt_submit:0:0", "sha256:other") + "[mcp_servers.contextos]\ncommand = \"x\"\n"
        #expect(CodexHookTrust.approval(hooksData: hooks(), hooksPath: path, configText: config)
                == .needsApproval(events: ["UserPromptSubmit", "Stop"], changed: false))
        #expect(CodexHookTrust.approval(hooksData: hooks(), hooksPath: path, configText: nil)
                == .needsApproval(events: ["UserPromptSubmit", "Stop"], changed: false))
    }

    @Test("matching hashes at our positions: approved; enabled = false: turned off")
    func approvedAndDisabled() {
        let approved = state("user_prompt_submit:1:0", promptHash) + "# note\n" + state("stop:1:0", stopHash)
        #expect(CodexHookTrust.approval(hooksData: hooks(), hooksPath: path, configText: approved) == .approved)
        // The same hashes at another position approve another hook, not ours.
        let shifted = state("user_prompt_submit:0:0", promptHash) + state("stop:0:0", stopHash)
        #expect(CodexHookTrust.approval(hooksData: hooks(), hooksPath: path, configText: shifted)
                == .needsApproval(events: ["UserPromptSubmit", "Stop"], changed: false))
        #expect(CodexHookTrust.approval(hooksData: hooks(otherFirst: false), hooksPath: path, configText: shifted) == .approved)
        let off = state("user_prompt_submit:1:0", promptHash, enabled: false) + state("stop:1:0", stopHash)
        #expect(CodexHookTrust.approval(hooksData: hooks(), hooksPath: path, configText: off) == .disabled(events: ["UserPromptSubmit"]))
    }

    @Test("a stored hash for an earlier form of the hook: changed, needs approval again")
    func changedHook() {
        let config = state("user_prompt_submit:1:0", "sha256:" + String(repeating: "0", count: 64)) + state("stop:1:0", stopHash)
        #expect(CodexHookTrust.approval(hooksData: hooks(), hooksPath: path, configText: config)
                == .needsApproval(events: ["UserPromptSubmit"], changed: true))
    }

    @Test("no ContextOS hook, or an unreadable hooks.json: unknown")
    func unknown() {
        let foreign = try! JSONSerialization.data(withJSONObject: ["hooks": ["Stop": [["hooks": [["type": "command", "command": "other"]]]]]])
        #expect(CodexHookTrust.approval(hooksData: foreign, hooksPath: path, configText: "") == .unknown)
        #expect(CodexHookTrust.approval(hooksData: Data("not json".utf8), hooksPath: path, configText: "") == .unknown)
    }

    @Test("config.toml state tables: basic and literal keys, comments, other tables")
    func stateParsing() {
        let text = """
        [hooks.state."/a/hooks.json:stop:0:0"]   # approved in /hooks
        trusted_hash = "sha256:aa" # comment
        enabled = false

        [hooks.state.'/b/hooks.json:stop:0:0']
        trusted_hash = 'sha256:bb'
        [hooks.state."plugin@x:hooks/hooks.json:stop:0:0"]
        trusted_hash = "sha256:cc"
        trusted_content_hash = "sha256:dd"
        [profiles.work]
        trusted_hash = "sha256:not-a-hook"
        """
        let states = CodexHookTrust.states(in: text)
        #expect(states["/a/hooks.json:stop:0:0"] == .init(trustedHash: "sha256:aa", enabled: false))
        #expect(states["/b/hooks.json:stop:0:0"] == .init(trustedHash: "sha256:bb", enabled: nil))
        #expect(states["plugin@x:hooks/hooks.json:stop:0:0"]?.trustedHash == "sha256:cc")
        #expect(states.count == 3)
    }
}
