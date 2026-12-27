import SwiftUI

struct SettingsMore: View {
    let title: String
    let entries: [MenuEntry]
    @Binding var isOpen: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                isOpen.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .imageScale(.small)
                        .foregroundStyle(.quiet)
                        .frame(width: 12)
                    Text(title)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(Self.spoken(isOpen: isOpen))
            .accessibilityIdentifier("recall.settings.more")
            if isOpen {
                ForEach(Self.lines(in: entries), id: \.self) { line in
                    Text(verbatim: line)
                        .foregroundStyle(.quiet)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    nonisolated static func spoken(isOpen: Bool) -> String { isOpen ? "Open" : "Closed" }

    nonisolated static func lines(in entries: [MenuEntry]) -> [String] {
        entries.compactMap { if case .info(let text) = $0 { text } else { nil } }
    }
}
