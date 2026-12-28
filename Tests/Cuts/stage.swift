import AVFoundation
import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let nouns = "lantern bicycle window mountain pencil blanket hammer violin curtain mirror island wagon ladder engine pillow river candle basket dragon feather garden guitar helmet kettle jacket lemon rocket saddle tunnel whistle bottle camera bridge castle ticket button carpet diamond elephant tractor".split(separator: " ").map(String.init)

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success ? found : nil
}

@MainActor
final class Stage: NSObject, NSApplicationDelegate {
    let folder: String, began = Date().timeIntervalSince1970
    var window: NSWindow?, text: NSTextView?, player: AVAudioPlayer?, next = 0, slide = 0

    init(_ folder: String) { self.folder = folder }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 120, y: 160, width: 760, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Made-up talk"
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 760, height: 420))
        text.font = .systemFont(ofSize: 26)
        window.contentView = text
        window.makeKeyAndOrderFront(nil)
        self.window = window
        self.text = text
        NSApplication.shared.activate(ignoringOtherApps: true)
        print("STAGE \(began)")
        turn()
        say()
        RunLoop.main.add(Timer(timeInterval: 4, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.turn() } }, forMode: .common)
        RunLoop.main.add(Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.say() } }, forMode: .common)
    }

    func turn() {
        var seed = UInt64(slide + 11)
        let parts = "ba de fi go lu mo ne pa ri so tu va we zi ka lo me nu".split(separator: " ")
        let words = (0..<16).map { _ -> String in
            (0..<3).map { _ -> String in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return String(parts[Int((seed >> 33) % UInt64(parts.count))])
            }.joined()
        }
        text?.string = "Slide \(1000 + slide) shows " + words.joined(separator: " ")
        print("SLIDE \(1000 + slide) \(Date().timeIntervalSince1970)")
        slide += 1
    }

    func say() {
        player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: "\(folder)/\(next).wav"))
        let plays = player?.play() ?? false
        print("SAID \(next) \(Date().timeIntervalSince1970) \(player?.duration ?? 0) \(plays)")
        next += 1
    }
}

if args.count == 3, args[1] == "talk" {
    UserDefaults.standard.set("NO", forKey: "NSTreatUnknownArgumentsAsOpen")
    let app = NSApplication.shared
    let stage = MainActor.assumeIsolated { Stage(args[2]) }
    app.delegate = stage
    app.setActivationPolicy(.regular)
    withExtendedLifetime(stage) { app.run() }
} else if args.count == 4, args[1] == "press", let pid = Int32(args[2]) {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 10)
    var queue = value(app, "AXWindows") as? [AXUIElement] ?? [], index = 0
    while index < queue.count, index < 1500 {
        let item = queue[index]
        if value(item, "AXRole") as? String == "AXButton", ["AXTitle", "AXDescription"].contains(where: { value(item, $0) as? String == args[3] }) {
            print("PRESSED \(AXUIElementPerformAction(item, "AXPress" as CFString).rawValue)")
            exit(0)
        }
        queue += value(item, "AXChildren") as? [AXUIElement] ?? []
        index += 1
    }
    print("NO BUTTON")
} else if args.count == 3, args[1] == "menu", let pid = Int32(args[2]) {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 5)
    guard let bar = value(app, "AXExtrasMenuBar"), let item = (value(bar as! AXUIElement, "AXChildren") as? [AXUIElement])?.first else { print("no menu bar item"); exit(0) }
    print(["AXTitle", "AXDescription", "AXHelp", "AXValue"].compactMap { value(item, $0) as? String }.filter { !$0.isEmpty }.joined(separator: " / "))
} else if args.count == 2, args[1] == "answer" {
    for name in ["UserNotificationCenter", "universalAccessAuthWarn", "CoreServicesUIAgent"] {
        for asking in NSWorkspace.shared.runningApplications where asking.executableURL?.lastPathComponent == name {
            let app = AXUIElementCreateApplication(asking.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 5)
            var queue = value(app, "AXWindows") as? [AXUIElement] ?? [], index = 0
            while index < queue.count, index < 400 {
                let item = queue[index]
                if value(item, "AXRole") as? String == "AXButton", let title = value(item, "AXTitle") as? String, title.hasPrefix("Allow") {
                    AXUIElementPerformAction(item, "AXPress" as CFString)
                    print("ANSWERED \(name) \(title)")
                    exit(0)
                }
                queue += value(item, "AXChildren") as? [AXUIElement] ?? []
                index += 1
            }
        }
    }
} else if args.count == 2, args[1] == "access" {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
    print("ACCESS accessibility \(AXIsProcessTrusted()) screen \(CGPreflightScreenCaptureAccess()) locked \(session["CGSSessionScreenIsLocked"] as? Bool ?? false)")
} else {
    exit(2)
}
