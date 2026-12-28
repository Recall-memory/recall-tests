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

final class Reader {
    let app: AXUIElement
    var field: AXUIElement?
    var fieldWindow: AXUIElement?
    var label = "none"
    var before = -1
    var walk = -1
    var known: [AXUIElement] = []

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
        guard let windows = value(app, "AXWindows") as? [AXUIElement],
            let window = windows.first(where: { !["none", ""].contains(text(value($0, "AXTitle"))) })
        else {
            return ["error": "no window"]
        }
        var answer: [String: Any] = [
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

    func several(_ element: AXUIElement, _ names: [String]) -> [AnyObject]? {
        var found: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &found)
        guard result == .success, let all = found as? [AnyObject], all.count == names.count else { return nil }
        return all
    }

    func bar(in window: AXUIElement) -> (AXUIElement?, Int) {
        var queue = [window]
        var index = 0
        while index < queue.count, index < 2000 {
            let node = queue[index]
            index += 1
            guard let both = several(node, ["AXRole", "AXChildren"]) else { continue }
            let role = both[0] as? String ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXTextField" { return (node, index - 1) }
            queue += both[1] as? [AXUIElement] ?? []
        }
        return (nil, index)
    }

    func many() -> [String: Any] {
        var listed: [AXUIElement] = []
        let listing = microseconds { listed = value(app, "AXWindows") as? [AXUIElement] ?? [] }
        var bars: [AXUIElement] = []
        var searches: [Int] = []
        var before: [Int] = []
        for window in listed {
            var found: (AXUIElement?, Int) = (nil, 0)
            searches.append(microseconds { found = bar(in: window) })
            before.append(found.1)
            if let one = found.0 { bars.append(one) }
        }
        var single: [Int] = []
        var rounds: [Int] = []
        for _ in 0..<50 {
            var sum = 0
            for one in bars {
                let took = microseconds { _ = several(one, ["AXRole", "AXValue", "AXFocused", "AXWindow"]) }
                single.append(took)
                sum += took
            }
            rounds.append(sum)
            usleep(20_000)
        }
        single.sort()
        rounds.sort()
        return [
            "windows": listed.count, "listing_us": listing, "fields": bars.count,
            "search_us": searches, "search_sum_us": searches.reduce(0, +), "elements_before": before,
            "question_middle_us": single.isEmpty ? -1 : single[single.count / 2],
            "question_slowest_us": single.last ?? -1,
            "all_windows_middle_us": rounds[rounds.count / 2], "all_windows_slowest_us": rounds.last ?? -1,
        ]
    }

    func mark() -> [String: Any] {
        known = value(app, "AXWindows") as? [AXUIElement] ?? []
        return ["windows": known.count]
    }

