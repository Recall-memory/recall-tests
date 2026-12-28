import RecallCore
import SwiftUI

enum OwnWindowMore {
    static let title = "Record More of Recall’s Windows"
    static let note =
        "Adds what Recall leaves out of its own windows by default. Approvals, Never Recorded, Cloud AI Apps, Remote MCP and deleted items still stay out, and so does anything Recall can tell comes from an app or site you exclude or hide now."

    private static let savedPictures: String? =
        "Pictures with no saved list of their apps, or whose list is missing or doesn’t say what was left out, as in older versions. An app or site you hide from AI apps can be visible in the background, even if you hid it before the picture was taken. So can one you excluded after it was taken, or a private window you chose to record. AI apps may get that picture through the new recording."

    private static let earlierRecordings: String? =
        "Earlier recordings of Recall itself. Each new recording has its own time limit, normally up to 7 days, so what it shows can stay after the original is gone, and longer if you open it again."

    private static let statusPage: String? =
        "The Status page, which can name apps Recall left out of the video."

    private static let hiddenPage: String? =
        "The Hidden from AI page. AI apps can then read which apps you hide from them."

    static var additions: [String] {
        [savedPictures, earlierRecordings, statusPage, hiddenPage].compactMap { $0 }
    }
}

struct OwnWindowMoreSettings: View {
    let isOn: Bool
    let isAvailable: Bool
    let choose: (Bool) -> Void

    var body: some View {
        Section {
            Toggle(
                OwnWindowMore.title,
                isOn: Binding(get: { isOn }, set: { if $0 != isOn { choose($0) } })
            )
            .disabled(!isAvailable && !isOn)
            .accessibilityIdentifier("recall.settings.ownWindows.recordMore")
        } footer: {
            VStack(alignment: .leading, spacing: PanelMetrics.tight) {
                SettingsNote(OwnWindowMore.note)
                ForEach(OwnWindowMore.additions, id: \.self) { SettingsNote("• \($0)") }
            }
        }
    }
}
