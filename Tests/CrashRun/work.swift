import AVFoundation
import AppKit
import ApplicationServices

setbuf(stdout, nil)
guard ProcessInfo.processInfo.environment["RECALL_CLOUD_JOB"] == "1" || Bundle.main.bundleIdentifier == "test.example.meeting" else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}
let args = CommandLine.arguments
let words = "the plan for garden budget needs another look before spring because our supplier moved every delivery and nobody told the team about new prices so we should compare both offers then decide which one fits a smaller office while keeping some money for travel training and repairs".split(separator: " ").map(String.init)

struct Pick {
    var seed: UInt64
    mutating func next(_ limit: Int) -> Int {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((seed >> 33) % UInt64(limit))
    }
    mutating func word() -> String { words[next(words.count)] }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func press(_ pid: Int32, _ title: String) -> Int32 {
    var queue = attribute(AXUIElementCreateApplication(pid), "AXWindows") as? [AXUIElement] ?? []
    var index = 0
    while index < queue.count, index < 1500 {
        let item = queue[index]
        if attribute(item, "AXRole") as? String == "AXButton", ["AXTitle", "AXDescription"].contains(where: { attribute(item, $0) as? String == title }) {
            return AXUIElementPerformAction(item, "AXPress" as CFString).rawValue
        }
        queue += attribute(item, "AXChildren") as? [AXUIElement] ?? []
        index += 1
    }
    return -99
}

func running(_ bundle: String) -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
}

func frontPID() -> Int32 {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.first { $0["kCGWindowLayer"] as? Int == 0 }?["kCGWindowOwnerPID"] as? Int32 ?? -1
}

final class Hands {
    var typed = 0, scrolled = 0, moved = 0, refocused = 0, missed = 0
    let source = CGEventSource(stateID: .hidSystemState)

    func focus(_ bundle: String) -> Bool {
        guard let app = running(bundle) else { missed += 1; return false }
        if frontPID() == app.processIdentifier { return true }
        refocused += 1
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-b", bundle]
        try? open.run()
        open.waitUntilExit()
        for _ in 0..<20 {
            if frontPID() == app.processIdentifier { return true }
            usleep(100_000)
        }
        missed += 1
        return false
    }

    func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
    }

    func type(_ text: String, pause: UInt32) {
        for letter in text {
            let unit = Array(String(letter).utf16)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: unit.count, unicodeString: unit)
                event?.post(tap: .cghidEventTap)
            }
            typed += 1
            usleep(pause)
        }
    }

    func move(_ x: Int, _ y: Int) {
        moved += 1
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    func scroll(_ lines: Int32) {
        scrolled += 1
        CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
    }
}

func drive(_ kind: String, _ seconds: Double, _ base: String, _ flag: String, _ meeting: String) {
    let hands = Hands()
    var pick = Pick(seed: UInt64(kind.utf8.reduce(7) { $0 * 31 + Int($1) }))
    let end = Date().addingTimeInterval(seconds)
    let editor = "com.apple.TextEdit", web = "com.apple.Safari", shell = "com.apple.Terminal"
    var step = 0
    func left() -> Bool { Date() < end }
    func rest(_ time: Double) { usleep(UInt32(max(0, min(time, end.timeIntervalSinceNow)) * 1_000_000)) }
    func visit() {
        guard hands.focus(web) else { return }
        hands.key(37, .maskCommand)
        hands.type("\(base)/page\(pick.next(12)).html?\(kind)\(step)", pause: 8_000)
        hands.key(36)
        hands.move(620 + pick.next(60), 420)
    }
    switch kind {
    case "write":
        while left() {
            guard hands.focus(editor) else { rest(1); continue }
            for _ in 0..<12 where left() { hands.type(pick.word() + " ", pause: 170_000) }
            hands.key(36)
            rest(Double(1 + pick.next(4)))
            step += 1
        }
    case "web":
        while left() {
            visit()
            rest(3)
            for _ in 0..<12 where left() {
                if hands.focus(web) { for _ in 0..<6 { hands.scroll(-3); usleep(40_000) } }
                rest(Double(2 + pick.next(3)))
            }
            step += 1
        }
    case "terminal":
        FileManager.default.createFile(atPath: flag, contents: nil)
        _ = hands.focus(shell)
        while left() { hands.move(400 + step % 40, 400); step += 1; rest(6) }
        try? FileManager.default.removeItem(atPath: flag)
    case "switch":
        while left() {
            let turn = step % 3
            if turn == 1, step % 6 == 1 { visit() } else { _ = hands.focus([editor, web, shell][turn]) }
            hands.move(500 + step % 50, 380)
            if turn == 0, frontPID() == running(editor)?.processIdentifier ?? -2 { hands.type(pick.word() + " ", pause: 120_000) }
            if turn == 1 { hands.scroll(-4) }
            step += 1
            rest(6)
        }
    case "still":
        _ = hands.focus(web)
        while left() { hands.move(600 + step % 2, 400); step += 1; rest(8) }
    case "nobody":
        rest(seconds)
    case "call":
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [meeting]
        try? open.run()
        open.waitUntilExit()
        rest(2)
        while left() { hands.move(640 + step % 30, 700); step += 1; rest(5) }
        running("test.example.meeting")?.terminate()
    default: break
    }
    print("DID \(kind) typed \(hands.typed) scrolled \(hands.scrolled) moved \(hands.moved) refocused \(hands.refocused) missed \(hands.missed)")
}

