import AppKit
import Foundation

@MainActor
final class Stage {
    private let page: NSWindow
    private let day = NSTextField(labelWithString: "January 1")
    private let go: String
    private let kind: PageKind
    private let mayPost = CGPreflightPostEventAccess()
    private var control: NSWindow?
    private var tooltip: (rest: Int, window: NSWindow)?
    private var status: NSWindow?
    private var shownDay = 0
    private var began: Double?
    private var opened = 0
    private var titles = 0
    private var isDone = false
    private var lastPoint: CGPoint?

    init(kind: PageKind, go: String) {
        self.kind = kind
        self.go = go
        let screen = NSScreen.screens.first?.visibleFrame ?? .zero
        page = NSWindow(
            contentRect: NSRect(
                x: screen.minX + 40, y: screen.minY + 20,
                width: min(1_000, screen.width - 80), height: min(560, screen.height - 60)
            ),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        page.isReleasedWhenClosed = false
        page.title = "Stripes"
        page.setAccessibilityDocument("http://127.0.0.1:8765/stripes.html")
        let size = page.contentView?.bounds.size ?? .zero
        let stripes = StripesView(
            frame: NSRect(x: 60, y: size.height - 320, width: size.width - 120, height: 220)
        )
        page.contentView?.addSubview(stripes)
        day.font = .systemFont(ofSize: 18)
        day.frame = NSRect(x: 60, y: size.height - 370, width: 300, height: 26)
        page.contentView?.addSubview(day)
        page.makeKeyAndOrderFront(nil)
    }

    static func run(kind: PageKind, go: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let stage = Stage(kind: kind, go: go)
        app.activate(ignoringOtherApps: true)
        stage.control = stage.small(
            NSRect(x: stage.page.frame.midX - 150, y: stage.page.frame.midY - 110, width: 300, height: 220)
        )
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { stage.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        say("stage \(kind.rawValue) page \(stage.page.frame) may_post \(stage.mayPost)")
        app.run()
    }

    private func small(_ place: NSRect) -> NSWindow {
        let window = NSWindow(
            contentRect: place, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        window.orderFrontRegardless()
        return window
    }

    private func point(at place: Double?) -> CGPoint {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = page.frame
        guard let place else {
            return CGPoint(x: frame.midX, y: top - frame.minY - 20)
        }
        let width = frame.width - 120
        return CGPoint(x: frame.minX + 60 + place * width, y: top - frame.minY - 300)
    }

    private func tick() {
        guard let began else {
            control?.orderFrontRegardless()
            guard let start = Pointer.start(from: go) else { return }
            began = start
            control?.close()
            control = nil
            return
        }
        let now = Date().timeIntervalSince1970 - began
        let place = Moves.place(at: now)
        if mayPost, now < Moves.length {
            let point = point(at: place)
            if point != lastPoint { Pointer.move(to: point) }
            lastPoint = point
        }
        if let place {
            let touched = Moves.day(at: place)
            if touched != shownDay {
                shownDay = touched
                day.stringValue = Moves.name(ofDay: touched)
                if kind == .title {
                    page.title = Moves.name(ofDay: touched)
                    titles += 1
                }
            }
        }
        if kind == .tooltip { showTooltip(Moves.tooltip(at: now), place: place) }
        if kind == .link { showStatus(place != nil) }
        if now > Moves.length + 1, !isDone {
            isDone = true
            say("stage \(kind.rawValue) opened \(opened) small windows, changed the title \(titles) times")
        }
    }

    private func showTooltip(_ rest: Int?, place: Double?) {
        if let tooltip, tooltip.rest != rest {
            tooltip.window.close()
            self.tooltip = nil
        }
        guard tooltip == nil, let rest, let place else { return }
        let x = page.frame.minX + 60 + place * (page.frame.width - 120)
        let left = min(x, page.frame.maxX - 130)
        let window = small(NSRect(x: left, y: page.frame.minY + 270, width: 110, height: 20))
        opened += 1
        tooltip = (rest: rest, window: window)
    }

    private func showStatus(_ shown: Bool) {
        if !shown {
            status?.close()
            status = nil
        } else if status == nil {
            status = small(NSRect(x: page.frame.minX, y: page.frame.minY, width: 260, height: 22))
            opened += 1
        }
    }
}

final class StripesView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width / CGFloat(Moves.days)
        for day in 0..<Moves.days {
            NSColor(
                hue: CGFloat(day) / 365, saturation: 0.3, brightness: 0.55 + CGFloat(day % 7) * 0.05,
                alpha: 1
            ).setFill()
            NSRect(x: CGFloat(day) * width, y: 0, width: width + 1, height: bounds.height).fill()
        }
    }
}
