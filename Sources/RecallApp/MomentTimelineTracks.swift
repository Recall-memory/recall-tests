import SwiftUI

extension TimelineTrack {
    var color: Color {
        switch self {
        case .screen: .blue
        case .microphone: .indigo
        case .system: .teal
        }
    }

    func color(on glass: GlassLook?) -> Color {
        guard let glass else { return color }
        return GlassLook.color(ink(isDark: glass.isDark))
    }

    func ink(isDark: Bool) -> UInt32 {
        switch self {
        case .screen: isDark ? 0xbfdcff : 0x0f4a9c
        case .microphone: isDark ? 0xe2c8ff : 0x5b2fb0
        case .system: isDark ? 0xa4f5e4 : 0x0b5f66
        }
    }
}

enum TimelineClock {
    static func elapsed(_ seconds: TimeInterval) -> String {
        let whole = Int(max(0, seconds).rounded(.down))
        return "\(whole / 60):" + String(whole % 60 + 100).dropFirst()
    }

    static func skipped(_ seconds: TimeInterval) -> String {
        let whole = Int(max(0, seconds).rounded())
        if whole < 60 { return "\(whole)s" }
        if whole < 3_600 { return "\(whole / 60)m" }
        if whole < 86_400 { return "\(whole / 3_600)h" }
        return "\(whole / 86_400)d"
    }
}

@MainActor
struct MomentTimelineTracks: View {
    @Environment(\.glass) private var glass
    let evidence: TimelineEvidence
    let offset: TimeInterval
    let silent: Set<TimelineSource>
    let seek: @MainActor (TimeInterval) -> Void
    let step: @MainActor (TimeInterval) -> Void

    @State private var zoom = TimelineZoom.fit
    @State private var width: CGFloat = 0
    @State private var held = false
    @State private var missed = false
    @State private var scrubbed: TimeInterval?
    @State private var hovered: CGFloat?

    private static let lane: CGFloat = 14
    private static let spacing: CGFloat = 3
    private static let ruler: CGFloat = 18

    private static var height: CGFloat {
        ruler + lane * CGFloat(TimelineTrack.allCases.count)
            + spacing * CGFloat(TimelineTrack.allCases.count)
    }

    private static func top(_ track: TimelineTrack) -> CGFloat {
        ruler + spacing + CGFloat(track.rawValue) * (lane + spacing)
    }

    var summary: String {
        guard let place = evidence.selection.place(at: offset) else { return "" }
        let stretch = evidence.selection.stretches[place.stretch]
        let length = TimelineClock.elapsed(evidence.selection.length)
        var parts = [
            "\(TimelineClock.elapsed(offset)) of \(length)",
            place.time.formatted(date: .omitted, time: .standard),
        ]
        let speaking = stretch.periods.filter {
            $0.source.track != .screen && $0.contains(place.time)
        }
        parts += speaking.map {
            silent.contains($0.source)
                ? "\($0.source.track.name) audio can’t be played" : $0.source.track.name
        }
        if evidence.frame(at: place) == nil { parts.append("no saved frame") }
        return parts.joined(separator: ", ")
    }

