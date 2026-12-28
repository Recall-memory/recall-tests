import AppKit
import ApplicationServices
import MachO

setbuf(stdout, nil)
let bundle = Bundle.main.bundleIdentifier ?? ""
let args = CommandLine.arguments
var virtual: Int32 = 0
var size = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &virtual, &size, nil, 0) == 0, virtual == 1,
    ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" || bundle.hasPrefix("test.example.")
else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, "AXChildren") as? [AXUIElement] ?? []
}

func named(_ start: [AXUIElement], roles: Set<String>) -> [(String, AXUIElement)] {
    var queue = start
    var index = 0
    var found: [(String, AXUIElement)] = []
    while index < queue.count, index < 2500 {
        let item = queue[index]
        if let role = attribute(item, "AXRole") as? String, roles.contains(role) {
            for name in ["AXTitle", "AXDescription"] {
                if let title = attribute(item, name) as? String, !title.isEmpty { found.append((title, item)) }
            }
        }
        queue += children(item)
        index += 1
    }
    return found
}

func windows() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}

func isLocked() -> Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
}

func key(_ code: CGKeyCode, _ flags: CGEventFlags) {
    let source = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

func openMenu(_ pid: Int32) -> [(String, AXUIElement)] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 3)
    guard let bar = attribute(app, "AXExtrasMenuBar"), let item = children(bar as! AXUIElement).first else { return [] }
    Thread.detachNewThread { AXUIElementPerformAction(item, "AXPress" as CFString) }
    for _ in 0..<30 {
        usleep(100_000)
        let found = named(children(item), roles: ["AXMenuItem"])
        if found.count > 3 { return found }
    }
    return []
}

func touchOwnPages() -> Int {
    var sum = 0
    for name in ["__TEXT", "__DATA_CONST", "__DATA", "__LINKEDIT"] {
        guard let segment = getsegbyname(name),
            let start = UnsafeRawPointer(bitPattern: Int(segment.pointee.vmaddr) + _dyld_get_image_vmaddr_slide(0))
        else { continue }
        for offset in stride(from: 0, to: Int(segment.pointee.filesize), by: 4096) {
            sum &+= Int(start.load(fromByteOffset: offset, as: UInt8.self))
        }
    }
    return sum
}

@MainActor
final class Shown: NSObject, NSApplicationDelegate {
    var kept: [NSWindow] = []
    var beat: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let places: [String: (CGFloat, NSColor)] = ["clock": (30, .black), "drive": (330, .blue), "late": (630, .green), "secret": (930, .magenta)]
        let (x, color) = places[bundle.split(separator: ".").last.map(String.init) ?? ""] ?? (30, .black)
        let screen = NSScreen.main?.frame ?? .zero
        let window = NSWindow(contentRect: NSRect(x: screen.minX + x, y: screen.minY + 110, width: 240, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        let isSecret = bundle.hasSuffix("secret")
        window.title = isSecret ? "Plan - Private Browsing" : "Patch"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.backgroundColor = color
        if isSecret {
            let words = NSTextField(labelWithString: "wisteria lanterns drift")
            words.frame = NSRect(x: 10, y: 10, width: 220, height: 20)
            window.contentView?.addSubview(words)
        }
        window.orderFrontRegardless()
        kept = [window]
        guard bundle.hasSuffix("clock") else { return }
        let bars = (0..<12).map { index in
            let bar = NSView(frame: NSRect(x: index * 20, y: 0, width: 20, height: 160))
            bar.wantsLayer = true
            window.contentView?.addSubview(bar)
            return bar
        }
        beat = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                for bar in bars { bar.layer?.backgroundColor = NSColor(white: .random(in: 0...1), alpha: 1).cgColor }
            }
        }
    }
}

if bundle.hasPrefix("test.example.") {
    if touchOwnPages() == -1 { exit(1) }
    let app = NSApplication.shared
    let shown = MainActor.assumeIsolated { Shown() }
    app.delegate = shown
    app.setActivationPolicy(bundle.hasSuffix("late") ? .accessory : .regular)
    app.run()
    exit(0)
}

