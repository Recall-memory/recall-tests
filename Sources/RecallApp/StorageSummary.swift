import SwiftUI

struct StorageSummary: View {
    let measure: @Sendable () async throws -> StorageSnapshot
    var mark: SettingsMark?
    var limitNote: String?
    var earlierNote: String?
    @State private var snapshot: StorageSnapshot?
    @State private var loading = true
    @State private var request = UUID()

    var body: some View {
        Section {
            HStack {
                Text("Database and media").fontWeight(.semibold)
                Spacer()
                if let snapshot {
                    Text(size(snapshot.total)).fontWeight(.semibold)
                }
                Button("Refresh") {
                    loading = true
                    request = UUID()
                }
                .disabled(loading)
            }
            .marked(.storageSizes, mark)
            if let snapshot {
                LabeledContent("Database and backups", value: size(snapshot.database))
                LabeledContent("Video", value: size(snapshot.video))
                LabeledContent("Audio", value: size(snapshot.audio))
                LabeledContent(
                    "Available on this disk",
                    value: snapshot.available.map(size) ?? "Unknown"
                )
                if snapshot.lowSpace {
                    Label {
                        Text(
                            "Low disk space. Screen video pauses below 5 GB free "
                                + "and resumes at 6 GB free."
                        )
                        .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(
                            ThemeInk(role: .warning)
                        )
                    }
                }
            } else if loading {
                Text("Checking storage…").foregroundStyle(.quiet)
            } else {
                Text("Couldn’t measure storage. Try refreshing.").foregroundStyle(.quiet)
            }
        } footer: {
            if limitNote != nil || earlierNote != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if let limitNote { SettingsNote(limitNote) }
                    if let earlierNote { SettingsNote(earlierNote) }
                }
            }
        }
        .task(id: request, priority: .utility) {
            let result = try? await measure()
            guard !Task.isCancelled else { return }
            snapshot = result
            loading = false
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
