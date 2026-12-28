import AppKit
import SwiftUI

enum WindowTheme: String, CaseIterable, Sendable {
    case clear, prism, opal, deepWater, ember, sky, sunrise, meadow, goldenHour, dusk, night

    static let key = "windowTheme"
    static let leftOut: Set<WindowTheme> = []
    static let offered = allCases.filter { !leftOut.contains($0) }
    static let words = offered.dropFirst().map(\.name).joined(separator: " ")

    var name: String {
        switch self {
        case .clear: "Clear"
        case .prism: "Prism"
        case .opal: "Opal"
        case .deepWater: "Deep water"
        case .ember: "Ember"
        case .sky: "Sky"
        case .sunrise: "Sunrise"
        case .meadow: "Meadow"
        case .goldenHour: "Golden hour"
        case .dusk: "Dusk"
        case .night: "Night"
        }
    }

    var look: GlassLook? {
        switch self {
        case .clear: nil
        case .prism:
            GlassLook(
                isDark: true,
                colors: [0x08090d, 0x0d1018, 0x141826, 0x1c2236],
                warp: 1.5,
                streaks: 0.1,
                rainbow: -1,
                accent: 0xdce9ff,
                control: 0x5b95f0,
                button: 0x3d5fc4
            )
        case .opal:
            GlassLook(
                isDark: false,
                colors: [0xf3f2f6, 0xfbe9f4, 0xe6ecff, 0xfff4de],
                warp: 1.3,
                rainbow: 0.75,
                accent: 0x3a45a8
            )
        case .deepWater:
            GlassLook(
                isDark: true,
                colors: [0x0a3f9a, 0x062765, 0x1d78d8, 0xa8dcff],
                calm: (0x0f56b0, 0x2070c4),
                warp: 1.9,
                streaks: 0.85,
                accent: 0xdcf0ff,
                control: 0x5aa6f5,
                button: 0x0a2c6e
            )
        case .ember:
            GlassLook(
                isDark: true,
                colors: [0x3a0f1c, 0x7a1d1f, 0xd9522a, 0xffb45c],
                calm: (0xa82c1a, 0xc04a12),
                warp: 1.7,
                streaks: 0.45,
                accent: 0xffeadb,
                control: 0xe8853a,
                button: 0x5a0f1e
            )
        case .sky:
            GlassLook(
                isDark: false,
                colors: [0xa9d3f4, 0xeef3f4, 0x8fe0e6, 0x86b5f5],
                warp: 0.9,
                accent: 0x0f4a8c
            )
        case .sunrise:
            GlassLook(
                isDark: false,
                colors: [0xfbd0c6, 0xd3e3f6, 0xffd9a8, 0xf9a39a],
                warp: 0.9,
                accent: 0x8c2f22
            )
        case .meadow:
            GlassLook(
                isDark: false,
                colors: [0xc3e9c8, 0xf1f5da, 0x95e0d0, 0x93d190],
                warp: 0.9,
                accent: 0x0e5238
            )
        case .goldenHour:
            GlassLook(
                isDark: false,
                colors: [0xfbd996, 0xfff1cc, 0xf9b98e, 0xf2b854],
                warp: 1,
                streaks: 0.12,
                accent: 0x6e3f06
            )
        case .dusk:
            GlassLook(
                isDark: true,
                colors: [0x402f68, 0x333a7e, 0x6d3f86, 0xc4626f],
                calm: (0x6d3f86, 0xa04668),
                warp: 1,
                streaks: 0.1,
                accent: 0xffe3f0,
                control: 0xd878b0,
                button: 0x34205c
            )
        case .night:
            GlassLook(
                isDark: true,
                colors: [0x0a1532, 0x0c1d48, 0x14566b, 0x2a4f9e],
                warp: 1.1,
                streaks: 0.15,
                accent: 0xd8eaff,
                control: 0x5a9ad8,
                button: 0x1f5f8f
            )
        }
    }

    @MainActor var appearance: NSAppearance? {
        look.flatMap { NSAppearance(named: $0.isDark ? .darkAqua : .aqua) }
    }
}

