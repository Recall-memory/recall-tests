import AppKit
import ApplicationServices
import ScreenCaptureKit

setbuf(stdout, nil)
let bundle = Bundle.main.bundleIdentifier ?? ""
let args = CommandLine.arguments
var virtual: Int32 = 0
var size = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &virtual, &size, nil, 0) == 0, virtual == 1,
    ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" || bundle.hasPrefix("test.example.")
else {
    print("Only for cloud Macs. Nothing was opened.")
    exit(3)
}

typealias Look = [String: [String: [Double]]]

func numbers(_ rect: CGRect) -> [Double] { [rect.minX, rect.minY, rect.width, rect.height].map { Double($0) } }

@MainActor
func look() -> Look {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &count)
    var layout: [String: [Double]] = [:]
    for id in ids.prefix(Int(count)) {
        let mode = CGDisplayCopyDisplayMode(id)
        layout["\(id)"] =
            numbers(CGDisplayBounds(id)) + [
                Double(mode?.pixelWidth ?? -1), Double(mode?.pixelHeight ?? -1), mode?.refreshRate ?? -1,
                Double(CGDisplayMirrorsDisplay(id)), CGDisplayRotation(id),
            ]
    }
    var screens: [String: [Double]] = [:]
    var usable: [String: [Double]] = [:]
    var light: [String: [Double]] = [:]
    for (index, screen) in NSScreen.screens.enumerated() {
        screens["\(index)"] = numbers(screen.frame) + [Double(screen.backingScaleFactor)]
        usable["\(index)"] = numbers(screen.visibleFrame)
        light["\(index)"] = [Double(screen.maximumExtendedDynamicRangeColorComponentValue)]
    }
    return ["layout": layout, "screens": screens, "usable": usable, "light": light]
}

func differs(_ one: Look, _ other: Look) -> [String] {
    ["layout", "screens", "usable", "light"].filter { one[$0] != other[$0] }
}

func say(_ row: [String: Any]) {
    var row = row
    row["at"] = row["at"] ?? Date().timeIntervalSince1970
    guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
    print(String(decoding: data, as: UTF8.self))
}

@MainActor
final class Watch: NSObject, NSApplicationDelegate {
    var last: Look = [:]
    var count = 0
    var observers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        last = look()
        say(["what": "start", "look": last])
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
            ) { _ in
                let at = Date().timeIntervalSince1970
                MainActor.assumeIsolated { self.told(at) }
            }
        )
        let changed: CGDisplayReconfigurationCallBack = { id, flags, _ in
            let at = Date().timeIntervalSince1970
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            CGGetActiveDisplayList(16, &ids, &count)
            let mode = CGDisplayCopyDisplayMode(id)
            say([
                "what": "exact", "at": at, "display": Int(id), "flags": Int(flags.rawValue), "main": Thread.isMainThread,
                "active": ids.prefix(Int(count)).map { Int($0) }, "bounds": numbers(CGDisplayBounds(id)),
                "pixels": [mode?.pixelWidth ?? -1, mode?.pixelHeight ?? -1],
            ])
        }
        let answer = CGDisplayRegisterReconfigurationCallback(changed, nil)
        say(["what": "listening", "exact": Int(answer.rawValue)])
        for (name, word) in [(NSWorkspace.didLaunchApplicationNotification, "launched"), (NSWorkspace.didTerminateApplicationNotification, "ended")] {
            observers.append(
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { note in
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    say(["what": word, "app": app?.bundleIdentifier ?? "none"])
                }
            )
        }
    }

    func told(_ at: Double) {
        count += 1
        let (number, before, now) = (count, last, look())
        last = now
        say(["what": "notice", "at": at, "number": number, "differs": differs(before, now), "look": now])
        for delay in [0.05, 0.2, 0.5, 1, 2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    let later = look()
                    let since = differs(now, later)
                    if !since.isEmpty { say(["what": "later", "number": number, "after": delay, "differs": since]) }
                    self.last = later
                }
            }
        }
    }
}

