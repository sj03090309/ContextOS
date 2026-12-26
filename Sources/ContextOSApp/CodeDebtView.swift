import SwiftUI
import AppKit
import ContextOSCore

/// Drives the 코드 부채 tab.
@MainActor
final class CodeDebtModel: ObservableObject {
    /// Repos with local AI history, for the picker.
    @Published var projects: [ProjectAITokenReader.ProjectIdentity] = []
    @Published var selected: String? = ProjectWindowMemory.debtProject {
        didSet {
            ProjectWindowMemory.debtProject = selected
            guard oldValue != selected else { return }
            // The last project's figures must not stand under this one's name.
            debt = CodeDebt()
            analyzed = false
            reload()
        }
    }
    @Published var debt = CodeDebt()
    @Published var kind: DebtKind = ProjectWindowMemory.debtKind {
        didSet { ProjectWindowMemory.debtKind = kind }
    }
    @Published var loading = false
    /// The analyzer ran and found nothing at all, vs. hasn't run yet.
    @Published var analyzed = false
    /// The list was read, so an empty one means there is nothing to pick.
    @Published private(set) var listed = false

    typealias Discovery = @Sendable () async -> [ProjectAITokenReader.ProjectIdentity]
    typealias Analysis = @Sendable (_ path: String, _ force: Bool) async -> CodeDebt
    private let discover: Discovery
    private let analyze: Analysis
    /// Only the newest request may fill the view, whichever finishes last.
    private var listGeneration = 0
    var needsList: Bool { listGeneration == 0 }
    private var generation = 0
    /// A project named from elsewhere, shown even if the list does not have it.
    private var requested: String?

    init(discover: @escaping Discovery = { await CodeDebtModel.discoverProjects() },
         analyze: @escaping Analysis = { await CodeDebtModel.analyzeProject(path: $0, force: $1) }) {
        self.discover = discover
        self.analyze = analyze
    }

    /// The tab was asked for, perhaps for one project: list and analyze again.
    func show(project: String?) {
        if let project {
            let path = ProjectAITokenReader.canonicalProject(project).path
            requested = path
            if selected == path { reload() } else { selected = path }
        } else if analyzed { reload() }
        loadProjects()
    }

    func loadProjects() {
        listGeneration += 1
        let request = listGeneration
        Task {
            var found = await discover()
            guard request == self.listGeneration else { return }
            // A project without AI history here, or not a Git folder, is still
            // the one that was asked for. A remembered one that is gone is not.
            if let selected = self.selected, !found.contains(where: { $0.path == selected }),
               selected == self.requested || ProjectActionPolicy.isDirectory(selected) {
                found.append(ProjectAITokenReader.canonicalProject(selected))
            }
            self.projects = found
            self.listed = true
            // A project remembered from before the window was last released
            // is analyzed now; otherwise start on the first one.
            if let selected = self.selected, found.contains(where: { $0.path == selected }) {
                if !self.analyzed && !self.loading { self.reload() }
            } else {
                self.selected = found.first?.path
            }
        }
    }

    func reload(force: Bool = false) {
        generation += 1
        let request = generation
        guard let path = selected else { loading = false; return }
        loading = true
        Task {
            let result = await analyze(path, force)
            guard request == self.generation else { return }
            self.debt = result
            self.analyzed = true
            self.loading = false
        }
    }

    /// From saved history while log collection is off, as the build log is.
    nonisolated static func discoverProjects() async -> [ProjectAITokenReader.ProjectIdentity] {
        BuildLogReader.repositories(in: (try? AgentSessionReader.historySnapshot()) ?? AgentUsageSnapshot())
            .map { ProjectAITokenReader.canonicalProject($0) }
    }

    nonisolated static func analyzeProject(path: String, force: Bool) async -> CodeDebt {
        if force { CodeDebtReader.invalidate() }
        return CodeDebtReader.analyze(root: URL(fileURLWithPath: path), force: force)
    }
}