struct GlassLook: Equatable, Sendable {
    static let leastContrast = 4.6
    static let layer = 0.08

    let isDark: Bool
    let colors: [UInt32]
    let calm: [UInt32]
    let warp: Float
    let streaks: Float
    let rainbow: Float
    let accent: UInt32
    let control: UInt32
    let button: UInt32

    init(
        isDark: Bool,
        colors: [UInt32],
        calm: (UInt32, UInt32)? = nil,
        warp: Float,
        streaks: Float = 0,
        rainbow: Float = 0,
        accent: UInt32,
        control: UInt32? = nil,
        button: UInt32? = nil
    ) {
        self.isDark = isDark
        self.colors = colors
        self.calm = calm.map { [$0.0, $0.1] } ?? Array(colors.suffix(2))
        self.warp = warp
        self.streaks = streaks
        self.rainbow = rainbow
        self.accent = accent
        self.control = control ?? accent
        self.button = button ?? accent
    }

    var text: UInt32 { isDark ? 0xf7f9fc : 0x14202f }
    var smallText: UInt32 { isDark ? 0xe2e8f2 : 0x33415a }
    var warning: UInt32 { isDark ? 0xffe6c7 : 0x7a3a00 }
    var recording: UInt32 { isDark ? 0xffe0da : 0x8f2318 }
    var plain: UInt32 { colors[isDark ? 1 : 0] }

    var limit: Double {
        let quietest = [smallText, accent, warning, recording].map(Self.luminance)
        if isDark {
            let most = ((quietest.min() ?? 1) + 0.05) / Self.leastContrast - 0.05
            return Self.linear((Self.encoded(most) - Self.layer) / (1 - Self.layer))
        }
        let least = ((quietest.max() ?? 0) + 0.05) * Self.leastContrast - 0.05
        return Self.linear(Self.encoded(least) / (1 - Self.layer))
    }

    func selection(marked: Bool) -> Color {
        isDark ? .black.opacity(marked ? 0.4 : 0.26) : .white.opacity(marked ? 0.75 : 0.5)
    }

    static func parts(_ color: UInt32) -> SIMD3<Double> {
        SIMD3(Double(color >> 16 & 0xff), Double(color >> 8 & 0xff), Double(color & 0xff)) / 255
    }

    static func linear(_ part: Double) -> Double {
        part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
    }

    static func encoded(_ part: Double) -> Double {
        part <= 0.0031308 ? part * 12.92 : 1.055 * pow(part, 1 / 2.4) - 0.055
    }

    static func luminance(_ color: UInt32) -> Double {
        let part = parts(color)
        return 0.2126 * linear(part.x) + 0.7152 * linear(part.y) + 0.0722 * linear(part.z)
    }

    static func color(_ color: UInt32) -> Color {
        let part = parts(color)
        return Color(.sRGB, red: part.x, green: part.y, blue: part.z)
    }
}

extension EnvironmentValues {
    @Entry var glass: GlassLook?
    @Entry var glassIsCalm = false
    @Entry var calmGlass: Bool?
}

extension GlassLook? {
    var accent: Color { map { GlassLook.color($0.accent) } ?? RecallPalette.accent }
    var control: Color { map { GlassLook.color($0.control) } ?? RecallPalette.button }
    var words: AnyShapeStyle {
        map { AnyShapeStyle(GlassLook.color($0.text)) } ?? AnyShapeStyle(.primary)
    }
    var quiet: AnyShapeStyle {
        map { AnyShapeStyle(GlassLook.color($0.smallText)) } ?? AnyShapeStyle(.secondary)
    }
    var button: Color { map { GlassLook.color($0.button) } ?? RecallPalette.button }

    func marking(_ text: AttributedString) -> AttributedString {
        guard let self else { return text }
        var text = text
        for run in text.runs {
            guard run.backgroundColor != nil else {
                if run.foregroundColor != nil {
                    text[run.range].foregroundColor = GlassLook.color(self.smallText)
                }
                continue
            }
            text[run.range].backgroundColor = Color(.sRGB, red: 1, green: 0.84, blue: 0.3)
            text[run.range].foregroundColor = Color(.sRGB, red: 0.1, green: 0.08, blue: 0)
        }
        return text
    }
}

