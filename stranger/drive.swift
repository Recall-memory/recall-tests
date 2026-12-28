import AppKit
import ApplicationServices
import Vision

setvbuf(stdout, nil, _IOLBF, 0)
let settings = ProcessInfo.processInfo.environment
let volume = settings["WALK_VOLUME"] ?? "Recall"
let folder = settings["WALK_DIR"] ?? "/tmp"
let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "film"
let installed = "/Applications/Recall.app"

func event(_ kind: String, _ text: String = "") {
    print("EVT\t\(String(format: "%.2f", Date().timeIntervalSince1970))\t\(kind)\t\(text)")
}
func say(_ text: String) { print("LOG\t\(text)") }

func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
}
func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
    guard let v = attribute(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(v, to: AXUIElement.self)
}
func kids(_ e: AXUIElement, _ name: String = "AXChildren") -> [AXUIElement] { attribute(e, name) as? [AXUIElement] ?? [] }
func role(_ e: AXUIElement) -> String { attribute(e, "AXRole") as? String ?? "?" }
func identifier(_ e: AXUIElement) -> String { attribute(e, "AXIdentifier") as? String ?? "" }
func words(_ e: AXUIElement) -> [String] {
    ["AXTitle", "AXDescription", "AXValue", "AXLabel"].compactMap { attribute(e, $0) as? String }.filter { !$0.isEmpty }
}
func frame(_ e: AXUIElement) -> CGRect? {
    guard let p = attribute(e, "AXPosition"), let s = attribute(e, "AXSize") else { return nil }
    var point = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &point); AXValueGetValue(s as! AXValue, .cgSize, &size)
    return size.width > 0 && size.height > 0 ? CGRect(origin: point, size: size) : nil
}
func collect(_ roots: [AXUIElement], _ yes: (AXUIElement) -> Bool) -> [AXUIElement] {
    var queue = roots, i = 0, hits: [AXUIElement] = []
    let end = Date().addingTimeInterval(4)
    while i < queue.count, i < 4000, Date() < end {
        if yes(queue[i]) { hits.append(queue[i]) }
        queue += kids(queue[i]); i += 1
    }
    return hits
}
func app(_ pid: pid_t) -> AXUIElement {
    let e = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(e, 3)
    return e
}
func windows(_ pid: pid_t) -> [AXUIElement] { kids(app(pid), "AXWindows") }
func running(_ bundle: String) -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first { !$0.isTerminated }
}
func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
@discardableResult func wait(_ limit: Double, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(limit)
    while Date() < end { if done() { return true }; spin(0.25) }
    return done()
}
func patient(_ text: String, _ limit: Double, _ done: () -> Bool) -> Bool {
    event("wait", text); let ok = wait(limit, done); event("go"); return ok
}
@discardableResult func tool(_ path: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    let end = Date().addingTimeInterval(60)
    while p.isRunning, Date() < end { spin(0.05) }
    if p.isRunning { p.terminate(); return -2 }
    return p.terminationStatus
}
func picture(_ name: String) { tool("/usr/sbin/screencapture", ["-x", "\(folder)/pics/\(name).png"]) }

var pointer = CGPoint(x: 640, y: 560)
func post(_ type: CGEventType, _ at: CGPoint, clicks: Int64 = 1) {
    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)
    e?.flags = []
    e?.setIntegerValueField(.mouseEventClickState, value: clicks)
    e?.post(tap: .cghidEventTap)
}
func glide(_ to: CGPoint, _ seconds: Double = 0.7, _ type: CGEventType = .mouseMoved) {
    let from = pointer, steps = max(6, Int(seconds * 40))
    for i in 1...steps {
        let t = Double(i) / Double(steps), k = t * t * (3 - 2 * t)
        pointer = CGPoint(x: from.x + (to.x - from.x) * k, y: from.y + (to.y - from.y) * k)
        post(type, pointer); spin(seconds / Double(steps))
    }
}
func click(_ at: CGPoint, times: Int = 1) {
    glide(at); spin(0.35)
    for n in 1...times { post(.leftMouseDown, at, clicks: Int64(n)); spin(0.07); post(.leftMouseUp, at, clicks: Int64(n)); spin(0.09) }
}
func drag(_ from: CGPoint, _ to: CGPoint) {
    glide(from); spin(0.4)
    post(.leftMouseDown, from); spin(0.35)
    glide(CGPoint(x: from.x + 12, y: from.y - 6), 0.3, .leftMouseDragged)
    glide(to, 1.6, .leftMouseDragged); spin(0.8)
    post(.leftMouseDragged, to); spin(0.1)
    post(.leftMouseUp, to); spin(0.4)
}
func handDrag(_ from: CGPoint, _ to: CGPoint, hold: Double) {
    let source = CGEventSource(stateID: .hidSystemState)
    func send(_ type: CGEventType, _ at: CGPoint, _ last: CGPoint) {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: .left)
        e?.setIntegerValueField(.mouseEventClickState, value: 1)
        e?.setDoubleValueField(.mouseEventPressure, value: type == .leftMouseUp ? 0 : 1)
        e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(at.x - last.x)); e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(at.y - last.y))
        e?.post(tap: .cghidEventTap)
    }
    glide(from); spin(0.6); send(.leftMouseDown, from, from); spin(hold)
    var last = from; let steps = 90
    for i in 1...steps {
        let t = Double(i) / Double(steps), at = CGPoint(x: (from.x + (to.x - from.x) * t).rounded(), y: (from.y + (to.y - from.y) * t).rounded())
        send(.leftMouseDragged, at, last); last = at; spin(0.03)
    }
    for _ in 0..<10 { send(.leftMouseDragged, to, to); spin(0.1) }
    send(.leftMouseUp, to, to); pointer = to; spin(0.5)
}
func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
@discardableResult func press(_ e: AXUIElement) -> Bool {
    guard let f = frame(e) else { return AXUIElementPerformAction(e, "AXPress" as CFString) == .success }
    click(center(f)); return true
}
let codes: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
    "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32,
    "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, " ": 49, ".": 47,
]
func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        e?.flags = flags; e?.post(tap: .cghidEventTap); spin(0.03)
    }
}
func type(_ text: String, _ pace: Double = 0.05) {
    for c in text {
        let small = Character(c.lowercased())
        guard let code = codes[small] else { continue }
        key(code, c == small ? [] : .maskShift); spin(pace)
    }
}

