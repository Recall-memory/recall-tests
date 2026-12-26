import AppKit
import SwiftUI

extension WindowTheme {
    static let dayKey = "windowThemeFollowsDay"
    private static let day: [(hour: Int, theme: WindowTheme)] = [
        (5, .sunrise), (9, .sky), (16, .goldenHour), (19, .dusk), (21, .night),
    ]

    static func following(
        _ date: Date,
        in calendar: Calendar = .current,
        without leftOut: Set<WindowTheme> = WindowTheme.leftOut
    ) -> WindowTheme {
        let hour = calendar.component(.hour, from: date)
        let parts = day.filter { !leftOut.contains($0.theme) }
        return (parts.last { $0.hour <= hour } ?? parts.last)?.theme ?? .clear
    }

    func shown(without leftOut: Set<WindowTheme> = WindowTheme.leftOut) -> WindowTheme {
        leftOut.contains(self) ? .clear : self
    }

    static func nextChange(after date: Date, in calendar: Calendar = .current) -> Date? {
        day.compactMap { part in
            calendar.nextDate(
                after: date,
                matching: DateComponents(hour: part.hour, minute: 0, second: 0),
                matchingPolicy: .nextTime
            )
        }.min()
    }
}

extension EnvironmentValues {
    @Entry var windowTheme = WindowTheme.clear
}

struct ThemedPanel: ViewModifier {
    @AppStorage(WindowTheme.key) private var picked = WindowTheme.clear
    @AppStorage(WindowTheme.dayKey) private var followsDay = false
    @State private var now = Date.now

    func body(content: Content) -> some View {
        let theme = followsDay ? WindowTheme.following(.now) : picked.shown()
        content
            .environment(\.windowTheme, theme)
            .modifier(ThemedWindow(theme: theme))
            .background { WindowAppearance(look: theme.appearance) }
            .task(id: followsDay ? now : nil) {
                guard followsDay else { return }
                let date = Date.now
                guard let next = WindowTheme.nextChange(after: date) else { return }
                try? await Task.sleep(for: .seconds(next.timeIntervalSince(date) + 1))
                if !Task.isCancelled { now = .now }
            }
            .onReceive(Self.clockChanges) { _ in if followsDay { now = .now } }
    }

    private static let clockChanges = NotificationCenter.default
        .publisher(for: .NSSystemClockDidChange)
        .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
        .receive(on: RunLoop.main)
}

struct WindowAppearance: NSViewRepresentable {
    let look: NSAppearance?

    func makeNSView(context: Context) -> WindowAppearanceView { WindowAppearanceView() }

    func updateNSView(_ view: WindowAppearanceView, context: Context) { view.look = look }
}

final class WindowAppearanceView: NSView {
    var look: NSAppearance? {
        didSet { if look != oldValue { window?.appearance = look } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let look { window?.appearance = look }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
