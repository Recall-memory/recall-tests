import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)
guard ProcessInfo.processInfo.environment["RECALL_CLOUD_JOB"] == "1" else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}
let args = CommandLine.arguments

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func kids(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, "AXChildren") as? [AXUIElement] ?? []
}
func title(_ element: AXUIElement) -> String { attribute(element, "AXTitle") as? String ?? "" }

func menu(_ pid: Int32, _ wanted: String) {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 10)
    guard let bar = attribute(app, "AXExtrasMenuBar"), let item = kids(bar as! AXUIElement).first
    else { return print("MENU no menu bar item") }
    DispatchQueue.global().async { AXUIElementPerformAction(item, "AXPress" as CFString) }
    var rows: [AXUIElement] = []
    for _ in 0..<30 {
        usleep(100_000)
        rows = kids(item).first.map(kids) ?? []
        if !rows.isEmpty { break }
    }
    if let hit = rows.first(where: { title($0).hasPrefix(wanted) }) {
        let result = AXUIElementPerformAction(hit, "AXPress" as CFString)
        print("MENU \(wanted) \(result.rawValue)")
        if result != .success, let open = kids(item).first {
            AXUIElementPerformAction(open, "AXCancel" as CFString)
        }
    } else {
        print("MENU missing \(wanted) in \(rows.map(title).filter { !$0.isEmpty }.prefix(12))")
        if let open = kids(item).first { AXUIElementPerformAction(open, "AXCancel" as CFString) }
    }
}

func button(_ pid: Int32, _ wanted: String) {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 5)
    var queue = attribute(app, "AXWindows") as? [AXUIElement] ?? []
    var index = 0
    while index < queue.count, index < 1500 {
        let item = queue[index]
        if attribute(item, "AXRole") as? String == "AXButton",
            title(item) == wanted || attribute(item, "AXDescription") as? String == wanted
        {
            return print("PRESS \(wanted) \(AXUIElementPerformAction(item, "AXPress" as CFString).rawValue)")
        }
        queue += kids(item)
        index += 1
    }
    print("PRESS missing \(wanted) in \(queue.count), trusted \(AXIsProcessTrusted())")
}

func press(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        usleep(20_000)
    }
}

func type(_ text: String) {
    for letter in text {
        let unit = Array(String(letter).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            event?.flags = []
            event?.keyboardSetUnicodeString(stringLength: unit.count, unicodeString: unit)
            event?.post(tap: .cghidEventTap)
        }
        usleep(40_000)
    }
}

final class Beat: @unchecked Sendable {
    let lock = NSLock()
    var asked: Date?
    var sampled = false
}

func watch(_ pid: Int32, _ limit: Double, _ folder: String) {
    let beat = Beat()
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 60)
    Thread.detachNewThread {
        var number = 0
        while true {
            usleep(200_000)
            let late = beat.lock.withLock { () -> Bool in
                guard let asked = beat.asked, !beat.sampled, Date().timeIntervalSince(asked) > limit
                else { return false }
                beat.sampled = true
                return true
            }
            guard late else { continue }
            number += 1
            let sample = Process()
            sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sample.arguments = ["\(pid)", "1", "-file", "\(folder)/hang-\(pid)-\(number).txt"]
            sample.standardOutput = FileHandle.nullDevice
            sample.standardError = FileHandle.nullDevice
            try? sample.run()
            sample.waitUntilExit()
        }
    }
    var worst = 0.0, asks = 0, blind = 0
    while kill(pid, 0) == 0 {
        let began = Date()
        beat.lock.withLock {
            beat.asked = began
            beat.sampled = false
        }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, "AXRole" as CFString, &value)
        let took = Date().timeIntervalSince(began)
        beat.lock.withLock { beat.asked = nil }
        asks += 1
        if result == .apiDisabled { blind += 1 }
        worst = max(worst, took)
        if took > limit {
            print("HANG \(pid) \(String(format: "%.1f", took)) s at \(Int(began.timeIntervalSince1970)) result \(result.rawValue)")
        }
        usleep(400_000)
    }
    print("WATCHED \(pid) asks \(asks) worst \(String(format: "%.2f", worst)) s blind \(blind)")
}

@MainActor
final class Crowd: NSObject, NSApplicationDelegate {
    let count: Int
    let words = "plan garden budget supplier delivery office travel repair contract design".split(separator: " ")
    var windows: [NSWindow] = []
    var step = 0

    init(count: Int) { self.count = count }

    func open(_ index: Int) {
        let window = NSWindow(
            contentRect: NSRect(x: 20 + index * 37 % 900, y: 40 + index * 53 % 500, width: 420, height: 300),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "Crowd \(index)"
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        text.string = (0..<60).map { "\(words[$0 % words.count]) \(index) \($0)" }.joined(separator: " ")
        window.contentView = text
        window.orderFront(nil)
        windows.append(window)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for index in 0..<count { open(index) }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.churn() }
        }
    }

    func churn() {
        step += 1
        let window = windows[step * 7 % windows.count]
        switch step % 5 {
        case 0:
            window.close()
            windows.removeAll { $0 === window }
            open(step)
        case 1: window.setFrameOrigin(NSPoint(x: step * 31 % 900, y: step * 17 % 500))
        case 2: window.orderFront(nil)
        case 3: window.setContentSize(NSSize(width: 200 + step * 13 % 500, height: 120 + step * 11 % 400))
        default:
            (window.contentView as? NSTextView)?.string += " \(words[step % words.count]) \(step)"
            window.title = "Crowd \(step)"
        }
    }
}

if args.count == 4, args[1] == "menu", let pid = Int32(args[2]) {
    menu(pid, args[3])
} else if args.count == 4, args[1] == "press", let pid = Int32(args[2]) {
    button(pid, args[3])
} else if args.count == 3, args[1] == "type" {
    type(args[2])
} else if args.count == 3, args[1] == "keys" {
    let codes: [Substring: CGKeyCode] = ["return": 36, "escape": 53, "down": 125, "up": 126, "tab": 48]
    for name in args[2].split(separator: ",") {
        if let code = codes[name] { press(code) }
        usleep(250_000)
    }
} else if args.count == 5, args[1] == "watch", let pid = Int32(args[2]), let limit = Double(args[3]) {
    watch(pid, limit, args[4])
} else if args.count == 3, args[1] == "crowd", let count = Int(args[2]) {
    let app = NSApplication.shared
    let crowd = MainActor.assumeIsolated { Crowd(count: count) }
    app.delegate = crowd
    app.setActivationPolicy(.regular)
    app.run()
}
