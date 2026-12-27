import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

enum Shape: String, CaseIterable, Sendable {
    case base, still, short, small, across, page

    var frame: CGRect {
        switch self {
        case .base: CGRect(x: 100, y: 200, width: 300, height: 220)
        case .still: CGRect(x: 500, y: 200, width: 300, height: 220)
        case .short: CGRect(x: 500, y: 200, width: 200, height: 120)
        case .small: CGRect(x: 500, y: 200, width: 60, height: 18)
        case .across: CGRect(x: 250, y: 280, width: 300, height: 220)
        case .page: CGRect(x: 450, y: 150, width: 500, height: 400)
        }
    }
}

@MainActor
enum Window {
    private static var window: NSWindow?
    private static var isBright = false

    static func run(_ shape: Shape) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let made = NSWindow(
            contentRect: shape.frame,
            styleMask: shape == .page ? [.titled] : [.borderless],
            backing: .buffered,
            defer: false
        )
        made.isReleasedWhenClosed = false
        made.hasShadow = false
        made.level = shape == .page ? .normal : .floating
        made.animationBehavior = .none
        if shape == .page { made.title = "Page" }
        made.backgroundColor = colour(shape, bright: true)
        window = made
        switch shape {
        case .base:
            made.orderFrontRegardless()
            every(1.0 / 30) {
                isBright.toggle()
                window?.backgroundColor = colour(.base, bright: isBright)
            }
        case .short:
            every(0.4) {
                window?.orderFrontRegardless()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    MainActor.assumeIsolated { window?.orderOut(nil) }
                }
            }
        case .still, .small, .across, .page:
            made.orderFrontRegardless()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(0) }
        app.run()
    }

    private static func colour(_ shape: Shape, bright: Bool) -> NSColor {
        shape == .base
            ? NSColor(srgbRed: 0, green: 0, blue: bright ? 1 : 0.9, alpha: 1)
            : NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
    }

    private static func every(
        _ seconds: Double,
        _ work: @escaping @MainActor @Sendable () -> Void
    ) {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in
            MainActor.assumeIsolated { work() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
}

struct Points: Sendable {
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

struct Seen: Sendable {
    var frames = 0
    var one = 0
    var two = 0
    var most = 0
    var times = 0
    var quiet = 999.0
    var stopped = false
}

final class Frames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var found: [(at: ContinuousClock.Instant, points: Points)] = []
    private var isStopped = false

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer),
            let points = Points.read(image)
        else { return }
        lock.withLock { found.append((at: .now, points: points)) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { isStopped = true }
    }

    func seen(since start: ContinuousClock.Instant, until end: ContinuousClock.Instant) -> Seen {
        lock.withLock {
            let mine = found.filter { $0.at >= start && $0.at <= end }
            var seen = Seen()
            seen.frames = mine.count
            seen.one = mine.count { $0.points.one >= Points.enough }
            seen.two = mine.count { $0.points.two >= Points.enough }
            seen.most = mine.map(\.points.two).max() ?? 0
            var wasThere = false
            for item in mine {
                let isThere = item.points.two >= Points.enough
                if isThere, !wasThere { seen.times += 1 }
                wasThere = isThere
            }
            if let last = mine.last { seen.quiet = (end - last.at) / .seconds(1) }
            seen.stopped = isStopped
            return seen
        }
    }
}

struct Case: Sendable {
    var shape: Shape
    var isEarly: Bool
    var isCopy: Bool
    var isChanged: Bool

    static var all: [Case] {
        var cases: [Case] = []
        for shape in Shape.allCases where shape != .base {
            for isCopy in [false, true] {
                for isEarly in [true, false] {
                    cases.append(
                        Case(shape: shape, isEarly: isEarly, isCopy: isCopy, isChanged: false)
                    )
                }
            }
        }
        for shape in [Shape.still, .short] {
            for isEarly in [true, false] {
                cases.append(
                    Case(shape: shape, isEarly: isEarly, isCopy: false, isChanged: true)
                )
            }
        }
        return cases
    }
}