struct ThemeFill: ShapeStyle {
    let plain: Double

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.glass?.selection(marked: false) ?? RecallPalette.selection.opacity(plain)
    }
}

struct ThemedText: View {
    let text: AttributedString
    @Environment(\.glass) private var glass

    var body: some View { Text(glass.marking(text)) }
}

struct ThemeInk: ShapeStyle {
    enum Role { case accent, text, secondary, warning, warningText, recording, good }

    let role: Role

    func resolve(in environment: EnvironmentValues) -> Color {
        guard let glass = environment.glass else {
            return switch role {
            case .accent: RecallPalette.accent
            case .warning, .warningText: .orange
            case .recording: RecallPalette.recording
            case .text: .primary
            case .secondary: .secondary
            case .good: .green
            }
        }
        return switch role {
        case .accent: GlassLook.color(glass.accent)
        case .warning, .warningText: GlassLook.color(glass.warning)
        case .recording: GlassLook.color(glass.recording)
        case .text: GlassLook.color(glass.text)
        case .secondary, .good: GlassLook.color(glass.smallText)
        }
    }
}

struct ThemeText: ViewModifier {
    let look: GlassLook?

    func body(content: Content) -> some View {
        if let look {
            content
                .foregroundStyle(
                    GlassLook.color(look.text),
                    GlassLook.color(look.smallText),
                    GlassLook.color(look.text).opacity(0.2)
                )
                .tint(GlassLook.color(look.control))
                .buttonStyle(ThemeButtonStyle(kind: .plain))
                .environment(\.glass, look)
                .environment(\.colorScheme, look.isDark ? .dark : .light)
        } else {
            content
        }
    }
}

struct ThemeWords: ViewModifier {
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View { content.modifier(ThemeText(look: glass)) }
}

struct ThemePane: View {
    @Environment(\.glass) private var glass

    var body: some View {
        if glass == nil { Color(nsColor: .windowBackgroundColor) }
    }
}

struct ThemedWindow: ViewModifier {
    let theme: WindowTheme
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.calmGlass) private var wanted
    @State private var isStrong = Self.wantsContrast

    func body(content: Content) -> some View {
        let look = theme.look
        let isSolid = wanted ?? solid
        let isCalm = wanted ?? (solid || isStrong || contrast == .increased)
        let edge: Double = look == nil ? 0.16 : isCalm ? 0.4 : 0
        content
            .tint(look.map { GlassLook.color($0.control) })
            .environment(\.glass, look)
            .environment(\.glassIsCalm, isCalm)
            .transformEnvironment(\.colorScheme) { scheme in
                if let look { scheme = look.isDark ? .dark : .light }
            }
            .background {
                if let look {
                    ThemeGlass(look: look, isCalm: isCalm)
                } else if isSolid {
                    Color(nsColor: .windowBackgroundColor)
                } else {
                    Rectangle().fill(.regularMaterial)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(edge)).allowsHitTesting(false) }
            .onReceive(Self.changes) { _ in isStrong = Self.wantsContrast }
    }

    private static var wantsContrast: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private static let changes = NSWorkspace.shared.notificationCenter
        .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
        .receive(on: RunLoop.main)

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: PanelMetrics.corner, style: .continuous)
    }
}

struct ThemeSidebarText: ViewModifier {
    @Environment(\.glass) private var glass
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        if let glass {
            content.foregroundStyle(
                prominence == .increased
                    ? Color(nsColor: .alternateSelectedControlTextColor)
                    : GlassLook.color(glass.text)
            )
        } else {
            content
        }
    }
}

struct ThemeSidebarSpace: ViewModifier {
    let isShort: Bool
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        content.padding(.bottom, isShort ? glass == nil ? 0 : CGFloat(GlassPainter.bright) : -8)
    }
}

struct ThemeRimSpace: ViewModifier {
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        content.padding(.bottom, glass == nil ? 0 : CGFloat(GlassPainter.bright))
    }
}

struct ThemeButton: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { environment.glass.button }
}

