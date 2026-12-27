import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

@MainActor
enum Window {
    private static var window: NSWindow?
    private static var isBright = false

    static func run(_ color: String, slot: Int, note: String) {
        try? String(ProcessInfo.processInfo.processIdentifier)
            .write(toFile: note, atomically: true, encoding: .utf8)
        UserDefaults.standard.register(defaults: [
            "NSTreatUnknownArgumentsAsOpen": "NO", "ApplePersistenceIgnoreState": true,
        ])
        NSApplication.shared.setActivationPolicy(.accessory)
        let made = NSWindow(
            contentRect: CGRect(x: 80 + 240 * slot, y: 260, width: 200, height: 160),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        made.isReleasedWhenClosed = false
        made.isRestorable = false
        made.hasShadow = false
        made.level = .floating
        window = made
        paint(color)
        made.orderFrontRegardless()
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { paint(color) }
        }
        RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { exit(0) }
        NSApplication.shared.run()
    }

    private static func paint(_ color: String) {
        isBright.toggle()
        let red = color == "two" ? (isBright ? 1 : 0.95) : 0
        let blue = color == "two" ? red : (isBright ? 1 : 0.9)
        window?.backgroundColor = NSColor(srgbRed: red, green: 0, blue: blue, alpha: 1)
    }
}

struct Points: Equatable, Sendable {
    static let enough = 20
    static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    var one = 0
    var two = 0

    static func read(_ buffer: CVPixelBuffer) -> Points? {
        guard CVPixelBufferGetPixelFormatType(buffer) == format else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        var found = Points()
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<CVPixelBufferGetWidthOfPlane(buffer, 1) {
                let blue = row[2 * x]
                let red = row[2 * x + 1]
                if blue >= 200, red <= 125 { found.one += 1 }
                if blue >= 165, red >= 165 { found.two += 1 }
            }
        }
        return found
    }

    static func made(blue: UInt8, red: UInt8) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 400, format, nil, &created)
        guard let created else { return nil }
        CVPixelBufferLockBaseAddress(created, [])
        defer { CVPixelBufferUnlockBaseAddress(created, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(created, 1) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(created, 1)
        for y in 0..<200 {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<320 {
                let inside = (100..<110).contains(x) && (50..<60).contains(y)
                row[2 * x] = inside ? blue : 128
                row[2 * x + 1] = inside ? red : 128
            }
        }
        return created
    }
}

func hostTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

final class Watch: @unchecked Sendable {
    static let shared = Watch()
    private let lock = NSLock()
    private var step = "start"
    private var since = hostTime()

    func now(_ step: String) {
        lock.withLock {
            self.step = step
            since = hostTime()
        }
    }

    private var last: (step: String, since: Double) { lock.withLock { (step, since) } }

    func begin() {
        now("start")
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 1)
                let last = Watch.shared.last
                guard hostTime() - last.since > 90 else { continue }
                say("STUCK " + last.step)
                _exit(7)
            }
        }
    }
}

func next(_ file: String) -> Int {
    (try? String(contentsOfFile: file, encoding: .utf8)).flatMap { Int($0) } ?? 0
}

func note(_ index: Int, in file: String) {
    try? String(index).write(toFile: file, atomically: true, encoding: .utf8)
}

struct Seen: Equatable, Sendable {
    var frames = 0
    var one = 0
    var two = 0
    var most = 0

    static func of(_ points: [Points]) -> Seen {
        Seen(
            frames: points.count,
            one: points.count { $0.one >= Points.enough },
            two: points.count { $0.two >= Points.enough },
            most: points.map(\.two).max() ?? 0
        )
    }

    var letter: String {
        if two > 0 { return "B" }
        return frames >= 5 && one == frames ? "A" : "C"
    }
}

final class Frames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var found: [(at: Double, points: Points)] = []
    private var isStopped = false

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, let image = CMSampleBufferGetImageBuffer(sampleBuffer),
            let points = Points.read(image)
        else { return }
        lock.withLock { found.append((hostTime(), points)) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { isStopped = true }
    }

    var stopped: Bool { lock.withLock { isStopped } }

    func seen(since start: Double) -> Seen {
        lock.withLock { Seen.of(found.filter { $0.at >= start }.map(\.points)) }
    }
}

