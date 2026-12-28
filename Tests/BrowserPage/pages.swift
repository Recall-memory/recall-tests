import AppKit
import ApplicationServices

setbuf(stdout, nil)
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let browserID = "com.apple.Safari"
var failed = 0

func say(_ step: String, _ worked: Bool, _ more: String = "") {
    print("\(worked ? "ok    " : "FAILED") \(step)\(more.isEmpty ? "" : ": \(more)")")
    if !worked { failed += 1 }
}

func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

func until(_ seconds: Double, _ isDone: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if isDone() { return true }
        wait(0.2)
    }
    return isDone()
}

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success ? found : nil
}

func text(_ element: AXUIElement, _ name: String) -> String { value(element, name) as? String ?? "" }

func find(_ root: AXUIElement, _ matches: (AXUIElement) -> Bool) -> AXUIElement? {
    var queue = [root], index = 0
    while index < queue.count, index < 6_000 {
        let element = queue[index]
        if matches(element) { return element }
        queue += value(element, "AXChildren") as? [AXUIElement] ?? []
        index += 1
    }
    return nil
}

func isNamed(_ element: AXUIElement, _ name: String) -> Bool {
    ["AXTitle", "AXDescription", "AXValue", "AXFilename"].contains { text(element, $0) == name }
}

func middle(_ element: AXUIElement) -> CGPoint? {
    guard let place = value(element, "AXPosition"), let size = value(element, "AXSize") else { return nil }
    var point = CGPoint.zero, area = CGSize.zero
    AXValueGetValue(place as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &area)
    guard area.width > 0, area.height > 0 else { return nil }
    return CGPoint(x: point.x + area.width / 2, y: point.y + area.height / 2)
}

func click(_ element: AXUIElement?, times: Int = 1) -> Bool {
    guard let element, let point = middle(element) else { return false }
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    wait(0.2)
    for time in 1...times {
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(time))
            event?.post(tap: .cghidEventTap)
            wait(0.05)
        }
    }
    return true
}

func browser() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: browserID).first }

