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

func line(_ value: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
    print(String(decoding: data, as: UTF8.self))
}

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success ? found : nil
}

func text(_ found: CFTypeRef?) -> String {
    if let found = found as? String { return found }
    if let found = found as? URL { return found.absoluteString }
    if let found = found as? NSNumber { return found.stringValue }
    return "none"
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    value(element, "AXChildren") as? [AXUIElement] ?? []
}

func heading(below page: AXUIElement, until end: Date) -> String {
    var queue = children(page)
    var index = 0
    while index < queue.count, index < 40, Date() < end {
        let node = queue[index]
        index += 1
        if value(node, "AXRole") as? String == "AXHeading" {
            let title = text(value(node, "AXTitle"))
            if title != "none", !title.isEmpty { return title }
            return children(node).first.map { text(value($0, "AXValue")) } ?? "none"
        }
        queue += children(node)
    }
    return "none"
}

func microseconds(_ work: () -> Void) -> Int {
    let began = DispatchTime.now().uptimeNanoseconds
    work()
    return Int((DispatchTime.now().uptimeNanoseconds - began) / 1000)
}

func frame(_ element: AXUIElement) -> CGRect {
    var place = CGPoint.zero
    var size = CGSize.zero
    if let at = value(element, "AXPosition"), let area = value(element, "AXSize") {
        AXValueGetValue(at as! AXValue, .cgPoint, &place)
        AXValueGetValue(area as! AXValue, .cgSize, &size)
    }
    return CGRect(origin: place, size: size)
}

func largest(_ windows: [AXUIElement]) -> AXUIElement? {
    windows.max { frame($0).width * frame($0).height < frame($1).width * frame($1).height }
}

final class Reader {
    let app: AXUIElement
    var field: AXUIElement?
    var fieldWindow: AXUIElement?
    var label = "none"
    var before = -1
    var walk = -1

    init(_ process: pid_t) {
        app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.25)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    func find(in window: AXUIElement) {
        field = nil
        fieldWindow = window
        (label, before) = ("none", -1)
        walk = microseconds {
            var queue = [window]
            var index = 0
            let end = Date().addingTimeInterval(2)
            while index < queue.count, index < 6000, Date() < end {
                let node = queue[index]
                index += 1
                let role = value(node, "AXRole") as? String ?? ""
                if role == "AXWebArea" { continue }
                if role == "AXTextField" {
                    field = node
                    before = index - 1
                    label = [text(value(node, "AXDescription")), text(value(node, "AXTitle")), text(value(node, "AXRoleDescription"))].joined(separator: " | ")
                    return
                }
                queue += children(node)
            }
            before = -index
        }
    }

    func ask() -> (String, String, Int)? {
        guard let field else { return nil }
        var found: CFArray?
        var result = AXError.failure
        let took = microseconds {
            result = AXUIElementCopyMultipleAttributeValues(field, ["AXValue", "AXFocused"] as CFArray, [], &found)
        }
        guard result == .success, let both = found as? [AnyObject], both.count == 2 else { return nil }
        return (both[0] as? String ?? "none", (both[1] as? NSNumber)?.stringValue ?? "none", took)
    }

    func read() -> [String: Any] {
        let began = Date()
        guard let windows = value(app, "AXWindows") as? [AXUIElement], let window = largest(windows) else {
            return ["error": "no window"]
        }
        var answer: [String: Any] = [
            "windows": windows.count,
            "title": text(value(window, "AXTitle")), "document": text(value(window, "AXDocument")),
        ]
        if fieldWindow.map({ !CFEqual($0, window) }) ?? true { find(in: window) }
        var asked = ask()
        if asked == nil, field != nil {
            find(in: window)
            asked = ask()
        }
        if let asked {
            answer["bar"] = asked.0
            answer["focused"] = asked.1
            answer["question"] = asked.2
        }
        var queue = [window]
        var index = 0
        let end = Date().addingTimeInterval(0.2)
        while index < queue.count, index < 2000, Date() < end {
            let node = queue[index]
            index += 1
            if value(node, "AXRole") as? String == "AXWebArea" {
                answer["area"] = text(value(node, "AXURL"))
                answer["loaded"] = text(value(node, "AXLoaded"))
                answer["progress"] = text(value(node, "AXLoadingProgress"))
                answer["heading"] = heading(below: node, until: end)
                break
            }
            queue += children(node)
        }
        answer["ms"] = Int(Date().timeIntervalSince(began) * 1000)
        return answer
    }

