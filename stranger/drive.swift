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
    event("note", "A script quit Recall and opened it again")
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
glide(CGPoint(x: 660, y: 540), 0.3); spin(1)
let plans: [String: [() -> Void]] = [
    "probe": [stepProbe], "first": [stepAccessibility, stepFirstPanel], "panel": [stepAccessibility, stepPanel], "return": [stepAccessibility, stepReturn, stepPlus], "web": [stepWeb], "install": [stepInstall], "open": [stepOpen, stepWelcome, stepPaused],
    "allow": [stepAccessibility, stepScreen, stepMicrophone, stepRest], "start": [stepStart], "show": [stepShow],
    "find": [stepNote, stepSearch, stepMenu], "again": [stepAgain],
]
guard let plan = plans[mode] else { print("no such mode"); exit(2) }
for step in plan { step() }
event("end", mode)
