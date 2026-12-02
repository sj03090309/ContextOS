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
    @Namespace private var sidebarHighlight
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var usage: WidgetUsageSnapshot { model.concurrentUsage.widget }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.padding([.leading, .vertical], 10)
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
                    .padding(.horizontal, 32).padding(.vertical, 28)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(SoftBackdrop())
        .tint(Brand.accent)
        .sheet(item: $ui.connectionPreview) { preview in
            ConnectionPreviewSheet(preview: preview).environmentObject(model).environmentObject(ui)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 22, height: 22).accessibilityHidden(true)
                Text("ContextOS").font(.headline)
            }.padding(.horizontal, 9).padding(.bottom, 18)
            ForEach(MainDashboardPage.allCases, id: \.self) { item in
                Button {
                    page = item
                } label: {
                    Label(item.rawValue, systemImage: item.icon)
                        .font(.system(size: 13, weight: page == item ? .semibold : .medium))
                        .foregroundStyle(page == item ? Brand.accent : Color.primary.opacity(0.72))
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .padding(.horizontal, 10)
                        .background {
                            if page == item {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Brand.surface)
                                    .matchedGeometryEffect(id: "sidebar-highlight", in: sidebarHighlight)
                            }
                        }
                        .contentShape(Rectangle())
                }.buttonStyle(PanelPressStyle())
                    .accessibilityAddTraits(page == item ? [.isSelected] : [])
            }
            Spacer()
            Label("이 Mac의 기록", systemImage: "internaldrive")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 9)
        }
        // Only the highlight springs; the page itself switches at once.
        .animation(PanelMotion.rubber(reduced: reduced), value: page)
        .padding(.horizontal, 10).padding(.vertical, 16)
        .frame(width: 158)
        .frame(maxHeight: .infinity)
        .glassPanel(radius: 22)
    }

    private var header: some View {
        HStack(alignment: .top) {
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
            if page == .today {
                if let updated = model.lastUpdated {
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(LiveHeader.ago(updated) + " 갱신").font(.caption).foregroundStyle(.secondary)
                    }
                }
                // This window hides project names and requests until asked.
                Button { ui.hidePrivateDetails.toggle() } label: {
                    Label(ui.hidePrivateDetails ? "이름 표시" : "이름 숨기기",
                          systemImage: ui.hidePrivateDetails ? "eye" : "eye.slash")
                }
            }
            if page != .connections {
                Button(action: model.refresh) { Label("새로고침", systemImage: "arrow.clockwise") }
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