    func fresh() -> [String: Any] {
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            let listed = value(app, "AXWindows") as? [AXUIElement] ?? []
            guard let window = listed.first(where: { one in !known.contains { CFEqual($0, one) } }) else {
                usleep(10_000)
                continue
            }
            known = listed
            var found: (AXUIElement?, Int) = (nil, 0)
            let first = microseconds { found = bar(in: window) }
            let firstFound = found.0 != nil
            let second = microseconds { found = bar(in: window) }
            guard let field = found.0 else {
                return ["first_us": first, "first_found": firstFound, "second_us": second, "second_found": false]
            }
            var asked: [Int] = []
            var unanswered = 0
            for _ in 0..<20 {
                var answer: [AnyObject]?
                asked.append(microseconds { answer = several(field, ["AXRole", "AXValue", "AXFocused", "AXWindow"]) })
                if answer == nil { unanswered += 1 }
                usleep(20_000)
            }
            asked.sort()
            return [
                "first_us": first, "first_found": firstFound, "second_us": second, "second_found": true,
                "elements_before": found.1, "question_middle_us": asked[asked.count / 2],
                "question_slowest_us": asked.last ?? -1, "unanswered": unanswered,
            ]
        }
        return ["error": "no new window"]
    }

    func look(_ queue: inout [AXUIElement], _ read: inout Int, _ silent: inout Int) -> AXUIElement? {
        let end = DispatchTime.now().uptimeNanoseconds + 100_000_000
        while !queue.isEmpty, read < 300, DispatchTime.now().uptimeNanoseconds < end {
            let node = queue.removeFirst()
            read += 1
            AXUIElementSetMessagingTimeout(node, 0.25)
            guard let both = several(node, ["AXRole", "AXChildren"]) else {
                silent += 1
                continue
            }
            let role = both[0] as? String ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXTextField" { return node }
            queue += both[1] as? [AXUIElement] ?? []
        }
        return nil
    }

    func timed(goesOn: Bool, soon: Bool) -> [String: Any] {
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            let listed = value(app, "AXWindows") as? [AXUIElement] ?? []
            guard let window = listed.first(where: { one in !known.contains { CFEqual($0, one) } }) else {
                usleep(10_000)
                continue
            }
            known = listed
            let began = Date()
            var queue = [window]
            var (read, silent, looks) = (0, 0, 0)
            while Date().timeIntervalSince(began) < 12 {
                looks += 1
                let lookedAt = Date()
                if look(&queue, &read, &silent) != nil {
                    return ["ms": Int(Date().timeIntervalSince(began) * 1000), "looks": looks, "silent": silent, "found": true]
                }
                if !goesOn || queue.isEmpty || read >= 300 { (queue, read) = ([window], 0) }
                let pause = soon ? 0.25 : max(0, 2 - Date().timeIntervalSince(lookedAt))
                usleep(UInt32(pause * 1_000_000))
            }
            return ["ms": 12_000, "looks": looks, "silent": silent, "found": false]
        }
        return ["error": "no new window"]
    }

    func batch() -> [String: Any] {
        let listed = value(app, "AXWindows") as? [AXUIElement] ?? []
        let new = listed.filter { one in !known.contains { CFEqual($0, one) } }
        known = listed
        var first: [Int] = []
        var second: [Int] = []
        var without = 0
        for window in new {
            var found: (AXUIElement?, Int) = (nil, 0)
            first.append(microseconds { found = bar(in: window) })
            if found.0 == nil { without += 1 }
        }
        for window in new { second.append(microseconds { _ = bar(in: window) }) }
        return ["first_us": first, "second_us": second, "first_without_field": without]
    }

    func enhance() -> [String: Any] {
        let result = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return ["enhanced": Int(result.rawValue)]
    }

    func about() -> [String: Any] {
        guard let window = (value(app, "AXWindows") as? [AXUIElement])?.first else { return ["error": "no window"] }
        find(in: window)
        var place = CGPoint.zero
        var size = CGSize.zero
        if let at = value(window, "AXPosition"), let area = value(window, "AXSize") {
            AXValueGetValue(at as! AXValue, .cgPoint, &place)
            AXValueGetValue(area as! AXValue, .cgSize, &size)
        }
        let times = (0..<200).compactMap { _ in ask()?.2 }.sorted()
        return [
            "label": label, "elements_before": before, "walk_us": walk, "questions": times.count,
            "question_middle_us": times.isEmpty ? -1 : times[times.count / 2],
            "question_slowest_us": times.last ?? -1, "text_fields_elements_known": fields(in: window),
            "x": Int(place.x + size.width / 2), "y": Int(place.y + size.height / 2),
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
        case "many": line(reader!.1.many())
        case "mark": line(reader!.1.mark())
        case "fresh": line(reader!.1.fresh())
        case "batch": line(reader!.1.batch())
        case "again": line(reader!.1.timed(goesOn: false, soon: false))
        case "sooner": line(reader!.1.timed(goesOn: false, soon: true))
        case "onward": line(reader!.1.timed(goesOn: true, soon: true))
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
