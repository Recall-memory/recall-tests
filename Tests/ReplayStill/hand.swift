import AppKit
import ApplicationServices

let words = Array(CommandLine.arguments.dropFirst())
let environment = ProcessInfo.processInfo.environment
guard environment["RECALL_CLOUD_JOB"] == "1", let pid = environment["HAND_PID"].flatMap(Int32.init),
    let command = words.first
else {
    print("Only for cloud Macs.")
    exit(3)
}
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 5)

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &found)
    return result == .success ? found : nil
}

func text(_ element: AXUIElement, _ name: String) -> String {
    value(element, name) as? String ?? ""
}

func children(_ element: AXUIElement, _ name: String = "AXChildren") -> [AXUIElement] {
    value(element, name) as? [AXUIElement] ?? []
}

struct Found {
    var element: AXUIElement
    var role: String
    var shown: String
    var id: String
    var more: String
}

func everything() -> [Found] {
    var queue = children(app, "AXWindows")
    var found: [Found] = []
    while found.count < 3000, !queue.isEmpty {
        let element = queue.removeFirst()
        let role = text(element, "AXRole")
        let words = [text(element, "AXTitle"), text(element, "AXDescription")]
        let plain = text(element, "AXValue")
        let content = plain.isEmpty ? text(element, "AXValueDescription") : plain
        let names = role == "AXStaticText" ? [content] + words : words
        found.append(
            Found(
                element: element,
                role: role,
                shown: names.first { !$0.isEmpty } ?? "",
                id: text(element, "AXIdentifier"),
                more: content
            )
        )
        queue += children(element)
    }
    return found
}

func press(_ element: AXUIElement) -> Never {
    let result = AXUIElementPerformAction(element, "AXPress" as CFString)
    print("pressed, \(result.rawValue)")
    exit(result == .success ? 0 : result == .cannotComplete ? 11 : 1)
}

switch command {
case "apps":
    print("Recall  (process \(pid))")
case "list":
    let all = everything()
    guard !all.isEmpty else {
        print("no window")
        exit(1)
    }
    for item in all where !item.shown.isEmpty || !item.id.isEmpty {
        let kind = item.role.dropFirst(2).lowercased()
        var line = "\(kind) \"\(item.shown)\"" + (item.id.isEmpty ? "" : " #\(item.id)")
        if !item.more.isEmpty, item.more != item.shown { line += " = \(item.more)" }
        print(line)
    }
case "press" where words.count == 3:
    let hits = everything().filter { item in
        var actions: CFArray?
        AXUIElementCopyActionNames(item.element, &actions)
        guard (actions as? [String])?.contains("AXPress") == true else { return false }
        return words[2].hasPrefix("#") ? item.id == words[2].dropFirst() : item.shown == words[2]
    }
    guard hits.count == 1, let hit = hits.first else {
        print("\(hits.count) fit")
        exit(hits.isEmpty ? 4 : 5)
    }
    press(hit.element)
case "icon-menu" where words.count == 3:
    guard let bar = value(app, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID(),
        let icon = children(unsafeBitCast(bar, to: AXUIElement.self)).first
    else {
        print("no menu bar icon")
        exit(4)
    }
    AXUIElementSetMessagingTimeout(icon, 1)
    AXUIElementPerformAction(icon, "AXPress" as CFString)
    for _ in 0..<30 {
        usleep(150_000)
        let items = children(icon).flatMap { children($0) }
        if let item = items.first(where: { text($0, "AXTitle") == words[2] }) {
            AXUIElementSetMessagingTimeout(item, 5)
            press(item)
        }
    }
    print("the menu has no such line")
    exit(4)
default:
    print("unknown command")
    exit(2)
}