enum Answer: Equatable, Sendable {
    case a, b
    case c(Int)
}

func judge(_ shape: Shape, before: Int?, filtered: Seen, control: Seen) -> Answer {
    guard let before else { return .c(1) }
    guard before == 0 else { return .c(2) }
    if filtered.most >= Points.enough { return .b }
    if filtered.most > 0 { return .c(3) }
    if filtered.stopped || control.stopped { return .c(4) }
    guard control.frames >= 40, filtered.frames >= 40 else { return .c(5) }
    guard filtered.frames * 2 >= control.frames, filtered.quiet < 0.5 else { return .c(6) }
    guard filtered.one * 10 >= filtered.frames * 9 else { return .c(7) }
    let isShown =
        shape == .short ? control.times >= 5 : control.two * 10 >= control.frames * 9
    return isShown ? .a : .c(8)
}

let bundleID = "test.example.window"

func content() async throws -> SCShareableContent {
    try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
}

func started(_ program: String, _ shape: Shape) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = ["window", shape.rawValue]
    try process.run()
    return process
}

func listed(_ process: Process) async throws -> SCRunningApplication? {
    for _ in 0..<20 {
        let id = process.processIdentifier
        if let app = try await content().applications.first(where: { $0.processID == id }) {
            return app
        }
        try await Task.sleep(for: .milliseconds(250))
    }
    return nil
}

func configuration(_ display: SCDisplay) -> SCStreamConfiguration {
    let made = SCStreamConfiguration()
    made.width = display.width / 4 * 2
    made.height = display.height / 4 * 2
    made.pixelFormat = Points.format
    made.showsCursor = false
    made.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    return made
}

func picture(of display: SCDisplay) async -> Points? {
    await withCheckedContinuation { reply in
        SCScreenshotManager.captureSampleBuffer(
            contentFilter: SCContentFilter(display: display, excludingWindows: []),
            configuration: configuration(display)
        ) { buffer, _ in
            reply.resume(
                returning: buffer.flatMap(CMSampleBufferGetImageBuffer).flatMap(Points.read)
            )
        }
    }
}

