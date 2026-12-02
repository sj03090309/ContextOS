import SwiftUI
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
    @ObservedObject var workTime: WorkTimeController
    @ObservedObject var settings = AppSettings.shared
    @State private var page: MainDashboardPage = .today
    private var usage: WidgetUsageSnapshot { model.concurrentUsage.widget }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 25) {
                    header
                    switch page {
                    case .today: today
                    case .history: history
                    case .connections: connections
                    }
                }.frame(maxWidth: 800, alignment: .leading)
                    .padding(.horizontal, 32).padding(.vertical, 28)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(Brand.canvas)
        .tint(Brand.accent)
        .sheet(item: $ui.connectionPreview) { preview in
            ConnectionPreviewSheet(preview: preview).environmentObject(model).environmentObject(ui)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Image(systemName: "rectangle.inset.filled.and.person.filled").accessibilityHidden(true)
                Text("ContextOS").font(.headline)
            }.padding(.horizontal, 9).padding(.bottom, 20)
            ForEach(MainDashboardPage.allCases, id: \.self) { item in
                Button {
                    page = item
                } label: {
                    Label(item.rawValue, systemImage: item.icon)
                        .font(.system(size: 13, weight: page == item ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .padding(.horizontal, 9)
                        .background(page == item ? Brand.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(page == item ? [.isSelected] : [])
            }
            Spacer()
            Label("이 Mac의 기록", systemImage: "internaldrive")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 9)
        }
        .padding(.horizontal, 14).padding(.vertical, 23)
        .frame(width: 165)
        .background(Brand.accent.opacity(0.045))
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text(page == .today ? "오늘의 작업 요약" : page.rawValue)
                    .font(.system(size: 30, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text(page == .today ? Date().formatted(date: .complete, time: .omitted)
                     : page == .history ? "최근 7일 동안 이 Mac에서 관측된 AI 사용량"
                     : "도구 연결 설정과 로컬 기록 권한을 확인합니다.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            if page != .connections {
                Button(action: model.refresh) { Label("새로고침", systemImage: "arrow.clockwise") }
            }
        }
    }

    private var today: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(alignment: .top, spacing: 0) {
                let activity = workTime.snapshot.activity
                let activityTime = activity.flatMap { $0.stale(at: Date()) ? nil : $0.estimatedNanoseconds }
                let tokens = MainDashboardEvidence.tokenTotal(usage, collection: model.agentLogCollectionEnabled,
                                                               fresh: model.hasFreshConcurrentUsage())
                metric("개발 활동", value: DashboardDuration.text(activityTime), detail: "지원 에디터의 활동 추정")
                Divider().frame(height: 78)
                metric("AI 사용량", value: tokens.map { UsageNumbers.compact($0) + " 토큰" } ?? "기록 없음",
                       detail: MainDashboardEvidence.collectionDetail(usage, collection: model.agentLogCollectionEnabled, fresh: model.hasFreshConcurrentUsage()))
                Divider().frame(height: 78)
                metric("MCP 최적화", value: model.savingsDisplayAvailable && model.queryCount > 0 ? UsageNumbers.compact(Int64(model.todaySaved)) + " 토큰" : "기록 없음",
                       detail: model.savingsStatus ?? "추정 절감량 · 청구액 아님")
            }
            .padding(.vertical, 14)
            .background(Brand.surface, in: RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 13) {
                Text("최근 AI 활동").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                if !model.agentLogCollectionEnabled {
                    Text("로컬 로그 집계를 켜야 새 AI 활동을 확인할 수 있어요.").foregroundStyle(.secondary)
                    Button("AI 연결로 이동") { page = .connections }
                } else if usage.isSample || !model.hasFreshConcurrentUsage() || usage.providers.isEmpty {
                    Text("확인된 최신 활동이 아직 없어요.").foregroundStyle(.secondary)
                } else {
                    ForEach(usage.providers.filter { $0.state != .unsupported }) { provider in
                        Divider()
                        let sessions = model.concurrentUsage.sessions.filter { $0.agent == provider.name }
                        HStack {
                            Label(provider.name, systemImage: "terminal")
                            Spacer()
                            Text(provider.state == .ready
                                 ? MainDashboardEvidence.sessionLine(working: sessions.filter { $0.state == .working }.count,
                                                                      waiting: sessions.filter { $0.state == .waiting }.count)
                                 : provider.statusLabel)
                                .foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 11) {
                Text("최근 MCP 최적화").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                if !model.savingsDisplayAvailable || model.recent.isEmpty {
                    Text("확인된 최적화 기록이 아직 없어요.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.recent.prefix(3).enumerated()), id: \.offset) { _, event in
                        Divider()
                        HStack {
                            Text(Date(timeIntervalSince1970: event.timestamp).formatted(date: .abbreviated, time: .shortened))
                            Spacer()
                            Text("약 " + UsageNumbers.compact(Int64(event.savedTokens)) + " 토큰 덜 전달")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }.padding(.vertical, 3)
                    }
                }
            }
        }
    }

    private func metric(_ title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.system(size: 23, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 12) {
            if usage.days.isEmpty || usage.isSample || !model.agentLogCollectionEnabled {
                Text("새로 집계된 기록이 없어요. 기존 달력 기록은 메뉴바에서 확인할 수 있어요.").foregroundStyle(.secondary)
            } else {
                Text(MainDashboardEvidence.collectionDetail(usage, collection: true, fresh: model.hasFreshConcurrentUsage()))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(usage.days.suffix(7).reversed())) { day in
                    HStack {
                        Text(day.date.formatted(date: .abbreviated, time: .omitted))
                        Spacer()
                        Text(day.tokens.map { UsageNumbers.compact($0) + " 토큰" } ?? "기록 없음").monospacedDigit()
                    }.padding(.vertical, 5)
                    Divider()
                }
            }
        }
    }

    private var connections: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("AI 로컬 로그 집계", isOn: $settings.agentLogsEnabled)
            Text("Codex·Claude Code의 로컬 세션 파일에는 대화와 도구 출력이 포함될 수 있어요. 끄면 새 기록을 읽지 않고 기존 집계는 보존해요.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Button(ui.hidePrivateDetails ? "연결 정보 표시" : "연결 정보 숨기기") { ui.hidePrivateDetails.toggle() }
            AgentsList()
            Text("연결 설정이 보인다는 것만으로 AI 도구가 MCP를 실제 호출했다고 판단하지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