    func fields(in window: AXUIElement) -> [Int] {
        var queue = [window]
        var index = 0
        var count = 0
        let end = Date().addingTimeInterval(5)
        while index < queue.count, index < 8000, Date() < end {
            let node = queue[index]
            index += 1
            let role = value(node, "AXRole") as? String ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXTextField" { count += 1 }
            queue += children(node)
        }
        return [count, index, queue.count]
    }

    func fieldNames(in window: AXUIElement) -> [String] {
        var queue = [window]
        var index = 0
        var names: [String] = []
        let end = Date().addingTimeInterval(5)
        while index < queue.count, index < 8000, Date() < end {
            let node = queue[index]
            index += 1
            let role = value(node, "AXRole") as? String ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXTextField" || role == "AXComboBox" || role == "AXSearchField" {
                let above = value(node, "AXParent").map { text(value($0 as! AXUIElement, "AXRole")) } ?? "none"
                names.append([role, text(value(node, "AXDescription")), text(value(node, "AXTitle")), text(value(node, "AXValue")), "in " + above].joined(separator: " | "))
            }
            queue += children(node)
        }
        return names
    }

    func enhance() -> [String: Any] {
        let result = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return ["enhanced": Int(result.rawValue)]
    }

    func about() -> [String: Any] {
        guard let window = largest(value(app, "AXWindows") as? [AXUIElement] ?? []) else {
            return ["error": "no window"]
        }
        find(in: window)
        let place = frame(window)
        let times = (0..<200).compactMap { _ in ask()?.2 }.sorted()
        return [
            "label": label, "elements_before": before, "walk_us": walk, "questions": times.count,
            "question_middle_us": times.isEmpty ? -1 : times[times.count / 2],
            "question_slowest_us": times.last ?? -1, "text_fields_elements_known": fields(in: window), "names": fieldNames(in: window),
            "x": Int(place.midX), "y": Int(place.maxY) - 30,
        ]
    }
}

func serveReads() {
    var reader: (pid_t, Reader)?
    while let asked = readLine() {
        let parts = asked.split(separator: " ").map(String.init)
        guard parts.count == 2, let app = NSRunningApplication.runningApplications(withBundleIdentifier: parts[1]).first else {
            line(["error": "not running"])
            continue
        }
        if reader?.0 != app.processIdentifier { reader = (app.processIdentifier, Reader(app.processIdentifier)) }
        switch parts[0] {
        case "about": line(reader!.1.about())
        case "enhance": line(reader!.1.enhance())
        default: line(reader!.1.read())
        }
    }
}

let source = CGEventSource(stateID: .hidSystemState)

func press(_ code: CGKeyCode, _ flags: CGEventFlags) {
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
        usleep(10_000)
    }
}

func serveHands() {
    while let asked = readLine() {
        let parts = asked.split(separator: " ", maxSplits: 1).map(String.init)
        let rest = parts.count > 1 ? parts[1] : ""
        let numbers = rest.split(separator: " ").compactMap { Double($0) }
        switch parts.first ?? "" {
        case "type": write(rest)
        case "key": press(CGKeyCode(numbers.first ?? 53), rest.contains("cmd") ? .maskCommand : [])
        case "click":
            let point = CGPoint(x: numbers[0], y: numbers[1])
            for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
                usleep(30_000)
            }
        default: break
        }
        print("ok")
    }
}

switch CommandLine.arguments.dropFirst().first ?? "" {
case "read": serveReads()
case "hands": serveHands()
case "access": print("accessibility \(AXIsProcessTrusted())")
default:
    print("read | hands | access")
    exit(2)
}