    private var viewport: TimelineViewport {
        TimelineViewport(selection: evidence.selection, width: width, zoom: zoom)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: Self.spacing) {
                    ForEach(TimelineTrack.allCases, id: \.self) { track in
                        Label(track.name, systemImage: track.symbol)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(glass.quiet)
                            .lineLimit(1)
                            .frame(height: Self.lane)
                    }
                }
                .padding(.top, Self.ruler + Self.spacing)
                .accessibilityHidden(true)
                zoomControls
            }
            .frame(width: 96, alignment: .leading)
            GeometryReader { proxy in
                let viewport = TimelineViewport(
                    selection: evidence.selection,
                    width: proxy.size.width,
                    zoom: zoom
                )
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in draw(in: &context, viewport: viewport) }
                        .clipped()
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary)
                        .frame(width: 2, height: Self.height - Self.ruler)
                        .offset(x: viewport.x(offset: offset) - 1, y: Self.ruler)
                        .opacity(viewport.shows(offset) ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .overlay(
                    TimelineZoomSurface(zoomed: viewport.zoomed, hover: { hovered = $0 }) {
                        apply($0, width: proxy.size.width)
                    }
                )
                .overlay(alignment: .topLeading) {
                    if let hovered, let text = Self.pointed(in: evidence, viewport, at: hovered) {
                        pointer(text, at: hovered, width: proxy.size.width)
                    }
                }
            }
            .frame(height: Self.height)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                width = $0
            }
            .onChange(of: offset) { old, new in
                guard new != scrubbed else { return }
                scrubbed = nil
                if held {
                    missed = true
                } else if missed {
                    missed = false
                    if !viewport.shows(new) { zoom = viewport.revealing(new) }
                } else if let followed = viewport.following(from: old, to: new) {
                    zoom = followed
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Playhead")
            .accessibilityValue(summary)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: step(1)
                case .decrement: step(-1)
                @unknown default: break
                }
            }
            .accessibilityAction(named: "Zoom in") { apply(.zoom(TimelineViewport.step, at: nil)) }
            .accessibilityAction(named: "Zoom out") {
                apply(.zoom(1 / TimelineViewport.step, at: nil))
            }
            .accessibilityAction(named: "Fit timeline") { apply(.fit) }
            .accessibilityIdentifier("recall.search.timeline.playhead")
        }
    }

    static func pointed(
        in evidence: TimelineEvidence,
        _ viewport: TimelineViewport,
        at x: CGFloat
    ) -> String? {
        guard let place = evidence.selection.place(at: viewport.offset(x: x)) else { return nil }
        let time = place.time.formatted(date: .omitted, time: .standard)
        let screen = evidence.selection.stretches[place.stretch].periods.last {
            $0.source.track == .screen && $0.start <= place.time && place.time <= $0.end
        }
        guard let screen, let app = Self.app(screen) else { return time }
        return "\(time) · \(app)"
    }

    private static func app(_ period: TimelinePeriod) -> String? {
        guard case .screen(let moment) = period.item.source, !moment.appName.isEmpty else {
            return nil
        }
        let name = moment.appName
        return name.count > 40 ? name.prefix(39) + "…" : name
    }

    private func pointer(_ text: String, at x: CGFloat, width: CGFloat) -> some View {
        let half = min(CGFloat(text.count) * 3.4 + 8, width / 2)
        return Color.clear
            .frame(width: 1, height: Self.ruler)
            .overlay {
                Text(text)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .frame(height: Self.ruler - 2)
                    .background(.primary, in: RoundedRectangle(cornerRadius: 5))
            }
            .offset(x: min(max(x, half), max(half, width - half)))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var zoomControls: some View {
        let shown = viewport
        return HStack(spacing: Self.spacing) {
            zoomButton("minus", "Zoom out", "out", enabled: shown.zoomed) {
                apply(.zoom(1 / TimelineViewport.step, at: nil))
            }
            zoomButton("plus", "Zoom in", "in", enabled: shown.canZoomIn) {
                apply(.zoom(TimelineViewport.step, at: nil))
            }
            if shown.zoomed {
                Button {
                    apply(.fit)
                } label: {
                    Text(Self.factor(shown.zoom.scale))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 34)
                        .frame(height: Self.ruler)
                        .background(.primary.opacity(0.08), in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(glass.quiet)
                .help("Fit the whole selection")
                .accessibilityLabel("Fit timeline")
                .accessibilityValue(Self.factor(shown.zoom.scale))
                .accessibilityIdentifier("recall.search.timeline.zoom.fit")
            }
        }
        .frame(height: Self.ruler)
    }

    private func zoomButton(
        _ symbol: String,
        _ title: String,
        _ name: String,
        enabled: Bool,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .frame(width: Self.ruler, height: Self.ruler)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(glass.quiet)
        .disabled(!enabled)
        .help("\(title) (\(name == "in" ? "+" : "−"))")
        .accessibilityLabel(title)
        .accessibilityIdentifier("recall.search.timeline.zoom.\(name)")
    }

    static func factor(_ scale: CGFloat) -> String {
        scale < 10 ? String(format: "%.1f×", scale) : "\(Int(scale.rounded()))×"
    }

    private func apply(_ gesture: TimelineZoomGesture, width: CGFloat? = nil) {
        let viewport = TimelineViewport(
            selection: evidence.selection,
            width: width ?? self.width,
            zoom: zoom
        )
        switch gesture {
        case .hold(let down):
            held = down
        case .scrub(let x):
            scrub(to: viewport.offset(x: x))
        case .edge(_, let x):
            let moved = viewport.applying(gesture, playhead: offset)
            guard moved != viewport.zoom else { return }
            zoom = moved
            scrub(
                to: TimelineViewport(
                    selection: evidence.selection,
                    width: viewport.width,
                    zoom: moved
                )
                .offset(x: x)
            )
        default:
            zoom = viewport.applying(gesture, playhead: offset)
        }
    }

    private func scrub(to target: TimeInterval) {
        scrubbed = target
        seek(target)
    }

    static func isPatterned(
        _ source: TimelineSource,
        hasPictures: Bool,
        silent: Set<TimelineSource>
    ) -> Bool {
        source.track == .screen ? !hasPictures : silent.contains(source)
    }

    private func draw(in context: inout GraphicsContext, viewport: TimelineViewport) {
        let layout = viewport.content
        let shift = viewport.shift
        let visible = -8...viewport.width + 8
        for tick in viewport.ticks(fitted: true) {
            context.fill(
                Path(CGRect(x: tick.x, y: Self.ruler - 3, width: 1, height: 3)),
                with: .color(.primary.opacity(0.35))
            )
            let label = context.resolve(
                Text(
                    tick.time,
                    format: tick.seconds
                        ? .dateTime.hour().minute().second() : .dateTime.hour().minute()
                )
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(glass.quiet)
            )
            let size = label.measure(in: CGSize(width: 200, height: Self.ruler))
            guard tick.x + 6 + size.width <= tick.end else { continue }
            context.draw(label, at: CGPoint(x: tick.x + 6, y: Self.ruler / 2 - 1), anchor: .leading)
        }
        for (index, stretch) in evidence.selection.stretches.enumerated() {
            let origin = layout.origin(of: index) - shift
            let width = CGFloat(stretch.length) * layout.scale
            if let skipped = evidence.selection.skipped(before: index),
                origin >= visible.lowerBound, origin - layout.gap <= visible.upperBound
            {
                gap(
                    skipped,
                    endingAt: origin,
                    width: layout.gap,
                    viewportWidth: viewport.width,
                    in: &context
                )
            }
            guard origin + width >= visible.lowerBound, origin <= visible.upperBound else {
                continue
            }
            let frames = evidence.frames[index]
            let left = max(origin, visible.lowerBound)
            let lane = min(origin + width, visible.upperBound) - left
            for track in TimelineTrack.allCases {
                let rect = CGRect(x: left, y: Self.top(track), width: lane, height: Self.lane)
                let path = Path(roundedRect: rect, cornerRadius: 3)
                if track == .screen, frames.isEmpty {
                    hatch(rect, from: origin, color: .primary.opacity(0.28), in: &context)
                    context.stroke(
                        path,
                        with: .color(.primary.opacity(0.3)),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                    )
                } else {
                    let spoken = track == .screen && evidence.spoken[index] != nil
                    let lit = glass?.selection(marked: false) ?? track.color.opacity(0.22)
                    let tint = spoken ? lit : .primary.opacity(0.06)
                    context.fill(path, with: .color(tint))
                }
            }
            for frame in frames {
                let span = layout.span(
                    from: frame.record.capturedAt,
                    to: frame.record.capturedAt,
                    in: index
                )
                let x = min(span.lowerBound - shift, origin + width - 1)
                guard visible.contains(x) else { continue }
                let tick = CGRect(x: x, y: Self.top(.screen) + Self.lane - 2, width: 1, height: 2)
                context.fill(
                    Path(tick),
                    with: .color(TimelineTrack.screen.color(on: glass).opacity(0.7))
                )
            }
            let unpictured = Self.unpictured(in: evidence, index)
            for period in stretch.periods {
                let track = period.source.track
                let color = track.color(on: glass)
                let span = layout.span(from: period.start, to: period.end, in: index)
                let lower = span.lowerBound - shift
                let upper = max(lower + 3, span.upperBound - shift)
                guard upper >= visible.lowerBound, lower <= visible.upperBound else { continue }
                let from = max(lower, visible.lowerBound)
                let rect = CGRect(
                    x: from,
                    y: Self.top(track),
                    width: min(upper, visible.upperBound) - from,
                    height: Self.lane
                )
                let path = Path(roundedRect: rect, cornerRadius: 3)
                if Self.isPatterned(
                    period.source,
                    hasPictures: !unpictured.contains(period.source),
                    silent: silent
                ) {
                    let anchor = track == .screen ? origin : lower
                    hatch(rect, from: anchor, color: color.opacity(0.6), in: &context)
                    context.stroke(
                        path,
                        with: .color(color),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                    )
                } else if track == .screen {
                    let fill = glass?.selection(marked: false) ?? color.opacity(0.26)
                    context.fill(path, with: .color(fill))
                    let edge = CGRect(x: from, y: rect.minY, width: 3, height: rect.height)
                    if from == lower {
                        context.fill(
                            Path(roundedRect: edge, cornerRadius: 1.5),
                            with: .color(color)
                        )
                    }
                    name(period, in: rect, context: &context)
                } else {
                    context.fill(path, with: .color(color.opacity(0.85)))
                }
            }
        }
    }

    private func name(
        _ period: TimelinePeriod,
        in rect: CGRect,
        context: inout GraphicsContext
    ) {
        guard rect.width >= 28, let app = Self.app(period) else { return }
        let label = context.resolve(
            Text(app).font(.system(size: 9.5, weight: .medium)).foregroundStyle(glass.words)
        )
        let size = label.measure(in: CGSize(width: 400, height: rect.height))
        let start = max(rect.minX, 0) + 6
        guard start + size.width + 4 <= rect.maxX else { return }
        context.draw(label, at: CGPoint(x: start, y: rect.midY - 1), anchor: .leading)
    }

    private func gap(
        _ skipped: TimeInterval,
        endingAt x: CGFloat,
        width: CGFloat,
        viewportWidth: CGFloat,
        in context: inout GraphicsContext
    ) {
        let inset = min(2, width / 4)
        let rect = CGRect(
            x: x - width + inset,
            y: Self.ruler + Self.spacing,
            width: width - inset * 2,
            height: Self.height - Self.ruler - Self.spacing
        )
        hatch(rect, color: .primary.opacity(0.16), in: &context)
        guard width >= TimelineLayout.gapWidth, x >= width, x <= viewportWidth else { return }
        context.draw(
            Text(TimelineClock.skipped(skipped))
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(glass.quiet),
            at: CGPoint(x: rect.midX, y: Self.ruler / 2)
        )
    }

    nonisolated static func unpictured(
        in evidence: TimelineEvidence,
        _ index: Int
    ) -> Set<TimelineSource> {
        let pictured = Set(evidence.frames[index].map(\.momentID))
        return Set(
            evidence.selection.stretches[index].periods.map(\.source).filter {
                guard case .screen(let id) = $0 else { return false }
                return !pictured.contains(id)
            }
        )
    }

    private func hatch(
        _ rect: CGRect,
        from anchor: CGFloat? = nil,
        color: Color,
        in context: inout GraphicsContext
    ) {
        var clipped = context
        clipped.clip(to: Path(roundedRect: rect, cornerRadius: 3))
        var lines = Path()
        let start = anchor ?? rect.minX
        var x = start + ((rect.minX - start) / 5).rounded(.down) * 5 - rect.height
        while x < rect.maxX {
            lines.move(to: CGPoint(x: x, y: rect.maxY))
            lines.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += 5
        }
        clipped.stroke(lines, with: .color(color), lineWidth: 1)
    }
}