func windows() -> [Int: String] {
    guard let number = browser()?.processIdentifier,
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [:] }
    var found: [Int: String] = [:]
    for each in list {
        guard (each[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == number,
            (each[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
            let id = (each[kCGWindowNumber as String] as? NSNumber)?.intValue,
            let bounds = each[kCGWindowBounds as String] as? [String: Any],
            ((bounds["Height"] as? NSNumber)?.doubleValue ?? 0) > 150
        else { continue }
        found[id] = each[kCGWindowName as String] as? String ?? "no title"
    }
    return found
}

func shows(_ words: String) -> Bool { windows().values.contains { $0.contains(words) } }
func listed() -> String { "\(windows().count) windows, titles \(windows().values.sorted())" }

func follow(_ numbers: [Int], _ what: String) {
    var past = 0
    for seconds in [0, 1, 2, 3] {
        wait(Double(seconds))
        past += seconds
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        for number in numbers {
            let own = list.first { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == number }
            let isShown = (own?[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
            let title = own?[kCGWindowName as String] as? String ?? "none"
            print("list   \(what), \(past) s later: \(own == nil ? "not listed" : isShown ? "listed, on the screen" : "listed, not on the screen"), title \(title), memory \(own?[kCGWindowMemoryUsage as String] ?? "none"), alpha \(own?[kCGWindowAlpha as String] ?? "none")")
        }
    }
}

func away(_ what: String) {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    let own = list.filter {
        ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == browser()?.processIdentifier
            && ($0[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue != true
    }
    print("away   \(what): \(own.count) windows not on the screen")
    for each in own {
        let bounds = each[kCGWindowBounds as String] as? [String: Any] ?? [:]
        print("away     layer \(each[kCGWindowLayer as String] ?? "none"), \(bounds["Width"] ?? "?") x \(bounds["Height"] ?? "?"), title \(each[kCGWindowName as String] as? String ?? "none")")
    }
}

func application() -> AXUIElement { AXUIElementCreateApplication(browser()?.processIdentifier ?? -1) }

func start(_ number: Int) {
    var button: AXUIElement?, looks = 0
    let isThere = until(15) {
        looks += 1
        button = find(application()) { text($0, "AXRole") == "AXButton" && isNamed($0, "Start") }
        return button.flatMap(middle) != nil
    }
    say("Start is there on page \(number)", isThere, "\(looks) looks")
    say("click Start on page \(number)", click(button))
    say("page \(number) runs", until(10) { shows("Page \(number) running") }, listed())
}

func menu(_ name: String, _ item: String) -> Bool {
    guard let bar = value(application(), "AXMenuBar") else { return false }
    let title = find(bar as! AXUIElement) { text($0, "AXRole") == "AXMenuBarItem" && isNamed($0, name) }
    guard let title, click(title) else { return false }
    wait(1)
    return click(find(title) { text($0, "AXRole") == "AXMenuItem" && isNamed($0, item) })
}

func corner(_ name: String) -> Bool {
    guard let window = (value(application(), "AXWindows") as? [AXUIElement])?.first(where: { value($0, "AXMinimized") as? Bool != true }),
        let button = value(window, name)
    else { return false }
    return click((button as! AXUIElement))
}

print("may click \(AXIsProcessTrusted()), may read titles \(CGPreflightScreenCaptureAccess())")
let setup = NSWorkspace.OpenConfiguration()
NSWorkspace.shared.open(
    [folder.appendingPathComponent("page-1.html")], withApplicationAt: URL(fileURLWithPath: "/Applications/Safari.app"),
    configuration: setup)
say("page 1 opens", until(40) { shows("Page 1") }, listed())
wait(3)
away("page 1 is open")
start(1)
say("page 1 ends by itself", until(20) { shows("Page 1 ended") }, listed())
start(1)

let link = find(application()) { text($0, "AXRole") == "AXLink" && (isNamed($0, "Second page") || find($0) { isNamed($0, "Second page") } != nil) }
say("click the link to page 2", click(link))
say("page 2 opens", until(15) { shows("Page 2") }, listed())
wait(2)
start(2)

let first = windows().keys.sorted()
say("click the yellow button", corner("AXMinimizeButton"))
say("the window leaves the screen", until(8) { windows().isEmpty }, listed())
follow(first, "after yellow")
away("minimized")
let titles = (value(application(), "AXWindows") as? [AXUIElement] ?? []).map { text($0, "AXTitle") }
say("the page goes on in the Dock", titles.contains { $0.contains("Page 2 running") }, "\(titles)")
let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
let picture = find(AXUIElementCreateApplication(dock?.processIdentifier ?? -1)) { text($0, "AXSubrole") == "AXMinimizedWindowDockItem" }
say("click the picture in the Dock", click(picture))
say("the window comes back", until(8) { shows("Page 2") }, listed())
wait(1)
let second = windows().keys.sorted()
say("it kept its number", first == second)
say("click the red button", corner("AXCloseButton"))
say("no window is left", until(8) { windows().isEmpty }, listed())
follow(second, "after red")
away("closed")

browser()?.activate()
wait(1)
say("File, New Private Window", menu("File", "New Private Window"))
say("one window opens", until(15) { windows().count == 1 }, listed())
let own = windows().keys.first
wait(2)
say("File, Open File…", menu("File", "Open File…"))
wait(3)
for isDown in [true, false] {
    let key = CGEvent(keyboardEventSource: nil, virtualKey: 4, keyDown: isDown)
    key?.flags = [.maskShift, .maskCommand]
    key?.post(tap: .cghidEventTap)
}
wait(2)
say("double-click the folder", click(find(application()) { isNamed($0, folder.lastPathComponent) }, times: 2))
wait(2)
say("double-click page 3", click(find(application()) { isNamed($0, "page-3.html") || isNamed($0, "page-3") }, times: 2))
say("page 3 opens", until(15) { shows("Page 3") }, listed())
say("it is in the same window, the only one", windows().count == 1 && windows().keys.first == own)
wait(2)
start(3)
away("private window is open")
let third = windows().keys.sorted()
say("click the red button", corner("AXCloseButton"))
say("no window is left", until(8) { windows().isEmpty }, listed())
follow(third, "after red, private")
away("private window is closed")
say("Safari, Quit Safari", menu("Safari", "Quit Safari"))
say("Safari is gone", until(15) { browser() == nil })
print(failed == 0 ? "ALL STEPS WORKED" : "\(failed) steps failed")
exit(failed == 0 ? 0 : 1)
