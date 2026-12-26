import Foundation
import CoreFoundation
import ContextOSCore

/// A minimal MCP server over stdio (newline-delimited JSON-RPC 2.0).
///
/// Exposes ContextOS to coding agents as tools. Deliberately dependency-free and
/// synchronous: MCP requests arrive one line at a time and are handled in order.
///
/// Protocol invariant: **stdout carries only JSON-RPC**. All logging goes to
/// stderr via `log(_:)`.
final class MCPServer {

    static let name = "contextos"
    static let version = ContextOSVersion.current
    #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
    let service = ContextService()
    /// One process can serve several contexts (a parent and its subagents, or
    /// a conversation before and after /clear). Bodies are elided only for the
    /// caller holding the receipt of the earlier delivery.
    private let lanes = DeliveryLanes()
    /// Cross-process "an agent is using me right now" signal for the menu-bar
    /// mascot, throttled to one post per second.
    let heartbeat = Heartbeat()
    /// The connected agent, from `initialize`. Kept in the environment so a
    /// hot-reloaded binary, which skips the handshake, still knows it.
    private var clientLabel: String? = ProcessInfo.processInfo.environment[MCPServer.clientKey]
    static let clientKey = "CONTEXTOS_MCP_CLIENT"
    #endif

    func run() {
        log("contextos-mcp \(Self.version) started (stdio)")
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        let input = MCPStdioInput(contract: (try? RuntimeContract.jsonData()) ?? Data())
        if input.resumedSession {
            send(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }
        let nextLine = { input.nextLine() }
        #else
        let nextLine = { readLine(strippingNewline: true) }
        #endif
        while let line = nextLine() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let object: Any
            do {
                object = try JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: .fragmentsAllowed)
            } catch {
                replyError(id: NSNull(), code: -32700, message: "Parse error")
                continue
            }
            guard let message = object as? [String: Any] else {
                replyError(id: NSNull(), code: -32600, message: "Invalid Request")
                continue
            }
            let handshake = handle(message)
            #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
            if handshake == .negotiated { input.markNegotiated() }
            else if handshake == .ready { input.markInitialized() }
            #endif
        }
        log("stdin closed, exiting")
    }

    // MARK: - Dispatch

    private enum HandshakeEvent: Equatable { case negotiated, ready }

    private func handle(_ message: [String: Any]) -> HandshakeEvent? {
        let id = message["id"]           // absent → notification (no reply)
        let validID = id == nil || id is NSNull || id is String
            // `-1e999` is read as minus infinity, which cannot be written back.
            || (id is NSNumber && CFGetTypeID(id as! NSNumber) != CFBooleanGetTypeID() && (id as! NSNumber).doubleValue.isFinite)
        guard message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String, !method.isEmpty, validID else {
            replyError(id: validID ? (id ?? NSNull()) : NSNull(), code: -32600, message: "Invalid Request")
            return nil
        }
        guard message["params"] == nil || message["params"] is [String: Any] else {
            replyError(id: id, code: -32602, message: "Invalid params: expected an object")
            return nil
        }
        let params = message["params"] as? [String: Any] ?? [:]

        // Only real work counts as "the agent is busy". `ping`, `initialize`,
        // `tools/list` and the initialized notification are connection
        // bookkeeping — Claude Code sends a keepalive `ping` on an idle
        // connection, so firing the heartbeat for every message made the mascot
        // eat whenever a session was merely *open*, with nothing being asked.
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        if UsageStore.isAgentActivity(method: method) { heartbeat.post() }
        #endif

        switch method {
        case "initialize":
            #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
            // Only the agent's product name is kept, to tell Claude Code and
            // Codex calls apart on the dashboard.
            let label = ToolCallCount.agentLabel(forClient: (params["clientInfo"] as? [String: Any])?["name"] as? String)
            clientLabel = label
            setenv(Self.clientKey, label, 1)
            #endif
            reply(id: id, result: initializeResult(requested: params["protocolVersion"] as? String))
            return id == nil ? nil : .negotiated
        case "notifications/initialized", "initialized":
            return id == nil ? .ready : nil // notification, nothing to return
        case "ping":
            reply(id: id, result: [:])
        case "tools/list":
            reply(id: id, result: ["tools": MCPToolContract.all])
        case "tools/call":
            handleToolCall(id: id, params: params)
        default:
            if id != nil {
                replyError(id: id, code: -32601, message: "Method not found: \(method)")
            }
        }
        return nil
    }

    private func initializeResult(requested: String?) -> [String: Any] {
        var result: [String: Any] = [
            // Unsupported client revisions are answered with one this server
            // implements instead of being echoed as supported.
            "protocolVersion": RuntimeContract.negotiatedProtocolVersion(requested: requested),
            "capabilities": ["tools": ["listChanged": true]],
            "serverInfo": ["name": Self.name, "version": Self.version],
            "instructions": MCPToolContract.usageInstructions
        ]
        if !RuntimeSupport.permits(.projectFiles) {
            result["instructions"] = PlatformSupportError(platform: .current, operation: .projectFiles).localizedDescription
        }
        return result
    }

    // MARK: - Tool calls

    private func handleToolCall(id: Any?, params: [String: Any]) {
        let name = params["name"] as? String ?? ""
        guard let contract = MCPToolContract.all.first(where: { $0["name"] as? String == name }),
              params["arguments"] == nil || params["arguments"] is [String: Any] else {
            replyError(id: id, code: -32602, message: "Invalid tool name or arguments")
            return
        }
        let args = params["arguments"] as? [String: Any] ?? [:]
        guard validArguments(args, contract: contract) else {
            replyError(id: id, code: -32602, message: "Invalid tool arguments")
            return
        }

        do {
            try RuntimeSupport.require(.projectFiles)
            #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
            let result: [String: Any]
            var savings: UsageEvent?
            var count = ToolCallCount(tool: name, project: try projectRoot(from: args).path, client: clientLabel)
            switch name {
            case "index_project":
                result = toolResult(try toolIndexProject(args))
            case "get_relevant_context":
                result = try contextResult(args, planOnly: true, count: &count, savings: &savings)
            case "read_optimized":
                result = try contextResult(args, planOnly: false, count: &count, savings: &savings)
            case "project_stats":
                result = toolResult(try toolProjectStats(args))
            case "get_project_rules":
                result = toolResult(try toolProjectRules(args))
            case "restore_session":
                result = toolResult(try toolRestoreSession(args, count: &count))
            case "remember":
                let reply = ProjectMemory.remember(text: string(args, "text") ?? "", kind: string(args, "kind"),
                                                   files: string(args, "files"), replaces: string(args, "replaces"),
                                                   projectRoot: try projectRoot(from: args))
                result = toolResult(reply.text, isError: reply.isError)
            case "recall":
                let reply = ProjectMemory.recall(query: string(args, "query"), limit: integer(args, "limit"),
                                                 projectRoot: try projectRoot(from: args))
                result = toolResult(reply.text, isError: reply.isError)
            default:
                reply(id: id, result: toolResult("Unknown tool: \(name)", isError: true))
                return
            }
            reply(id: id, result: result)
            // Counted only for a call that succeeded, and after its reply, so
            // the local counters can never fail, change or delay an answer.
            guard result["isError"] as? Bool != true else { return }
            if let savings { UsageStore.record(savings) }
            UsageStore.recordToolCall(count)
            if count.memoryDelivered {
                UsageStore.recordToolCall(ToolCallCount(tool: ToolCallCount.memoryNote, project: count.project))
            }
            #endif
        } catch let error as PlatformSupportError {
            reply(id: id, result: toolResult(error.localizedDescription, isError: true))
        } catch let error as ToolError {
            reply(id: id, result: toolResult(error.description, isError: true))
        } catch let error where Self.isIndexBusy(error) {
            // Passes by itself, so the agent is told to ask again.
            reply(id: id, result: toolResult(String(describing: error), isError: true))
        } catch {
            log("tool request failed")
            reply(id: id, result: toolResult("Unable to process this project request.", isError: true))
        }
    }

    private static func isIndexBusy(_ error: Error) -> Bool {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        if case IndexStoreError.busy = error { return true }
        #endif
        return false
    }

    #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
    private func toolIndexProject(_ args: [String: Any]) throws -> String {
        let root = try projectRoot(from: args)
        let stats = try service.reindex(projectRoot: root)
        var lines = [
            "Indexed \(root.path)",
            "files: \(stats.filesIndexed) (skipped \(stats.filesSkipped)), symbols: \(stats.symbolsIndexed), imports: \(stats.importsIndexed)"
        ]
        if !stats.byLanguage.isEmpty {
            let langs = stats.byLanguage.sorted { $0.value > $1.value }
                .map { "\($0.key.displayName) \($0.value)" }.joined(separator: ", ")
            lines.append("languages: \(langs)")
        }
        return lines.joined(separator: "\n")
    }

    private func contextResult(_ args: [String: Any], planOnly: Bool, count: inout ToolCallCount,
                               savings: inout UsageEvent?) throws -> [String: Any] {
        guard let query = string(args, "query"), !query.isEmpty else { throw ToolError.missing("query") }
        let suppliedReceipt = planOnly ? nil : string(args, "receipt")
        count.receiptSent = suppliedReceipt?.isEmpty == false
        let root = try projectRoot(from: args)
        let chosen = SessionModel.choose(argument: string(args, "model"),
                                         environment: ProcessInfo.processInfo.environment["CONTEXTOS_MODEL"],
                                         session: sessionModel(projectRoot: root))
        let request = MCPContextRequest(
            model: chosen.model, source: chosen.source,
            limit: integer(args, "token_budget"), remaining: integer(args, "remaining_context_tokens"),
            reserved: integer(args, "reserved_tokens"), scale: (args["token_scale"] as? NSNumber)?.doubleValue)
        let service = ContextService(optimizer: ContextOptimizer(estimator: request.estimator))

        guard request.budget > 0 else { return request.result("", status: "no_budget") }
        if planOnly {
            let selection = try service.relevantContext(query: query, projectRoot: root, tokenBudget: request.budget)
            guard !selection.isEmpty || !selection.omissions.isEmpty else { return request.noMatches() }
            count.incomplete = !selection.omissions.isEmpty
            var plan = request.plan(selection)
            // Notes about the planned files, only while the whole answer fits.
            let notes = ProjectMemory.linkedLines(paths: selection.included.map(\.path), projectRoot: root)
            if !notes.isEmpty {
                let candidate = plan + "\n" + notes.joined(separator: "\n")
                if request.estimator.estimate(text: candidate) <= request.budget {
                    plan = candidate
                    count.memoryDelivered = true
                }
            }
            return request.result(plan, status: selection.omissions.isEmpty ? "ok" : "incomplete")
        }

        // A switch to a model that counts text differently also starts a new
        // history: the earlier bodies were budgeted for another reader.
        let lane = lanes.resolve(receipt: suppliedReceipt, model: request.model, fresh: args["fresh"] as? Bool == true)
        count.receiptMatched = lane.continued
        let receipt = request.receiptLine(lane.receipt)
        let receiptCost = receipt.isEmpty ? 0 : request.estimator.estimate(text: receipt)
        let (selection, bundle, elided, full, delivered) = try service.optimizedBundle(
            query: query, projectRoot: root, tokenBudget: request.budget - receiptCost, memory: lane.memory)
        count.bodiesElided = elided
        guard !selection.isEmpty || !selection.omissions.isEmpty else { return request.noMatches() }
        // Optional lines, most useful first; each is kept only while the whole
        // text, counted as sent, still fits the budget.
        var text = bundle, cost = delivered, sentReceipt = false
        var extras: [(line: String, kind: Extra)] = []
        if !bundle.isEmpty, !receipt.isEmpty { extras.append((receipt, .receipt)) }
        // A short sign that relevant code did not fit comes before saved notes:
        // notes can still be fetched with recall, a missed selection cannot.
        if !bundle.isEmpty, let guidance = ContextOptimizer.scoreGuidance(included: selection.included, excluded: selection.excluded) {
            extras.append(("// " + guidance + "\n", .guidance))
        }
        // Saved decisions about the delivered files: why this code is the way it is.
        let notes = bundle.isEmpty ? [] : ProjectMemory.linkedLines(paths: selection.included.map(\.path), projectRoot: root)
        if !notes.isEmpty { extras.append((notes.joined(separator: "\n") + "\n", .memory)) }
        for extra in extras {
            let isReceipt = extra.kind == .receipt
            // Comment lines start on a line of their own, inserted before the receipt.
            let base = isReceipt || !sentReceipt ? text : String(text.dropLast(receipt.count))
            let line = isReceipt || base.hasSuffix("\n") ? extra.line : "\n" + extra.line
            let candidate = base + line + (isReceipt || !sentReceipt ? "" : receipt)
            let candidateCost = request.estimator.estimate(text: candidate)
            guard candidateCost <= request.budget else { continue }
            text = candidate; cost = candidateCost
            if isReceipt { sentReceipt = true }
            if extra.kind == .memory { count.memoryDelivered = true }
        }
        count.incomplete = !selection.omissions.isEmpty
        savings = ContextService.deliveryEvent(query: query, projectRoot: root, fullTokens: full, deliveredTokens: cost,
            contextScore: selection.contextScore, fileCount: selection.included.count,
            omitted: selection.omissions.count)
        var result = request.result(text, status: selection.omissions.isEmpty ? "ok" : "incomplete", estimatedTokens: cost)
        if sentReceipt, var meta = result["_meta"] as? [String: Any],
           var ours = meta["sj03090309.github.io/contextos"] as? [String: Any] {
            ours["receipt"] = lane.receipt
            meta["sj03090309.github.io/contextos"] = ours
            result["_meta"] = meta
        }
        return result
    }

    /// The model Claude Code's hooks recorded for this session, read only
    /// when a call and the environment name none. Only Claude Code has such
    /// hooks: for another agent a record in the same project would be some
    /// other tool's model, so it is not consulted.
    private func sessionModel(projectRoot: URL) -> String? {
        let sessionID = ProcessInfo.processInfo.environment["CLAUDE_CODE_SESSION_ID"]
        guard sessionID?.isEmpty == false || clientLabel == ManagedAgent.claudeCode.rawValue else { return nil }
        return SessionModel.read(projectRoot: projectRoot, sessionID: sessionID)?.model
    }

    private func toolProjectStats(_ args: [String: Any]) throws -> String {
        let root = try projectRoot(from: args)
        try service.ensureIndexed(projectRoot: root)
        let s = try service.summary(projectRoot: root)
        var out = "Index for \(root.path)\nfiles: \(s.files), symbols: \(s.symbols), imports: \(s.imports)"
        if !s.byLanguage.isEmpty {
            let langs = s.byLanguage.sorted { $0.value > $1.value }
                .map { "\($0.key.displayName) \($0.value)" }.joined(separator: ", ")
            out += "\nlanguages: \(langs)"
        }
        return out
    }

    private func toolProjectRules(_ args: [String: Any]) throws -> String {
        let root = try projectRoot(from: args)
        let answer: String?
        do { answer = try service.projectRulesAnswer(projectRoot: root) } catch {
            throw ToolError.rejected("규칙 파일을 확인하지 못했습니다. 폴더가 없거나 읽을 수 없습니다: \(root.path)")
        }
        guard let rules = answer else {
            return "No project rule files found (looked for: \(ContextService.ruleFileCandidates.joined(separator: ", "))). "
                 + "Create .contextos/rules.md to add project-specific rules."
        }
        return rules
    }

    private func toolRestoreSession(_ args: [String: Any], count: inout ToolCallCount) throws -> String {
        let root = try projectRoot(from: args)
        // Best-effort index so the snapshot can report project size; a failure
        // here shouldn't block the git/status half of the summary.
        _ = try? service.ensureIndexed(projectRoot: root)
        let memory = ProjectMemory.summaryLines(projectRoot: root)
        count.memoryDelivered = !memory.isEmpty
        return service.sessionSnapshot(projectRoot: root, memory: memory)
    }

    /// Optional lines after a `read_optimized` bundle, in priority order.
    private enum Extra { case receipt, memory, guidance }

    // MARK: - Argument helpers

    /// The project folder a call works on. An agent-supplied `path` must stay
    /// inside the folder this server was started in (or `CONTEXTOS_ALLOWED_ROOTS`),
    /// and no call may use the disk root, the home folder or a system folder.
    private func projectRoot(from args: [String: Any]) throws -> URL {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let supplied = string(args, "path")
        let expanded = supplied ?? cwd.path
        let root = URL(fileURLWithPath: (expanded as NSString).expandingTildeInPath).standardizedFileURL
        do {
            try ProjectRootPolicy.check(requested: root, workingDirectory: cwd, explicit: supplied != nil)
        } catch let violation as ProjectRootPolicy.Violation {
            throw ToolError.rejected(violation.localizedDescription)
        }
        if supplied != nil, let reason = ContextService.refusalToOpen(root, workingDirectory: cwd) {
            throw ToolError.rejected(reason)
        }
        return root
    }

    private func string(_ args: [String: Any], _ key: String) -> String? {
        args[key] as? String
    }

    #endif

    private func integer(_ args: [String: Any], _ key: String) -> Int? {
        if let n = args[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return Int(n.stringValue) ?? Int(exactly: n.doubleValue)
        }
        return nil
    }

    private func validArguments(_ args: [String: Any], contract: [String: Any]) -> Bool {
        guard let schema = contract["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: [String: Any]],
              let required = schema["required"] as? [String],
              required.allSatisfy({ args[$0] != nil }) else { return false }
        if properties["reserved_tokens"] != nil, args["reserved_tokens"] != nil, args["remaining_context_tokens"] == nil { return false }
        for (key, value) in args {
            guard let property = properties[key] else { continue }
            switch property["type"] as? String {
            case "string":
                // A required query must say something; recall's optional one
                // may be empty and then lists the newest notes.
                guard let string = value as? String, !string.contains("\0"),
                      key != "query" || !required.contains("query")
                        || !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            case "integer":
                guard let number = integer(args, key), number >= (property["minimum"] as? Int ?? Int.min) else { return false }
            case "number":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite, number.doubleValue > 0 else { return false }
            case "boolean":
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            default: return false
            }
        }
        return true
    }

    // MARK: - JSON-RPC output

    private func toolResult(_ text: String, isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private func reply(id: Any?, result: [String: Any]) {
        guard let id else { return } // notification: no reply
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func replyError(id: Any?, code: Int, message: String) {
        guard let id else { return }
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func send(_ object: [String: Any]) {
        // A value JSON cannot hold raises an exception `try?` does not catch.
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object) else {
            log("failed to serialize response")
            return
        }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A])) // newline delimiter
    }
}

/// Posts the cross-process activity notification, at most once per second.
#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
final class Heartbeat {
    private var last = Date.distantPast
    func post() {
        let now = Date()
        guard now.timeIntervalSince(last) >= 1 else { return }
        last = now
        DistributedNotificationCenter.default().postNotificationName(
            UsageStore.activityNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
}

#endif

enum ToolError: Error, CustomStringConvertible {
    case missing(String)
    case rejected(String)
    var description: String {
        switch self {
        case .missing(let field): return "Missing required argument: \(field)"
        case .rejected(let reason): return reason
        }
    }
}

/// stderr logger — keeps stdout clean for the protocol.
func log(_ message: String) {
    FileHandle.standardError.write(Data(("[contextos-mcp] " + message + "\n").utf8))
}
