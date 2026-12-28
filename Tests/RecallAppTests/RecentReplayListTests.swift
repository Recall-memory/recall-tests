import AppKit
import RecallCore
import SwiftUI
import Testing

@testable import RecallApp

@MainActor
private func list(in view: NSView) -> NSScrollView? {
    if let list = view as? NSScrollView { return list }
    return view.subviews.lazy.compactMap { list(in: $0) }.first
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func aLongerReplayKeepsTheCurrentMomentInViewAndARefreshStaysPut() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    for minute in 1...30 {
        let start = Double(minute) * 90
        _ = try fixture.moment(start, updated: start + 20, text: "Synthetic note \(minute)")
    }
    _ = try fixture.moment(3_580, updated: 3_595, text: "Synthetic newest note")
    var now = fixture.start.addingTimeInterval(3_600)
    let player = TimelinePlayerModel(now: { now })
    player.configureRecent(seconds: 30)
    defer { player.stop() }

    _ = NSApplication.shared
    let host = NSHostingView(
        rootView: MomentTimeline(
            items: [],
            context: fixture.context,
            canAccess: { true },
            onBack: {},
            player: player
        )
    )
    host.frame = NSRect(x: 0, y: 0, width: 720, height: 490)
    let window = NSWindow(
        contentRect: host.frame,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer {
        window.contentView = nil
        window.close()
    }
    func reaches(_ isDone: () -> Bool) async throws -> Bool {
        for _ in 0..<1_000 {
            host.layoutSubtreeIfNeeded()
            if isDone() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
    #expect(try await reaches { player.evidence?.lines.count == 1 && list(in: host) != nil })
    let newest = try #require(player.currentLine)

    player.chooseSpan(3_600)
    #expect(try await reaches { player.evidence?.lines.count == 31 })
    #expect(player.currentLine == newest)
    #expect(
        try await reaches {
            guard let list = list(in: host), let page = list.documentView else { return false }
            let shown = list.documentVisibleRect
            return page.bounds.height > shown.height * 2
                && shown.maxY >= page.bounds.maxY - 20
        }
    )

    let scroll = try #require(list(in: host))
    func resting() async throws -> CGFloat {
        var place = scroll.documentVisibleRect.minY
        var same = 0
        for _ in 0..<1_000 where same < 30 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            let next = scroll.documentVisibleRect.minY
            same = next == place ? same + 1 : 0
            place = next
        }
        #expect(same == 30, "The list never came to rest")
        return place
    }
    let bottom = try await resting()
    let wheel = try #require(
        CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: 400,
            wheel2: 0,
            wheel3: 0
        )
    )
    scroll.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
    let chosen = try await resting()
    #expect(chosen < bottom - 200)
    now += 2
    await player.refreshRecent()
    #expect(player.window?.end == now)
    #expect(player.currentLine == newest)
    let after = try await resting()
    #expect(abs(after - chosen) < 1, "\(bottom), \(chosen), \(after)")
    #expect(!window.isVisible)
}