@MainActor
final class Clock: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var beat: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screen = NSScreen.main?.frame ?? .zero
        let window = NSWindow(
            contentRect: NSRect(x: screen.minX + 20, y: screen.midY - 180, width: 600, height: 360),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.title = "Patch"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        self.window = window
        let bars = (0..<12).map { index in
            let bar = NSView(frame: NSRect(x: index * 50, y: 0, width: 50, height: 360))
            bar.wantsLayer = true
            window.contentView?.addSubview(bar)
            return bar
        }
        beat = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                for bar in bars { bar.layer?.backgroundColor = NSColor(white: .random(in: 0...1), alpha: 1).cgColor }
                guard bundle.hasSuffix("other"), let screen = NSScreen.screens.last, NSScreen.screens.count > 1,
                    window.screen != screen
                else { return }
                window.setFrameOrigin(NSPoint(x: screen.frame.minX + 100, y: screen.frame.minY + 100))
            }
        }
    }
}

final class Stream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let name: String
    let lock = NSLock()
    var counts: [String: Int] = [:]
    var stream: SCStream?

    init(_ name: String) { self.name = name }

    func open(_ display: SCDisplay) async throws {
        let settings = SCStreamConfiguration()
        settings.width = 480
        settings.height = 270
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 2)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: name))
        try await stream.startCapture()
        self.stream = stream
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let all = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let status = (all?.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        let names: [SCFrameStatus: String] = [.complete: "picture", .idle: "still", .blank: "blank", .suspended: "suspended", .started: "started", .stopped: "stopped"]
        lock.withLock { counts[status.flatMap { names[$0] } ?? "none", default: 0] += 1 }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        say(["what": "stream ended", "name": name, "code": (error as NSError).code])
    }

    func take() -> [String: Int] {
        lock.withLock {
            defer { counts = [:] }
            return counts
        }
    }
}

func streams(for seconds: Int, freshAt: Int) async {
    var open: [Stream] = []
    func add(_ word: String) async {
        do {
            for display in try await SCShareableContent.current.displays {
                let one = Stream("\(word) \(display.displayID)")
                try await one.open(display)
                open.append(one)
            }
            say(["what": "streams open", "name": word, "names": open.map(\.name)])
        } catch {
            say(["what": "streams failed", "name": word, "code": (error as NSError).code])
        }
    }
    say(["what": "streams may start", "allowed": CGPreflightScreenCaptureAccess()])
    await add("first")
    for second in 0..<seconds {
        try? await Task.sleep(for: .seconds(1))
        if second == freshAt { await add("fresh") }
        say(["what": "pictures", "second": second, "counts": Dictionary(uniqueKeysWithValues: open.map { ($0.name, $0.take()) })])
    }
}

func children(_ element: AXUIElement, _ name: String = "AXChildren") -> [AXUIElement] {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value as? [AXUIElement] ?? []
}

func word(_ element: AXUIElement, _ name: String) -> String {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value as? String ?? ""
}

func serve(_ delegate: any NSApplicationDelegate, _ policy: NSApplication.ActivationPolicy) -> Never {
    let app = NSApplication.shared
    app.delegate = delegate
    app.setActivationPolicy(policy)
    withExtendedLifetime(delegate) { app.run() }
    exit(0)
}

if ["test.example.clock", "test.example.other"].contains(bundle) { MainActor.assumeIsolated { serve(Clock(), .accessory) } }

switch args.count > 1 ? args[1] : "" {
case "watch":
    MainActor.assumeIsolated { serve(Watch(), .accessory) }
case "streams" where args.count == 4:
    _ = NSApplication.shared
    Task {
        await streams(for: Int(args[2]) ?? 0, freshAt: Int(args[3]) ?? 0)
        exit(0)
    }
    RunLoop.main.run()
case "quit" where args.count == 3:
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: args[2])
    print("QUIT \(apps.map { $0.terminate() })")
case "press" where args.count == 4:
    var queue = children(AXUIElementCreateApplication(Int32(args[2]) ?? 0), "AXWindows")
    var index = 0
    while index < queue.count, index < 2500 {
        let item = queue[index]
        if word(item, "AXRole") == "AXButton", word(item, "AXTitle").hasPrefix(args[3]) || word(item, "AXDescription").hasPrefix(args[3]) {
            print("PRESS \(AXUIElementPerformAction(item, "AXPress" as CFString).rawValue)")
            exit(0)
        }
        queue += children(item)
        index += 1
    }
    print("PRESS not there")
case "nudge" where args.count == 3:
    let step = Double(args[2]) ?? 0
    CGEvent(
        mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 700 + step, y: 200),
        mouseButton: .left
    )?.post(tap: .cghidEventTap)
default:
    print("unknown")
}
