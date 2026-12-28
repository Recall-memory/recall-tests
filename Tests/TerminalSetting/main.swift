import AppKit
import ApplicationServices

setbuf(stdout, nil)
var virtual: Int32 = 0
var size = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &virtual, &size, nil, 0) == 0, virtual == 1,
    ProcessInfo.processInfo.environment["RECALL_CLOUD_JOB"] == "1",
    CommandLine.arguments.count == 2
else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}
let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let terminal = "com.apple.Terminal"
let programs = ["sleep", "Python", "python"]

func stop(_ code: Int32, _ words: String) -> Never {
    print("STOPPED \(code): \(words)")
    exit(code)
}

func run(_ path: String, _ arguments: [String]) -> String {
    let task = Process()
    let pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = arguments
    task.standardOutput = pipe
    task.standardError = pipe
    do { try task.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    let answer = AXUIElementCopyAttributeValue(element, name as CFString, &found)
    return answer == .success ? found : nil
}

func text(_ element: AXUIElement, _ name: String) -> String {
    value(element, name) as? String ?? ""
}

func inside(_ start: AXUIElement) -> [AXUIElement] {
    var all = [start]
    var index = 0
    while index < all.count, all.count < 4000 {
        all += value(all[index], "AXChildren") as? [AXUIElement] ?? []
        index += 1
    }
    return all
}

func named(_ element: AXUIElement) -> String {
    [text(element, "AXTitle"), text(element, "AXDescription")].first { !$0.isEmpty } ?? ""
}

func find(_ start: AXUIElement, _ roles: [String], _ name: String) -> AXUIElement? {
    inside(start).first { roles.contains(text($0, "AXRole")) && named($0) == name }
}

func wait(_ seconds: Double, _ ready: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if ready() { return true }
        usleep(200_000)
    }
    return ready()
}

func press(_ element: AXUIElement, _ what: String) {
    let answer = AXUIElementPerformAction(element, "AXPress" as CFString)
    print("PRESSED \(what) \(answer.rawValue)")
    usleep(700_000)
}

func isOn(_ box: AXUIElement) -> Bool {
    (value(box, "AXValue") as? NSNumber)?.intValue == 1
}

func app() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: terminal)
        .first { !$0.isTerminated }
}

func root() -> AXUIElement {
    guard let pid = app()?.processIdentifier else { stop(10, "Terminal isn't running") }
    return AXUIElementCreateApplication(pid)
}

func windows() -> [AXUIElement] {
    value(root(), "AXWindows") as? [AXUIElement] ?? []
}

func open(_ name: String) {
    let file = work.appendingPathComponent("\(name).command")
    let words = """
        #!/bin/bash
        echo $$ >> '\(work.path)/pids'
        printf '\\033]0;%s\\007' '\(name) window'
        while true; do
          /bin/sleep 1.2
          /usr/bin/python3 -c 'import time; time.sleep(1.2)'
        done
        """
    do {
        try words.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    } catch { stop(11, "Couldn't write \(name)") }
    _ = run("/usr/bin/open", ["-a", "Terminal", file.path])
    guard wait(30, { windows().contains { text($0, "AXTitle").contains("\(name) window") } }) else {
        stop(12, "No window called \(name): \(windows().map { text($0, "AXTitle") })")
    }
    sleep(3)
}

func titles(_ name: String, _ when: String) -> Bool {
    var seen: [String: Int] = [:]
    for _ in 0..<48 {
        for window in windows() where text(window, "AXTitle").contains("\(name) window") {
            seen[text(window, "AXTitle"), default: 0] += 1
        }
        usleep(250_000)
    }
    let shown = seen.keys.contains { title in programs.contains { title.contains($0) } }
    let word = shown ? "SHOWN" : "not shown"
    print("TITLES \(name), \(when): \(seen.count) different, program name \(word)")
    for (title, count) in seen.sorted(by: { $0.value > $1.value }).prefix(6) {
        print("  \(count) x \(title)")
    }
    if seen.isEmpty { stop(13, "The window \(name) is gone") }
    return shown
}

func picture(_ name: String) {
    let file = work.appendingPathComponent("\(name).png").path
    let answer = run("/usr/sbin/screencapture", ["-x", file])
    let there = FileManager.default.fileExists(atPath: file)
    print("PICTURE \(name) \(there ? "saved" : "missing") \(answer)")
}

