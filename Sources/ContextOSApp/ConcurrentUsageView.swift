import AppKit
import SwiftUI
import ContextOSUsage
import ContextOSUsageUI

struct UsageOverviewCard: View {
    let snapshot: ConcurrentUsageSnapshot
    @Binding var expanded: Bool
    private var data: WidgetUsageSnapshot { snapshot.widget }
    private var working: Int { snapshot.sessions.filter { $0.state == .working }.count }
    private var waiting: Int { snapshot.sessions.filter { $0.state == .waiting }.count }
    private var hasSource: Bool { data.providers.contains { $0.state == .ready || $0.state == .partial || $0.state == .noRecords } }
    private var collectionNotice: String? {
        if data.isSample { return nil }
        if data.providers.isEmpty { return "집계 준비 중" }
        return data.health == "로컬 기록 집계" ? nil : data.health
    }
    private var scopeHelp: String {
        "이 Mac의 Codex·Claude Code 기록에 남은 오늘의 토큰 사용량이에요. 웹(claude.ai·chatgpt.com)이나 클라우드 작업에서 쓴 사용량은 포함하지 않아요. 모델별 사용량은 실제 토큰 이벤트 기준이며, 세션별 합계에는 모델을 바꾼 뒤의 사용량도 포함해요. —는 기록 없음, 0은 사용량 0을 뜻해요.\n사용량 반영 \(data.generatedAt.formatted(date: .omitted, time: .shortened)) · \(data.timeZoneID)"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("오늘 AI 사용량")
                    .font(.system(size: 11, weight: .medium))
                    .help(scopeHelp)
                Spacer()
                if let collectionNotice {
                    Text(collectionNotice)
                        .font(.system(size: DashboardFont.footnote)).foregroundStyle(data.providers.contains(where: \.hasCollectionFailure) ? Brand.caution : Color.secondary)
                        .help(data.providers.filter { $0.hasCollectionFailure || $0.isCollecting == true || !($0.issues ?? []).isEmpty }
                            .map { $0.name + ": " + $0.statusLabel }.joined(separator: "\n"))
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(TodayDashboardData.tokens(data.today))
                    .font(.system(size: 31, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .accessibilityLabel("오늘 AI 사용량, 토큰")
                    .accessibilityValue(data.today.map(String.init) ?? "확인 가능한 집계 없음")
                Text("토큰")
                    .font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                    .fixedSize().accessibilityHidden(true)
                Spacer(minLength: 8)
                Text(hasSource ? "작업 \(working) · 대기 \(waiting)" : "작업 — · 대기 —")
                    .font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                    .monospacedDigit()
                    .help("이 Mac에서 관측된 로컬 세션의 상태예요. 클라우드 작업 수는 포함하지 않아요.")
            }
            Divider().opacity(0.5)
            TodayModelsList(models: snapshot.todayModels, expanded: $expanded)
            if data.isSample { Text("검증용 예시 · 실제 사용량이 아니에요").font(.system(size: DashboardFont.footnote)).foregroundStyle(Brand.caution) }
        }
        .dashboardCard(radius: 22, padding: 16)
    }
}

struct TodayModelsList: View {
    let models: [TodayModelUsage]
    @Binding var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        let preview = ModelUsagePreview(models, expanded: expanded)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("오늘 모델별").font(.system(size: DashboardFont.footnote, weight: .medium))
                Spacer()
                Text("\(models.count)항목").font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
            }
            if models.isEmpty {
                Text("확인 가능한 오늘 모델 기록이 없어요").font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
            } else if expanded && models.count > 3 {
                ScrollView { LazyVStack(spacing: 8) { ForEach(preview.visible) { row($0) } } }
                    .frame(height: min(160, CGFloat(models.count) * 23))
            } else {
                ForEach(preview.visible) { row($0) }
            }
            if models.count > 3 {
                Button {
                    withAnimation(PanelMotion.response(reduced: reduced)) { expanded.toggle() }
                } label: {
                    HStack {
                        Text(expanded ? "접기" : "추가 \(preview.hiddenCount)항목 · \(TodayDashboardData.tokens(preview.hiddenTokens)) 토큰")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }.font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary).contentShape(Rectangle())
                }.buttonStyle(PanelPressStyle()).accessibilityValue(expanded ? "전체 표시" : "3항목 표시")
            }
        }
    }
    private func row(_ model: TodayModelUsage) -> some View {
        HStack(spacing: 8) {
            Text(model.key.provider + " · " + model.key.model).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text(TodayDashboardData.tokens(model.tokens)).monospacedDigit().fixedSize()
        }.font(.system(size: 10.5)).help(model.key.provider + " · " + model.key.model)
    }
}

