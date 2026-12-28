import AppKit

struct Look {
    var milliseconds: Double
    var windows: Int
    var titled: Int
}

enum Way: String, CaseIterable {
    case everything = "all unpacked"
    case ownOnly = "three unpacked"
    case answer = "answer only"
}

let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]

func unpackAll() -> [(UInt32, String)] {
    let own = ProcessInfo.processInfo.processIdentifier
    let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { info in
        guard let number = info[kCGWindowNumber as String] as? UInt32,
            let owner = info[kCGWindowOwnerPID as String] as? Int32,
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            CGRect(dictionaryRepresentation: bounds as CFDictionary) != nil
        else { return nil }
        let title = info[kCGWindowName as String] as? String ?? ""
        _ = info[kCGWindowLayer as String] as? Int
        _ = info[kCGWindowAlpha as String] as? Double
        return owner == own ? (number, title) : nil
    }
}

func value(_ key: CFString, in info: CFDictionary) -> UnsafeRawPointer? {
    CFDictionaryGetValue(info, Unmanaged.passUnretained(key).toOpaque())
}

func integer(_ key: CFString, in info: CFDictionary) -> Int64? {
    guard let raw = value(key, in: info) else { return nil }
    var number: Int64 = 0
    let read = CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .sInt64Type, &number)
    return read ? number : nil
}

func unpack(only wanted: Set<UInt32>) -> [(UInt32, String)] {
    let own = Int64(ProcessInfo.processInfo.processIdentifier)
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) else { return [] }
    var found: [(UInt32, String)] = []
    for index in 0..<CFArrayGetCount(list) {
        let info = unsafeBitCast(CFArrayGetValueAtIndex(list, index), to: CFDictionary.self)
        guard integer(kCGWindowOwnerPID, in: info) == own,
            let number = integer(kCGWindowNumber, in: info).map({ UInt32($0) }),
            wanted.contains(number), let bounds = value(kCGWindowBounds, in: info),
            CGRect(dictionaryRepresentation: unsafeBitCast(bounds, to: CFDictionary.self)) != nil
        else { continue }
        let title = value(kCGWindowName, in: info).map {
            unsafeBitCast($0, to: CFString.self) as String
        }
        found.append((number, title ?? ""))
    }
    return found
}

func look(_ way: Way, wanted: Set<UInt32>) -> Look {
    let start = ContinuousClock.now
    var found: [(UInt32, String)] = []
    var answered = 0
    switch way {
    case .everything: found = unpackAll()
    case .ownOnly: found = unpack(only: wanted)
    case .answer:
        answered = CGWindowListCopyWindowInfo(options, kCGNullWindowID).map(CFArrayGetCount) ?? 0
    }
    let took = ContinuousClock.now - start
    return Look(
        milliseconds: took / .milliseconds(1),
        windows: way == .answer ? answered : found.count,
        titled: found.filter { !$0.1.isEmpty }.count
    )
}

func line(_ name: String, _ looks: [Look]) -> String {
    let times = looks.map(\.milliseconds).sorted()
    func at(_ share: Double) -> String {
        let index = min(times.count - 1, Int((Double(times.count) * share).rounded(.up)) - 1)
        return String(format: "%.2f", times[max(0, index)])
    }
    let seen = looks.map(\.windows).min() ?? 0
    let titled = looks.map(\.titled).min() ?? 0
    return "TIME \(name) | windows \(seen), with a title \(titled) | looks \(times.count)"
        + " | middle \(at(0.5)) ms | 99 of 100 under \(at(0.99)) ms | slowest \(at(1)) ms"
}

func measure(_ name: String, rounds: Int, pause: TimeInterval, wanted: Set<UInt32>) {
    var looks: [Way: [Look]] = [:]
    for round in 0..<rounds {
        for step in Way.allCases.indices {
            let way = Way.allCases[(round + step) % Way.allCases.count]
            Thread.sleep(forTimeInterval: pause)
            looks[way, default: []].append(look(way, wanted: wanted))
        }
    }
    for way in Way.allCases { print(line("\(name), \(way.rawValue)", looks[way] ?? [])) }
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
    CommandLine.arguments.count == 4, let count = Int(CommandLine.arguments[1]), count > 3,
    let calmRounds = Int(CommandLine.arguments[3])
else {
    print("Only for a GitHub Mac: time WINDOWS NAME CALM-ROUNDS")
    exit(2)
}
let name = CommandLine.arguments[2]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let windows = MainActor.assumeIsolated { makeWindows(count) }

Thread.detachNewThread {
    let limit = ContinuousClock.now + .seconds(30)
    while unpackAll().count < count, ContinuousClock.now < limit {
        Thread.sleep(forTimeInterval: 0.2)
    }
    let seen = unpackAll()
    let wanted = Set(seen.map(\.0).sorted().prefix(3))
    guard seen.count >= count, unpack(only: wanted).count == 3 else {
        print("FAILED \(name): only \(seen.count) of \(count) windows")
        exit(1)
    }
    measure("\(name), every 20 ms", rounds: 700, pause: 0.02, wanted: wanted)
    if calmRounds > 0 {
        measure("\(name), every second", rounds: calmRounds, pause: 1, wanted: wanted)
    }
    exit(0)
}
withExtendedLifetime(windows) { app.run() }
