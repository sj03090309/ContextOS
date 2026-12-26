import AppKit
import SwiftUI
import Testing
@testable import ContextOSCore
@testable import ContextOSApp

@Suite("Audit: project window", .serialized)
@MainActor
struct AuditAppUsageProjectWindowTests {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
    private func day(_ offset: Int) -> String {
        TimeKeys.localDay(TimeKeys.localStartOfDay(Date().timeIntervalSince1970, daysBefore: offset))
    }
    private func forget() {
        ProjectWindowMemory.period = .week
        ProjectWindowMemory.debtProject = nil
        ProjectWindowMemory.pendingDay = nil
        ProjectWindowMemory.pendingTab = nil
        ProjectWindowMemory.pendingDebtProject = nil
        ProjectWindowMemory.needsReload = false
        ProjectWindowMemory.tab = .buildLog
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("apw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// Text drawn is not readable from a bitmap, but a changed one is.
    private func pixels<V: View>(_ view: V) throws -> Data {
        _ = NSApplication.shared
        let size = NSRect(x: 0, y: 0, width: 760, height: 360)
        let window = NSWindow(contentRect: size.offsetBy(dx: -10_000, dy: -10_000), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []; host.frame = size; window.contentView = host
        window.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: size))
        host.cacheDisplay(in: size, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        if let path = ProcessInfo.processInfo.environment["CONTEXTOS_DESIGN_QA_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("debt-\(UUID().uuidString.prefix(4)).png"))
        }
        return png
    }

    @Test("A slow older request cannot replace the period or project picked after it")
    func newestRequestWins() async throws {
        forget(); defer { forget() }
        let week = BuildPeriod.week.since()
        let log = BuildLogModel { since, _, _ in
            try? await Task.sleep(for: .milliseconds(since == week ? 150 : 5))
            var loaded = BuildLogModel.Loaded(); loaded.tokensByDay = ["since": Int(since)]
            return loaded
        }
        log.reload()
        log.select(day: day(20))
        #expect(log.period == .month)
        try await wait { !log.loading }
        try await Task.sleep(for: .milliseconds(250))
        #expect(log.tokensByDay["since"] == Int(BuildPeriod.month.since()))

        let big = try folder(), small = try folder()
        defer { for url in [big, small] { try? FileManager.default.removeItem(at: url) } }
        let debt = CodeDebtModel(discover: { [] }, analyze: { path, _ in
            try? await Task.sleep(for: .milliseconds(path == big.path ? 150 : 5))
            var value = CodeDebt(); value.filesScanned = path == big.path ? 400 : 1
            return value
        })
        debt.selected = big.path
        debt.selected = small.path
        try await wait { !debt.loading }
        try await Task.sleep(for: .milliseconds(250))
        #expect(debt.debt.filesScanned == 1 && debt.analyzed)
    }

    @Test("Asking for the window again reads once more, for a day inside the period too")
    func readsAgain() async throws {
        forget(); defer { forget() }
        final class Calls: @unchecked Sendable { var count = 0; let lock = NSLock(); func add() { lock.withLock { count += 1 } } }
        let calls = Calls()
        let model = BuildLogModel { _, _, _ in calls.add(); return .init() }
        model.show(day: nil)
        try await wait { !model.loading }
        model.show(day: day(0))
        try await wait { !model.loading }
        #expect(calls.count == 2)
        #expect(model.selectedDay == day(0) && model.period == .week)
        model.show(day: day(40))
        try await wait { !model.loading }
        #expect(calls.count == 3 && model.period == .quarter)
    }

    @Test("A day older than ninety days is read by itself")
    func olderDay() async throws {
        forget(); defer { forget() }
        let old = day(120)
        let model = BuildLogModel { _, older, _ in
            var loaded = BuildLogModel.Loaded()
            loaded.olderDay = older.map { var day = BuildDay(day: $0, commits: []); day.tokens = 1_500; return day }
            return loaded
        }
        model.show(day: old)
        try await wait { !model.loading }
        #expect(model.visibleDays.map(\.day) == [old])
        #expect(model.visibleDays.first?.tokens == 1_500)
        #expect(model.period == .week)
        model.select(day: old)
        #expect(model.visibleDays.isEmpty)
    }

    @Test("The older day comes from the repository's own history")
    func olderDayFromGit() async throws {
        let repo = try folder(); defer { try? FileManager.default.removeItem(at: repo) }
        let stamp = TimeKeys.localStartOfDay(Date().timeIntervalSince1970, daysBefore: 120) + 43_200
        for arguments in [["init", "-q"], ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "old"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = ["-C", repo.path] + arguments
            git.environment = ["GIT_AUTHOR_DATE": "@\(Int(stamp)) +0000", "GIT_COMMITTER_DATE": "@\(Int(stamp)) +0000",
                               "HOME": repo.path, "GIT_CONFIG_NOSYSTEM": "1"]
            try git.run(); git.waitUntilExit()
            #expect(git.terminationStatus == 0)
        }
        var usage = AgentUsageSnapshot()
        usage.byProjectAgent = [repo.path: ["Codex": 1]]
        let start = BuildLogReader.dayStart(day(120))
        #expect(BuildLogReader.log(since: start, snapshot: usage).days.first { $0.day == day(120) }?.commits.count == 1)
        #expect(BuildPeriod.covering(day: day(120)) == nil)
    }

    @Test("The project asked for is analyzed even if the list does not have it")
    func requestedProject() async throws {
        forget(); defer { forget() }
        let other = try folder(), wanted = try folder()
        defer { for url in [other, wanted] { try? FileManager.default.removeItem(at: url) } }
        let known = ProjectAITokenReader.canonicalProject(other.path)
        let analyze: CodeDebtModel.Analysis = { path, _ in
            var value = CodeDebt(); value.filesScanned = path.hasSuffix(wanted.lastPathComponent) ? 7 : 1
            return value
        }
        let model = CodeDebtModel(discover: { [known] }, analyze: analyze)
        model.show(project: wanted.path)
        try await wait { model.listed && !model.loading }
        #expect(model.debt.filesScanned == 7)
        #expect(model.projects.count == 2)
        #expect(model.projects.contains { $0.path == model.selected })
        // One that is gone says so instead of turning into another project.
        try FileManager.default.removeItem(at: wanted)
        let gone = CodeDebtModel(discover: { [known] })
        gone.show(project: wanted.path)
        try await wait { gone.listed && !gone.loading }
        #expect(gone.debt.isUnreadable)
        #expect(gone.selected != known.path)
    }

    @Test("An unreadable folder and an empty list are not a clean project; hidden details stay hidden")
    func debtStates() async throws {
        forget(); defer { forget() }
        func model(_ debt: CodeDebt, projects: Bool = true) async throws -> CodeDebtModel {
            forget()
            let identity = ProjectAITokenReader.canonicalProject("/tmp")
            let model = CodeDebtModel(discover: { projects ? [identity] : [] }, analyze: { _, _ in debt })
            model.loadProjects()
            try await wait { model.listed && !model.loading }
            return model
        }
        var unreadable = CodeDebt(); unreadable.isUnreadable = true
        let clean = try pixels(CodeDebtView(model: try await model(CodeDebt())))
        let failed = try pixels(CodeDebtView(model: try await model(unreadable)))
        let empty = try pixels(CodeDebtView(model: try await model(CodeDebt(), projects: false)))
        #expect(clean != failed && clean != empty && failed != empty)

        func item(_ name: String) -> DebtItem {
            DebtItem(kind: .duplicateFunction, path: name + ".swift", line: 3, title: name,
                     detail: "7줄 · 2곳 동일 — \(name).swift:9", severity: 1)
        }
        func debt(_ name: String) -> CodeDebt {
            var value = CodeDebt(); value.items = [item(name)]; value.counts = [.duplicateFunction: 1]
            return value
        }
        ProjectWindowMemory.debtKind = .duplicateFunction; defer { ProjectWindowMemory.debtKind = .untested }
        let first = try await model(debt("secretOne")), second = try await model(debt("other"))
        #expect(try pixels(CodeDebtView(model: first, hidePrivateDetails: true)) == pixels(CodeDebtView(model: second, hidePrivateDetails: true)))
        #expect(try pixels(CodeDebtView(model: first, hidePrivateDetails: false)) != pixels(CodeDebtView(model: second, hidePrivateDetails: false)))
        #expect(DebtRowText.measurement(item("a")) == "7줄 · 2곳 동일")
    }

    @Test("The editor's own tool gets the line each time, as separate arguments")
    func editorCommand() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let record = root.appendingPathComponent("calls.txt")
        func editor(_ name: String, tool: String, status: Int = 0) throws -> URL {
            let app = root.appendingPathComponent(name + ".app"), url = app.appendingPathComponent(tool)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nfor a in \"$@\"; do printf '%s|' \"$a\"; done >> '\(record.path)'\necho >> '\(record.path)'\nexit \(status)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return app
        }
        func calls() -> [String] { ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        let file = root.appendingPathComponent("a $(touch x) 'b'.swift")
        try Data().write(to: file)
        var fallbacks = 0
        let code = try editor("Visual Studio Code", tool: "Contents/Resources/app/bin/code")
        for line in [3, 9] {
            EditorOpener.open(file, line: line, in: code) { fallbacks += 1 }
            try await wait { calls().contains("-g|\(file.path):\(line)|") }
        }
        #expect(calls() == ["-g|\(file.path):3|", "-g|\(file.path):9|"])
        let sublime = try editor("Sublime Text", tool: "Contents/SharedSupport/bin/subl")
        #expect(EditorOpener.command(for: file, line: 4, editor: sublime)?.arguments == ["\(file.path):4"])
        #expect(EditorOpener.command(for: file, line: 4, editor: URL(fileURLWithPath: "/Applications/Xcode.app"))?.arguments == ["--line", "4", file.path])
        #expect(fallbacks == 0)
        // No tool, or one that fails: the file still opens.
        EditorOpener.open(file, line: 1, in: root.appendingPathComponent("Plain.app")) { fallbacks += 1 }
        #expect(fallbacks == 1)
        EditorOpener.open(file, line: 1, in: try editor("Cursor", tool: "Contents/Resources/app/bin/cursor", status: 1)) { fallbacks += 1 }
        try await wait { fallbacks == 2 }
        #expect(fallbacks == 2)
    }
}