struct ProviderSessionsCard: View {
    let provider: UsageProvider
    let groups: [ModelSessionGroup]
    @State private var expanded = false
    @State private var showAll = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    init(provider: UsageProvider, groups: [ModelSessionGroup], initiallyExpanded: Bool = false) {
        self.provider = provider; self.groups = groups
        _expanded = State(initialValue: initiallyExpanded)
    }
    private var count: Int { groups.reduce(0) { $0 + $1.sessions.count } }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                withAnimation(PanelMotion.response(reduced: reduced)) { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Circle().fill(provider.state == .ready ? Brand.positive : Color.secondary).frame(width: 4, height: 4)
                    Text(provider.name).font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text("세션 \(count)개").font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                    Image(systemName: "chevron.down").font(.system(size: 8)).rotationEffect(.degrees(expanded ? 180 : 0))
                }.contentShape(Rectangle())
            }.buttonStyle(PanelPressStyle()).accessibilityValue(expanded ? "펼쳐짐" : "접힘")
            if expanded {
                if provider.isCollecting == true || provider.state != .ready {
                    Text(provider.isCollecting == true ? "기록 집계 중" : provider.state.label)
                        .font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                }
                ForEach(provider.issues ?? [], id: \.rawValue) { issue in
                    Text(issue.label).font(.system(size: DashboardFont.footnote)).foregroundStyle(issue.isFailure ? Brand.caution : Color.secondary)
                }
                if groups.isEmpty { Text("아직 세션 기록이 없어요").font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary) }
                ForEach(showAll ? groups : Array(groups.prefix(3))) { ModelSessionsDisclosure(group: $0) }
                if groups.count > 3 {
                    Button(showAll ? "모델 접기" : "추가 \(groups.count - 3)개 모델 상태 보기") { showAll.toggle() }
                        .font(.system(size: DashboardFont.footnote)).buttonStyle(PanelPressStyle())
                }
            }
        }.dashboardCard(radius: 13, padding: 11)
    }
}

struct ModelSessionsDisclosure: View {
    let group: ModelSessionGroup
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                Text("세션별 오늘 토큰 · 모델 전환분 포함").font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(Array(group.sessions.enumerated()), id: \.element.id) { index, session in
                            HStack {
                                Text("세션 \(index + 1) · " + session.state.label).lineLimit(1)
                                Spacer()
                                Text(TodayDashboardData.tokens(session.todayTokens)).monospacedDigit()
                            }.font(.system(size: DashboardFont.footnote))
                        }
                    }
                }.frame(height: min(120, CGFloat(group.sessions.count) * 21))
            }.padding(.top, 5)
        } label: {
            HStack {
                Text(group.key.model).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 5)
                Text("\(group.sessions.count)개").monospacedDigit().foregroundStyle(.secondary)
            }.font(.system(size: 10.5))
        }
    }
}

struct PopoverUsageDetail: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    private var data: WidgetUsageSnapshot { model.concurrentUsage.widget }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if model.agentLogCollectionEnabled, !data.providers.isEmpty, !model.hasFreshConcurrentUsage() {
                    Label("최신 사용량을 확인하고 있어요", systemImage: "clock")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .dashboardCard(radius: 13)
                } else {
                    UsageOverviewCard(snapshot: model.concurrentUsage, expanded: $ui.usageExpanded)
                    let notices = model.usageNotices()
                    if !notices.isEmpty {
                        UsageNoticeLines(notices: notices, size: DashboardFont.caption).dashboardCard(radius: 13)
                    }
                    ForEach(data.providers.filter { $0.state != .unsupported }) { provider in
                        ProviderSessionsCard(provider: provider, groups: model.usageSessionGroups[provider.name] ?? [])
                    }
                }
            }.padding(.horizontal, 16).padding(.bottom, 12)
        }
    }
}

