import AppKit
import Combine
import RecallKit
import SwiftUI

@MainActor
final class TimelineSession {
    static let recentSeconds: TimeInterval = 30

    let items: [SearchItem]
    let canAccess: @MainActor () -> Bool
    let player: TimelinePlayerModel
    var requestSelectionFrames: (@MainActor () -> Void)?

    init(
        items: [SearchItem],
        canAccess: @escaping @MainActor () -> Bool,
        player: TimelinePlayerModel
    ) {
        self.items = items
        self.canAccess = canAccess
        self.player = player
    }

    var isRecent: Bool { items.isEmpty }
}

@MainActor
final class TimelineOpening {
    private static let lifetime: TimeInterval = 0.35
    private weak var session: TimelineSession?
    private weak var window: SearchWindow?
    private var earliest = ProcessInfo.processInfo.systemUptime
    private var pending: (deadline: ContinuousClock.Instant, released: TimeInterval?)?
    private var selectionChanges: AnyCancellable?

    init(_ session: TimelineSession, marks: SearchSelectionModel) {
        self.session = session
        selectionChanges = marks.$selection.dropFirst().sink { [weak self] _ in self?.cancel() }
    }

    func matches(_ items: [SearchItem]) -> Bool {
        session?.items == items
    }

    private func focused(in window: SearchWindow) -> Bool {
        guard let session, window.model?.visibleTimeline === session,
            window.timelineKeyWindow(window), !(window.firstResponder is NSText),
            !(window.firstResponder is NSControl), !session.player.backControlFocused,
            !session.player.expandControlFocused, !session.player.soundControlFocused,
            session.player.sound != .asking
        else { return false }
        return session.canAccess()
    }

    var shouldAdvance: Bool {
        guard let pending, ContinuousClock.now < pending.deadline, let window else { return false }
        return focused(in: window)
    }

    func cancel() {
        earliest = ProcessInfo.processInfo.systemUptime
        pending = nil
        window = nil
    }

    func release(at timestamp: TimeInterval) {
        guard timestamp >= earliest, timestamp <= ProcessInfo.processInfo.systemUptime,
            pending?.released == nil
        else { return }
        pending?.released = timestamp
    }

    func step(_ event: NSEvent, in window: SearchWindow) {
        guard event.timestamp >= earliest else { return }
        guard event.keyCode == 124, focused(in: window) else {
            cancel()
            return
        }
        guard !event.isARepeat else { return }
        let now = ContinuousClock.now
        let age = ProcessInfo.processInfo.systemUptime - event.timestamp
        guard (0..<Self.lifetime).contains(age) else { return }
        let pressed = now - .seconds(age)
        if let pending {
            guard let released = pending.released, event.timestamp >= released,
                pressed >= pending.deadline
            else { return }
        }
        guard let model = window.model, let session,
            model.marks.selection.items(in: model.marks.rows) == session.items
        else { return }
        earliest = event.timestamp
        self.window = window
        pending = (pressed + .seconds(Self.lifetime), nil)
    }
}

extension SearchPanelModel {
    func showTimeline(
        _ items: [SearchItem],
        canAccess: @escaping @MainActor () -> Bool = { true },
        player: TimelinePlayerModel = TimelinePlayerModel()
    ) {
        guard !items.isEmpty else { return }
        timeline?.player.stop()
        player.audio = { [weak self] in self?.audioCapture ?? .unknown }
        let session = TimelineSession(items: items, canAccess: canAccess, player: player)
        if !marks.selection.isEmpty { player.opening = TimelineOpening(session, marks: marks) }
        timeline = session
        timelineOpened(session)
    }

    func showMoment(
        _ item: SearchItem,
        player: TimelinePlayerModel = TimelinePlayerModel()
    ) {
        timeline?.player.stop()
        player.audio = { [weak self] in self?.audioCapture ?? .unknown }
        player.around = item
        let session = TimelineSession(items: [item], canAccess: { true }, player: player)
        timeline = session
        timelineOpened(session)
    }