func describe(_ start: AXUIElement) {
    for item in inside(start).prefix(400) where !named(item).isEmpty {
        print("  \(text(item, "AXRole")) \(named(item).prefix(80))")
    }
}

func settings() -> AXUIElement? {
    windows().first { find($0, ["AXButton"], "Profiles") != nil }
}

let version = run("/usr/bin/sw_vers", ["-productVersion"])
print("MACOS \(version) ALLOWED TO CLICK \(AXIsProcessTrusted())")
guard AXIsProcessTrusted() else { stop(14, "This Mac doesn't let the script click") }

open("first")
let before = titles("first", "before")
picture("1-before")

app()?.activate()
sleep(1)
let menu = ["Settings…", "Settings...", "Settings", "Preferences…"]
guard
    let item = inside(root()).first(where: {
        text($0, "AXRole") == "AXMenuItem" && menu.contains(named($0))
    })
else {
    describe(root())
    stop(16, "No Settings in the menu")
}
press(item, "menu \(named(item))")
guard wait(10, { settings() != nil }), let window = settings() else {
    windows().forEach(describe)
    picture("2-no-settings")
    stop(17, "No settings window with Profiles")
}
guard let profiles = find(window, ["AXButton"], "Profiles") else { stop(18, "No Profiles") }
press(profiles, "Profiles")

func tab() -> AXUIElement? {
    settings().flatMap { find($0, ["AXRadioButton", "AXTab", "AXButton"], "Window") }
}
guard wait(10, { tab() != nil }), let pane = tab() else {
    settings().map(describe)
    picture("2-no-window-tab")
    stop(19, "No Window tab")
}
let standard = run("/usr/bin/defaults", ["read", terminal, "Default Window Settings"])
let rows = (settings().map(inside) ?? []).filter {
    text($0, "AXRole") == "AXRow" && (value($0, "AXSelected") as? Bool ?? false)
}
let chosen = rows.flatMap(inside).map { text($0, "AXValue") }.filter { !$0.isEmpty }
print("DEFAULT PROFILE \(standard) CHOSEN \(chosen)")
press(pane, "Window")

func box(_ name: String) -> AXUIElement? {
    settings().flatMap { find($0, ["AXCheckBox"], name) }
}
let wanted = ["Active process name", "Arguments"]
let ready = wait(10) { wanted.allSatisfy { box($0) != nil } }
print("CHECKBOXES IN THE WINDOW TAB")
for item in settings().map(inside) ?? [] where text(item, "AXRole") == "AXCheckBox" {
    print("  \(isOn(item) ? "on " : "off") \(named(item))")
}
picture("2-window-tab-before")
guard ready else {
    settings().map(describe)
    stop(20, "The names are different here")
}
for name in wanted {
    guard let one = box(name) else { stop(21, "\(name) is gone") }
    guard value(one, "AXEnabled") as? Bool ?? true else {
        print("GRAY, can't be clicked: \(name)")
        continue
    }
    if isOn(one) { press(one, name) } else { print("ALREADY OFF \(name)") }
    guard wait(5, { box(name).map(isOn) == false }) else {
        picture("3-stays-on")
        stop(22, "\(name) stays on")
    }
    print("OFF \(name)")
}
picture("3-window-tab-after")

let atOnce = titles("first", "right after the click")
open("second")
let newWindow = titles("second", "a new window, Terminal not restarted")
picture("4-after")

let pids = (try? String(contentsOf: work.appendingPathComponent("pids"), encoding: .utf8)) ?? ""
for pid in pids.split(separator: "\n").compactMap({ Int32($0) }) where pid > 1 {
    kill(pid, SIGTERM)
}
sleep(4)
app()?.terminate()
if !wait(20, { app() == nil }) {
    picture("5-still-open")
    stop(23, "Terminal didn't quit")
}
sleep(2)
open("third")
let restarted = titles("third", "after quitting and opening Terminal")
picture("5-after-restart")

func word(_ shown: Bool) -> String { shown ? "shown" : "gone" }
print("RESULT macOS \(version), the program's name: before \(word(before))")
print("  at once \(word(atOnce)), in a new window \(word(newWindow))")
print("  after quitting and opening Terminal \(word(restarted))")
guard before else { stop(24, "The program name wasn't in the title to begin with") }
exit(restarted ? 25 : 0)
