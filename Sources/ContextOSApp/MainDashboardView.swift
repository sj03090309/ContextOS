import SwiftUI
import AppKit
import ContextOSUsage
import ContextOSCore

enum MainDashboardPage: String, CaseIterable {
    case today = "오늘", history = "기록", connections = "AI 연결"
    var icon: String {
        switch self { case .today: "rectangle.grid.2x2"; case .history: "calendar"; case .connections: "link" }
    }
}

/// Keep live claims narrower than what the local records prove.
enum MainDashboardEvidence {
    static func tokenTotal(_ snapshot: WidgetUsageSnapshot, collection: Bool, fresh: Bool) -> Int64? {
        guard !snapshot.isSample, collection, fresh else { return nil }
        return snapshot.today
    }
    static func collectionDetail(_ snapshot: WidgetUsageSnapshot, collection: Bool, fresh: Bool) -> String {
        guard collection else { return "로컬 로그 집계 꺼짐" }
        guard fresh, !snapshot.isSample, !snapshot.providers.isEmpty else { return "최신 집계 확인 중" }
        return snapshot.health == "로컬 기록 집계" ? "Codex · Claude Code 로컬 기록" : snapshot.health
    }
    static func sessionLine(working: Int, waiting: Int) -> String {
        if working > 0 { return "작업 중 \(working)개" }
        if waiting > 0 { return "응답 대기 \(waiting)개" }
        return "진행 중으로 확인된 작업 없음"
    }
}

struct MainDashboardView: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    // Only the development-time card observes the clock, so a ticking duration
    // does not redraw the chart and lists.
    let workTime: WorkTimeController
    @ObservedObject var settings = AppSettings.shared
    @State private var page: MainDashboardPage = .today
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var usage: WidgetUsageSnapshot { model.concurrentUsage.widget }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                switch page {
                case .today:
                    TodayDashboard(workTime: workTime) { page = .connections }
                case .history: history
                case .connections: connections
                }
            }.frame(maxWidth: 800, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 20)
                .frame(maxWidth: .infinity)
        }
        // Content scrolls beneath the glass rather than stopping above it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MainDashboardDock(page: $page).padding(.top, 8).padding(.bottom, 18)
        }
        .background(SoftBackdrop().ignoresSafeArea())
        .tint(Brand.accent)
        .sheet(item: $ui.connectionPreview) { preview in
            ConnectionPreviewSheet(preview: preview).environmentObject(model).environmentObject(ui)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 6) {
                Text(page.rawValue)
                    .font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
                if page != .today {
                    Text(page == .history ? "최근 7일 동안 이 Mac에서 관측된 AI 사용량"
                         : "도구 연결 설정과 로컬 기록 권한을 확인합니다.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 16)
            if page == .today, let updated = model.lastUpdated {
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Label("이 Mac의 기록 · " + LiveHeader.ago(updated) + " 갱신", systemImage: "internaldrive")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 0) {
            if usage.days.isEmpty || usage.isSample || !model.agentLogCollectionEnabled {
                Text("새로 집계된 기록이 없어요. 기존 달력 기록은 메뉴바에서 확인할 수 있어요.").foregroundStyle(.secondary)
            } else {
                Text(MainDashboardEvidence.collectionDetail(usage, collection: true, fresh: model.hasFreshConcurrentUsage()))
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
                ForEach(Array(usage.days.suffix(7).reversed())) { day in
                    HStack {
                        Text(day.date.formatted(date: .abbreviated, time: .omitted))
                        Spacer()
                        Text(day.tokens.map { TokenEstimator.korean(Int($0)) + " 토큰" } ?? "기록 없음")
                            .fontWeight(.semibold).monospacedDigit()
                    }.padding(.vertical, 10)
                    if day.id != usage.days.suffix(7).first?.id { Divider().opacity(0.5) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: 18)
    }

    private var connections: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("AI 로컬 로그 집계", isOn: $settings.agentLogsEnabled)
                Text("Codex·Claude Code의 로컬 세션 파일에는 대화와 도구 출력이 포함될 수 있어요. 끄면 새 기록을 읽지 않고 기존 집계는 보존해요.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dashboardCard(radius: 22, padding: 18)
            Button(ui.hidePrivateDetails ? "연결 정보 표시" : "연결 정보 숨기기") { ui.hidePrivateDetails.toggle() }
            AgentsList()
            Text("연결 설정이 보인다는 것만으로 AI 도구가 MCP를 실제 호출했다고 판단하지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// The window's floating chrome: page tabs in one glass capsule, and the two
/// actions that act on the whole window as separate glass buttons beside it.
private struct MainDashboardDock: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    @Binding var page: MainDashboardPage
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var highlight
    @State private var refreshTurn = 0.0

    var body: some View {
        GlassCluster {
            HStack(spacing: GlassDock.gap) {
                tabs
                privacy
                refresh
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(MainDashboardPage.allCases, id: \.self) { item in
                let selected = page == item
                Button { page = item } label: {
                    Label(item.rawValue, systemImage: item.icon)
                        .symbolVariant(selected ? .fill : .none)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        // Secondary text fades into the glass; keep inactive tabs readable.
                        .foregroundStyle(selected ? Brand.accent : Color.primary.opacity(0.72))
                        .padding(.horizontal, 16)
                        .frame(minHeight: GlassDock.inlineTab)
                        .background {
                            if selected {
                                DockSelection().matchedGeometryEffect(id: "window-dock-highlight", in: highlight)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(PanelPressStyle())
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        // Only the highlight springs; the page itself switches at once.
        .animation(PanelMotion.rubber(reduced: reduced), value: page)
        .padding(GlassDock.inset)
        .glassCapsule()
    }

    /// Display only: hides project names, paths and requests in this window.
    private var privacy: some View {
        let hidden = ui.hidePrivateDetails
        return DockCircleButton(symbol: hidden ? "eye.slash" : "eye",
                                help: hidden ? "개인 정보 표시" : "개인 정보 숨기기",
                                tint: hidden ? Color.primary.opacity(0.72) : Brand.accent) {
            ui.hidePrivateDetails.toggle()
        }
        .accessibilityValue(hidden ? "숨김" : "표시 중")
    }

    /// Rereads the local AI logs and project records; nothing is fetched remotely.
    private var refresh: some View {
        DockCircleButton(symbol: "arrow.clockwise", help: "로컬 기록 다시 읽기 (⌘R)",
                         tint: Color.primary.opacity(0.72), rotation: .degrees(refreshTurn)) {
            refreshTurn += 360
            model.refresh()
        }
        .keyboardShortcut("r", modifiers: .command)
    }
}

private struct DockCircleButton: View {
    let symbol: String
    let help: String
    let tint: Color
    var rotation: Angle = .zero
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .contentTransition(reduced ? .identity : .symbolEffect(.replace))
                .rotationEffect(reduced ? .zero : rotation)
                .animation(reduced ? nil : .easeOut(duration: 0.32), value: rotation)
                .frame(width: GlassDock.inlineHeight, height: GlassDock.inlineHeight)
                .contentShape(Circle())
        }
        .buttonStyle(PanelPressStyle())
        .glassCircle()
        .help(help)
        .accessibilityLabel(help)
    }
}
