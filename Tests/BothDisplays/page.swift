import AppKit
import ImageIO

setbuf(stdout, nil)
let words = CommandLine.arguments

final class Page: NSView {
    let color: NSColor
    var step = 0

    init(_ color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        color.setFill()
        bounds.fill()
        NSColor.white.setFill()
        let height = bounds.height * CGFloat(step % 37) / 74
        NSRect(x: bounds.width * 0.3, y: 0, width: bounds.width * 0.4, height: height).fill()
    }
}

final class Holder: NSObject, NSApplicationDelegate {
    let display: UInt32
    let color: NSColor
    let isFull: Bool
    let isStill: Bool
    var window: NSWindow?
    var signals: (any DispatchSourceSignal)?

    init(display: UInt32, color: NSColor, isFull: Bool, isStill: Bool) {
        self.display = display
        self.color = color
        self.isFull = isFull
        self.isStill = isStill
    }

    func applicationDidFinishLaunching(_ notification: Notification) { place(tries: 50) }

    func place(tries: Int) {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let found = NSScreen.screens.first {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == display
        }
        guard let screen = found else {
            guard tries > 0 else {
                print("PAGE found no display \(display)")
                exit(1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.place(tries: tries - 1) }
            return
        }
        let area = screen.visibleFrame
        let frame = area.insetBy(dx: area.width * 0.1, dy: area.height * 0.1)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Pattern page"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        let page = Page(color)
        window.contentView = page
        window.setFrame(frame, display: true)
        self.window = window
        toFront()
        if isFull {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { window.toggleFullScreen(nil) }
        }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { self.toFront() }
        source.resume()
        signals = source
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            guard !self.isStill else { return }
            page.step = Int(Date().timeIntervalSince1970 * 2)
            page.needsDisplay = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            let number = (window.screen?.deviceDescription[key] as? NSNumber)?.uint32Value ?? 0
            let isFull = window.styleMask.contains(.fullScreen)
            print("PAGE on display \(number) wanted \(self.display) full screen \(isFull)")
        }
    }

    func toFront() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

func look(at path: String) {
    guard
        let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let space = CGColorSpace(name: CGColorSpace.sRGB)
    else {
        print("PICTURE unreadable")
        return
    }
    let (width, height) = (320, 200)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    var (red, magenta, white) = (0, 0, 0)
    for pixel in stride(from: 0, to: bytes.count, by: 4) {
        let (r, g, b) = (bytes[pixel], bytes[pixel + 1], bytes[pixel + 2])
        if r > 160, g < 120, b < 110 { red += 1 }
        if r > 160, g < 120, b > 160 { magenta += 1 }
        if r > 225, g > 225, b > 225 { white += 1 }
    }
    let all = Double(width * height) / 100
    print(
        String(
            format: "PICTURE %d %d red %.1f magenta %.1f white %.1f",
            image.width,
            image.height,
            Double(red) / all,
            Double(magenta) / all,
            Double(white) / all
        )
    )
}

if words.count == 3, words[1] == "look" {
    look(at: words[2])
} else if words.count == 2, words[1] == "displays" {
    var all = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &all, &count)
    for display in all.prefix(Int(count)) {
        let place = CGDisplayBounds(display)
        print(
            "DISPLAY",
            display,
            Int(place.width),
            Int(place.height),
            Int(place.minX),
            Int(place.minY),
            display == CGMainDisplayID() ? "main" : "other"
        )
    }
} else if words.count == 2, words[1] == "mouse" {
    let source = CGEventSource(stateID: .hidSystemState)
    var turn = 0
    while getppid() != 1 {
        turn += 1
        CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: CGPoint(x: 300 + turn % 40, y: 60),
            mouseButton: .left
        )?.post(tap: .cghidEventTap)
        if let anyInput = CGEventType(rawValue: ~0), turn % 10 == 1 {
            usleep(200_000)
            let waited = CGEventSource.secondsSinceLastEventType(
                .combinedSessionState,
                eventType: anyInput
            )
            print("MOUSE", turn, String(format: "last input %.1f s ago", waited))
        }
        sleep(4)
    }
} else if words.count == 5, words[1] == "page", let display = UInt32(words[2]) {
    let app = NSApplication.shared
    let color =
        words[3] == "red"
        ? NSColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1)
        : NSColor(srgbRed: 0.9, green: 0.1, blue: 0.9, alpha: 1)
    let holder = Holder(
        display: display,
        color: color,
        isFull: words[4] == "full",
        isStill: words[4] == "still"
    )
    app.delegate = holder
    app.setActivationPolicy(.regular)
    app.run()
} else {
    exit(2)
}