@MainActor
final class Meeting: NSObject, NSApplicationDelegate, AVAudioPlayerDelegate {
    var window: NSWindow?
    var tiles: [CALayer] = []
    var player: AVAudioPlayer?
    var files: [URL] = []
    var turn = 0, frame = 0
    let note = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent().appendingPathComponent("meeting.log")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 80, width: 1080, height: 660), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Planning call"
        window.backgroundColor = .black
        let view = window.contentView ?? NSView()
        view.wantsLayer = true
        for index in 0..<2 {
            let tile = CAGradientLayer()
            tile.frame = NSRect(x: 20 + index * 530, y: 60, width: 510, height: 560)
            tile.cornerRadius = 12
            view.layer?.addSublayer(tile)
            let face = CALayer()
            face.frame = NSRect(x: 155, y: 180, width: 200, height: 240)
            face.cornerRadius = 100
            face.backgroundColor = NSColor.systemOrange.cgColor
            tile.addSublayer(face)
            tiles.append(tile)
            let name = NSTextField(labelWithString: ["Speaker one", "Speaker two"][index])
            name.textColor = .white
            name.frame = NSRect(x: 30 + index * 530, y: 30, width: 200, height: 20)
            view.addSubview(name)
        }
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let folder = Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")
        files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "aiff" }.sorted { $0.path < $1.path }
        speak()
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.draw() } }
        RunLoop.main.add(timer, forMode: .common)
    }

    func draw() {
        frame += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, tile) in tiles.enumerated() {
            let phase = Double(frame) / 11 + Double(index) * 2
            (tile as? CAGradientLayer)?.colors = [
                NSColor(hue: 0.55 + 0.04 * sin(phase / 9), saturation: 0.5, brightness: 0.5, alpha: 1).cgColor,
                NSColor(hue: 0.62, saturation: 0.4, brightness: 0.3, alpha: 1).cgColor,
            ]
            tile.sublayers?.first?.position = CGPoint(x: 255 + 14 * sin(phase), y: 300 + 9 * cos(phase * 1.3))
        }
        CATransaction.commit()
    }

    func speak() {
        guard !files.isEmpty else { return }
        player = try? AVAudioPlayer(contentsOf: files[turn % files.count])
        player?.delegate = self
        let started = player?.play() ?? false
        try? "turn \(turn) playing \(started)\n".write(to: note, atomically: true, encoding: .utf8)
        turn += 1
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { MainActor.assumeIsolated { self.speak() } }
    }
}

let systemOwners = ["SecurityAgent", "universalAccessAuthWarn", "UserNotificationCenter", "CoreServicesUIAgent"]

func windowText(_ pid: Int32) -> [String] {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
    var queue = attribute(AXUIElementCreateApplication(pid), "AXWindows") as? [AXUIElement] ?? []
    var index = 0
    var found: [String] = []
    let end = Date().addingTimeInterval(5)
    while index < queue.count, index < 400, Date() < end {
        let item = queue[index]
        let role = attribute(item, "AXRole") as? String ?? "?"
        for name in ["AXTitle", "AXValue", "AXDescription"] {
            if let text = attribute(item, name) as? String, !text.isEmpty { found.append("\(role): \(text)") }
        }
        queue += attribute(item, "AXChildren") as? [AXUIElement] ?? []
        index += 1
    }
    return found
}

func recordSystemWindows(_ folder: String) {
    setvbuf(stdout, nil, _IOLBF, 0)
    var open: Set<Int> = []
    var pictures = 0
    var first = true
    func write(_ line: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        print(String(decoding: data, as: UTF8.self))
    }
    while getppid() != 1 {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            sleep(1)
            continue
        }
        var now: Set<Int> = []
        for window in list {
            guard let owner = window["kCGWindowOwnerName"] as? String, systemOwners.contains(owner),
                let id = window["kCGWindowNumber"] as? Int, let pid = window["kCGWindowOwnerPID"] as? Int
            else { continue }
            now.insert(id)
            guard !open.contains(id) else { continue }
            let seen = Date().timeIntervalSince1970
            write([
                "event": first ? "ALREADY THERE" : "OPENED", "time": seen, "id": id, "owner": owner,
                "name": window["kCGWindowName"] as? String ?? "", "bounds": "\(window["kCGWindowBounds"] ?? "")",
            ])
            var text: [String] = []
            for _ in 0..<4 where text.isEmpty {
                usleep(400_000)
                text = windowText(Int32(pid))
            }
            var line: [String: Any] = ["event": "DETAILS", "time": seen, "id": id, "text": text]
            if pictures < 5 {
                pictures += 1
                let path = "\(folder)/system-window-\(Int(seen))-\(id).png"
                let camera = Process()
                camera.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                camera.arguments = ["-x", path]
                if (try? camera.run()) != nil {
                    let end = Date().addingTimeInterval(10)
                    while camera.isRunning, Date() < end { usleep(100_000) }
                    if camera.isRunning { camera.terminate() }
                }
                line["picture"] = FileManager.default.fileExists(atPath: path) ? path : "none"
            }
            write(line)
        }
        for id in open.subtracting(now) { write(["event": "CLOSED", "time": Date().timeIntervalSince1970, "id": id]) }
        open = now
        if first { write(["event": "RECORDING", "time": Date().timeIntervalSince1970, "id": 0]) }
        first = false
        sleep(1)
    }
}

