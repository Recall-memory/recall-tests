import AppKit

struct Look {
    var milliseconds: Double
    var windows: Int
    var titled: Int
}

func look() -> Look {
    let own = ProcessInfo.processInfo.processIdentifier
    let start = ContinuousClock.now
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    var windows = 0
    var titled = 0
    for info in list {
        guard info[kCGWindowNumber as String] is UInt32,
            let owner = info[kCGWindowOwnerPID as String] as? Int32,
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            CGRect(dictionaryRepresentation: bounds as CFDictionary) != nil
        else { continue }
        let title = info[kCGWindowName as String] as? String ?? ""
        if owner == own {
            windows += 1
            if !title.isEmpty { titled += 1 }
        }
    }
    let took = ContinuousClock.now - start
    return Look(milliseconds: took / .milliseconds(1), windows: windows, titled: titled)
}

func line(_ name: String, _ looks: [Look]) -> String {
    let times = looks.map(\.milliseconds).sorted()
    func at(_ share: Double) -> String {
        let index = min(times.count - 1, Int((Double(times.count) * share).rounded(.up)) - 1)
        return String(format: "%.2f", times[max(0, index)])
    }
    let seen = looks.map(\.windows).min() ?? 0
    let titled = looks.map(\.titled).min() ?? 0
    return "TIME \(name) | windows seen \(seen), with a title \(titled) | looks \(times.count)"
        + " | middle \(at(0.5)) ms | 99 of 100 under \(at(0.99)) ms | slowest \(at(1)) ms"
}

@MainActor
func makeWindows(_ count: Int) -> [NSWindow] {
    (0..<count).map { index in
        let window = NSWindow(
            contentRect: NSRect(
                x: 40 + (index % 20) * 25,
                y: 40 + (index / 20) * 30,
                width: 320,
                height: 220
            ),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let end = index % 4 == 0 ? " " + String(repeating: "long title ", count: 25) : ""
        window.title = "Garden page \(index)\(end)"
        window.orderFrontRegardless()
        return window
    }
}

guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
    CommandLine.arguments.count == 3, let count = Int(CommandLine.arguments[1])
else {
    print("Only for a GitHub Mac: time WINDOWS NAME")
    exit(2)
}
let name = CommandLine.arguments[2]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let windows = MainActor.assumeIsolated { makeWindows(count) }

Thread.detachNewThread {
    let limit = ContinuousClock.now + .seconds(30)
    while look().windows < count, ContinuousClock.now < limit { Thread.sleep(forTimeInterval: 0.2) }
    guard look().windows >= count else {
        print("FAILED \(name): only \(look().windows) of \(count) windows")
        exit(1)
    }
    var quick: [Look] = []
    for _ in 0..<1_000 {
        quick.append(look())
        Thread.sleep(forTimeInterval: 0.02)
    }
    print(line("\(name), every 20 ms", quick))
    var calm: [Look] = []
    for _ in 0..<100 {
        Thread.sleep(forTimeInterval: 1)
        calm.append(look())
    }
    print(line("\(name), every second", calm))
    exit(0)
}
withExtendedLifetime(windows) { app.run() }