struct Places: Sendable {
    var color: String
    var copy: String
    var other: String
    var toolOne: String
    var toolTwo: String
    var notes: String
}

struct Case: Sendable {
    var named: [KeyPath<Places, String> & Sendable]
    var others: [KeyPath<Places, String> & Sendable]
    var isLate = false
    var excepts = false
    var narrows = false
}

let cases = [
    Case(named: [\.toolOne], others: [\.toolTwo]),
    Case(named: [\.toolOne], others: [\.toolTwo], isLate: true),
    Case(named: [\.toolOne], others: [\.toolOne]),
    Case(named: [\.toolOne], others: [\.toolTwo], narrows: true),
    Case(named: [\.color], others: [\.copy]),
    Case(named: [\.color], others: [\.copy], isLate: true),
    Case(named: [\.color], others: [\.copy], excepts: true),
    Case(named: [\.color], others: [\.other]),
    Case(named: [\.color], others: [\.other], isLate: true),
    Case(named: [\.color], others: [\.other], narrows: true),
    Case(named: [\.other], others: [\.color, \.copy]),
    Case(named: [\.color], others: [\.toolTwo]),
    Case(named: [\.toolOne], others: [\.color]),
]

enum Start: CaseIterable, Sendable { case open, direct }

final class Programs: @unchecked Sendable {
    private let notes: String
    private var count = 0
    private var running: Set<Int32> = []

    init(notes: String) { self.notes = notes }

