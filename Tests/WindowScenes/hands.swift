import AVFoundation
import AppKit
import ApplicationServices

setbuf(stdout, nil)
let bundle = Bundle.main.bundleIdentifier ?? ""
let args = CommandLine.arguments
var virtual: Int32 = 0
var size = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &virtual, &size, nil, 0) == 0, virtual == 1,
    ProcessInfo.processInfo.environment["RECALL_CLOUD_JOB"] == "1" || bundle.hasPrefix("test.example.")
else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}

AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func buttons(_ pid: Int32) -> [(String, AXUIElement)] {
    var queue = attribute(AXUIElementCreateApplication(pid), "AXWindows") as? [AXUIElement] ?? []
    var index = 0
    var found: [(String, AXUIElement)] = []
    while index < queue.count, index < 2500 {
        let item = queue[index]
        if attribute(item, "AXRole") as? String == "AXButton" {
            for name in ["AXTitle", "AXDescription"] {
                if let title = attribute(item, name) as? String, !title.isEmpty { found.append((title, item)) }
            }
        }
        queue += attribute(item, "AXChildren") as? [AXUIElement] ?? []
        index += 1
    }
    return found
}

func windows() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}

func frontPID() -> Int32 {
    windows().first { $0["kCGWindowLayer"] as? Int == 0 }?["kCGWindowOwnerPID"] as? Int32 ?? -1
}

func running(_ id: String) -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: id).first { !$0.isTerminated }
}

let source = CGEventSource(stateID: .hidSystemState)

func key(_ code: CGKeyCode, _ flags: CGEventFlags) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

func type(_ text: String) {
    for letter in text {
        let unit = Array(String(letter).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            event?.flags = []
            event?.keyboardSetUnicodeString(stringLength: unit.count, unicodeString: unit)
            event?.post(tap: .cghidEventTap)
        }
        usleep(25_000)
    }
}

func mouse(_ kind: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left) {
    CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: point, mouseButton: button)?.post(tap: .cghidEventTap)
    usleep(30_000)
}

func focus(_ id: String) -> String {
    guard let app = running(id) else { return "missing" }
    if frontPID() == app.processIdentifier { return "ok" }
    let element = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(element, 3)
    AXUIElementSetAttributeValue(element, "AXFrontmost" as CFString, kCFBooleanTrue)
    for turn in 0..<40 {
        if frontPID() == app.processIdentifier { return "ok" }
        if turn == 10 {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-b", id]
            try? open.run()
        }
        usleep(100_000)
    }
    return "late"
}

func titles(_ id: String) -> String {
    guard let app = running(id) else { return "missing" }
    let named = windows().first { $0["kCGWindowOwnerPID"] as? Int32 == app.processIdentifier && $0["kCGWindowLayer"] as? Int == 0 }?["kCGWindowName"] as? String ?? ""
    let element = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(element, 1)
    let window = (attribute(element, "AXWindows") as? [AXUIElement])?.first
    let read = window.flatMap { attribute($0, "AXTitle") as? String } ?? ""
    return "\(named) | \(read)".replacingOccurrences(of: "\n", with: " ")
}

func serve() {
    while let line = readLine() {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let rest = parts.count > 1 ? parts[1] : ""
        let numbers = rest.split(separator: " ").compactMap { Double($0) }
        let point = numbers.count >= 2 ? CGPoint(x: numbers[0], y: numbers[1]) : .zero
        var answer = "ok"
        switch parts.first ?? "" {
        case "focus": answer = focus(rest)
        case "front": answer = "\(frontPID())"
        case "type": type(rest)
        case "key":
            var flags: CGEventFlags = []
            if rest.contains("cmd") { flags.insert(.maskCommand) }
            if rest.contains("ctrl") { flags.insert(.maskControl) }
            if rest.contains("shift") { flags.insert(.maskShift) }
            key(CGKeyCode(numbers.first ?? 53), flags)
        case "move": mouse(.mouseMoved, point)
        case "click":
            mouse(.mouseMoved, point)
            mouse(.leftMouseDown, point)
            mouse(.leftMouseUp, point)
        case "menu":
            mouse(.mouseMoved, point)
            mouse(.rightMouseDown, point, .right)
            mouse(.rightMouseUp, point, .right)
        case "scroll":
            CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: Int32(numbers.first ?? -3), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        case "where":
            let place = CGEvent(source: nil)?.location ?? .zero
            answer = "\(Int(place.x)) \(Int(place.y))"
        case "count": answer = "\(windows().count)"
        case "shows": answer = "\(windows().filter { $0["kCGWindowOwnerName"] as? String == rest }.count)"
        default: answer = "unknown"
        }
        print(answer)
    }
}

