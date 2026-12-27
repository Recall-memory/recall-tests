import SwiftUI

private struct SoundAnchor: PreferenceKey {
    struct Bounds {
        let trigger: Anchor<CGRect>
        var controls: Anchor<CGRect>?
    }

    static var defaultValue: Bounds? { nil }

    static func reduce(value: inout Bounds?, nextValue: () -> Bounds?) {
        value = nextValue() ?? value
    }
}

private struct SoundTrigger: ViewModifier {
    let asking: Bool
    let action: () -> Void
    let focusChanged: (Bool) -> Void
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var reading: Bool

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .accessibilityFocused($reading)
            .anchorPreference(key: SoundAnchor.self, value: .bounds) {
                SoundAnchor.Bounds(trigger: $0)
            }
            .onChange(of: focused) { focusChanged(focused) }
            .onDisappear { focusChanged(false) }
            .onKeyPress(keys: [.return, .space], phases: [.down, .repeat]) { press in
                guard focused, !asking, press.modifiers.isEmpty else { return .ignored }
                if press.phase == .down { action() }
                return .handled
            }
            .onChange(of: asking) {
                if !asking {
                    focused = true
                    reading = true
                }
            }
    }
}

extension View {
    func soundTrigger(
        asking: Bool,
        action: @escaping () -> Void,
        focusChanged: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        modifier(SoundTrigger(asking: asking, action: action, focusChanged: focusChanged))
    }

    func soundControlGroup() -> some View {
        transformAnchorPreference(key: SoundAnchor.self, value: .bounds) { bounds, controls in
            bounds?.controls = controls
        }
    }

    func soundConfirmation(
        request: SoundRequest?,
        identifier: String,
        answer: @escaping (SoundRequest, SoundRequest.Choice) -> Void
    ) -> some View {
        self
            .disabled(request != nil)
            .accessibilityHidden(request != nil)
            .allowsHitTesting(request == nil)
            .overlayPreferenceValue(SoundAnchor.self) { anchor in
                if let request, let anchor {
                    GeometryReader { proxy in
                        let placement = SoundPlacement(
                            trigger: proxy[anchor.trigger],
                            size: proxy.size,
                            controls: anchor.controls.map { proxy[$0] }
                        )
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { answer(request, .cancel) }
                            .accessibilityHidden(true)
                            .overlay(alignment: placement.above ? .bottomLeading : .topLeading) {
                                SoundConfirmation(
                                    request: request,
                                    identifier: identifier,
                                    above: placement.above,
                                    answer: answer
                                )
                                .id(request.id)
                                .frame(width: placement.width)
                                .padding(.leading, placement.x)
                                .padding(placement.above ? .top : .bottom, 12)
                                .padding(
                                    placement.above ? .bottom : .top,
                                    placement.above ? proxy.size.height - placement.y : placement.y
                                )
                            }
                    }
                }
            }
    }
}

struct SoundPlacement {
    let above: Bool
    let width: CGFloat
    let x: CGFloat
    let y: CGFloat

    init(trigger: CGRect, size: CGSize, controls: CGRect? = nil) {
        let row = controls.map { trigger.union($0) } ?? trigger
        let gap: CGFloat = controls == nil ? 8 : 12
        above = row.midY >= size.height / 2
        let margin = min(12, size.width / 2)
        width = min(368, size.width - 2 * margin)
        x = min(max(margin, trigger.midX - 88), size.width - width - margin)
        y = above ? min(size.height - 12, row.minY - gap) : max(12, row.maxY + gap)
    }
}

struct SoundConfirmation: View {
    let request: SoundRequest
    let identifier: String
    let above: Bool
    let answer: (SoundRequest, SoundRequest.Choice) -> Void

    @FocusState private var focused: SoundRequest.Choice?
    @AccessibilityFocusState private var reading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !above { buttons }
            ViewThatFits(in: .vertical) {
                warning
                ScrollView { warning }
            }
            if above { buttons }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.14))
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier + ".ask")
        .onKeyPress(keys: [.return, .space], phases: [.down, .repeat]) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return activate(focused, phase: press.phase)
        }
        .onAppear {
            focused = .cancel
            reading = true
        }
    }

    func activate(_ choice: SoundRequest.Choice?, phase: KeyPress.Phases = .down) -> KeyPress.Result
    {
        guard phase == .down else { return .handled }
        guard let choice else { return .ignored }
        answer(request, choice)
        return .handled
    }

    private var warning: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ThemeInk(role: .warning))
                .accessibilityHidden(true)
            Text(request.plan.warning.joined(separator: "\n"))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier + ".warning")
                .accessibilitySortPriority(2)
                .accessibilityFocused($reading)
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button("Cancel") { _ = activate(.cancel) }
                .focused($focused, equals: .cancel)
                .accessibilitySortPriority(1)
                .accessibilityIdentifier(identifier + ".cancel")
            Button("Play Sound") { _ = activate(.play) }
                .modifier(ThemeProminent())
                .focused($focused, equals: .play)
                .accessibilityIdentifier(identifier + ".allow")
        }
        .controlSize(.small)
        .fixedSize()
    }
}
