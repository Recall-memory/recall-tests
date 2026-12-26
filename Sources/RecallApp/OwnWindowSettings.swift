import RecallCore
import SwiftUI

struct OwnWindowSettings: View {
    let choice: OwnWindowRecording
    var mark: SettingsMark?
    let choose: (OwnWindowRecording) -> Void

    var body: some View {
        Section {
            Picker(
                OwnWindowRecording.settingsTitle,
                selection: Binding(get: { choice }, set: { if $0 != choice { choose($0) } })
            ) {
                ForEach(OwnWindowRecording.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .modifier(ThemeControl())
            .accessibilityIdentifier("recall.settings.ownWindows")
            .marked(.ownWindows, mark)
        } footer: {
            VStack(alignment: .leading, spacing: PanelMetrics.tight) {
                SettingsNote(OwnWindowRecording.settingsNote)
                DisclosureGroup("Learn more") {
                    SettingsNote(OwnWindowRecording.settingsDetails)
                }
                .font(.subheadline)
                .accessibilityIdentifier("recall.settings.ownWindows.more")
            }
        }
    }
}