final class Face: NSView {
    var second = 0
    override func draw(_ dirty: NSRect) {
        var seed = UInt64(truncatingIfNeeded: second) &* 0x9E37_79B9_7F4A_7C15 | 1
        let width = bounds.width / 24, height = bounds.height / 8
        for index in 0..<192 {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            (seed & 1 == 0 ? NSColor.black : NSColor.white).setFill()
            NSRect(x: Double(index % 24) * width, y: Double(index / 24) * height, width: width, height: height).fill()
        }
    }
}

final class Patch: NSView {
    let color: NSColor

    init(_ color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

@MainActor
final class Shown: NSObject, NSApplicationDelegate {
    var kept: [NSWindow] = []
    var shownOn: [NSRect] = []
    var player: AVAudioPlayer?
    let folder = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if bundle.hasSuffix("clock") {
            clock()
        } else if bundle.hasSuffix("leftout") || bundle.hasSuffix("twin") {
            patch(NSColor(srgbRed: 0.95, green: 0, blue: 0.95, alpha: 1), x: 30)
        } else if bundle.hasSuffix("shown") {
            patch(NSColor(srgbRed: 0, green: 0.8, blue: 0.1, alpha: 1), x: 330)
        } else {
            filler()
        }
    }

    func patch(_ color: NSColor, x: CGFloat) {
        let screen = NSScreen.main?.frame ?? .zero
        let window = NSWindow(contentRect: NSRect(x: screen.minX + x, y: screen.minY + 110, width: 240, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Patch"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.contentView = Patch(color)
        window.orderFrontRegardless()
        kept = [window]
    }

    func faces() {
        let screens = NSScreen.screens.map(\.frame)
        guard screens != shownOn else { return }
        shownOn = screens
        kept.forEach { $0.orderOut(nil) }
        kept = screens.map { place in
            let window = NSWindow(contentRect: NSRect(x: place.maxX - 260, y: place.minY + 90, width: 240, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Clock"
            window.level = .floating
            window.isReleasedWhenClosed = false
            window.contentView = Face()
            window.orderFrontRegardless()
            return window
        }
    }

    func clock() {
        faces()
        let play = folder.appendingPathComponent("play")
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.faces()
                for window in self.kept {
                    (window.contentView as? Face)?.second = Int(Date().timeIntervalSince1970)
                    window.contentView?.needsDisplay = true
                }
                if FileManager.default.fileExists(atPath: play.path) {
                    try? FileManager.default.removeItem(at: play)
                    self.player = try? AVAudioPlayer(contentsOf: self.folder.appendingPathComponent("voice.aiff"))
                    self.player?.play()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func filler() {
        for index in 0..<60 {
            let window = NSWindow(contentRect: NSRect(x: 40 + index * 6, y: 120 + index * 5, width: 420, height: 260), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Filler \(index)"
            window.contentView?.addSubview(NSTextField(labelWithString: "Filler text \(index)"))
            window.orderFrontRegardless()
            kept.append(window)
        }
    }
}

if bundle.hasPrefix("test.example.") {
    let app = NSApplication.shared
    let shown = MainActor.assumeIsolated { Shown() }
    app.delegate = shown
    app.setActivationPolicy(.regular)
    app.run()
} else if args.count == 2, args[1] == "access" {
    let sizes = NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: " ")
    print("ACCESS accessibility \(AXIsProcessTrusted()) screen \(CGPreflightScreenCaptureAccess()) post \(CGPreflightPostEventAccess()) mic \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) screens \(sizes)")
} else if args.count == 4, args[1] == "press", let pid = Int32(args[2]) {
    let all = buttons(pid)
    if let item = all.first(where: { $0.0 == args[3] }) {
        print("PRESS \(args[3]) \(AXUIElementPerformAction(item.1, "AXPress" as CFString).rawValue)")
    } else {
        print("PRESS \(args[3]) not there, buttons: \(all.map(\.0).prefix(12))")
    }
} else if args.count == 3, args[1] == "titles" {
    print(titles(args[2]))
} else if args.count == 2, args[1] == "serve" {
    serve()
}