/// Code debt: counted facts, each one somewhere you can open.
///
/// There is no health score here on purpose — see `CodeDebtReader`'s notes. The
/// UI's job is to show what was measured and the rule that produced it, so the
/// user can judge rather than be graded.
struct CodeDebtView: View {
    @ObservedObject var model: CodeDebtModel
    /// File paths are hidden like the dashboard's; the file still opens.
    var hidePrivateDetails = true

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 268)
                .padding(14)
            Divider()
            items
        }
        .onAppear {
            if model.needsList { model.loadProjects() }
        }
    }

    /// There are figures to show: the folder was read. A count of zero before
    /// that, or for a folder that cannot be read, would look like a clean one.
    private var measured: Bool { model.analyzed && !model.debt.isUnreadable }

    // MARK: - Sidebar: one card per kind

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(DebtKind.allCases, id: \.self) { kind in
                card(kind)
            }
            Spacer()
            if measured {
                Text("\(model.debt.filesScanned)개 파일 검사됨")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    private func card(_ kind: DebtKind) -> some View {
        let count = model.debt.counts[kind] ?? 0
        let isSelected = model.kind == kind
        return Button { model.kind = kind } label: {
            HStack(spacing: 10) {
                Image(systemName: kind.symbolName)
                    .font(.system(size: 13))
                    .foregroundStyle(count > 0 ? Brand.caution : Color.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(kind.label).font(.system(size: 12, weight: .medium))
                    // The rule that produced the count, always visible: a number
                    // whose definition is hidden is a number you can't argue with.
                    Text(kind.rule(model.debt.thresholds))
                        .font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(measured ? "\(count)" : "—")
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    delta(kind)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(isSelected ? AnyShapeStyle(Brand.accent.opacity(0.18))
                               : AnyShapeStyle(.quaternary.opacity(0.5)),
                    in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isSelected ? Brand.accent : .clear, lineWidth: 1))
    }

    /// Trend vs. the oldest snapshot in the window — absent until history exists.
    @ViewBuilder
    private func delta(_ kind: DebtKind) -> some View {
        if measured, let change = model.debt.deltas[kind], change != 0 {
            Text(change > 0 ? "▲\(change)" : "▼\(-change)")
                .font(.system(size: DashboardFont.footnote, weight: .medium).monospacedDigit())
                .foregroundStyle(change > 0 ? Brand.negative : Brand.positive)
        }
    }

    // MARK: - Items

    private var items: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let list = model.debt.items(model.kind)
                    if model.listed && model.projects.isEmpty && !model.loading {
                        message("분석할 프로젝트가 없어요", symbol: "folder",
                                detail: "AI로 작업한 적이 있는 Git 저장소가 여기에 나와요.")
                    } else if model.debt.isUnreadable && !model.loading {
                        message("폴더를 읽지 못했어요", symbol: "exclamationmark.triangle",
                                detail: "폴더가 옮겨졌거나 읽을 권한이 없을 수 있어요. 확인한 뒤 새로고침해 주세요.")
                    } else if list.isEmpty && model.analyzed && !model.loading {
                        message("이 항목은 깨끗해요.", symbol: "checkmark.circle",
                                detail: model.kind.rule(model.debt.thresholds) + " — 해당하는 게 없어요.")
                    } else {
                        ForEach(list) { row($0) }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(model.kind.label).font(.system(size: 13, weight: .semibold))
            if measured {
                Text("\(model.debt.items(model.kind).count)개")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            if model.debt.deltas.isEmpty && measured {
                // Better to say the trend doesn't exist yet than to draw a flat
                // line that looks like "nothing is changing".
                Text("추세는 내일부터 — 오늘 첫 기록")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func message(_ title: String, symbol: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .medium))
            Text(detail)
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.top, 24)
    }

    private func row(_ item: DebtItem) -> some View {
        Button { open(item) } label: {
            HStack(alignment: .top, spacing: 10) {
                Text("\(item.line)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hidePrivateDetails ? DebtRowText.hiddenTitle(item.kind) : item.title)
                        .font(.system(size: 12))
                        .foregroundStyle(hidePrivateDetails ? Color.secondary : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(hidePrivateDetails ? "경로 숨김" : item.path)
                            .lineLimit(1).truncationMode(.middle)
                        Text(hidePrivateDetails ? DebtRowText.measurement(item) : item.detail).foregroundStyle(Brand.caution)
                    }
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
        .help(hidePrivateDetails ? "파일 열기 · \(item.line)번째 줄" : "열기: \(item.path):\(item.line)")
    }

    /// Open the file at the line, in whatever the user actually edits with.
    ///
    /// Deliberately asks LaunchServices which app owns the file rather than
    /// reaching for Xcode: `/usr/bin/xed` exists on macOS even when Xcode does
    /// not, so "is xed there?" is not the question — "is Xcode what you use?" is.
    /// Editors that can't be told a line still get the file; the row shows the
    /// line number either way.
    private func open(_ item: DebtItem) {
        guard let root = model.selected else { return }
        let url = URL(fileURLWithPath: root).appendingPathComponent(item.path)
        guard ProjectActionPolicy.isPlainFile(url.path) else { return }

        guard let editor = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            NSWorkspace.shared.open(url); return
        }
        EditorOpener.open(url, line: item.line, in: editor) {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init())
        }
    }
}

/// What a debt row says while names are hidden: the measurement, never a file
/// or function name or the text of a TODO.
enum DebtRowText {
    static func hiddenTitle(_ kind: DebtKind) -> String {
        switch kind {
        case .untested: "파일 이름 숨김"
        case .staleTodo: "TODO 내용 숨김"
        case .largeFunction, .duplicateFunction: "함수 이름 숨김"
        }
    }
    /// A duplicate's detail lists the other files after a dash.
    static func measurement(_ item: DebtItem) -> String {
        guard item.kind == .duplicateFunction else { return item.detail }
        return item.detail.components(separatedBy: " — ").first ?? item.detail
    }
}

/// Opens a file at a line. `open -a … --args` cannot: a running app never gets
/// the arguments. The command line tool inside the editor's own bundle hands
/// them to the instance that is already open.
enum EditorOpener {
    static func command(for file: URL, line: Int, editor: URL) -> (tool: URL, arguments: [String])? {
        if editor.deletingPathExtension().lastPathComponent == "Xcode" {
            return (URL(fileURLWithPath: "/usr/bin/xed"), ["--line", "\(line)", file.path])
        }
        let place = "\(file.path):\(line)"
        // VS Code and the editors built on it share the "goto" argument.
        for name in ["code", "code-insiders", "codium", "cursor", "windsurf"] {
            let tool = editor.appendingPathComponent("Contents/Resources/app/bin/\(name)")
            if FileManager.default.isExecutableFile(atPath: tool.path) { return (tool, ["-g", place]) }
        }
        let sublime = editor.appendingPathComponent("Contents/SharedSupport/bin/subl")
        return FileManager.default.isExecutableFile(atPath: sublime.path) ? (sublime, [place]) : nil
    }

    /// `fallback` opens the file without a line: for an editor that takes none,
    /// or when its tool does not run.
    @MainActor
    static func open(_ file: URL, line: Int, in editor: URL, fallback: @escaping @MainActor @Sendable () -> Void) {
        guard let command = command(for: file, line: line, editor: editor) else { fallback(); return }
        let process = Process()
        process.executableURL = command.tool
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { finished in
            guard finished.terminationStatus != 0 else { return }
            Task { @MainActor in fallback() }
        }
        do { try process.run() } catch { fallback() }
    }
}
