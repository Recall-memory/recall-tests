import AppKit

final class Page: NSView {
    var step = 0
    let moves: Bool
    init(moves: Bool) {
        self.moves = moves
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black]
        for line in 0..<18 {
            "Line \(line) of a page about gardens, budgets and travel plans.".draw(at: NSPoint(x: 24, y: 30 + line * 24), withAttributes: style)
        }
        guard moves else { return }
        NSColor.black.setFill()
        NSRect(x: 24 + step % 5 * 110, y: 4, width: 100, height: 22).fill()
    }
}

@MainActor
final class Shown: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let page = Page(moves: Bundle.main.bundleIdentifier?.hasSuffix("moving") == true)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 160, width: 620, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Garden notes"
        window.contentView = page
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
        guard page.moves else { return }
        RunLoop.main.add(Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                page.step += 1
                page.setNeedsDisplay(NSRect(x: 0, y: 0, width: 620, height: 28))
            }
        }, forMode: .common)
    }
}

let app = NSApplication.shared
let shown = MainActor.assumeIsolated { Shown() }
app.delegate = shown
app.setActivationPolicy(.regular)
app.run()