struct ConcurrentUsageView: View {
    var snapshot: ConcurrentUsageSnapshot
    var appPresence: [String: Bool] = [:]
    var bridgeStatus: String
    var refresh: () -> Void
    private var data: WidgetUsageSnapshot { snapshot.widget }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("AI 사용 현황").font(.system(size: 25, weight: .semibold))
                    Text(data.isSample ? "검증용 예시 · 실제 사용량이 아니에요" : "Codex · Claude Code의 관측 가능한 로컬 기록")
                        .font(.system(size: 12)).foregroundStyle(data.isSample ? Brand.caution : .secondary)
                }
                Spacer()
                Button(action: refresh) { Label("새로고침", systemImage: "arrow.clockwise") }
            }
            if data.providers.isEmpty {
                Label("로컬 집계를 준비하고 있어요. 잠시 후 새로고침해 주세요.", systemImage: "hourglass")
                    .font(.callout).foregroundStyle(.secondary)
            }
            UsageNoticeLines(notices: UsageNotices.lines(warningAgents: snapshot.formatWarningAgents,
                                                         rateLimits: snapshot.codexRateLimits),
                             size: DashboardFont.caption)
            Text("수집 범위: 이 Mac의 로컬 세션 기록만 세요. 웹(claude.ai·chatgpt.com)이나 클라우드 작업에서 쓴 사용량은 포함하지 않아요.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(KoreanTokenText.short(data.today)).font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                VStack(alignment: .leading) {
                    Text("오늘 관측 토큰 합계").font(.headline)
                    Text(data.comparison).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(data.timeZoneID).font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(data.providers.filter { $0.state != .unsupported }) { provider in providerSection(provider) }
                    let unsupported = data.providers.filter { $0.state == .unsupported }.map(\.name)
                    if !unsupported.isEmpty {
                        Text("수집 미지원: " + unsupported.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(alignment: .top, spacing: 22) {
                        ranks("오늘 모델 순위", data.models)
                        ranks("7일 프로젝트 순위", data.projects)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("사용량 반영 \(data.generatedAt.formatted(date: .abbreviated, time: .standard)) · \(data.health)")
                Text("— 확인 가능한 집계 없음 · 0은 기록된 사용량 0 · 앱이 켜져 있다고 작업하거나 사용한 것은 아니에요.")
                Text("요청별 기록이 있는 하위 작업은 중복 없이 포함해요. 예전 형식의 하위 작업 기록은 사용량을 나눌 수 없어 빠질 수 있어요.")
                Text("위젯: \(bridgeStatus) · 갱신 시점은 macOS가 정해요.")
            }.font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
        }.padding(24).frame(minWidth: 720, idealWidth: 780, minHeight: 640, idealHeight: 760)
            .background(Color(nsColor: .windowBackgroundColor))
    }
    private func providerSection(_ provider: UsageProvider) -> some View {
        let sessions = snapshot.sessions.filter { $0.agent == provider.name }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(provider.name == "Codex" ? "Codex · 로컬 기록" : provider.name).font(.system(size: 15, weight: .semibold))
                Text(provider.statusLabel).font(.caption).foregroundStyle(provider.state == .ready ? Brand.positive : .secondary)
                Spacer()
                Text(appPresence[provider.name].map { $0 ? "데스크톱 앱 실행 중" : "데스크톱 앱 미실행" } ?? "앱/CLI 실행 여부 미확인")
                    .font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                Text(KoreanTokenText.short(data.agents.first { $0.name == provider.name }?.tokens)).monospacedDigit()
            }
            if sessions.isEmpty { Text("관측된 세션 없음").font(.caption).foregroundStyle(.secondary) }
            ForEach(sessions) { session in
                HStack(alignment: .top, spacing: 12) {
                    Circle().fill(session.state == .working ? Brand.positiveDot : session.state == .waiting ? Brand.caution : .secondary)
                        .frame(width: 6, height: 6).padding(.top, 5)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.project).lineLimit(1)
                        Text("\(session.model) · 세션 \(session.id.prefix(8))").font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary).lineLimit(1)
                        if session.agent == "Codex" { Text(session.origin.label).font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(session.state.label).font(.system(size: 11))
                        if let last = session.lastEvent { Text(last, style: .relative).font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary) }
                    }.frame(width: 100, alignment: .trailing)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("오늘 \(KoreanTokenText.short(session.todayTokens))")
                        Text("기록 합계 \(KoreanTokenText.short(session.totalTokens))").foregroundStyle(.secondary)
                    }.font(.system(size: DashboardFont.footnote)).monospacedDigit().frame(width: 100, alignment: .trailing)
                }.padding(.vertical, 3)
            }
        }.padding(14).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
    }
    private func ranks(_ title: String, _ values: [UsageRank]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if values.isEmpty { Text("기록 없음").foregroundStyle(.secondary) }
            ForEach(values) { rank in
                HStack { Text(rank.name).lineLimit(1); Spacer(); Text(KoreanTokenText.short(rank.tokens)).monospacedDigit() }
            }
        }.font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
final class UsageWindowController {
    private var window: NSWindow?
    func show<V: View>(_ view: V, title: String) {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title; window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("contextos-usage-detail")
        window.contentViewController = NSHostingController(rootView: view)
        window.minSize = NSSize(width: 720, height: 640)
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }
}