func measure(_ item: Case, number: String, program: String, copy: String) async throws -> Answer {
    let first = try started(program, .base)
    defer {
        first.terminate()
        first.waitUntilExit()
    }
    guard let known = try await listed(first), let display = try await content().displays.first
    else { return .c(9) }
    let before = await picture(of: display)?.two
    var second: Process?
    defer {
        second?.terminate()
        second?.waitUntilExit()
    }
    let other = item.isCopy ? copy : program
    if item.isEarly {
        let early = try started(other, item.shape)
        second = early
        guard try await listed(early) != nil else { return .c(10) }
    }
    let filter = SCContentFilter(display: display, including: [known], exceptingWindows: [])
    let open = SCContentFilter(display: display, excludingWindows: [])
    let filtered = Frames()
    let control = Frames()
    let queue = DispatchQueue(label: "frames")
    let stream = SCStream(
        filter: item.isChanged ? open : filter,
        configuration: configuration(display),
        delegate: filtered
    )
    try stream.addStreamOutput(filtered, type: .screen, sampleHandlerQueue: queue)
    let whole = SCStream(
        filter: open,
        configuration: configuration(display),
        delegate: control
    )
    try whole.addStreamOutput(control, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    try await whole.startCapture()
    if item.isChanged {
        try await Task.sleep(for: .seconds(1))
        try await stream.updateContentFilter(filter)
        try await Task.sleep(for: .seconds(2))
    }
    let from = ContinuousClock.now
    let late = try second ?? started(other, item.shape)
    second = late
    let new = try await listed(late)
    try await Task.sleep(for: .seconds(1))
    let settled = ContinuousClock.now
    try await Task.sleep(for: .seconds(4))
    let end = ContinuousClock.now
    try? await stream.stopCapture()
    try? await whole.stopCapture()
    guard let new else { return .c(10) }
    guard known.bundleIdentifier == bundleID, new.bundleIdentifier == bundleID else {
        return .c(11)
    }
    guard first.isRunning, late.isRunning else { return .c(12) }
    var mine = filtered.seen(since: settled, until: end)
    mine.most = filtered.seen(since: from, until: end).most
    let all = control.seen(since: settled, until: end)
    let quiet = Int(min(mine.quiet, 99) * 100)
    say(
        "\(number) \(all.frames) \(all.two) \(all.times) \(mine.frames) \(mine.one) "
            + "\(mine.two) \(mine.most) \(quiet)"
    )
    return judge(item.shape, before: before, filtered: mine, control: all)
}

func say(_ line: String) {
    print("W " + line)
    fflush(stdout)
}

func run(program: String, copy: String, rounds: Int) async -> Bool {
    _ = await MainActor.run { NSApplication.shared }
    guard CGPreflightScreenCaptureAccess() else {
        say("0")
        return false
    }
    var counts = [0, 0, 0]
    for round in 1...rounds {
        for (index, item) in Case.all.enumerated() {
            let number = "\(round).\(index + 1)"
            let answer: Answer
            do {
                answer = try await measure(item, number: number, program: program, copy: copy)
            } catch {
                answer = .c(13)
            }
            switch answer {
            case .a:
                counts[0] += 1
                say("\(number) A")
            case .b:
                counts[1] += 1
                say("\(number) B")
            case .c(let code):
                counts[2] += 1
                say("\(number) C\(code)")
            }
        }
    }
    let result = counts[1] > 0 ? "B" : counts[2] > 0 ? "C" : "A"
    say("RESULT \(result) \(counts[0]) \(counts[1]) \(counts[2])")
    return result != "C"
}

func check() -> Bool {
    func seen(_ frames: Int, _ one: Int, _ two: Int, _ most: Int, _ times: Int, _ quiet: Double = 0)
        -> Seen
    {
        Seen(frames: frames, one: one, two: two, most: most, times: times, quiet: quiet)
    }
    let there = seen(100, 100, 100, 500, 1)
    let clean = seen(100, 100, 0, 0, 0)
    let one = Points.made(blue: 240, red: 110).flatMap(Points.read)
    let two = Points.made(blue: 214, red: 230).flatMap(Points.read)
    let none = Points.made(blue: 128, red: 128).flatMap(Points.read)
    let checks = [
        one?.one == 100 && one?.two == 0,
        two?.one == 0 && two?.two == 100,
        none?.one == 0 && none?.two == 0,
        judge(.still, before: 0, filtered: clean, control: there) == .a,
        judge(.still, before: 0, filtered: there, control: there) == .b,
        judge(.still, before: nil, filtered: clean, control: there) == .c(1),
        judge(.still, before: 30, filtered: clean, control: there) == .c(2),
        judge(.still, before: 0, filtered: seen(100, 100, 0, 7, 0), control: there) == .c(3),
        judge(.still, before: 0, filtered: seen(1, 1, 0, 0, 0, 3), control: there) == .c(5),
        judge(.still, before: 0, filtered: seen(45, 45, 0, 0, 0), control: there) == .c(6),
        judge(.still, before: 0, filtered: seen(100, 100, 0, 0, 0, 2), control: there) == .c(6),
        judge(.still, before: 0, filtered: seen(100, 20, 0, 0, 0), control: there) == .c(7),
        judge(.still, before: 0, filtered: clean, control: clean) == .c(8),
        judge(.short, before: 0, filtered: clean, control: seen(100, 100, 4, 90, 2)) == .c(8),
        judge(.short, before: 0, filtered: clean, control: seen(100, 100, 14, 90, 9)) == .a,
        Case.all.count == 24,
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
if words.count == 2, words[0] == "window", let shape = Shape(rawValue: words[1]) {
    Window.run(shape)
} else if words.count == 3, words[0] == "run" {
    exit(await run(program: words[1], copy: words[2], rounds: 2) ? 0 : 5)
}
exit(2)
