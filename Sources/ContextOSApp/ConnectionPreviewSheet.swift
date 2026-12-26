import SwiftUI
import ContextOSCore

struct ConnectionPreviewSheet: View {
    let preview: ConnectionPreview
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState
    private var title: String {
        switch preview.action {
        case "disconnect": return "연결 해제"
        case "restore": return "설정 백업 복구"
        case ConnectionManager.slimAction: return "claude.ai 커넥터·안 쓴 스킬 설명 빼기 켜기"
        case ConnectionManager.slimOffAction: return "claude.ai 커넥터·안 쓴 스킬 설명 빼기 끄기"
        default: return "연결 설정"
        }
    }
    /// What applying does to the files listed below it. Slim changes the
    /// tool's own settings and restore puts a backup back: neither is "only
    /// ContextOS's entry".
    nonisolated static func explanation(action: String) -> String {
        let restart = " 적용한 뒤에는 그 도구를 다시 시작해야 반영돼요."
        switch action {
        case ConnectionManager.slimAction:
            return "아래 설정 파일에 Claude Code 자체 설정을 추가해요. 무엇을 추가하는지는 아래에 적었고, 이미 정해 둔 값은 그대로 둬요."
        case ConnectionManager.slimOffAction:
            return "이 설정을 켤 때 추가한 Claude Code 설정만 아래 파일에서 빼요. 직접 정한 값은 그대로 둬요."
        case "restore": return "아래 설정 파일을 최근 연결·해제 직전으로 되돌려요." + restart
        default: return "아래 설정 파일에서 ContextOS 항목만 바꿔요. 다른 도구의 설정은 그대로 둬요." + restart
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(preview.agent.rawValue + " · " + title).font(.headline)
            Text(Self.explanation(action: preview.action))
                .font(.subheadline).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(preview.files, id: \.self) { file in
                        // Hidden details show the file's name, not where it lives.
                        Text(ui.hidePrivateDetails ? (file as NSString).lastPathComponent : file)
                            .font(.system(.caption, design: .monospaced))
                    }
                    ForEach(preview.warnings, id: \.self) { warning in
                        Text(warning).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 180)
            Text("바꾸기 전 백업은 이 Mac에만 저장돼요. 설정에 개인 정보가 있을 수 있으니 백업을 공유하지 마세요.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("취소") { if ui.connectionPreview?.id == preview.id { ui.connectionPreview = nil } }
                    .keyboardShortcut(.cancelAction).disabled(model.connectionBusy)
                Spacer()
                if model.connectionBusy { ProgressView().controlSize(.small) }
                Button(preview.hasChanges ? "적용" : "확인") { model.applyConnectionPreview(preview, in: ui) }
                    .keyboardShortcut(.defaultAction).disabled(model.connectionBusy)
            }
        }.padding(22).frame(width: 380)
        .interactiveDismissDisabled(model.connectionBusy)
    }
}