func timeAnswers(_ pid: Int32) {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 60)
    var asks = 0
    while kill(pid, 0) == 0 {
        let began = Date()
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, "AXRole" as CFString, &value)
        let took = Date().timeIntervalSince(began)
        asks += 1
        if asks == 1 || took > 0.5 {
            print("ANSWER \(String(format: "%.2f %.2f", began.timeIntervalSince1970, took)) result \(result.rawValue)")
        }
        usleep(150_000)
    }
    print("ASKED \(asks)")
}

func bigWindows(_ pid: Int) -> Int {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.filter { window in
        let bounds = window["kCGWindowBounds"] as? [String: Any] ?? [:]
        return window["kCGWindowOwnerPID"] as? Int == pid && (window["kCGWindowLayer"] as? Int ?? 99) < 25
            && (bounds["Width"] as? Double ?? 0) > 300 && (bounds["Height"] as? Double ?? 0) > 60
    }.count
}

if Bundle.main.bundleIdentifier == "test.example.meeting" {
    let app = NSApplication.shared
    let meeting = MainActor.assumeIsolated { Meeting() }
    app.delegate = meeting
    app.setActivationPolicy(.regular)
    app.run()
} else if args.count == 2, args[1] == "access" {
    print("ACCESS accessibility \(AXIsProcessTrusted()) screen \(CGPreflightScreenCaptureAccess()) post \(CGPreflightPostEventAccess()) mic \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
} else if args.count == 2, args[1] == "asks" {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let askers = ["SecurityAgent", "universalAccessAuthWarn", "UserNotificationCenter", "CoreServicesUIAgent"]
    for owner in list.compactMap({ $0["kCGWindowOwnerName"] as? String }) where askers.contains(owner) { print("ASKS \(owner)") }
} else if args.count == 4, args[1] == "press", let pid = Int32(args[2]) {
    print("PRESS \(args[3]) \(press(pid, args[3]))")
} else if args.count == 7, args[1] == "drive", let seconds = Double(args[3]) {
    drive(args[2], seconds, args[4], args[5], args[6])
} else if args.count == 3, args[1] == "shows", let pid = Int(args[2]) {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let isShown = list.contains { $0["kCGWindowOwnerPID"] as? Int == pid && $0["kCGWindowLayer"] as? Int == 0 }
    print(isShown ? "SHOWN" : "HIDDEN")
} else if args.count == 3, args[1] == "record-system-windows" {
    recordSystemWindows(args[2])
} else if args.count == 3, args[1] == "time-answers", let pid = Int32(args[2]) {
    setvbuf(stdout, nil, _IOLBF, 0)
    timeAnswers(pid)
} else if args.count == 3, args[1] == "one-answer", let pid = Int32(args[2]) {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 60)
    var value: CFTypeRef?
    print("ONE ANSWER \(AXUIElementCopyAttributeValue(app, "AXRole" as CFString, &value).rawValue)")
} else if args.count == 3, args[1] == "big-windows", let pid = Int(args[2]) {
    print("BIG WINDOWS \(bigWindows(pid))")
} else if args.count == 2, args[1] == "look" {
    let workspace = NSWorkspace.shared
    print("LOOK less transparency \(workspace.accessibilityDisplayShouldReduceTransparency) more contrast \(workspace.accessibilityDisplayShouldIncreaseContrast) less motion \(workspace.accessibilityDisplayShouldReduceMotion)")
} else if args.count == 2, args[1] == "test-notice" {
    print("NOTICE \(CFUserNotificationDisplayNotice(6, CFOptionFlags(kCFUserNotificationNoteAlertLevel), nil, nil, nil, "Recorder check" as CFString, "This made-up notice closes by itself." as CFString, "OK" as CFString))")
} else if args.count == 2, args[1] == "windows" {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in list where (window["kCGWindowLayer"] as? Int ?? 0) < 25 {
        print("WINDOW \(window["kCGWindowOwnerName"] ?? "?") \(window["kCGWindowBounds"] ?? "")".replacingOccurrences(of: "\n", with: " "))
    }
}