    func start(_ program: String, color: String, slot: Int, how: Start = .direct) async -> Int32? {
        count += 1
        let note = "\(notes)/\(ProcessInfo.processInfo.processIdentifier)-\(count)"
        let words = ["window", color, String(slot), note]
        let process = Process()
        switch how {
        case .direct:
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = words
        case .open:
            let app = URL(fileURLWithPath: program).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments =
                ["-n", "-g", "--env", "GITHUB_ACTIONS=true", app.path, "--args"] + words
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        if how == .direct {
            running.insert(process.processIdentifier)
            return process.processIdentifier
        }
        for _ in 0..<1_000 {
            if let text = try? String(contentsOfFile: note, encoding: .utf8),
                let id = Int32(text), id > 1
            {
                running.insert(id)
                return id
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    func finish() async {
        for id in running { kill(id, SIGKILL) }
        running = []
        try? await Task.sleep(for: .milliseconds(500))
    }
}

func content() async -> SCShareableContent? {
    try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
}

func listed(_ ids: [Int32]) async -> SCShareableContent? {
    for _ in 0..<40 {
        if let found = await content(),
            ids.allSatisfy({ id in
                found.applications.contains { $0.processID == id }
                    && found.windows.contains {
                        $0.owningApplication?.processID == id && $0.isOnScreen
                    }
            })
        {
            return found
        }
        try? await Task.sleep(for: .milliseconds(250))
    }
    return nil
}

func filter(_ content: SCShareableContent, naming ids: [Int32], except: [Int32])
    -> SCContentFilter?
{
    guard let display = content.displays.first else { return nil }
    return SCContentFilter(
        display: display,
        including: content.applications.filter { ids.contains($0.processID) },
        exceptingWindows: content.windows.filter {
            except.contains($0.owningApplication?.processID ?? 0)
        }
    )
}

func names(_ ids: [Int32], in content: SCShareableContent?) -> String {
    ids.map { id in
        let app = content?.applications.first { $0.processID == id }
        let known = NSRunningApplication(processIdentifier: id)?.bundleIdentifier ?? ""
        return (app.map { $0.bundleIdentifier.isEmpty ? "0" : "1" } ?? "-")
            + (known.isEmpty ? "0" : "1")
    }.joined(separator: ",")
}

func show(_ item: Case, _ places: Places, _ programs: Programs) async -> String {
    var named: [Int32] = []
    var others: [Int32] = []
    for path in item.named {
        guard let id = await programs.start(places[keyPath: path], color: "one", slot: 0) else {
            return "C 1"
        }
        named.append(id)
    }
    func startOthers() async -> Bool {
        for (index, path) in item.others.enumerated() {
            guard
                let id = await programs.start(
                    places[keyPath: path],
                    color: "two",
                    slot: index + 1
                )
            else { return false }
            others.append(id)
        }
        return true
    }
    if !item.isLate, await !startOthers() { return "C 1" }
    guard let first = await listed(named + others), let display = first.displays.first,
        let final = filter(
            first,
            naming: named + (item.excepts ? others : []),
            except: item.excepts ? others : []
        ),
        let wide = filter(first, naming: named + others, except: [])
    else { return "C 2" }
    let configuration = SCStreamConfiguration()
    configuration.width = display.width / 4 * 2
    configuration.height = display.height / 4 * 2
    configuration.pixelFormat = Points.format
    configuration.showsCursor = false
    configuration.queueDepth = 4
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
    let frames = Frames()
    let stream = SCStream(
        filter: item.narrows ? wide : final,
        configuration: configuration,
        delegate: frames
    )
    var before = Seen()
    Watch.shared.now("stream")
    do {
        try stream.addStreamOutput(
            frames,
            type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "frames")
        )
        try await stream.startCapture()
        try await Task.sleep(for: .seconds(2))
        if item.narrows {
            before = frames.seen(since: 0)
            try await stream.updateContentFilter(final)
        }
    } catch {
        return "C 3"
    }
    let opened = hostTime()
    if item.isLate {
        guard await startOthers(), await listed(named + others) != nil else { return "C 4" }
    }
    let changed = hostTime()
    var waited = 0.0
    repeat {
        try? await Task.sleep(for: .milliseconds(500))
        waited = hostTime() - changed
        guard item.narrows else { break }
    } while frames.seen(since: hostTime() - 1).two > 0 && waited < 20
    let start = hostTime()
    try? await Task.sleep(for: .seconds(2.5))
    let seen = frames.seen(since: start)
    let after = await content()
    if item.isLate { before = frames.seen(since: opened) }
    Watch.shared.now("all")
    let everything = hostTime()
    if let display = after?.displays.first {
        try? await stream.updateContentFilter(
            SCContentFilter(display: display, excludingWindows: [])
        )
    }
    while frames.seen(since: everything).most < 1_000, hostTime() - everything < 3 {
        try? await Task.sleep(for: .milliseconds(100))
    }
    let control = frames.seen(since: everything).most
    let isStopped = frames.stopped
    let stopping = Task { try? await stream.stopCapture() }
    try? await Task.sleep(for: .milliseconds(300))
    stopping.cancel()
    let numbers = [
        seen.frames, seen.one, seen.two, seen.most, before.two, Int(waited * 10), control,
    ]
    var letter = seen.letter
    if item.isLate, before.two > 0 { letter = "B" }
    if letter == "A", control < 1_000 || (item.narrows && before.two == 0) { letter = "C 6" }
    if letter == "C" { letter = "C 0" }
    return (isStopped ? "C 5 " : letter + " ")
        + numbers.map(String.init).joined(separator: " ") + " "
        + names(named + others, in: after)
}

struct Looks: Equatable, Sendable {
    var looks = 0
    var isKnownAt = -1
    var isListedAt = -1
    var windowAt = -1
    var nameAt = -1
    var nameless = 0
    var namelessButKnown = 0
    var lastNameless = -1
    var lastUnknown = -1

    mutating func add(at time: Int, isKnown: Bool, isListed: Bool, hasWindow: Bool, hasName: Bool) {
        looks += 1
        if isKnown, isKnownAt < 0 { isKnownAt = time }
        if isListed, isListedAt < 0 { isListedAt = time }
        if hasWindow, windowAt < 0 { windowAt = time }
        if isListed, hasName, nameAt < 0 { nameAt = time }
        guard isListed, !hasName else { return }
        nameless += 1
        lastNameless = time
        if isKnown { namelessButKnown += 1 } else { lastUnknown = time }
    }

    var line: String {
        [
            looks, isKnownAt, isListedAt, windowAt, nameAt, nameless, namelessButKnown,
            lastNameless, lastUnknown,
        ]
        .map(String.init).joined(separator: " ")
    }
}

func look(at id: Int32, for seconds: Double, since start: Double) async -> Looks {
    var found = Looks()
    while hostTime() - start < seconds {
        let began = hostTime()
        let known = NSRunningApplication(processIdentifier: id)?.bundleIdentifier ?? ""
        if let list = await content() {
            let app = list.applications.first { $0.processID == id }
            found.add(
                at: Int((hostTime() - start) * 1_000),
                isKnown: !known.isEmpty,
                isListed: app != nil,
                hasWindow: list.windows.contains { $0.owningApplication?.processID == id },
                hasName: app?.bundleIdentifier.isEmpty == false
            )
        }
        let rest = 0.05 - (hostTime() - began)
        if rest > 0 { try? await Task.sleep(for: .seconds(rest)) }
    }
    return found
}

func say(_ line: String) {
    print("F " + line)
    fflush(stdout)
}

func check() -> Bool {
    let one = Points.made(blue: 240, red: 110).flatMap(Points.read)
    let two = Points.made(blue: 214, red: 230).flatMap(Points.read)
    let blue = Points(one: 90)
    var looks = Looks()
    looks.add(at: 50, isKnown: true, isListed: false, hasWindow: false, hasName: false)
    looks.add(at: 100, isKnown: true, isListed: true, hasWindow: false, hasName: false)
    looks.add(at: 150, isKnown: false, isListed: true, hasWindow: true, hasName: false)
    looks.add(at: 200, isKnown: true, isListed: true, hasWindow: true, hasName: true)
    let checks = [
        one == Points(one: 100),
        two == Points(two: 100),
        Points.made(blue: 128, red: 128).flatMap(Points.read) == Points(),
        Seen.of(Array(repeating: blue, count: 9)).letter == "A",
        Seen.of(Array(repeating: blue, count: 9) + [Points(one: 90, two: 40)]).letter == "B",
        Seen.of(Array(repeating: blue, count: 4)).letter == "C",
        Seen.of(Array(repeating: blue, count: 9) + [Points()]).letter == "C",
        Seen.of([]).letter == "C",
        looks.line == "4 50 100 150 200 2 1 150 150",
        cases.count == 13,
    ]
    say("check \(checks.count { $0 }) of \(checks.count)")
    return checks.allSatisfy { $0 }
}

let words = Array(CommandLine.arguments.dropFirst())
if words == ["check"] { exit(check() ? 0 : 4) }
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
    print("Only for GitHub's Macs: it opens windows and records the screen.")
    exit(3)
}
if words.count == 4, words[0] == "window", let slot = Int(words[2]) {
    Window.run(words[1], slot: slot, note: words[3])
} else if words.count == 9, words[0] == "run", let seconds = Double(words[7]) {
    _ = await MainActor.run { NSApplication.shared }
    guard CGPreflightScreenCaptureAccess() else {
        say("0")
        exit(5)
    }
    say("macOS " + ProcessInfo.processInfo.operatingSystemVersionString)
    let places = Places(
        color: words[1],
        copy: words[2],
        other: words[3],
        toolOne: words[4],
        toolTwo: words[5],
        notes: words[6]
    )
    let limit = hostTime() + seconds
    let file = words[8]
    let programs = Programs(notes: places.notes)
    Watch.shared.begin()
    for path in [places.color, places.copy, places.other, places.toolOne, places.toolTwo] {
        _ = await programs.start(path, color: "one", slot: 0)
    }
    try? await Task.sleep(for: .seconds(3))
    await programs.finish()
    let size = cases.count + Start.allCases.count
    for index in next(file)..<max(next(file), 6 * size) where hostTime() < limit {
        note(index + 1, in: file)
        let round = index / size + 1
        let place = index % size
        Watch.shared.now("\(round).\(place + 1)")
        if place < cases.count {
            let line = await show(cases[place], places, programs)
            await programs.finish()
            say("\(round).\(place + 1) \(line)")
            continue
        }
        let way = place - cases.count
        let first = await programs.start(places.color, color: "one", slot: 0, how: .open)
        _ = await listed([first].compactMap { $0 })
        let start = hostTime()
        guard let first,
            let second = await programs.start(
                places.copy,
                color: "two",
                slot: 1,
                how: Start.allCases[way]
            )
        else {
            say("\(round) L\(way + 1) E")
            await programs.finish()
            continue
        }
        let found = await look(at: second, for: 8, since: start)
        Watch.shared.now("later")
        if round == 1 { try? await Task.sleep(for: .seconds(50)) }
        let ids = names([first, second], in: await content())
        say("\(round) L\(way + 1) \(found.line) \(ids)")
        await programs.finish()
    }
    say("END")
    exit(0)
}
exit(2)