struct Pane { let owner: String, pid: pid_t, title: String, layer: Int, frame: CGRect }
func panes() -> [Pane] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard let b = w["kCGWindowBounds"] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), let pid = w["kCGWindowOwnerPID"] as? pid_t else { return nil }
        let program = NSRunningApplication(processIdentifier: pid)?.executableURL?.lastPathComponent
        return Pane(owner: program ?? w["kCGWindowOwnerName"] as? String ?? "?", pid: pid, title: w["kCGWindowName"] as? String ?? "", layer: w["kCGWindowLayer"] as? Int ?? 0, frame: r)
    }
}
func survey(_ at: String) {
    say("WINDOWS \(at): " + panes().filter { $0.layer != 25 && $0.layer != 24 && $0.owner != "Dock" }.map { "\($0.owner)|\($0.title)|\($0.layer)|\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: " ; "))
}
let asking = ["UserNotificationCenter", "universalAccessAuthWarn", "CoreServicesUIAgent"]
let guarding = ["SecurityAgent", "coreautha", "LocalAuthenticationRemoteService", "coreauthd", "authorizationhost"]
func shown(_ owners: [String]) -> Pane? { panes().first { p in owners.contains { p.owner.hasPrefix($0) } && p.frame.width > 150 && p.frame.height > 80 } }
func buttons(_ pid: pid_t, _ yes: (String) -> Bool) -> [AXUIElement] {
    collect(windows(pid)) { role($0) == "AXButton" && words($0).contains(where: yes) }
}
func tree(_ pid: pid_t, _ name: String) {
    say("TREE \(name): " + collect(windows(pid)) { !words($0).isEmpty }.prefix(70).compactMap { e in words(e).first.map { "\(role(e).dropFirst(2)):\($0.prefix(50))" } }.joined(separator: " | "))
}

let settingsApp = "com.apple.systempreferences"
func recallPid() -> pid_t? {
    NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.harsha0912.recall").first { !$0.isTerminated && $0.bundleURL?.path == installed }?.processIdentifier
}
func recallHas(_ yes: (AXUIElement) -> Bool) -> AXUIElement? { recallPid().flatMap { collect(windows($0), yes).first } }
func recallButton(_ label: String) -> AXUIElement? { recallHas { role($0) == "AXButton" && words($0).contains { $0.hasPrefix(label) } } }
func enabled(_ e: AXUIElement) -> Bool { attribute(e, "AXEnabled") as? Bool ?? true }
func welcome() -> AXUIElement? { recallPid().flatMap { windows($0).first { words($0).contains { $0 == "Welcome to Recall" || $0 == "Recall" } } } }
func allowed(_ permission: String) -> Bool { recallHas { words($0).contains { $0.hasPrefix("\(permission): Granted") } } != nil }
func show(_ window: AXUIElement?) {
    guard let window else { return }
    AXUIElementPerformAction(window, "AXRaise" as CFString)
    if let pid = recallPid(), NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, let f = frame(window) {
        click(CGPoint(x: f.midX + 60, y: f.minY + 13))
    }
    spin(0.5)
}
func settingsPane() -> Pane? {
    guard let pid = running(settingsApp)?.processIdentifier else { return nil }
    return panes().filter { $0.pid == pid && $0.layer == 0 }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
}
func closeSettings() {
    guard let pid = running(settingsApp)?.processIdentifier else { return }
    if let w = windows(pid).first, let b = element(w, "AXCloseButton") { press(b) }
    if !wait(3, { settingsPane() == nil }) { running(settingsApp)?.terminate(); wait(4) { settingsPane() == nil } }
}

func isSecret(_ e: AXUIElement) -> Bool { role(e) == "AXSecureTextField" || attribute(e, "AXSubrole") as? String == "AXSecureTextField" }
func passwordPid() -> pid_t? {
    if let q = shown(guarding) { return q.pid }
    guard let pid = running(settingsApp)?.processIdentifier else { return nil }
    return collect(windows(pid), isSecret).isEmpty ? nil : pid
}
func leavePassword() {
    guard let asker = passwordPid() else { return }
    event("password", "macOS asks for the Mac's password")
    spin(3.5); picture("password-\(Int(Date().timeIntervalSince1970))"); survey("password"); tree(asker, "password")
    if let cancel = buttons(asker, { $0 == "Cancel" }).first { press(cancel) } else { key(53) }
    if !wait(3, { passwordPid() == nil }) { key(53); wait(3) { passwordPid() == nil } }
}
func allowByScript(_ service: String) {
    event("note", "Nobody types a password here: a test script gives this access")
    say("ALLOW \(service) exit \(tool("/bin/bash", ["\(folder)/allow.sh", service]))")
    spin(2)
}
func reopenQuestion() -> AXUIElement? {
    let owners = [running(settingsApp)?.processIdentifier].compactMap { $0 } + panes().filter { p in asking.contains { p.owner.hasPrefix($0) } }.map(\.pid)
    for pid in owners { if let b = buttons(pid, { $0.hasPrefix("Quit") && $0.contains("Reopen") }).first { return b } }
    return nil
}
func recallSwitch() -> AXUIElement? {
    guard let pid = running(settingsApp)?.processIdentifier else { return nil }
    let all = windows(pid)
    if let direct = collect(all, { ["AXCheckBox", "AXSwitch"].contains(role($0)) && (words($0).contains { $0.hasPrefix("Recall") } || identifier($0).contains("Recall")) }).first { return direct }
    guard let label = collect(all, { role($0) == "AXStaticText" && words($0).contains("Recall") }).compactMap(frame).first else { return nil }
    return collect(all) { ["AXCheckBox", "AXSwitch"].contains(role($0)) }.first { e in frame(e).map { abs($0.midY - label.midY) < 14 && $0.minX > label.minX } ?? false }
}
func isOn(_ e: AXUIElement) -> Bool { (attribute(e, "AXValue") as? NSNumber)?.boolValue ?? false }

func dropPlace(_ s: Pane) -> CGPoint {
    let known = ["bash", "provisioner", "hosted-compute-agent", "osascript"]
    if let row = collect(windows(s.pid), { e in role(e) == "AXStaticText" && words(e).contains { w in known.contains { w.hasPrefix($0) } } }).compactMap(frame).first {
        return CGPoint(x: s.frame.minX + s.frame.width * 0.66, y: row.midY)
    }
    return CGPoint(x: s.frame.minX + s.frame.width * 0.66, y: s.frame.minY + 170)
}
func give(_ permission: String, _ service: String, done: () -> Bool) {
    guard pressRecall("\(permission): Allow") else { event("miss", "No button for \(permission)"); return allowByScript(service) }
    guard patient("System Settings opens", 25, { settingsPane() != nil }) else { event("miss", "System Settings didn't open"); return allowByScript(service) }
    let tile = { recallHas { e in words(e).contains { $0.hasSuffix("drag into the list") } }.flatMap(frame) }
    let pressed = Date()
    var before = ""
    let watch = {
        let now = "panel \(helper() != nil), \(everything())"
        if now != before { say("WATCH \(permission.prefix(6)) \(String(format: "%.2f", Date().timeIntervalSince(pressed))): \(now)"); before = now }
    }
    wait(12) { watch(); return tile() != nil }; wait(2.5) { watch(); return false }
    survey("\(permission) settings"); if let p = settingsPane() { tree(p.pid, "\(permission) settings") }
    picture("\(permission.prefix(6))-panel")
    if let from = tile(), let s = settingsPane() {
        let to = dropPlace(s)
        say("DRAG from \(center(from)) to \(to)"); drag(center(from), to)
    } else { event("miss", "Recall's drag panel wasn't there"); lost(permission) }
    wait(8) { passwordPid() != nil || reopenQuestion() != nil || done() }
    let locked = passwordPid() != nil
    if locked { leavePassword(); spin(1) }
    if !locked, let button = recallSwitch(), !isOn(button) { press(button); wait(5) { passwordPid() != nil }; if passwordPid() != nil { leavePassword() } }
    survey("\(permission) after the drag"); if let p = settingsPane() { tree(p.pid, "\(permission) after the drag") }
    if reopenQuestion() == nil, !done(), !(recallSwitch().map(isOn) ?? false) { allowByScript(service) }
    picture("\(permission.prefix(6))-given")
}
@discardableResult func answerAllow(_ limit: Double, _ look: Double) -> Bool {
    guard wait(limit, { shown(asking) != nil }), let q = shown(asking) else { return false }
    spin(look); survey("question"); tree(q.pid, "question"); picture("question-\(Int(Date().timeIntervalSince1970))")
    guard let yes = buttons(q.pid, { $0.hasPrefix("Allow") || $0 == "OK" }).first else { say("QUESTION no Allow button"); return false }
    press(yes)
    if !wait(3, { shown(asking) == nil }) { say("QUESTION mouse click didn't work"); AXUIElementPerformAction(yes, "AXPress" as CFString); wait(3) { shown(asking) == nil } }
    say("QUESTION answered \(shown(asking) == nil)")
    return shown(asking) == nil
}
func finderItem(_ names: [String], in title: String) -> CGRect? {
    guard let pid = running("com.apple.finder")?.processIdentifier else { return nil }
    let place = windows(pid).filter { words($0).contains { $0.hasPrefix(title) } }
    let hits = collect(place) { e in words(e).contains { names.contains($0) } || names.contains(attribute(e, "AXFilename") as? String ?? "") }
    let best = hits.first { role($0) == "AXImage" } ?? hits.first { ["AXTextField", "AXStaticText", "AXCell", "AXGroup"].contains(role($0)) }
    return best.flatMap(frame)
}
func finderWindow(_ title: String) -> CGRect? {
    guard let pid = running("com.apple.finder")?.processIdentifier else { return nil }
    return windows(pid).first { words($0).contains { $0.hasPrefix(title) } }.flatMap(frame)
}
func menuBarItem() -> AXUIElement? { recallPid().flatMap { element(app($0), "AXExtrasMenuBar") }.flatMap { kids($0).first } }

if mode == "clear" {
    print("TRUST AX \(AXIsProcessTrusted()) SCREEN \(CGPreflightScreenCaptureAccess())")
    survey("before"); answerAllow(3, 0.2); survey("after"); exit(0)
}

func stepInstall() {
    event("step", "1 Open the download")
    tool("/usr/bin/open", [NSHomeDirectory() + "/Downloads"]); wait(8) { finderItem(["Recall.dmg", "Recall"], in: "Downloads") != nil }; spin(1.5)
    if let f = finderItem(["Recall.dmg", "Recall"], in: "Downloads") { click(center(f), times: 2) } else { say("FINDER no Recall.dmg"); survey("downloads") }
    if !patient("The disk image opens", 20, { finderWindow(volume) != nil }) {
        event("note", "A script opened the disk image"); tool("/usr/bin/open", [NSHomeDirectory() + "/Downloads/Recall.dmg"]); wait(20) { finderWindow(volume) != nil }
    }
    spin(3); picture("disk")
    event("step", "1 Drag Recall into Applications")
    if let w = finderWindow(volume) {
        let a = finderItem(["Recall.app", "Recall"], in: volume).map(center) ?? CGPoint(x: w.minX + 180, y: w.minY + 242)
        let b = finderItem(["Applications"], in: volume).map(center) ?? CGPoint(x: w.minX + 480, y: w.minY + 242)
        say("INSTALL drag \(a) to \(b) window \(w)")
        drag(a, b)
        for n in 2...3 where !wait(6, { FileManager.default.fileExists(atPath: installed) }) {
            event("note", "The drag didn't start, try \(n)"); picture("drag-\(n - 1)-failed"); handDrag(a, b, hold: n == 2 ? 0.1 : 1.2)
        }
    }
    if FileManager.default.fileExists(atPath: installed) { event("good", "Recall was dragged into Applications") }
    let whole = { tool("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed]) == 0 }
    if !patient("Copying", 45, whole) {
        event("note", "No drag worked, a script copied Recall"); picture("drag-failed"); survey("drag failed")
        tool("/usr/bin/ditto", ["/Volumes/\(volume)/Recall.app", installed])
    }
    spin(1.5)
}
func opening(_ limit: Double) -> Bool { wait(limit) { shown(asking) != nil || welcome() != nil || menuBarItem() != nil } }
func openFromApplications(_ name: String) {
    tool("/usr/bin/open", ["-R", installed]); wait(8) { finderItem(["Recall.app", "Recall"], in: "Applications") != nil }; spin(1.5)
    if let f = finderItem(["Recall.app", "Recall"], in: "Applications") { click(center(f), times: 2) } else { say("FINDER no Recall in Applications"); survey("applications") }
    if !opening(25) {
        event("note", "The double-click didn't open Recall, a script did"); picture("\(name)-not-opened")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = [installed]; try? p.run()
        _ = opening(30)
    }
}
func answerDownloadQuestion(_ name: String) -> Bool {
    guard wait(6, { shown(["CoreServicesUIAgent"]) != nil }), let q = shown(["CoreServicesUIAgent"]) else { return false }
    spin(1); survey(name); tree(q.pid, name); picture(name)
    let text = collect(windows(q.pid)) { role($0) == "AXStaticText" }.flatMap(words).joined(separator: " / ")
    say("QUESTION TEXT \(text)"); event("question", "macOS asks whether to open Recall, checked by Apple \(text.contains("Apple checked it for malicious software and none was detected"))")
    guard let yes = buttons(q.pid, { $0 == "Open" }).first else { event("miss", "macOS's question has no Open button"); return true }
    press(yes)
    if !wait(4, { shown(["CoreServicesUIAgent"]) == nil }) { AXUIElementPerformAction(yes, "AXPress" as CFString); wait(4) { shown(["CoreServicesUIAgent"]) == nil } }
    return true
}
func stepOpen() {
    event("step", "Open Recall from Applications, the first time")
    openFromApplications("first-open")
    if !answerDownloadQuestion("first-open-question") { event("note", "macOS asked nothing at the first start") }
    if !wait(40, { welcome() != nil }) { event("miss", "The welcome window didn't come"); survey("no welcome"); picture("no-welcome") }
}
let safari = "com.apple.Safari"
func safariPid() -> pid_t? { running(safari)?.processIdentifier }
func links(_ yes: (AXUIElement) -> Bool) -> [AXUIElement] { safariPid().map { collect(windows($0)) { role($0) == "AXLink" && yes($0) } } ?? [] }
func address(_ e: AXUIElement) -> String { (attribute(e, "AXURL") as? URL)?.absoluteString ?? (attribute(e, "AXURL") as? NSURL)?.absoluteString ?? "" }
func pageShown(_ e: AXUIElement) -> CGRect? {
    guard let f = frame(e), let w = safariPid().flatMap({ windows($0).first }).flatMap(frame) else { return nil }
    return f.minY > w.minY + 60 && f.maxY < w.maxY - 10 && f.width > 20 ? f : nil
}
func downloaded() -> Bool {
    let place = NSHomeDirectory() + "/Downloads"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: place)) ?? []
    return names.contains("Recall.dmg") && !names.contains { $0.hasSuffix(".download") }
}
func safariQuestion() -> AXUIElement? { safariPid().flatMap { p in collect(windows(p)) { role($0) == "AXButton" && words($0).contains("Allow") }.first } }
func stepWeb() {
    event("step", "Open recall-memory.com in Safari")
    tool("/usr/bin/open", ["-a", "Safari", "https://recall-memory.com"])
    if !wait(60, { !links { words($0).contains("Download for Mac") || !address($0).isEmpty && address($0).hasSuffix("#install") }.isEmpty }) { event("miss", "The website's links weren't found"); survey("site"); if let p = safariPid() { tree(p, "site") } }
    spin(4); picture("site")
    let direct = { links { address($0).hasSuffix("/Recall.dmg") }.first }
    let top = links { address($0).hasSuffix("#install") && words($0).contains("Download for Mac") }.first ?? links { address($0).hasSuffix("#install") }.first
    let answer = {
        if let yes = safariQuestion() {
            picture("safari-question"); event("question", "Safari asks whether to allow downloads"); press(yes)
            if !wait(4, { safariQuestion() == nil }) { AXUIElementPerformAction(yes, "AXPress" as CFString); wait(4) { safariQuestion() == nil } }
        }
    }
    var ok = false
    if let top {
        press(top); let reacted = wait(10) { safariQuestion() != nil || downloaded() }; spin(1); picture("after-top-button")
        event("top", "Top button pressed: Safari reacted \(reacted)")
        answer()
        if reacted { ok = patient("Downloading", 120, downloaded) }
        event(ok ? "good" : "miss", ok ? "One press on the top button downloaded the file" : "One press on the top button didn't download the file")
    } else { event("miss", "No top download button") }
    wait(10) { direct() != nil }
    if let link = direct() { event("link", address(link)) } else { event("miss", "No direct download link") }
    if !ok, let link = direct() {
        if pageShown(link) == nil { event("note", "A script scrolled to the download button"); AXUIElementPerformAction(link, "AXScrollToVisible" as CFString); spin(2) }
        picture("download-button")
        if let f = pageShown(link) { click(center(f)) } else { event("note", "A script pressed the download button"); AXUIElementPerformAction(link, "AXPress" as CFString) }
        wait(8) { safariQuestion() != nil || downloaded() }
        answer()
        ok = patient("Downloading", 120, downloaded)
    }
    spin(3); picture("downloaded"); survey("downloaded")
    event(ok ? "good" : "miss", ok ? "Recall.dmg is in Downloads" : "The download didn't arrive")
    let steps = direct().flatMap(pageShown) != nil
    event(steps ? "good" : "miss", "The install steps are in sight: \(steps)")
}
func stepWelcome() {
    event("step", "2 The welcome window")
    show(welcome()); survey("welcome"); if let p = recallPid() { tree(p, "welcome") }
    picture("welcome")
    if let w = welcome().flatMap(frame) { glide(CGPoint(x: w.midX, y: w.midY), 0.8) }
    spin(7)
}
func stepAccessibility() {
    event("step", "3 Allow Accessibility")
    give("Accessibility", "kTCCServiceAccessibility", done: { allowed("Accessibility") })
    wait(4) { allowed("Accessibility") }
    spin(1.5); closeSettings(); show(welcome()); spin(2)
    picture("accessibility-done")
}
func covering(_ e: AXUIElement) -> String? {
    guard let f = frame(e), let top = panes().first(where: { $0.layer == 0 && $0.frame.contains(center(f)) }) else { return nil }
    return top.pid == recallPid() ? nil : top.owner
}
func pressRecall(_ label: String) -> Bool {
    for round in 1...3 {
        guard let e = recallButton(label) else { return false }
        guard let over = covering(e) else { press(e); return true }
        event("note", "\(over) lay over Recall's button, try \(round)"); picture("covered-\(round)")
        if let w = welcome(), let f = frame(w) { AXUIElementPerformAction(w, "AXRaise" as CFString); click(CGPoint(x: f.midX + 60, y: f.minY + 13)) }
        spin(1.5)
        if round == 2, let pid = recallPid() { NSRunningApplication(processIdentifier: pid)?.activate(options: []); spin(1.5) }
    }
    guard let e = recallButton(label) else { return false }
    event("note", "A script pressed Recall's covered button"); AXUIElementPerformAction(e, "AXPress" as CFString)
    return true
}
func restart() {
    event("note", "A script quit Recall and opened it again"); say("ON PURPOSE \(Int(Date().timeIntervalSince1970)): quit and open")
    if let p = recallPid() { NSRunningApplication(processIdentifier: p)?.terminate(); wait(15) { recallPid() == nil } }
    tool("/usr/bin/open", [installed]); _ = patient("Recall opens again", 30, { welcome() != nil })
}
func stepScreen() {
    event("step", "4 Allow screen recording")
    let before = recallPid()
    give("Screen & System Audio Recording", "kTCCServiceScreenCapture", done: { allowed("Screen & System Audio Recording") })
    wait(5) { reopenQuestion() != nil }
    if let again = reopenQuestion() {
        event("reopen", "macOS asks to quit and reopen Recall"); spin(3); picture("quit-reopen"); press(again)
        if !wait(4, { reopenQuestion() == nil }) { AXUIElementPerformAction(again, "AXPress" as CFString) }
        _ = patient("Recall opens again", 25, { recallPid() != nil && recallPid() != before && welcome() != nil })
    }
    if !allowed("Screen & System Audio Recording"), recallPid() == nil || recallPid() == before {
        restart()
    }
    spin(2); picture("open-again"); survey("open again"); closeSettings(); show(welcome()); spin(4)
    if !allowed("Accessibility") { event("miss", "Accessibility isn't shown as allowed") }
    if !allowed("Screen & System Audio Recording") { event("miss", "Screen recording isn't shown as allowed") }
}
func stepMicrophone() {
    event("step", "5 Allow the microphone")
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
    guard pressRecall("Microphone: ") else { event(settings["WALK_LEFT"] == "1" ? "note" : "miss", "No microphone button"); return }
    if !answerAllow(12, 3) {
        event("note", "No microphone question after the first press, \(front) was in front"); survey("no microphone question"); picture("no-microphone-question")
        _ = pressRecall("Microphone: ")
        if !answerAllow(12, 3) { event("miss", "No microphone question after two presses"); picture("no-microphone-question-2") }
    }
    if !wait(5, { allowed("Microphone") }) { allowByScript("kTCCServiceMicrophone"); restart(); show(welcome()) }
    spin(1.5)
    if !allowed("Microphone") { event("miss", "The microphone isn't shown as allowed") }
    picture("three-permissions")
}
func stepRest() {
    event("step", "6 The rest of the welcome window")
    show(welcome())
    guard let w = welcome().flatMap(frame) else { event("miss", "No welcome window"); return }
    glide(CGPoint(x: w.midX, y: w.midY)); spin(1)
    for _ in 0..<30 { CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -14, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap); spin(0.06) }
    spin(5); picture("welcome-end")
}
func stepStart() {
    event("step", "7 Start recording")
    guard pressRecall("Start recording") else { event("miss", "No Start recording button"); picture("no-start"); return }
    survey("right after Start recording")
    let asked = answerAllow(12, 4)
    for n in 1...3 {
        spin(n == 1 ? 0.5 : 2)
        let all = panes().filter { $0.layer == 0 && $0.frame.width > 200 }
        event("order", "\(n): \(all.prefix(3).map(\.owner).joined(separator: ", ")), in front \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")"); picture("untouched-\(n)")
    }
    event(asked ? "answered" : "note", asked ? "macOS asked about the private window picker" : "macOS didn't ask about the private window picker")
    if !wait(5, { recallButton("Open search") != nil }) { event("miss", "The last page didn't come") }
    show(welcome()); spin(5); picture("started")
    _ = pressRecall("Done")
    spin(1)
}
func stepNote() {
    event("step", "8 Write a note")
    answerAllow(0.5, 3)
    let file = NSHomeDirectory() + "/Documents/Note.txt"
    try? "\n".write(toFile: file, atomically: true, encoding: .utf8)
    tool("/usr/bin/open", ["-a", "TextEdit", file]); wait(12) { running("com.apple.TextEdit").map { !windows($0.processIdentifier).isEmpty } ?? false }; spin(1)
    if let p = running("com.apple.TextEdit")?.processIdentifier {
        if let area = collect(windows(p), { role($0) == "AXTextArea" }).first {
            if let f = frame(area) { click(CGPoint(x: f.midX, y: f.minY + 40)) }
            type("The purple harbor lantern is number 4417.", 0.06); spin(0.5)
            if !words(area).contains(where: { $0.contains("4417") }) {
                event("note", "A script put the text in"); AXUIElementSetAttributeValue(area, "AXValue" as CFString, "The purple harbor lantern is number 4417." as CFString)
            }
        } else { event("miss", "TextEdit has no text area") }
    }
    picture("note"); event("wait", "Recall saves the note"); spin(14); event("go")
}
func panelOpen() -> Bool { recallHas { identifier($0) == "recall.search.query" } != nil }
func found() -> AXUIElement? { recallHas { identifier($0).hasPrefix("recall.search.row.") && words($0).contains { $0.contains("4417") || $0.contains("lantern") } } }
func stepSearch() {
    event("step", "9 Option-F and the first search")
    answerAllow(0.5, 3)
    key(3, .maskAlternate)
    if !wait(5, panelOpen) { event("note", "Option-F didn't open search, the menu did"); picture("no-search"); openMenu(); pick("Search Recall") ; wait(6, panelOpen) }
    spin(1); type("purple harbor", 0.09)
    var hit = patient("The search answers", 30, { found() != nil })
    if !hit { picture("not-found"); key(0, .maskCommand); type("purple harbor", 0.09); hit = patient("Searching again", 45, { found() != nil }) }
    if let p = recallPid() { tree(p, "search") }
    spin(3); picture("found")
    event("step", "10 Open the memory")
    let opened = { recallHas { words($0).contains("Back to search results") } != nil }
    if let row = found() ?? recallHas({ identifier($0) == "recall.search.row.0" }) { press(row) } else { event("miss", "Nothing was found") }
    if !wait(4, opened) { key(36); wait(4, opened) }
    if !opened() { event("miss", "The memory didn't open") } else { event("good", "The first words were found and opened") }
    spin(6); picture("memory"); if let p = recallPid() { tree(p, "memory") }
    for _ in 0..<4 where panelOpen() || opened() { key(53); spin(0.8) }
}
func openMenu() {
    guard let item = menuBarItem(), let f = frame(item) else { event("miss", "Recall isn't in the menu bar"); return }
    click(center(f)); spin(0.8)
}
func rows() -> [AXUIElement] { menuBarItem().flatMap { kids($0).first }.map { kids($0) } ?? [] }
func pick(_ title: String) { if let row = rows().first(where: { words($0).contains { $0.hasPrefix(title) } }) { press(row) } }
func stepMenu() {
    event("step", "11 The Recall menu")
    openMenu()
    let shownRows = rows().compactMap(frame).filter { $0.width > 40 }
    say("MENU \(rows().compactMap { words($0).first }.joined(separator: " | "))")
    if shownRows.isEmpty { event("miss", "The menu didn't open") }
    picture("menu")
    for r in shownRows.prefix(9) { glide(CGPoint(x: r.minX + 70, y: r.midY), 0.35); spin(0.45) }
    spin(3); key(53); spin(1.5)
}
func menuWords(_ name: String) {
    openMenu(); let all = rows().compactMap { words($0).first }
    say("MENU \(name): \(all.joined(separator: " | "))"); event("menu", "\(name): \(all.prefix(3).joined(separator: " | "))")
    if all.isEmpty { event("miss", "The menu didn't open: \(name)") }
    picture("menu-\(name)"); key(53); spin(1)
}
func stepPaused() { event("step", "The menu before Start recording"); menuWords("before-start"); show(welcome()) }
func stepAgain() {
    event("step", "Quit Recall from its menu")
    openMenu()
    if rows().contains(where: { words($0).contains { $0 == "Quit Recall" } }) { pick("Quit Recall") } else { event("miss", "No Quit Recall in the menu"); key(53) }
    if !patient("Recall quits", 40, { recallPid() == nil }) { event("miss", "Recall didn't quit"); survey("quit"); picture("not-quit"); return }
    spin(2)
    event("step", "Open Recall again")
    openFromApplications("second-open")
    if answerDownloadQuestion("second-open-question") { event("miss", "macOS asked a second time") }
    if !wait(40, { menuBarItem() != nil }) { event("miss", "Recall isn't back in the menu bar") }
    if answerAllow(6, 2) { event("question", "macOS asked something again after the second start") }
    spin(8); survey("second start"); picture("second-start"); if let p = recallPid() { tree(p, "second start") }
    menuWords("second-start")
    key(3, .maskAlternate)
    if !wait(6, panelOpen) { event("note", "Option-F didn't open search after the second start"); openMenu(); pick("Search Recall"); wait(6, panelOpen) }
    spin(1); type("purple harbor", 0.09)
    let kept = wait(30) { found() != nil }
    event(kept ? "good" : "miss", kept ? "The first words are still found after the second start" : "The first words aren't found after the second start"); picture("found-again")
    for _ in 0..<3 where panelOpen() { key(53); spin(0.8) }
}
func helper() -> Pane? { panes().first { $0.owner == "RecallApp" && $0.title == "Recall permission help" } }
func everything() -> String {
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
    let count = NSRunningApplication.runningApplications(withBundleIdentifier: settingsApp).filter { !$0.isTerminated }.count
    let list = panes().map { "\($0.owner)|\($0.title.prefix(30))|\($0.layer)|\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: " ; ")
    return "front \(front), Settings running \(count), \(list)"
}
func recallWindows() -> String {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    let own = recallPid()
    return list.filter { $0["kCGWindowOwnerPID"] as? pid_t == own }.map { w in
        "\(w["kCGWindowName"] as? String ?? "")|\(w["kCGWindowLayer"] as? Int ?? 0)|shown \(w["kCGWindowIsOnscreen"] as? Bool ?? false)|alpha \(w["kCGWindowAlpha"] as? Double ?? -1)"
    }.joined(separator: " ; ")
}
func lost(_ permission: String) {
    say("LOST \(everything())"); say("LOST Recall's windows: \(recallWindows())"); say("LOST granted \(allowed(permission))")
    picture("\(permission.prefix(6))-lost")
    func back(_ how: String, _ limit: Double) -> Bool {
        let came = wait(limit) { helper() != nil }
        event("note", "\(permission.prefix(6)) panel, \(how): \(came ? "it is there" : "it isn't there")")
        say("LOST \(how): \(everything())")
        return came
    }
    if back("after 8 more seconds", 8) { return }
    if let s = settingsPane() { click(CGPoint(x: s.frame.maxX - 90, y: s.frame.minY + 26)) }
    if back("after a click on System Settings", 4) { return }
    show(welcome()); spin(1.5); say("LOST Recall in front: \(everything())")
    tool("/usr/bin/open", ["-b", settingsApp])
    if back("after Recall and System Settings came to the front again", 6) { return }
    show(welcome()); spin(1)
    guard pressRecall("\(permission): Allow") else { return event("note", "No Allow button to press again") }
    if back("after Allow again", 12) { return }
    say("LOST at the end, Recall's windows: \(recallWindows())")
}
func stepProbe() {
    event("step", "Close the panel on purpose, then look for it")
    closeSettings(); show(welcome()); spin(1)
    guard pressRecall("Accessibility: Allow"), wait(25, { helper() != nil }) else { event("note", "The panel never came in the trial"); return lost("Accessibility") }
    spin(2)
    guard let x = helperButton({ $0 == "Close" }) else { return event("note", "No close button in the trial") }
    press(x)
    event("note", "Closed on purpose: \(wait(4) { helper() == nil })")
    lost("Accessibility")
}
func openPanel() -> Bool {
    guard pressRecall("Screen & System Audio Recording: Allow") else { event("note", "No Allow button"); return false }
    wait(25) { settingsPane() != nil }
    return wait(12) { helper() != nil }
}
func stepPanel() {
    let rounds = 20
    var came = 0, stayed = 0, vanished = 0, back = 0
    event("step", "Open the screen recording panel \(rounds) times")
    for n in 1...rounds {
        closeSettings(); show(welcome()); spin(1)
        guard openPanel() else { event("miss", "Round \(n): the panel never came"); say("NEVER \(n): " + everything()); picture("never-\(n)"); continue }
        came += 1
        let start = Date()
        var before = "", looked = false, gone: Double?
        while Date().timeIntervalSince(start) < 12 {
            let passed = Date().timeIntervalSince(start), there = helper() != nil, now = everything()
            if now != before { say("ROUND \(n) after \(String(format: "%.2f", passed)), panel \(there): \(now)"); before = now }
            if there { gone = nil } else if gone == nil { gone = passed }
            if n % 2 == 1, !looked, passed > 2.5 { looked = true; if let s = settingsPane() { tree(s.pid, "round \(n)") }; picture("round-\(n)") }
            spin(0.1)
        }
        guard let gone else { stayed += 1; continue }
        vanished += 1
        event("miss", "Round \(n): the panel vanished after \(String(format: "%.1f", gone)) s, script looked \(looked)"); picture("vanished-\(n)")
        say("GRANTED accessibility \(allowed("Accessibility")), screen \(allowed("Screen & System Audio Recording"))")
        show(welcome()); spin(1)
        if openPanel(), !wait(6, { helper() == nil }) { back += 1; event("good", "Round \(n): Allow again brought the panel back") } else { event("note", "Round \(n): Allow again didn't bring it back"); say("NOT BACK \(n): " + everything()) }
        picture("again-\(n)")
    }
    event("good", "COUNT of \(rounds): came \(came), stayed \(stayed), vanished \(vanished), back after Allow again \(back)")
}
func helperButton(_ yes: (String) -> Bool) -> AXUIElement? {
    recallPid().flatMap { p in collect(windows(p).filter { words($0).contains("Recall permission help") }) { role($0) == "AXButton" && words($0).contains(where: yes) }.first }
}
func stepReturn() {
    var closed = 0, back = 0
    for n in 1...6 {
        let leaves = n % 2 == 0
        event("step", "Close the panel, \(leaves ? "close System Settings too, " : "")then press Allow again, round \(n)")
        closeSettings(); show(welcome()); spin(1)
        guard openPanel() else { event("miss", "Round \(n): the panel never came"); say("NEVER \(n): " + everything()); picture("return-never-\(n)"); continue }
        spin(2)
        guard let x = helperButton({ $0 == "Close" }) else { event("miss", "Round \(n): no close button on the panel"); continue }
        press(x)
        guard wait(4, { helper() == nil }) else { event("miss", "Round \(n): the panel didn't close"); continue }
        closed += 1; spin(3)
        if helper() != nil { event("note", "Round \(n): the panel came back by itself") }
        if leaves { closeSettings() }
        show(welcome()); spin(1)
        let came = openPanel(), stays = came && !wait(6) { helper() == nil }
        if stays { back += 1 } else { say("NOT BACK \(n): " + everything()) }
        event(stays ? "good" : "miss", "Round \(n): Allow again, panel came \(came), stayed \(stays)"); picture("return-\(n)")
    }
    event("good", "COUNT closed \(closed), back after Allow again \(back)")
}
func stepPlus() {
    event("step", "The way with +")
    closeSettings(); show(welcome()); spin(1)
    guard openPanel() else { event("miss", "The panel never came"); return }
    spin(2)
    if let help = helperButton({ $0.hasPrefix("Can") && $0.hasSuffix("drag it?") }) { press(help); spin(2); picture("plus-steps"); if let p = recallPid() { tree(p, "plus steps") } } else { event("miss", "The panel has no button for the + way") }
    guard let s = settingsPane(), let plus = collect(windows(s.pid), { role($0) == "AXButton" && words($0).contains("Add") }).first else { event("miss", "No + in System Settings"); return }
    press(plus); spin(4); picture("plus-pressed"); say("PLUS " + everything())
    if let now = settingsPane() { tree(now.pid, "plus pressed") }
    if passwordPid() != nil { event("note", "+ asks for the Mac's password first, nobody types one here"); leavePassword() } else { event("note", "+ asks for no password first") }
    spin(2); picture("plus-after")
}
func stepFirstPanel() {
    event("step", "The first opening of the screen recording panel")
    event("note", "Accessibility shown as granted \(allowed("Accessibility"))")
    let pressed = Date()
    guard openPanel() else { event("miss", "The first panel never came"); say("NEVER " + everything()); picture("first-never"); return }
    let start = Date()
    event("note", String(format: "The first panel came after %.1f s", start.timeIntervalSince(pressed)))
    var before = "", looked = false, gone: Double?
    while Date().timeIntervalSince(start) < 15 {
        let passed = Date().timeIntervalSince(start), there = helper() != nil, now = everything()
        if now != before { say("FIRST after \(String(format: "%.2f", passed)), panel \(there): \(now)"); before = now }
        if there { gone = nil } else if gone == nil { gone = passed; say("GONE granted accessibility \(allowed("Accessibility")), screen \(allowed("Screen & System Audio Recording"))") }
        if !looked, passed > 2.5 { looked = true; if let s = settingsPane() { tree(s.pid, "first panel") }; picture("first-panel") }
        spin(0.1)
    }
    guard let gone else { event("good", "The first panel stayed"); return }
    event("miss", "The first panel vanished after \(String(format: "%.1f", gone)) s"); picture("first-vanished")
    show(welcome()); spin(1)
    let came = openPanel(), stays = came && !wait(6) { helper() == nil }
    event("note", "After it vanished, Allow again: panel came \(came), stayed \(stays)"); picture("first-again")
    if !stays { say("NOT BACK " + everything()) }
}
struct Moment { let words: String, code: String, color: String, stay: Double, moving: Bool, kind: String }
let chrome = "com.google.Chrome"
let desktop = NSHomeDirectory() + "/Desktop"
func largeScreen() {
    let all = CGDisplayCopyAllDisplayModes(CGMainDisplayID(), nil) as? [CGDisplayMode] ?? []
    say("SCREEN modes \(Set(all.map { "\($0.width)x\($0.height)/\($0.pixelWidth)" }).sorted().joined(separator: " "))")
    guard let best = all.filter({ $0.width >= 1280 && $0.width <= 1920 && $0.isUsableForDesktopGUI() }).max(by: { ($0.width, $0.height) < ($1.width, $1.height) }) else { return }
    say("SCREEN set \(CGDisplaySetDisplayMode(CGMainDisplayID(), best, nil).rawValue)"); spin(4)
    let b = CGDisplayBounds(CGMainDisplayID()); say("SCREEN now \(Int(b.width))x\(Int(b.height))")
}
func page(_ m: Moment) -> String {
    let move = m.moving ? "<script>let n=1;setInterval(()=>{n++;document.getElementById('n').textContent='Step '+n;const r=document.createElement('p');r.textContent='Row '+n+' was added to the list';document.getElementById('l').prepend(r)},3000)</script>" : ""
    return "<!doctype html><meta charset=utf-8><title>\(m.words) page</title><style>body{margin:0;font:16px/1.5 Helvetica;background:#fff;color:#111}h1{margin:0;padding:36px 48px;background:\(m.color);color:#fff;font-size:44px}main{padding:24px 48px}small{font-size:12px}#n{font-size:30px}</style><h1>\(m.words) page</h1><main><p>The body line says number \(m.code)16.</p><p><small>The small line says number \(m.code)12.</small></p><p id=n>\(m.moving ? "Step 1" : "Nothing moves here")</p><div id=l></div></main>\(move)"
}
func fill(_ bundle: String) {
    guard let pid = running(bundle)?.processIdentifier, let w = windows(pid).first else { say("FILL no window of \(bundle)"); return }
    let b = CGDisplayBounds(CGMainDisplayID())
    var at = CGPoint(x: 0, y: 32), size = CGSize(width: b.width, height: b.height - 110)
    if let v = AXValueCreate(.cgPoint, &at) { AXUIElementSetAttributeValue(w, "AXPosition" as CFString, v) }
    if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(w, "AXSize" as CFString, v) }
}
func start(_ path: String, _ args: [String]) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run()
}
func openPage(_ n: Int) {
    start("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", ["--user-data-dir=\(folder)/chrome", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-search-engine-choice-screen", "--new-window", "http://127.0.0.1:8123/\(n).html"])
}
func desk() {
    let file = NSHomeDirectory() + "/Documents/Desk.txt"
    if !FileManager.default.fileExists(atPath: file) { try? "A plain desk note.\n".write(toFile: file, atomically: true, encoding: .utf8) }
    tool("/usr/bin/open", ["-a", "TextEdit", file]); wait(8) { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.TextEdit" }
    fill("com.apple.TextEdit")
}
func read(_ file: String) -> [String] {
    guard let image = NSImage(contentsOfFile: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
    let ask = VNRecognizeTextRequest(); ask.recognitionLevel = .accurate; ask.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: image).perform([ask])
    return ask.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
}
func judge(_ file: String, _ m: Moment) -> String {
    guard let rep = NSImage(contentsOfFile: file)?.representations.first as? NSBitmapImageRep ?? (try? Data(contentsOf: URL(fileURLWithPath: file))).flatMap({ NSBitmapImageRep(data: $0) }) else { return "the file can't be read" }
    var black = 0, all = 0, kinds = Set<Int>()
    for x in stride(from: 0, to: rep.pixelsWide, by: 4) { for y in stride(from: 0, to: rep.pixelsHigh, by: 4) {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let r = Int(c.redComponent * 255), g = Int(c.greenComponent * 255), b = Int(c.blueComponent * 255)
        all += 1; if max(r, g, b) < 12 { black += 1 }; kinds.insert((r / 16) << 8 | (g / 16) << 4 | b / 16)
    } }
    let text = read(file), joined = text.joined(separator: " ").lowercased()
    say("READ \(file.split(separator: "/").last ?? ""): \(text.joined(separator: " | "))")
    return "\(rep.pixelsWide)x\(rep.pixelsHigh), black \(all == 0 ? 0 : black * 100 / all)%, \(kinds.count) colors, title \(joined.contains(m.words)), body line \(joined.contains(m.code + "16")), small line \(joined.contains(m.code + "12"))"
}
func files() -> Set<String> { Set(((try? FileManager.default.contentsOfDirectory(atPath: desktop)) ?? []).filter { $0.hasSuffix(".png") && !$0.hasPrefix(".") }) }
func selectionKeys() {
    let source = CGEventSource(stateID: .hidSystemState)
    func send(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags) { let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down); e?.flags = flags; e?.post(tap: .cghidEventTap); spin(0.08) }
    send(55, true, .maskCommand); send(56, true, [.maskCommand, .maskShift])
    send(21, true, [.maskCommand, .maskShift]); send(21, false, [.maskCommand, .maskShift])
    send(56, false, .maskCommand); send(55, false, [])
}
func shoot(_ name: String, _ m: Moment, _ area: CGRect) {
    let old = files(), began = Date(), r = area.insetBy(dx: 6, dy: 6)
    let from = CGPoint(x: r.minX, y: r.minY), to = CGPoint(x: r.maxX, y: r.maxY)
    glide(from, 0.4); selectionKeys(); spin(1.2); survey("\(name) while selecting")
    drag(from, to)
    var how = "Shift-Command-4"
    if !wait(14, { !files().subtracting(old).isEmpty }) {
        event("note", "\(name): Shift-Command-4 made no file, trying macOS's own selection tool"); survey("\(name) no file"); picture("\(name)-no-file")
        how = "screencapture -i"; start("/usr/sbin/screencapture", ["-i", "\(desktop)/\(name)-tool.png"]); spin(2); drag(from, to); wait(8) { !files().subtracting(old).isEmpty }
    }
    guard let made = files().subtracting(old).sorted().first else { event("note", "\(name): no screenshot file at all"); return }
    spin(0.5); let kept = "\(folder)/pics/\(name)-shot.png"
    try? FileManager.default.copyItem(atPath: "\(desktop)/\(made)", toPath: kept)
    event("note", "\(name): \(how), file after \(String(format: "%.1f", Date().timeIntervalSince(began))) s, \(judge(kept, m)), Timeline still open \(timelineOpen())")
}
func timelineOpen() -> Bool { recallHas { identifier($0) == "recall.search.timeline.back" } != nil }
func stageNow() -> (String, AXUIElement?, String) {
    let all = recallPid().map { collect(windows($0)) { identifier($0).hasPrefix("recall.search.timeline.frame") } } ?? []
    if let f = all.first(where: { identifier($0) == "recall.search.timeline.frame" }) { return ("picture", f, words(f).joined(separator: " ")) }
    return (all.first.map { identifier($0).replacingOccurrences(of: "recall.search.timeline.frame.", with: "") } ?? "nothing or a spinner", nil, all.flatMap(words).joined(separator: " "))
}
func lookUp(_ name: String, _ m: Moment, _ shownAt: Date, _ limit: Double) {
    let small = m.words.lowercased(), first = String(small.split(separator: " ")[0])
    func s(_ d: Date) -> String { String(format: "%.1f", Date().timeIntervalSince(d)) }
    event("step", "\(name): \(m.kind), \(small), shown \(s(shownAt)) s ago")
    let began = Date()
    key(3, .maskAlternate)
    if !wait(5, panelOpen) { event("miss", "\(name): search didn't open"); return }
    if let q = recallHas({ identifier($0) == "recall.search.query" }), words(q).contains(where: { !$0.isEmpty && $0 != "Search Recall" }) { key(0, .maskCommand) }
    type(small, 0.09)
    let row = { recallHas { e in identifier(e).hasPrefix("recall.search.row.") && words(e).contains { $0.lowercased().contains(first) } } }
    guard wait(25, { row() != nil }), let hit = row() else { event("miss", "\(name): nothing was found"); picture("\(name)-nothing"); if let p = recallPid() { tree(p, "\(name) nothing") }; for _ in 0..<3 where panelOpen() { key(53); spin(0.6) }; return }
    let foundAfter = s(began); picture("\(name)-1-found"); say("ROW \(words(hit).joined(separator: " / ").prefix(300))")
    press(hit)
    let opened = { recallHas { identifier($0) == "recall.search.detail.timeline" } != nil }
    if !wait(4, opened) { key(36); wait(4, opened) }
    guard opened() else { event("miss", "\(name): the result didn't open"); picture("\(name)-not-opened"); return }
    let openAfter = s(began)
    let inside = wait(3) { recallHas { identifier($0) == "recall.search.frame" } != nil }
    if inside, let f = recallHas({ identifier($0) == "recall.search.frame" }), let r = frame(f) { event("note", "\(name): the opened result shows a picture already, \(Int(r.width))x\(Int(r.height)), \(words(f).joined(separator: " "))") }
    picture("\(name)-2-opened")
    let asked = Date(); key(15, .maskCommand)
    guard wait(8, timelineOpen) else { event("miss", "\(name): Command-R opened no Timeline"); picture("\(name)-no-timeline"); return }
    var last = "", ready = false
    while Date().timeIntervalSince(asked) < limit {
        let now = stageNow()
        if now.0 != last { say("STAGE \(name) after \(s(asked)): \(now.0) \(now.2)"); last = now.0; if now.1 == nil { picture("\(name)-3-\(now.0.prefix(8))") } }
        if now.1 != nil { ready = true; break }
        spin(0.3)
    }
    guard ready else { event("note", "\(name): found \(foundAfter) s, open \(openAfter) s, no picture in the Timeline within \(Int(limit)) s, it says \(last): \(stageNow().2)"); picture("\(name)-3-none"); if let p = recallPid() { tree(p, "\(name) none") }; closeAll(); return }
    let pictureAfter = s(asked), total = s(began)
    spin(1.5); let label = stageNow().2, small1 = stageNow().1.flatMap(frame) ?? .zero
    event("note", "\(name): found \(foundAfter) s, open \(openAfter) s, picture \(pictureAfter) s after Command-R, all \(total) s, \(Int(small1.width))x\(Int(small1.height)), \(label), page shown \(s(shownAt)) s ago")
    picture("\(name)-4-timeline")
    shoot("\(name)-small", m, small1)
    if let e = recallHas({ identifier($0) == "recall.search.timeline.expand" }) {
        press(e); spin(2); let large = stageNow().1.flatMap(frame) ?? .zero
        event("note", "\(name): expanded \(Int(large.width))x\(Int(large.height))"); picture("\(name)-5-expanded")
        if large.width > 100 { shoot("\(name)-large", m, large) }
        if let e = recallHas({ identifier($0) == "recall.search.timeline.expand" }) { press(e); spin(1) }
    } else { event("note", "\(name): the Timeline wasn't open any more for the larger view"); picture("\(name)-5-gone") }
    closeAll()
}
func closeAll() { for _ in 0..<5 where panelOpen() || timelineOpen() || recallHas({ identifier($0).hasPrefix("recall.search.") }) != nil { key(53); spin(0.7) } }
func showAll(_ name: String, _ list: [Moment], from base: Int, quiet: Double, limit: Double) {
    event("step", "\(name): four made-up moments")
    var times: [Date] = []
    for (i, m) in list.enumerated() {
        if i >= 2 { desk(); spin(9) }
        openPage(base + i)
        let up = wait(15) { running(chrome).map { windows($0.processIdentifier).contains { words($0).contains { $0.lowercased().contains(m.words.lowercased()) } } } ?? false }
        let t = Date(); times.append(t); fill(chrome)
        if !up { event("miss", "\(name) \(i + 1): the page didn't open"); survey("page \(i)") }
        if m.stay > 5 { spin(2); picture("\(name)-page-\(i + 1)"); spin(m.stay - 2) } else { spin(m.stay) }
        say("PAGE \(name) \(i + 1) \(m.words) shown for \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
    }
    desk(); spin(8); if quiet > 0 { event("wait", "\(Int(quiet)) s of nothing"); spin(quiet); event("go") }
    for i in [3, 2, 1, 0] { lookUp("\(name)-\(i + 1)", list[i], times[i], limit) }
}
func stepShow() {
    largeScreen()
    if recallPid() == nil { event("miss", "Recall isn't running") }
    let one = [
        Moment(words: "Copper Falcon", code: "71", color: "#b3400f", stay: 40, moving: true, kind: "a page that changes"),
        Moment(words: "Silver Meadow", code: "72", color: "#1f6f43", stay: 45, moving: false, kind: "a still page"),
        Moment(words: "Velvet Anchor", code: "73", color: "#1d4fa3", stay: 3, moving: false, kind: "3 s after a switch, then away"),
        Moment(words: "Amber Glacier", code: "74", color: "#6b3fa0", stay: 8, moving: false, kind: "8 s after a switch, then away"),
    ]
    let two = [
        Moment(words: "Scarlet Bison", code: "81", color: "#b3400f", stay: 40, moving: true, kind: "a page that changes"),
        Moment(words: "Quiet Orchard", code: "82", color: "#1f6f43", stay: 45, moving: false, kind: "a still page"),
        Moment(words: "Marble Comet", code: "83", color: "#1d4fa3", stay: 3, moving: false, kind: "3 s after a switch, then away"),
        Moment(words: "Indigo Saddle", code: "84", color: "#6b3fa0", stay: 8, moving: false, kind: "8 s after a switch, then away"),
    ]
    let site = folder + "/site"; try? FileManager.default.createDirectory(atPath: site, withIntermediateDirectories: true)
    for (i, m) in (one + two).enumerated() { try? page(m).write(toFile: "\(site)/\(i).html", atomically: true, encoding: .utf8) }
    start("/usr/bin/python3", ["-I", "-m", "http.server", "8123", "--bind", "127.0.0.1", "--directory", site]); spin(3)
    desk(); spin(6)
    showAll("now", one, from: 0, quiet: 0, limit: 75)
    showAll("later", two, from: 4, quiet: 200, limit: 60)
    tool("/usr/bin/pkill", ["-f", "http.server 8123"]); running(chrome)?.terminate(); spin(2)
}
func seen() -> [String] {
    guard let pid = recallPid() else { return [] }
    return collect(windows(pid)) { ["AXStaticText", "AXButton", "AXHeading"].contains(role($0)) && !words($0).isEmpty }.compactMap { words($0).first }
}
func sees(_ name: String) {
    let all = seen()
    say("SEES \(name): \(all.joined(separator: " | "))")
    event("note", "\(name): \(all.isEmpty ? "no window of Recall" : all.prefix(4).map { String($0.prefix(50)) }.joined(separator: " | "))")
    survey(name); picture(name.replacingOccurrences(of: " ", with: "-"))
}
func has(_ text: String) -> Bool { seen().contains { $0.replacingOccurrences(of: "’", with: "'").contains(text) } }
func check(_ ok: Bool, _ good: String, _ bad: String) { event(ok ? "good" : "miss", ok ? good : bad) }
func appState() -> [String: Any] {
    let file = NSHomeDirectory() + "/Library/Application Support/Recall/app-status.json"
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
}
func keepStatus(_ name: String) {
    let file = "\(folder)/status-\(name.replacingOccurrences(of: " ", with: "-")).txt"
    tool("/bin/bash", ["-c", "'\(installed)/Contents/MacOS/recall' status > '\(file)' 2>&1"])
    let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
    say("RECALL STATUS \(name): \(text.replacingOccurrences(of: "\n", with: " / "))")
}
func menuNow(_ name: String) -> [String] {
    openMenu(); let all = rows().compactMap { words($0).first }
    say("MENU \(name): \(all.joined(separator: " | "))"); event("menu", "\(name): \(all.prefix(4).joined(separator: " | "))")
    picture("menu-\(name.replacingOccurrences(of: " ", with: "-"))"); key(53); spin(0.8)
    return all
}
func noteOnScreen(_ name: String, _ text: String) -> Date {
    let file = NSHomeDirectory() + "/Documents/\(name).txt"
    try? (text + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    tool("/usr/bin/open", ["-a", "TextEdit", file])
    wait(12) { running("com.apple.TextEdit").map { windows($0.processIdentifier).contains { words($0).contains { $0.hasPrefix(name) } } } ?? false }
    return Date()
}
func rowWith(_ part: String) -> Bool { recallHas { e in identifier(e).hasPrefix("recall.search.row.") && words(e).contains { $0.lowercased().contains(part) } } != nil }
func openSearch() -> Bool {
    key(3, .maskAlternate); if wait(5, panelOpen) { return true }
    event("note", "Option-F opened nothing"); picture("option-f-nothing"); openMenu(); pick("Search Recall"); return wait(6, panelOpen)
}
func closeSearch() { for _ in 0..<4 where panelOpen() { key(53); spin(0.7) } }
func findAfter(_ name: String, _ query: String, _ part: String, _ since: Date) {
    guard openSearch() else { event("miss", "\(name): search can't be opened"); return }
    key(0, .maskCommand); type(query, 0.07)
    let typed = Date(); spin(2)
    if !rowWith(part) { sees("\(name) search first answer") }
    if wait(40, { rowWith(part) }) {
        event("good", "\(name): found \(String(format: "%.0f", Date().timeIntervalSince(typed))) s after typing, \(String(format: "%.0f", Date().timeIntervalSince(since))) s after it was on screen")
    } else {
        key(0, .maskCommand); type(query, 0.07); let again = wait(30) { rowWith(part) }
        event("miss", "\(name): not found within 40 s, after typing it again \(again ? "it is" : "it isn't")"); sees("\(name) search last answer")
    }
    picture("\(name.replacingOccurrences(of: " ", with: "-"))-search"); closeSearch()
}
func begin(_ name: String) {
    event("step", name); openFromApplications("first-open"); _ = answerDownloadQuestion("first-open-question")
    if !wait(40, { welcome() != nil }) { event("miss", "The welcome window didn't come"); sees("no welcome") }
    let front = NSWorkspace.shared.frontmostApplication?.bundleURL?.path == installed
    event(front ? "good" : "note", "Welcome window, Recall in front \(front)")
}
func question(_ yes: Bool, _ limit: Double) -> Bool {
    guard wait(limit, { shown(asking) != nil }), let q = shown(asking) else { return false }
    spin(2); let all = collect(windows(q.pid)) { !words($0).isEmpty }.compactMap { words($0).first }
    say("ASKS \(all.joined(separator: " | "))"); event("question", all.filter { $0.count > 12 }.prefix(1).joined()); picture("asks-\(Int(Date().timeIntervalSince1970))")
    let choices = buttons(q.pid) { _ in true }
    let hit = choices.first { e in words(e).contains { w in yes ? w.hasPrefix("Allow") || w == "OK" : w.hasPrefix("Don") || w == "Deny" || w == "Open System Settings" || w == "Not Now" } }
    guard let hit else { event("note", "No fitting button: \(choices.compactMap { words($0).first }.joined(separator: ", "))"); return false }
    event("answered", words(hit).first ?? "?"); press(hit); wait(4) { shown(asking) == nil }; spin(1); return true
}
func startNow() { check(pressRecall("Start recording"), "Pressed Start recording", "No Start recording button") }
func quitAndOpen() { restart(); show(welcome()); spin(2) }
func allowAll() {
    allowByScript("kTCCServiceAccessibility"); allowByScript("kTCCServiceScreenCapture"); allowByScript("kTCCServiceMicrophone"); quitAndOpen()
}
func trustedNow() -> Bool { appState()["accessibilityTrusted"] as? Bool == true || allowed("Accessibility") }
func giveAccessibility() {
    allowByScript("kTCCServiceAccessibility"); let given = Date()
    DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.apple.accessibility.api"), object: nil, userInfo: nil, deliverImmediately: true)
    if wait(20, trustedNow) { event("note", "Accessibility reached the running Recall after \(Int(Date().timeIntervalSince(given))) s") } else {
        event("note", "The script's way of giving Accessibility doesn't reach a running Recall, so it's opened again"); restart()
        if !wait(15, trustedNow) { event("note", "Accessibility isn't there after opening it again either, so this way isn't tested") }
    }
}
func wayEager() {
    begin("Start recording at once, nothing allowed"); startNow(); spin(3)
    while question(true, 4) {}
    sees("eager after start"); check(has("can't record yet") || has("Access needed"), "It says that access is missing", "It doesn't say that access is missing")
    _ = menuNow("eager after start"); keepStatus("eager after start")
    if pressRecall("Review Permissions") { spin(3); sees("eager review"); check(has("Accessibility"), "Review Permissions shows them", "Review Permissions shows no permissions") } else { event("miss", "No Review Permissions button") }
    giveAccessibility(); let given = Date()
    let going = wait(60) { appState()["state"] as? String == "recording" }
    check(going, "Recording \(Int(Date().timeIntervalSince(given))) s after Accessibility, without opening Recall again", "Not recording 60 s after Accessibility, state \(appState()["state"] ?? "none")")
    sees("eager with access"); _ = menuNow("eager with access"); keepStatus("eager with access")
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(10); findAfter("eager", "purple harbor", "harbor", t)
}
func wayNo() {
    begin("Say no first"); giveAccessibility(); show(welcome())
    if pressRecall("Screen & System Audio Recording: Allow"), wait(25, { settingsPane() != nil }) {
        spin(4); closeSettings(); check(wait(6) { helper() == nil }, "The drag panel went with System Settings", "The drag panel stays without System Settings"); show(welcome()); sees("no after closing settings")
    } else { event("miss", "Screen recording opened no System Settings") }
    if pressRecall("Microphone: ") { if !question(false, 12) { event("note", "macOS didn't ask about the microphone") } }
    spin(2); sees("no after the microphone")
    if pressRecall("Microphone: ") {
        let opened = wait(10) { settingsPane() != nil }; spin(2); survey("microphone again"); picture("no-microphone-again")
        check(opened, "Pressing it again opens System Settings", "Pressing it again opens nothing"); closeSettings(); show(welcome())
    } else { event("miss", "No microphone button after a no") }
    startNow(); while question(true, 6) {}
    spin(3); sees("no after start"); check(has("Access needed"), "It names the missing access", "It doesn't name the missing access")
    let menu = menuNow("no after start"); keepStatus("no after start")
    say("NAMED IN THE MENU \(menu.contains { $0.localizedCaseInsensitiveContains("microphone") || $0.localizedCaseInsensitiveContains("permission") || $0.localizedCaseInsensitiveContains("screen recording") })")
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(10); findAfter("no", "purple harbor", "harbor", t)
}
func wayLater() {
    begin("Screen recording allowed, Recall not opened again"); giveAccessibility(); show(welcome())
    if pressRecall("Microphone: ") { _ = question(true, 12) }
    allowByScript("kTCCServiceScreenCapture"); show(welcome()); spin(4); sees("later before start")
    startNow(); while question(true, 8) {}
    spin(20); sees("later after start"); _ = menuNow("later after start"); keepStatus("later after start")
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(20); findAfter("later", "purple harbor", "harbor", t); keepStatus("later at the end")
}
func wayClose() {
    begin("Close the welcome window")
    if let w = welcome(), let x = element(w, "AXCloseButton") { press(x) }
    check(wait(4) { welcome() == nil }, "The window is closed", "The window doesn't close"); spin(2); picture("closed")
    let menu = menuNow("closed"); check(menu.contains { $0.hasPrefix("Finish Setup") }, "The menu offers Finish Setup", "The menu has no Finish Setup")
    key(3, .maskAlternate); let search = wait(5, panelOpen); spin(2); sees("closed option-f"); event("note", "Option-F after closing opens search \(search)"); closeSearch()
    openMenu(); pick("Finish Setup"); check(wait(6) { welcome() != nil }, "Finish Setup brings the window back", "Finish Setup brings no window"); spin(1); sees("finish setup")
    if let w = welcome(), let x = element(w, "AXCloseButton") { press(x) }; wait(4) { welcome() == nil }
    tool("/usr/bin/open", [installed]); let back = wait(6) { !seen().isEmpty }; spin(1); sees("opened again after closing"); check(back, "Opening Recall again shows a window", "Opening Recall again shows nothing")
    if welcome() == nil || recallButton("Start recording") == nil { openMenu(); pick("Finish Setup"); wait(6) { recallButton("Start recording") != nil } }
    giveAccessibility(); show(welcome()); startNow(); while question(true, 6) {}
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(10); findAfter("close", "purple harbor", "harbor", t)
}
func copies() -> Int { NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "io.github.harsha0912.recall" && !$0.isTerminated }.count }
func wayTwice() {
    event("step", "Open Recall twice"); start("/usr/bin/open", [installed]); spin(0.4); start("/usr/bin/open", [installed]); spin(1); start("/usr/bin/open", [installed])
    check(wait(40) { welcome() != nil }, "The welcome window came", "The welcome window didn't come"); spin(4)
    check(copies() == 1, "One Recall runs", "\(copies()) copies of Recall run"); sees("twice")
    giveAccessibility(); show(welcome()); startNow(); while question(true, 6) {}
    spin(3); _ = pressRecall("Done"); spin(2)
    tool("/usr/bin/open", [installed]); let back = wait(6) { !seen().isEmpty }; spin(1); sees("opened while recording"); check(back, "Opening it while it records shows a window", "Opening it while it records shows nothing")
    closeSearch(); for _ in 0..<2 where !seen().isEmpty { key(13, .maskCommand); spin(0.8) }
    let other = NSHomeDirectory() + "/Downloads/Recall.app"; tool("/usr/bin/ditto", [installed, other])
    start("/usr/bin/open", ["-n", other]); spin(12); event("note", "With a second copy from Downloads, \(copies()) run"); survey("second copy"); picture("second-copy")
    for a in NSWorkspace.shared.runningApplications where a.bundleIdentifier == "io.github.harsha0912.recall" && a.bundleURL?.path != installed {
        say("SECOND COPY \(collect(windows(a.processIdentifier)) { !words($0).isEmpty }.compactMap { words($0).first }.joined(separator: " | "))"); a.terminate()
    }
    if let q = shown(asking) { say("SECOND COPY ASKS \(collect(windows(q.pid)) { !words($0).isEmpty }.compactMap { words($0).first }.joined(separator: " | "))") }
    spin(5); sees("after the second copy"); check(recallPid() != nil, "The first Recall still runs", "The first Recall is gone")
    try? FileManager.default.removeItem(atPath: other)
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(10); findAfter("twice", "purple harbor", "harbor", t)
}
func wayQuick() {
    begin("Search right away"); allowAll(); startNow(); while question(true, 10) {}
    spin(2); sees("quick after start"); _ = pressRecall("Done"); spin(1)
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); findAfter("quick", "purple harbor", "harbor", t)
    spin(20)
    for (name, query) in [("a typo", "purpel harbor"), ("parts of words", "purp lant"), ("a question", "what number is the lantern"), ("the number", "4417")] {
        guard openSearch() else { event("miss", "Search can't be opened"); break }
        key(0, .maskCommand); type(query, 0.07); let ok = wait(8) { rowWith("4417") || rowWith("harbor") }
        event("note", "Search with \(name): \(ok ? "found" : "not found")"); if !ok { sees("quick \(name)") }; closeSearch(); spin(1)
    }
    keepStatus("quick at the end")
}
func sound(_ name: String) -> String {
    let file = "\(folder)/sound-\(name).txt"; tool("/bin/bash", ["-c", "/usr/sbin/system_profiler SPAudioDataType > '\(file)' 2>&1"])
    let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""; say("SOUND \(name): \(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " / "))"); return text
}
func wayMic() {
    let none = !sound("before").contains("Input Channels"); event("note", "This Mac has \(none ? "no" : "a") sound input")
    begin("A Mac without a microphone"); allowAll(); let first = recallPid(); startNow(); while question(true, 10) {}
    spin(8); sees("mic after start"); _ = pressRecall("Done"); _ = menuNow("mic after start"); keepStatus("mic after start")
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(10); findAfter("mic", "purple harbor", "harbor", t)
    let script = "set -e; cd '\(folder)'; curl -fsS -m 45 --retry 1 -o in.pkg https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg; echo '57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf  in.pkg' | shasum -a 256 -c; sudo -n installer -pkg in.pkg -target /; rm in.pkg; sudo -n killall coreaudiod"
    let added = tool("/bin/bash", ["-c", script]); spin(12); let there = sound("added").contains("BlackHole")
    event("note", "A sound input was added: \(there), exit \(added)"); _ = menuNow("mic added"); keepStatus("mic added")
    if there {
        check(recallPid() == first && first != nil, "Recall still runs after a sound input came", "Recall ended when a sound input came")
        let t = noteOnScreen("Kitchen", "The silver kettle bridge is number 5528."); spin(10); findAfter("mic added", "silver kettle", "kettle", t)
        tool("/bin/bash", ["-c", "sudo -n rm -rf /Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver; sudo -n killall coreaudiod"]); spin(12); event("note", "The sound input is gone again: \(!sound("removed").contains("BlackHole"))")
        check(recallPid() == first && first != nil, "Recall still runs after the sound input went", "Recall ended when the sound input went"); _ = menuNow("mic removed"); keepStatus("mic removed")
        let u = noteOnScreen("Office", "The amber window ladder is number 6639."); spin(10); findAfter("mic removed", "amber window", "ladder", u)
    }
}
func wayReady() {
    begin("Set up for an AI app"); allowAll(); let pressed = Date(); startNow(); while question(true, 10) {}
    say("STARTED AT \(pressed.timeIntervalSince1970)"); spin(2); sees("ready"); _ = pressRecall("Done")
}
func openShortcuts() {
    openMenu(); pick("Settings"); wait(8) { !seen().isEmpty }; spin(1.5)
    if let e = recallHas({ e in ["AXButton", "AXStaticText", "AXRow", "AXCell"].contains(role(e)) && words(e).contains("Shortcuts") }) { press(e); spin(2) } else { event("miss", "Settings has no Shortcuts") }
}
func markerSwitch() -> AXUIElement? {
    guard let pid = recallPid() else { return nil }
    let all = windows(pid), kinds = ["AXCheckBox", "AXSwitch"]
    if let direct = collect(all, { kinds.contains(role($0)) && words($0).contains { $0.contains("Enable time marker") } }).first { return direct }
    guard let label = collect(all, { role($0) == "AXStaticText" && words($0).contains { $0.hasPrefix("Enable time marker") } }).compactMap(frame).first else { return nil }
    return collect(all) { kinds.contains(role($0)) }.first { e in frame(e).map { abs($0.midY - label.midY) < 14 && $0.minX > label.minX } ?? false }
}
func welcomeOrSettings() -> CGRect? { recallPid().flatMap { windows($0).first }.flatMap(frame) }
func setMarker() {
    openShortcuts(); guard let e = markerSwitch() else { event("miss", "The time marker has no switch"); sees("shortcuts"); return }
    AXUIElementPerformAction(e, "AXScrollToVisible" as CFString); spin(1); picture("marker-off")
    if !isOn(e) { press(e); spin(2) }
    if markerSwitch().map(isOn) != true, let e = markerSwitch() { event("note", "The click didn't turn it on, a script presses it"); AXUIElementPerformAction(e, "AXPress" as CFString); spin(2) }
    check(markerSwitch().map(isOn) ?? false, "The marker's switch is on", "The marker's switch doesn't go on")
    if let w = welcomeOrSettings() { glide(CGPoint(x: w.maxX - 220, y: w.maxY - 90)); for _ in 0..<14 { CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap); spin(0.05) }; spin(1) }
}
func markerSays() -> String { seen().first { $0.contains("Fn to start") || $0.contains("Fn once to start") || $0.contains("confirm this Mac") || $0.contains("Marking") && $0.contains("now") || $0.contains("Time marking") || $0.contains("monitor Fn") || $0.contains("verify this session") } ?? "none of the known texts" }
func markerOn() {
    event("step", "Turn on the time marker"); setMarker(); let text = markerSays(); event("note", "The marker says: \(text)"); sees("marker on"); picture("marker-on")
    if text.contains("confirm this Mac") {
        event("note", "It wants a lock and unlock first; a script puts the confirmation in place"); keepStatus("marker before")
        let build = "\(ProcessInfo.processInfo.operatingSystemVersionString)"; say("BUILD \(build)")
        tool("/bin/bash", ["-c", "printf '{\"build\":\"%s\",\"learnedAt\":\"%s\"}' \"$(sysctl -n kern.osversion)\" \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\" > \"$HOME/Library/Application Support/Recall/lock-check.json\"; chmod 600 \"$HOME/Library/Application Support/Recall/lock-check.json\""])
        event("note", "A script quit Recall and opened it again"); say("ON PURPOSE \(Int(Date().timeIntervalSince1970)): quit and open")
        if let p = recallPid() { NSRunningApplication(processIdentifier: p)?.terminate(); wait(20) { recallPid() == nil } }
        tool("/usr/bin/open", [installed]); wait(30) { menuBarItem() != nil }; spin(8); while question(true, 3) {}
        setMarker(); event("note", "The marker now says: \(markerSays())"); sees("marker on again")
    }
    for _ in 0..<2 where !seen().isEmpty { key(13, .maskCommand); spin(0.8) }
    _ = menuNow("marker on")
}
func tapFn(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 63, keyDown: down)
    e?.type = .flagsChanged; e?.flags = down ? .maskSecondaryFn : []
    e?.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); e?.post(tap: .cghidEventTap)
}
func fnTwice() { for _ in 0..<2 { tapFn(true); spin(0.07); tapFn(false); spin(0.14) } }
func menuHas(_ title: String) -> Bool { openMenu(); let yes = rows().contains { words($0).contains { $0.hasPrefix(title) } }; key(53); spin(0.6); return yes }
func markStart() {
    let at = Date(); fnTwice(); spin(1.5); picture("fn-start"); survey("after fn"); var how = "Fn twice"
    if !menuHas("Stop and Copy") {
        event("note", "Fn twice started nothing here, the menu does it"); how = "the menu"; openMenu(); pick("Mark Context Start"); spin(1)
        check(menuHas("Stop and Copy"), "Marking runs", "Marking doesn't run"); say("MARKED \(Date().timeIntervalSince1970 - 2.5)")
    } else { say("MARKED \(at.timeIntervalSince1970)") }
    event("note", "Marking started with \(how)")
}
func markStop() {
    let board = NSPasteboard.general, before = board.changeCount, at = Date(); fnTwice()
    var how = "Fn twice"; if !wait(3, { board.changeCount != before }) { event("note", "Fn twice stopped nothing here, the menu does it"); how = "the menu"; openMenu(); pick("Stop and Copy"); wait(4) { board.changeCount != before } }
    say("STOPPED \(at.timeIntervalSince1970)"); let text = board.string(forType: .string) ?? ""
    check(text.hasPrefix("$recall-context from "), "Stopped with \(how), copied: \(text)", "Stopped with \(how), the clipboard has no command"); picture("fn-stop")
}
func shopPage() {
    start("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", ["--user-data-dir=\(folder)/chrome", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-search-engine-choice-screen", "--new-window", "http://127.0.0.1:8123/shop.html"])
    check(wait(25) { running(chrome).map { windows($0.processIdentifier).contains { words($0).contains { $0.contains("Garden Shop") } } } ?? false }, "The page is open", "The page didn't open"); fill(chrome); spin(2); picture("shop")
}
func pressShop(_ part: Double, _ name: String) {
    guard let w = settingsLike(chrome) else { event("miss", "No page to click"); return }
    click(CGPoint(x: w.minX + 260, y: w.minY + part)); spin(0.6); picture("clicked-\(name)"); say("CLICKED \(name) \(Date().timeIntervalSince1970 - 0.6)")
}
func settingsLike(_ bundle: String) -> CGRect? { running(bundle).flatMap { windows($0.processIdentifier).first }.flatMap(frame) }
func wayReplay() {
    begin("A fresh picture in Replay"); allowAll(); startNow(); while question(true, 10) {}
    _ = pressRecall("Done"); spin(1)
    let site = folder + "/site"; try? FileManager.default.createDirectory(atPath: site, withIntermediateDirectories: true)
    let list = [Moment(words: "Copper Falcon", code: "71", color: "#b3400f", stay: 25, moving: false, kind: "a still page"), Moment(words: "Silver Meadow", code: "72", color: "#1f6f43", stay: 25, moving: false, kind: "a still page")]
    for (i, m) in list.enumerated() { try? page(m).write(toFile: "\(site)/\(i).html", atomically: true, encoding: .utf8) }
    start("/usr/bin/python3", ["-I", "-m", "http.server", "8123", "--bind", "127.0.0.1", "--directory", site]); spin(3); desk(); spin(4)
    for (i, rest) in [(0, 45.0), (1, 75.0)] {
        let m = list[i], name = "replay-\(i + 1)", first = m.words.lowercased().split(separator: " ")[0]
        openPage(i); check(wait(20) { running(chrome).map { windows($0.processIdentifier).contains { words($0).contains { $0.contains(m.words) } } } ?? false }, "\(name): the page is open", "\(name): the page didn't open")
        fill(chrome); let shownAt = Date(); spin(m.stay); picture("\(name)-page"); desk(); spin(rest)
        func age() -> Int { Int(Date().timeIntervalSince(shownAt)) }
        openMenu(); pick("Replay Last 30 Seconds"); let asked = Date()
        guard wait(8, timelineOpen) else { event("miss", "\(name): Replay didn't open"); picture("\(name)-none"); continue }
        spin(1); if let five = recallHas({ e in ["AXRadioButton", "AXButton"].contains(role(e)) && words(e).contains { $0 == "5m" || $0.hasPrefix("5 min") || $0.contains("5 minutes") } }) { press(five); spin(2) } else { event("note", "\(name): no button for 5 minutes") }
        let line = { recallHas { e in identifier(e).hasPrefix("recall.search.timeline.line.") && (words(e) + collect([e]) { _ in true }.flatMap(words)).contains { $0.lowercased().contains(first) } } }
        guard wait(20, { line() != nil }), let hit = line() else { event("miss", "\(name): the page isn't in Replay's list, \(age()) s after it was shown"); picture("\(name)-not-listed"); if let p = recallPid() { tree(p, name) }; closeAll(); continue }
        AXUIElementPerformAction(hit, "AXScrollToVisible" as CFString); spin(0.5); press(hit); let chosen = Date(); var last = ""
        let there = wait(45) { let now = stageNow(); if now.0 != last { last = now.0; say("STAGE \(name) after \(String(format: "%.1f", Date().timeIntervalSince(chosen))): \(now.0) \(now.2)") }; return now.1 != nil }
        guard there, let small = stageNow().1.flatMap(frame) else { event("note", "\(name): no picture within 45 s, it says \(last), page \(age()) s old"); picture("\(name)-no-picture"); closeAll(); continue }
        event("note", "\(name): picture \(String(format: "%.1f", Date().timeIntervalSince(chosen))) s after choosing the page, \(String(format: "%.1f", Date().timeIntervalSince(asked))) s after opening Replay, page \(age()) s old, \(stageNow().2)")
        spin(1); picture("\(name)-small"); say("SMALL \(small)")
        if let e = recallHas({ identifier($0) == "recall.search.timeline.expand" }) { press(e); spin(2) }
        if let large = stageNow().1.flatMap(frame) { picture("\(name)-large"); shoot("\(name)-large", m, large) } else { event("note", "\(name): the picture was gone in the larger view") }
        if let e = recallHas({ identifier($0) == "recall.search.timeline.expand" }) { press(e); spin(1) }
        closeAll()
    }
    keepStatus("replay at the end"); tool("/usr/bin/pkill", ["-f", "http.server 8123"])
}
func hideApp() {
    desk(); spin(3); openMenu()
    guard let row = rows().first(where: { words($0).contains { $0.hasPrefix("Hide ") } }), let f = frame(row) else { event("miss", "The menu offers no hiding from AI"); key(53); return }
    let names = words(row).joined(separator: " / "); say("HIDE ROW \(names)")
    guard names.contains("TextEdit") else { event("note", "The menu would hide another app, so hiding isn't tested"); key(53); return }
    glide(center(f)); spin(1.5)
    let options = kids(row).flatMap { kids($0) }.filter { !words($0).isEmpty }
    say("HIDE OPTIONS \(options.compactMap { words($0).first }.joined(separator: " | "))"); picture("hide-options")
    guard let last = options.last(where: { !words($0).contains { $0.hasPrefix("Manage") } }) else { event("miss", "Hiding has no choices"); key(53); key(53); return }
    let name = words(last).first ?? "?"
    if frame(last) != nil { press(last) } else { AXUIElementPerformAction(last, "AXPress" as CFString) }
    spin(3); say("HIDDEN TextEdit, choice \(name)"); event("note", "Hidden from AI through the menu, choice \(name)"); survey("after hiding"); picture("hidden")
}
func findLocal() {
    guard openSearch() else { event("miss", "Search can't be opened"); return }
    key(0, .maskCommand); type("blue walrus", 0.07); let ok = wait(30) { rowWith("5593") || rowWith("walrus") }
    check(ok, "Recall's own search finds the hidden app's page", "Recall's own search doesn't find the hidden app's page"); picture("local-search"); closeSearch()
}
func choose() {
    let file = settings["CHOICE_FILE"] ?? ""
    for turn in 1...3 {
        tool("/usr/bin/open", ["-a", "TextEdit", file])
        _ = wait(8) { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.TextEdit" }; spin(3)
        openMenu()
        guard let row = rows().first(where: { words($0).contains { $0.hasPrefix("Hide ") } }), let f = frame(row), words(row).contains(where: { $0.contains("TextEdit") }) else { say("CHOICE no row in turn \(turn)"); picture("choice-\(turn)-no-row"); key(53); spin(1); continue }
        let options = { kids(row).flatMap { kids($0) }.filter { !words($0).isEmpty } }
        let wanted = { options().first { words($0).contains("Always") } }
        if turn < 3 {
            glide(CGPoint(x: f.minX + 40, y: f.midY), 0.4)
            _ = wait(1.2) { (wanted().flatMap(frame)?.width ?? 0) > 40 }; spin(0.35)
            guard let to = wanted().flatMap(frame), to.width > 40 else { say("CHOICE no line in turn \(turn)"); picture("choice-\(turn)-no-line"); key(53); key(53); spin(1); continue }
            glide(CGPoint(x: to.midX, y: f.midY), 0.25); glide(center(to), 0.25); spin(0.3); picture("choice-\(turn)-before"); click(center(to))
        } else {
            glide(CGPoint(x: f.minX + 40, y: f.midY), 0.4); spin(0.4); key(124); spin(0.4)
            for _ in 0..<8 { if let e = wanted(), attribute(e, "AXSelected") as? Bool == true { break }; key(125); spin(0.25) }
            picture("choice-\(turn)-before"); key(36)
        }
        let box = { recallHas { words($0).contains { $0.hasPrefix("Hiding screen data for TextEdit from AI until removed") } } }
        if wait(8, { box() != nil }) {
            spin(1); picture("choice-\(turn)-box"); say("CHOICE BOX turn \(turn), \(turn < 3 ? "mouse" : "keyboard")")
            if let ok = recallButton("OK") { press(ok) } else { key(36) }
            say("CHOICE CLOSED \(wait(6) { box() == nil })"); return
        }
        say("CHOICE no box in turn \(turn)"); survey("no box \(turn)"); picture("choice-\(turn)-no-box"); key(53); key(53); spin(1)
    }
}
func seeOwn() {
    for part in ["5593", "8264"] {
        guard openSearch() else { say("OWN \(part) no search"); continue }
        key(0, .maskCommand); type(part == "5593" ? "blue walrus" : "green otter", 0.07)
        say("OWN \(part) \(wait(25) { rowWith(part) })"); picture("own-\(part)"); closeSearch(); spin(1)
    }
}
func quitAll() {
    openMenu(); let there = rows().contains { words($0).contains { $0.hasPrefix("Quit & Close AI Connections") } }
    check(there, "The menu has Quit & Close AI Connections", "The menu has no Quit & Close AI Connections"); say("QUIT AT \(Date().timeIntervalSince1970)")
    pick("Quit & Close AI Connections"); wait(20) { recallPid() == nil }; event("note", "Recall ended: \(recallPid() == nil)"); picture("quit-all")
}
func wayPicker() {
    begin("Say no to the private window picker"); allowAll(); startNow()
    if !question(false, 15) { event("note", "macOS didn't ask about the window picker, this way isn't tested") }
    spin(3); closeSettings(); spin(15); sees("picker after no"); _ = menuNow("picker after no"); keepStatus("picker after no")
    let t = noteOnScreen("Garden", "The purple harbor lantern is number 4417."); spin(15); findAfter("picker", "purple harbor", "harbor", t)
    if let q = shown(asking) { event("note", "macOS asks again"); say("ASKS AGAIN \(collect(windows(q.pid)) { !words($0).isEmpty }.compactMap { words($0).first }.joined(separator: " | "))"); picture("picker-asks-again") }
    _ = menuNow("picker at the end"); keepStatus("picker at the end")
}
func topOwner() -> String { panes().first { $0.layer == 0 && $0.frame.width > 200 && $0.frame.height > 150 }?.owner ?? "nothing" }
func frontName() -> String { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nothing" }
func pageOnTop() -> Bool { topOwner() == "RecallApp" }
func trace(_ name: String, _ seconds: Double) {
    let begun = Date(); var before = ""
    while Date().timeIntervalSince(begun) < seconds {
        let now = "top \(topOwner()), front \(frontName()), question \(shown(asking) != nil)"
        if now != before { say("TRACE \(name) \(String(format: "%.2f", Date().timeIntervalSince(begun))): \(now)"); before = now }
        spin(0.1)
    }
}
func stand(_ name: String) { survey(name); picture(name.replacingOccurrences(of: " ", with: "-")) }
func heldQuestion(_ name: String, _ limit: Double, _ look: Double) -> Pane? {
    guard wait(limit, { shown(asking) != nil }), let q = shown(asking) else { event("miss", "\(name): macOS didn't ask, so this isn't tested"); stand("\(name) no question"); return nil }
    trace("\(name) while asked", look)
    let over = panes().first { $0.layer != 24 && $0.layer != 25 && !["Dock", "WindowServer", "Window Server", "NotificationCenter", "Notification Center", "ControlCenter", "Control Center"].contains($0.owner) && $0.frame.contains(center(q.frame)) }
    check(over?.pid == q.pid, "\(name): nothing covers macOS's question after \(Int(look)) s", "\(name): \(over?.owner ?? "nothing") covers macOS's question"); stand("\(name) asked")
    return shown(asking)
}
func answer(_ name: String, _ q: Pane, _ yes: Bool) {
    let choices = buttons(q.pid) { _ in true }
    guard let hit = choices.first(where: { e in words(e).contains { yes ? $0.hasPrefix("Allow") || $0 == "OK" : $0.hasPrefix("Don") } }) else { return event("miss", "\(name): no fitting button") }
    event("answered", "\(name): \(words(hit).first ?? "?")"); press(hit)
}
func returns(_ name: String) {
    trace("\(name) after the answer", 4)
    check(pageOnTop(), "\(name): Recall's page is on top again", "\(name): \(topOwner()) is on top, not Recall's page"); stand("\(name) after")
}
func startAndHold(_ name: String, _ look: Double) -> Pane? { startNow(); return heldQuestion(name, 20, look) }
func openNote() -> CGRect? {
    _ = noteOnScreen("Garden", "A plain note."); running("com.apple.TextEdit")?.activate(options: []); spin(1.5)
    return settingsLike("com.apple.TextEdit")
}
func wayBack() {
    begin("Setup comes back after each answer"); show(welcome())
    if pressRecall("Microphone: "), let q = heldQuestion("microphone", 15, 5) { answer("microphone", q, true); returns("microphone") }
    if pressRecall("Accessibility: Allow"), wait(25, { settingsPane() != nil }) {
        spin(5); stand("accessibility settings"); say("BEFORE top \(topOwner())"); let first = recallPid(); giveAccessibility()
        if allowed("Accessibility"), recallPid() == first {
            trace("accessibility", 5); let came = pageOnTop(); event(came ? "good" : "note", "accessibility: page on top \(came), with \(topOwner()) on top"); stand("accessibility after")
            if came, let s = running(settingsApp) {
                s.activate(options: []); if let f = settingsPane()?.frame { click(CGPoint(x: f.maxX - 25, y: f.maxY - 12)) }
                spin(1); let went = topOwner() == "System Settings"; trace("back in System Settings", 15)
                if went { check(topOwner() == "System Settings", "System Settings stays in front for 15 s", "\(topOwner()) went over System Settings") } else { event("note", "System Settings didn't come to the front, so staying back isn't tested") }
                stand("settings kept")
            }
        } else { event("note", "Accessibility didn't reach the running Recall, so its return isn't tested") }
    } else { event("miss", "Accessibility opened no System Settings") }
    closeSettings(); allowAll()
    if let q = startAndHold("start", 6) {
        answer("start", q, true); returns("start"); check(recallButton("Open search") != nil, "The last page is there", "The last page isn't there")
        _ = openNote(); trace("another app after the page came back", 12)
        check(topOwner() == "TextEdit", "Another app opened later stays on top", "\(topOwner()) is over the app opened later"); stand("later app")
    }
}
func wayBackSettings() {
    begin("System Settings is open at Start recording"); allowAll()
    tool("/usr/bin/open", ["-b", settingsApp]); wait(15) { settingsPane() != nil }; spin(2); show(welcome())
    guard let q = startAndHold("start", 4) else { return }
    answer("start", q, true); trace("settings open after the answer", 8); let front = frontName()
    if front == settingsApp { check(topOwner() == "System Settings", "System Settings is in front, and the page stays back", "\(topOwner()) went over System Settings") }
    else { check(pageOnTop(), "\(front) is in front, and the page is on top", "\(topOwner()) is on top while \(front) is in front") }
    stand("settings open after")
}
func wayBackTyping() {
    begin("Someone types elsewhere after the answer"); allowAll()
    guard let q = startAndHold("start", 2) else { return }
    guard let f = openNote() else { return event("miss", "TextEdit has no window") }
    let still = shown(asking); event("note", "The question is still open behind or over the note: \(still != nil)")
    answer("start", still ?? q, true); spin(0.3)
    running("com.apple.TextEdit")?.activate(options: []); spin(0.2)
    if topOwner() == "TextEdit" { click(CGPoint(x: f.midX, y: f.maxY - 30)) }
    key(125, .maskCommand); let text = " made up words for the garden and the stone path"
    let begun = Date(); type(text, 0.2); trace("typing", max(1, 14 - Date().timeIntervalSince(begun)))
    let have = running("com.apple.TextEdit").map { collect(windows($0.processIdentifier)) { role($0) == "AXTextArea" }.flatMap(words).joined() } ?? ""
    check(have.contains(text.trimmingCharacters(in: .whitespaces)), "Every letter landed in the note", "Letters are missing in the note: \(have.suffix(60))")
    check(topOwner() == "TextEdit", "The note stays on top", "\(topOwner()) went over the note"); stand("typing after")
}
func wayBackNo() {
    begin("No to the microphone"); show(welcome())
    guard pressRecall("Microphone: "), let q = heldQuestion("microphone", 15, 3) else { return }
    answer("microphone", q, false); returns("microphone no"); spin(3)
    check(settingsPane() == nil, "Nothing else opens after a no", "System Settings opened by itself after a no")
    check(!allowed("Microphone"), "The microphone isn't shown as allowed", "The microphone is shown as allowed after a no")
}
func stack() -> String {
    let own = running(settingsApp)?.processIdentifier
    let shownNow = panes().filter { $0.layer < 24 && $0.frame.width > 150 && $0.frame.height > 80 && $0.owner != "Dock" }.prefix(5)
    return shownNow.map { "\($0.owner)\($0.pid == own ? "*" : "") \(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: " > ")
}
func watchSwitch(_ name: String, _ seconds: Double) {
    let begun = Date(); var before = ""; var marks = [0.4, 1.2, 2.5, 5, 9]
    while Date().timeIntervalSince(begun) < seconds {
        let past = Date().timeIntervalSince(begun), now = "front \(frontName()), from the top: \(stack())"
        if now != before { say("TRACE \(name) \(String(format: "%.2f", past)): \(now)"); before = now }
        if let next = marks.first, past >= next { marks.removeFirst(); picture("\(name.replacingOccurrences(of: " ", with: "-"))-\(next)") }
        spin(0.05)
    }
}
func laterButton() -> AXUIElement? {
    let owners = [running(settingsApp)?.processIdentifier].compactMap { $0 } + panes().filter { p in asking.contains { p.owner.hasPrefix($0) } }.map(\.pid)
    for pid in owners { if let b = buttons(pid, { $0 == "Later" }).first { return b } }
    return nil
}
func lookAtReopen(_ name: String) {
    guard let b = reopenQuestion(), let f = frame(b) else { event("note", "\(name): macOS doesn't ask to quit and reopen Recall"); return }
    let top = panes().first { $0.layer < 24 && !["Dock", "WindowServer", "Window Server"].contains($0.owner) && $0.frame.contains(center(f)) }
    event("reopen", "\(name): macOS asks to quit and reopen Recall")
    check(top?.owner != "RecallApp", "\(name): the question stays visible, with \(top?.owner ?? "nothing") on top there", "\(name): Recall's page covers the question")
    if let pid = running(settingsApp)?.processIdentifier { tree(pid, "\(name) reopen") }
}
func wayMicOn() {
    begin("No to the microphone, then on in System Settings"); show(welcome())
    guard pressRecall("Microphone: "), let q = heldQuestion("microphone", 15, 2) else { return }
    answer("microphone", q, false); returns("microphone no"); let first = recallPid()
    for n in 1...4 {
        let name = "switch \(n)"; show(welcome())
        guard pressRecall("Microphone: ") else { return event("miss", "\(name): no microphone button") }
        guard wait(15, { settingsPane() != nil }) else { return event("miss", "\(name): System Settings didn't open") }
        guard wait(20, { recallSwitch() != nil }), let on = recallSwitch() else { stand("\(name) no switch"); if let p = settingsPane() { tree(p.pid, name) }; return event("miss", "\(name): no switch for Recall, so this isn't tested") }
        if isOn(on) { return event("miss", "\(name): the switch is on already, so this isn't tested") }
        spin(1.5); stand("\(name) before"); let place = topOwner(); press(on); let pressed = Date(); watchSwitch(name, 11)
        if passwordPid() != nil { leavePassword(); return event("note", "\(name): macOS wants a password, so this isn't tested") }
        lookAtReopen(name); stand("\(name) after")
        if let s = recallSwitch() { event("note", "\(name): the switch is on \(isOn(s)), \(place) was on top before, now \(topOwner())") }
        event("note", "\(name): Recall runs on \(recallPid() == first), setup says allowed \(allowed("Microphone")), \(Int(Date().timeIntervalSince(pressed))) s after the click")
        if let later = laterButton() { press(later); spin(2); trace("\(name) after Later", 3) }
        guard n < 4, recallPid() == first else { return }
        tool("/usr/bin/open", ["-b", settingsApp]); running(settingsApp)?.activate(options: []); spin(2)
        guard let off = recallSwitch(), isOn(off) else { return event("note", "\(name): the switch can't be turned off again, so it ends here") }
        press(off); watchSwitch("\(name) off", 4); lookAtReopen("\(name) off"); stand("\(name) off after")
        if let later = laterButton() { press(later); spin(2) }
        wait(8) { !allowed("Microphone") }; event("note", "\(name): off again, setup says allowed \(allowed("Microphone")), Recall runs on \(recallPid() == first)")
        guard recallPid() == first else { return }
    }
}
glide(CGPoint(x: 660, y: 540), 0.3); spin(1)
let plans: [String: [() -> Void]] = [
    "probe": [stepProbe], "first": [stepAccessibility, stepFirstPanel], "panel": [stepAccessibility, stepPanel], "return": [stepAccessibility, stepReturn, stepPlus], "web": [stepWeb], "install": [stepInstall], "open": [stepOpen, stepWelcome, stepPaused],
    "allow": [stepAccessibility, stepScreen, stepMicrophone, stepRest], "start": [stepStart], "show": [stepShow],
    "way-back": [wayBack], "way-back-settings": [wayBackSettings], "way-back-typing": [wayBackTyping], "way-back-no": [wayBackNo], "way-mic-on": [wayMicOn], "way-eager": [wayEager], "way-no": [wayNo], "way-later": [wayLater], "way-close": [wayClose], "way-twice": [wayTwice], "way-quick": [wayQuick], "way-picker": [wayPicker], "way-mic": [wayMic], "way-ready": [wayReady], "hide-app": [hideApp], "choose": [choose], "see-own": [seeOwn], "find-local": [findLocal], "quit-all": [quitAll], "way-replay": [wayReplay],
    "marker-on": [markerOn], "mark-start": [markStart], "mark-stop": [markStop], "shop": [shopPage], "shop-export": [{ pressShop(300, "export") }], "shop-save": [{ pressShop(520, "save") }],
    "find": [stepNote, stepSearch, stepMenu], "again": [stepAgain],
]
guard let plan = plans[mode] else { print("no such mode"); exit(2) }
for step in plan { step() }
event("end", mode)