let word = args.count > 1 ? args[1] : ""
let pid = args.count > 2 ? Int32(args[2]) ?? 0 : 0
switch word {
case "access":
    print("ACCESS accessibility \(AXIsProcessTrusted()) screen \(CGPreflightScreenCaptureAccess()) post \(CGPreflightPostEventAccess()) locked \(isLocked())")
case "press" where args.count == 4:
    let all = named(attribute(AXUIElementCreateApplication(pid), "AXWindows") as? [AXUIElement] ?? [], roles: ["AXButton", "AXRadioButton"])
    if let item = all.first(where: { $0.0.hasPrefix(args[3]) }) {
        print("PRESS \(args[3]) \(AXUIElementPerformAction(item.1, "AXPress" as CFString).rawValue)")
    } else {
        print("PRESS \(args[3]) not there, others: \(all.map { String($0.0.prefix(30)) }.prefix(12))")
    }
case "menu" where args.count == 4:
    let all = openMenu(pid)
    if let item = all.first(where: { $0.0 == args[3] }) {
        let pressed = Date().timeIntervalSince1970
        print("MENU \(args[3]) \(AXUIElementPerformAction(item.1, "AXPress" as CFString).rawValue) at \(pressed)")
    } else {
        print("MENU \(args[3]) not there, others: \(all.map { String($0.0.prefix(40)) }.prefix(20))")
        key(53, [])
    }
case "top" where args.count == 3:
    let all = openMenu(pid)
    print("TOP \(all.count) lines \(all.map { String($0.0.prefix(120)) })")
    key(53, [])
case "message" where args.count == 3:
    let windows = attribute(AXUIElementCreateApplication(pid), "AXWindows") as? [AXUIElement] ?? []
    for window in windows where named(children(window), roles: ["AXButton"]).contains(where: { $0.0 == "OK" }) {
        var queue = children(window)
        var index = 0
        while index < queue.count, index < 500 {
            if attribute(queue[index], "AXRole") as? String == "AXStaticText", let words = attribute(queue[index], "AXValue") as? String {
                print("MESSAGE \(words.replacingOccurrences(of: "\n", with: " "))")
            }
            queue += children(queue[index])
            index += 1
        }
    }
    print("MESSAGES of \(windows.count) windows")
case "front":
    let owner = windows().first { $0["kCGWindowLayer"] as? Int == 0 }?["kCGWindowOwnerName"] as? String ?? "none"
    print("FRONT \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none") window \(owner)")
case "reply" where args.count == 3:
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 1)
    let began = Date()
    let isThere = attribute(app, "AXRole") != nil
    print("REPLY \(isThere) \(Int(Date().timeIntervalSince(began) * 1000))")
case "shows" where args.count == 3:
    print(windows().filter { ($0["kCGWindowOwnerName"] as? String)?.lowercased() == args[2].lowercased() }.count)
case "end" where args.count == 4:
    guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "test.example.drive" else {
        print("END not there")
        exit(1)
    }
    print("END \(args[3] == "hard" ? app.forceTerminate() : app.terminate())")
case "eject" where args.count == 3 && args[2].hasPrefix("/private/tmp/recallcrash/"):
    do {
        try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: args[2]))
        print("EJECT done")
    } catch {
        print("EJECT \((error as NSError).code)")
    }
case "leave":
    key(12, [.maskCommand, .maskControl])
    for _ in 0..<100 {
        if isLocked() {
            print("LEAVE \(Date().timeIntervalSince1970)")
            exit(0)
        }
        usleep(50_000)
    }
    print("LEAVE none")
case "nudge":
    for place in [CGPoint(x: 400, y: 300), CGPoint(x: 410, y: 305)] {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: place, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(50_000)
    }
    print("NUDGE")
default:
    print("unknown")
}