    @discardableResult
    func showRecent(player: TimelinePlayerModel = TimelinePlayerModel()) -> TimelineSession? {
        guard settings == nil, search != nil else { return nil }
        openWhenReady = nil
        if let timeline, timeline.isRecent { return timeline }
        timeline?.player.stop()
        player.audio = { [weak self] in self?.audioCapture ?? .unknown }
        player.configureRecent(seconds: TimelineSession.recentSeconds)
        let session = TimelineSession(items: [], canAccess: { true }, player: player)
        timeline = session
        return session
    }

    func gate(
        _ session: TimelineSession,
        access: @escaping @MainActor () -> Bool
    ) -> @MainActor () -> Bool {
        { [weak self] in
            guard let self else { return false }
            guard self.timeline === session else { return false }
            if session.canAccess() && access() { return true }
            session.player.opening?.cancel()
            if session.isRecent {
                Task { @MainActor [weak self] in
                    guard let self, self.timeline === session else { return }
                    self.closeTimeline()
                }
            }
            return false
        }
    }

    func closeTimeline() {
        guard let timeline else { return }
        timeline.player.stop()
        self.timeline = nil
        returned = true
        focus += 1
    }

    func timelineKey(_ code: UInt16) -> Bool {
        guard let timeline else { return false }
        switch code {
        case 53:
            if timeline.player.sound == .asking {
                timeline.player.cancelSound()
            } else {
                closeTimeline()
            }
        case 48: return false
        default: timeline.player.key(code)
        }
        return true
    }
}

extension TimelinePlayerModel {
    func key(_ code: UInt16) {
        switch code {
        case 49, 40: togglePlayback()
        case 123: step(by: -1)
        case 124: step(by: 1)
        case 126: stepLine(-1)
        case 125: stepLine(1)
        case 115: seek(to: 0)
        case 119: if recent == nil { seek(to: .greatestFiniteMagnitude) } else { goLive() }
        case 3: expanded.toggle()
        case 46: toggleSound()
        case 37: goLive()
        default: break
        }
    }
}

struct TimelineWindowSize: NSViewRepresentable {
    static let expandedSize = NSSize(width: 1180, height: 780)

    let expanded: Bool

    static func frame(_ size: NSSize, around frame: NSRect, within visible: NSRect) -> NSRect {
        let width = min(size.width, max(0, visible.width - 20)).rounded(.down)
        let height = min(size.height, max(0, visible.height - 20)).rounded(.down)
        let x = min(max(frame.midX - width / 2, visible.minX + 10), visible.maxX - 10 - width)
        let y = min(max(frame.midY - height / 2, visible.minY + 10), visible.maxY - 10 - height)
        return NSRect(x: x.rounded(.down), y: y.rounded(.down), width: width, height: height)
    }

    final class Anchor: NSView {
        var visible: @MainActor (NSWindow) -> NSRect? = { $0.screen?.visibleFrame }
        private var compact: NSSize?
        var expanded = false {
            didSet { apply() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window, let visible = visible(window) else { return }
            if expanded, compact == nil {
                compact = window.frame.size
                window.setFrame(
                    TimelineWindowSize.frame(
                        TimelineWindowSize.expandedSize,
                        around: window.frame,
                        within: visible
                    ),
                    display: true
                )
            } else if !expanded, let size = compact {
                compact = nil
                window.setFrame(
                    TimelineWindowSize.frame(size, around: window.frame, within: visible),
                    display: true
                )
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        if view.expanded != expanded { view.expanded = expanded }
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.expanded = false
    }
}

struct TimelineScrubSurface: NSViewRepresentable {
    let scrub: @MainActor (CGFloat) -> Void

    final class Surface: NSView {
        var scrub: @MainActor (CGFloat) -> Void = { _ in }

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            scrub(convert(event.locationInWindow, from: nil).x)
        }

        override func mouseDragged(with event: NSEvent) {
            scrub(convert(event.locationInWindow, from: nil).x)
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.scrub = scrub
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.scrub = scrub
    }
}
