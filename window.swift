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

func line(_ value: Any) {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
    print(String(decoding: data, as: UTF8.self))
}

var unanswered = 0

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &found)
    if result == .cannotComplete || result == .invalidUIElement || result == .failure { unanswered += 1 }
    return result == .success ? found : nil
}

func text(_ found: CFTypeRef?) -> String? {
    if let found = found as? String { return found }
    if let found = found as? URL { return found.absoluteString }
    if let found = found as? NSNumber { return found.stringValue }
    return nil
}

func said(_ element: AXUIElement, _ name: String) -> Any { text(value(element, name)) as Any? ?? NSNull() }

func children(_ element: AXUIElement) -> [AXUIElement] { value(element, "AXChildren") as? [AXUIElement] ?? [] }

func role(_ element: AXUIElement) -> String { value(element, "AXRole") as? String ?? "" }

func element(_ owner: AXUIElement, _ name: String) -> AXUIElement? {
    guard let found = value(owner, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
    return (found as! AXUIElement)
}

func place(_ window: AXUIElement) -> [Int] {
    var (at, size) = (CGPoint.zero, CGSize.zero)
    if let one = value(window, "AXPosition") { AXValueGetValue(one as! AXValue, .cgPoint, &at) }
    if let one = value(window, "AXSize") { AXValueGetValue(one as! AXValue, .cgSize, &size) }
    return [Int(at.x), Int(at.y), Int(size.width), Int(size.height)]
}

final class Reader {
    let app: AXUIElement
    let process: pid_t

    init(_ process: pid_t) {
        self.process = process
        app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        AXUIElementSetMessagingTimeout(app, 0.25)
    }

    var windows: [AXUIElement] { value(app, "AXWindows") as? [AXUIElement] ?? [] }
    var front: AXUIElement? { element(app, "AXFocusedWindow") ?? element(app, "AXMainWindow") ?? windows.first }

    func page(_ area: AXUIElement, inside: Bool, until end: Date, into pages: inout [[String: Any]]) {
        var row: [String: Any] = ["at": Date().timeIntervalSince1970, "inside": inside]
        row["address"] = said(area, "AXURL")
        row["title"] = said(area, "AXTitle")
        var (queue, index, words, below) = (children(area), 0, [String](), [AXUIElement]())
        while index < queue.count, index < 400, Date() < end {
            let node = queue[index]
            index += 1
            switch role(node) {
            case "AXWebArea": below.append(node)
            case "AXStaticText": if let found = text(value(node, "AXValue")), words.count < 20 { words.append(String(found.prefix(80))) }
            default: queue += children(node)
            }
        }
        row["words"] = words
        row["cut"] = index < queue.count
        row["again"] = said(area, "AXURL")
        row["till"] = Date().timeIntervalSince1970
        pages.append(row)
        for one in below { page(one, inside: true, until: end, into: &pages) }
    }

    func look() -> [String: Any] {
        unanswered = 0
        let began = Date()
        guard let window = front else { return ["error": "no window", "at": began.timeIntervalSince1970] }
        var answer: [String: Any] = ["at": began.timeIntervalSince1970, "place": place(window)]
        answer["title"] = said(window, "AXTitle")
        answer["document"] = said(window, "AXDocument")
        var (queue, index, pages) = ([window], 0, [[String: Any]]())
        let end = began.addingTimeInterval(1.5)
        while index < queue.count, index < 4000, Date() < end {
            let node = queue[index]
            index += 1
            switch role(node) {
            case "AXWebArea": page(node, inside: false, until: end, into: &pages)
            case "AXTextField": if answer["field"] == nil { answer["field"] = said(node, "AXValue") }
            default: queue += children(node)
            }
        }
        answer["pages"] = pages
        answer["title again"] = said(window, "AXTitle")
        answer["document again"] = said(window, "AXDocument")
        answer["cut"] = index < queue.count
        answer["unanswered"] = unanswered
        answer["ms"] = Int(Date().timeIntervalSince(began) * 1000)
        return answer
    }

    func names(_ window: AXUIElement) -> [String] {
        var (queue, index, names) = ([window], 0, [String]())
        let end = Date().addingTimeInterval(0.4)
        while index < queue.count, index < 250, Date() < end {
            let node = queue[index]
            index += 1
            let kind = role(node)
            if kind == "AXWebArea" { continue }
            for name in ["AXTitle", "AXDescription"] {
                if let found = text(value(node, name)), !found.isEmpty, names.count < 60 { names.append(kind + ": " + found.prefix(60)) }
            }
            queue += children(node)
        }
        return names
    }

    func follow(_ seconds: Double, _ named: Bool) -> [String: Any] {
        let known = windows
        let before = front.flatMap { text(value($0, "AXTitle")) }
        print("ready")
        let began = Date()
        var (rows, last, looks) = ([[String: Any]](), "", 0)
        var (fresh, arrived): (AXUIElement?, Date?) = (nil, nil)
        while Date().timeIntervalSince(arrived ?? began) < (arrived == nil ? 6 : seconds) {
            if fresh == nil { fresh = windows.first { one in !known.contains { CFEqual($0, one) } } }
            if let window = fresh ?? (known.isEmpty ? nil : front) {
                let title = text(value(window, "AXTitle"))
                let kind = text(value(window, "AXSubrole")) ?? "none"
                if fresh != nil || title != before { arrived = arrived ?? Date() }
                let now = "\(fresh != nil)|\(title ?? "none")|\(kind)"
                if arrived != nil {
                    looks += 1
                    if now != last {
                        rows.append(["ms": Int(Date().timeIntervalSince(arrived!) * 1000), "new": fresh != nil, "title": title as Any? ?? NSNull(), "kind": kind])
                        last = now
                    }
                }
            }
            usleep(10_000)
        }
        return ["rows": rows, "looks": looks, "came": arrived != nil, "names": named ? (fresh ?? front).map(names) ?? [] : []]
    }

    func menus() -> [AXUIElement] {
        guard let bar = element(app, "AXMenuBar") else { return [] }
        var (queue, index, items) = (children(bar), 0, [AXUIElement]())
        while index < queue.count, index < 3000 {
            let node = queue[index]
            index += 1
            if role(node) == "AXMenuItem" { items.append(node) }
            queue += children(node)
        }
        return items
    }

    func press(_ key: String, _ flags: Int) -> [String: Any] {
        for item in menus() where (text(value(item, "AXMenuItemCmdChar")) ?? "").uppercased() == key {
            guard (value(item, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue == flags else { continue }
            let title = said(item, "AXTitle")
            return ["pressed": title, "result": Int(AXUIElementPerformAction(item, "AXPress" as CFString).rawValue)]
        }
        return ["error": "no such item"]
    }

    func named(_ key: String, _ flags: Int) -> [String: Any] {
        for item in menus() where (text(value(item, "AXMenuItemCmdChar")) ?? "").uppercased() == key {
            if (value(item, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue == flags { return ["title": said(item, "AXTitle")] }
        }
        return ["error": "no such item"]
    }

    func forward(_ running: NSRunningApplication) -> Bool {
        for _ in 0..<40 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == process { return true }
            AXUIElementSetAttributeValue(app, "AXFrontmost" as CFString, kCFBooleanTrue)
            running.activate(options: [.activateAllWindows])
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return false
    }

    func shortcuts() -> [String: Any] {
        ["items": menus().compactMap { item -> String? in
            guard let title = text(value(item, "AXTitle")), !title.isEmpty else { return nil }
            let key = text(value(item, "AXMenuItemCmdChar")) ?? ""
            return key.isEmpty ? title : "\(title) [\(key) \((value(item, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue ?? -1)]"
        }]
    }

    func pick(_ x: Double, _ y: Double, _ wanted: String) -> [String: Any] {
        var found: AXUIElement?
        let everything = AXUIElementCreateSystemWide()
        for (right, down) in [(20.0, 12.0), (40, 30), (20, 60), (-20, -12), (20, -12), (-20, 12)] {
            guard AXUIElementCopyElementAtPosition(everything, Float(x + right), Float(y + down), &found) == .success, var node = found else { continue }
            for _ in 0..<4 where role(node) != "AXMenu" { if let up = element(node, "AXParent") { node = up } }
            guard role(node) == "AXMenu" else { continue }
            let items = children(node)
            let titles = items.map { text(value($0, "AXTitle")) ?? "" }
            let rule = try? NSRegularExpression(pattern: wanted, options: .caseInsensitive)
            for (item, title) in zip(items, titles) where rule?.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil {
                return ["pressed": title, "result": Int(AXUIElementPerformAction(item, "AXPress" as CFString).rawValue), "titles": titles]
            }
            AXUIElementPerformAction(node, "AXCancel" as CFString)
            return ["error": "no such item", "titles": titles]
        }
        return ["error": "no menu"]
    }

    func close() -> [String: Any] {
        for window in windows {
            if let button = element(window, "AXCloseButton") { AXUIElementPerformAction(button, "AXPress" as CFString) }
        }
        usleep(300_000)
        return ["left": windows.count]
    }
}

let source = CGEventSource(stateID: .hidSystemState)

func tap(_ code: CGKeyCode, _ flags: CGEventFlags) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

func write(_ letters: String) {
    for letter in letters {
        let unit = Array(String(letter).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            event?.flags = []
            event?.keyboardSetUnicodeString(stringLength: unit.count, unicodeString: unit)
            event?.post(tap: .cghidEventTap)
        }
        usleep(6_000)
    }
}

func click(_ x: Double, _ y: Double, right: Bool) {
    let point = CGPoint(x: x, y: y)
    for kind in right ? [CGEventType.mouseMoved, .rightMouseDown, .rightMouseUp] : [.mouseMoved, .leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: point, mouseButton: right ? .right : .left)?
            .post(tap: .cghidEventTap)
        usleep(30_000)
    }
}

guard CommandLine.arguments.count == 2 else { exit(2) }
if CommandLine.arguments[1] == "access" {
    print(AXIsProcessTrusted())
    exit(0)
}
let wanted = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().path
var reader: Reader?
while let asked = readLine() {
    let parts = asked.split(separator: " ", maxSplits: 1).map(String.init)
    let rest = parts.count > 1 ? parts[1] : ""
    let numbers = rest.split(separator: " ").compactMap { Double($0) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.001))
    let running = NSWorkspace.shared.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath().path == wanted && !$0.isTerminated }
    guard let running else {
        line(["error": "not running"])
        continue
    }
    if reader?.process != running.processIdentifier { reader = Reader(running.processIdentifier) }
    let now = reader!
    if ["press", "type", "key", "click", "menu"].contains(parts.first ?? ""), !now.forward(running) {
        line(["error": "not in front"])
        continue
    }
    switch parts.first ?? "" {
    case "title": line(["title": now.front.map { said($0, "AXTitle") } ?? NSNull()] as [String: Any])
    case "named": line(now.named(String(rest.prefix(1)), Int(numbers.last ?? 0)))
    case "look": line(now.look())
    case "ask": line(["result": Int(AXUIElementSetAttributeValue(now.app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue).rawValue)])
    case "follow": line(now.follow(numbers.first ?? 2, rest.contains("names")))
    case "press": line(now.press(String(rest.prefix(1)), Int(numbers.last ?? 0)))
    case "shortcuts": line(now.shortcuts())
    case "close": line(now.close())
    case "front": line(["result": now.forward(running)])
    case "type": write(rest); line([:] as [String: Any])
    case "key":
        var flags: CGEventFlags = []
        if rest.contains("cmd") { flags.insert(.maskCommand) }
        if rest.contains("shift") { flags.insert(.maskShift) }
        if rest.contains("option") { flags.insert(.maskAlternate) }
        tap(CGKeyCode(numbers.first ?? 53), flags)
        line([:] as [String: Any])
    case "click": click(numbers[0], numbers[1], right: false); line([:] as [String: Any])
    case "menu":
        click(numbers[0], numbers[1], right: true)
        usleep(500_000)
        line(now.pick(numbers[0], numbers[1], String(rest.split(separator: " ", maxSplits: 2).last ?? "")))
    default: line(["error": "unknown"])
    }
}
