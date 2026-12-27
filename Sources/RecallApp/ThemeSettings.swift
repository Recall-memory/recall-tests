import SwiftUI

struct ThemeSettings: View {
    var mark: SettingsMark?
    @AppStorage(WindowTheme.key) private var picked = WindowTheme.clear
    @AppStorage(WindowTheme.dayKey) private var followsDay = false
    @Environment(\.windowTheme) private var shown

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 12)]

    var body: some View {
        Section {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(WindowTheme.offered, id: \.self) { theme in
                    ThemeTile(theme: theme, isOn: theme == shown) {
                        followsDay = false
                        picked = theme
                    }
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(SettingsItem.theme.title)
            .marked(.theme, mark)
        }
        Section {
            Toggle(isOn: $followsDay) {
                Text(SettingsItem.followTheDay.title).foregroundStyle(ThemeInk(role: .text))
                Text("The theme changes through the day, from Sunrise to Night.")
                    .foregroundStyle(ThemeInk(role: .secondary))
            }
            .accessibilityIdentifier("recall.settings.theme.day")
            .marked(.followTheDay, mark)
        }
    }
}

private struct ThemeTile: View {
    private static let size = CGSize(width: 416, height: 248)

    let theme: WindowTheme
    let isOn: Bool
    let pick: () -> Void
    @Environment(\.glassIsCalm) private var isCalm
    @State private var picture: CGImage?

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 5) {
                ZStack {
                    if let look = theme.look {
                        GlassLook.color(look.plain)
                        if !isCalm, let picture { Image(decorative: picture, scale: 2).resizable() }
                    } else {
                        Rectangle().fill(.regularMaterial)
                    }
                }
                .frame(height: 62)
                .clipShape(shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.2)) }
                .padding(3)
                .overlay {
                    if isOn {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(ThemeInk(role: .accent), lineWidth: 2)
                    }
                }
                Text(theme.name)
                    .font(.subheadline.weight(isOn ? .semibold : .regular))
                    .foregroundStyle(ThemeInk(role: .text))
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("recall.settings.theme.\(theme.rawValue)")
        .task {
            guard picture == nil, let look = theme.look else { return }
            picture = await GlassPainter.drawn(look, GlassFrame(size: Self.size, scale: 0.5))
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }
}