struct ThemeProminent: ViewModifier {
    var isRound = false
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        if glass != nil {
            content.buttonStyle(ThemeButtonStyle(kind: isRound ? .round : .main))
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}

private struct ThemeButtonStyle: ButtonStyle {
    enum Kind { case plain, main, round }

    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        ThemeButtonFace(
            kind: kind,
            isPressed: configuration.isPressed,
            isDestructive: configuration.role == .destructive
        ) {
            configuration.label
        }
    }
}

private struct ThemeButtonFace<Label: View>: View {
    let kind: ThemeButtonStyle.Kind
    let isPressed: Bool
    let isDestructive: Bool
    @ViewBuilder let label: Label
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.controlSize) private var size

    var body: some View {
        let isRound = kind == .round
        let shape = isRound ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 6))
        let isSmall = size == .small || size == .mini
        let isFilled = isEnabled && kind != .plain
        let role: ThemeInk.Role =
            !isEnabled ? .secondary : isDestructive ? .recording : .text
        let ink = isFilled ? AnyShapeStyle(.white) : AnyShapeStyle(ThemeInk(role: role))
        label
            .font(isSmall ? .subheadline : nil)
            .foregroundStyle(ink)
            .padding(.horizontal, isRound ? 3 : isSmall ? 8 : 10)
            .padding(.vertical, isRound ? 3 : isSmall ? 1 : 3)
            .background {
                if isEnabled {
                    let fill =
                        isFilled
                        ? AnyShapeStyle(ThemeButton()) : AnyShapeStyle(ThemeFill(plain: 0.1))
                    shape.fill(fill)
                    if isPressed {
                        shape.fill(isFilled ? AnyShapeStyle(.black.opacity(0.25)) : fill)
                    }
                }
            }
            .overlay { shape.stroke(ink, lineWidth: 1).opacity(isEnabled ? 0.35 : 0.2) }
            .overlay {
                if isFocused {
                    shape.stroke(ThemeInk(role: .accent), lineWidth: 2).padding(-3)
                }
            }
            .contentShape(shape)
    }
}

struct ThemeControl: ViewModifier {
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        if let glass {
            content.tint(GlassLook.color(glass.text)).buttonStyle(.automatic)
        } else {
            content
        }
    }
}

struct ThemeField: View {
    let title: String
    @Binding var text: String
    let isFocused: Bool
    @State private var isComposing = false

    var body: some View {
        TextField(title, text: $text, prompt: Text(verbatim: ""))
            .background(alignment: .leading) {
                if text.isEmpty, !isComposing {
                    Text(title)
                        .foregroundStyle(.quiet)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onReceive(Self.edits) { note in
                guard isFocused, let editor = note.object as? NSTextView, editor.isFieldEditor
                else { return }
                let isMarked = editor.hasMarkedText() && !editor.string.isEmpty
                if isComposing != isMarked { isComposing = isMarked }
            }
            .onChange(of: isFocused) { if !isFocused { isComposing = false } }
    }

    private static let edits = NotificationCenter.default
        .publisher(for: NSText.didChangeNotification)
        .merge(
            with: NotificationCenter.default
                .publisher(for: NSTextView.didChangeSelectionNotification)
        )
}

struct ThemeMenu: ViewModifier {
    let isOn: Bool
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        content.tint(glass.map { GlassLook.color(isOn ? $0.accent : $0.smallText) })
    }
}

struct ThemeQuiet: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle { environment.glass.quiet }
}

struct ThemeFaint: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.glass == nil ? AnyShapeStyle(.tertiary) : environment.glass.quiet
    }
}

extension ShapeStyle where Self == ThemeQuiet {
    static var quiet: ThemeQuiet { ThemeQuiet() }
}

extension ShapeStyle where Self == ThemeFaint {
    static var faint: ThemeFaint { ThemeFaint() }
}

struct ThemeLink: ViewModifier {
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        if let glass {
            content.buttonStyle(.plain).underline()
                .foregroundStyle(GlassLook.color(glass.accent))
        } else {
            content.buttonStyle(.link)
        }
    }
}
