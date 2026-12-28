import AppKit
import ApplicationServices

setbuf(stdout, nil)
var virtual: Int32 = 0
var length = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &virtual, &length, nil, 0) == 0, virtual == 1,
    ProcessInfo.processInfo.environment["CLOUD_JOB"] == "1"
else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}

AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success ? found : nil
}

func text(_ found: CFTypeRef?) -> String? {
    (found as? String) ?? (found as? URL)?.absoluteString
}

func address(_ window: AXUIElement) -> (String, String) {
    if let document = text(value(window, "AXDocument")), document.hasPrefix("http") {
        return (document, "document")
    }
    var queue = [window]
    var index = 0
    let end = Date().addingTimeInterval(0.2)
    while index < queue.count, index < 2000, Date() < end {
        let node = queue[index]
        index += 1
        if value(node, "AXRole") as? String == "AXWebArea" {
            return (text(value(node, "AXURL")) ?? "none", "area")
        }
        queue += value(node, "AXChildren") as? [AXUIElement] ?? []
    }
    return ("none", index >= 2000 || Date() >= end ? "limit" : "missing")
}

func pid(_ bundle: String) -> Int32 {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.processIdentifier ?? -1
}

func read(_ bundle: String) -> String {
    let app = AXUIElementCreateApplication(pid(bundle))
    AXUIElementSetMessagingTimeout(app, 0.25)
    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    let began = Date()
    let windows = value(app, "AXWindows") as? [AXUIElement] ?? []
    guard let window = windows.first(where: { (value($0, "AXTitle") as? String ?? "").contains("Same page") }) else {
        return "\(Int(Date().timeIntervalSince(began) * 1000)) none window"
    }
    let (found, how) = address(window)
    return "\(Int(Date().timeIntervalSince(began) * 1000)) \(found) \(how)"
}

func place(_ bundle: String) -> CGRect? {
    let app = AXUIElementCreateApplication(pid(bundle))
    guard let window = (value(app, "AXWindows") as? [AXUIElement])?.first, let at = value(window, "AXPosition"), let size = value(window, "AXSize") else { return nil }
    var point = CGPoint.zero
    var area = CGSize.zero
    AXValueGetValue(at as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &area)
    return CGRect(origin: point, size: area)
}

@MainActor
final class Cover {
    static var window: NSWindow?

    static func show(_ how: String, over bundle: String) -> String {
        guard let under = place(bundle), let screen = NSScreen.screens.first else { return "no place" }
        var frame = under.insetBy(dx: -4, dy: -4)
        if how == "part" { frame.size.width *= 0.6 }
        frame.origin.y = screen.frame.height - frame.maxY
        let made = window ?? NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        made.isReleasedWhenClosed = false
        made.backgroundColor = .systemTeal
        made.setFrame(frame, display: true)
        window = made
        NSApplication.shared.activate(ignoringOtherApps: true)
        made.makeKeyAndOrderFront(nil)
        made.orderFrontRegardless()
        return "ok"
    }

    static func hide() -> String {
        window?.orderOut(nil)
        return "ok"
    }
}

NSApplication.shared.setActivationPolicy(.regular)
Thread.detachNewThread {
    while let line = readLine() {
        let parts = line.split(separator: " ").map(String.init)
        switch parts.first ?? "" {
        case "read": print(read(parts[1]))
        case "cover": print(DispatchQueue.main.sync { MainActor.assumeIsolated { Cover.show(parts[1], over: parts[2]) } })
        case "hide": print(DispatchQueue.main.sync { MainActor.assumeIsolated { Cover.hide() } })
        case "access": print("accessibility \(AXIsProcessTrusted())")
        default: print("unknown")
        }
    }
    exit(0)
}
NSApplication.shared.run()
