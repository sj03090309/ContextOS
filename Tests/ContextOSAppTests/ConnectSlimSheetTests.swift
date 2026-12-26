import Testing
import ContextOSCore
@testable import ContextOSApp

/// The connection preview says what each action really changes.
@Suite("Connection preview explanation")
struct ConnectSlimSheetTests {
    @Test func onlyTheConnectionClaimsToChangeContextOSEntriesAlone() {
        for action in ["connect", "disconnect"] {
            #expect(ConnectionPreviewSheet.explanation(action: action).contains("ContextOS 항목만"))
        }
        for action in [ConnectionManager.slimAction, ConnectionManager.slimOffAction, "restore"] {
            #expect(!ConnectionPreviewSheet.explanation(action: action).contains("ContextOS 항목만"))
        }
        #expect(ConnectionPreviewSheet.explanation(action: ConnectionManager.slimAction).contains("Claude Code 자체 설정"))
    }
}
