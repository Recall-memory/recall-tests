import SwiftUI

struct TimelineKeyHints: View {
    struct Hint: Hashable {
        let key: String
        let title: String

        init(_ key: String, _ title: String) {
            self.key = key
            self.title = title
        }
    }

    let full: [Hint]
    let short: [Hint]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(full)
            row(short)
            Color.clear.frame(width: 0, height: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.quiet)
        .accessibilityHidden(true)
    }

    private func row(_ hints: [Hint]) -> some View {
        HStack(spacing: 10) {
            ForEach(hints, id: \.self) { hint in
                HStack(spacing: 4) {
                    Text(hint.key).font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 4).frame(height: 16)
                        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    Text(hint.title)
                }
                .fixedSize()
            }
        }
    }
}
