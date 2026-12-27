import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

enum Shape: String, CaseIterable, Sendable {
    case base, still, short, small, across, page, later

    var frame: CGRect {
        switch self {
        case .base: CGRect(x: 100, y: 200, width: 300, height: 220)
        case .still: CGRect(x: 500, y: 200, width: 300, height: 220)
        case .short: CGRect(x: 500, y: 200, width: 200, height: 120)
        case .small: CGRect(x: 500, y: 460, width: 60, height: 18)
        case .across: CGRect(x: 250, y: 280, width: 300, height: 220)
        case .page: CGRect(x: 450, y: 150, width: 500, height: 400)
        case .later: CGRect(x: 100, y: 20, width: 300, height: 150)
        }
    }
}

@MainActor
enum Window {
    private static var window: NSWindow?
    private static var extra: NSWindow?
    private static var signals: DispatchSourceSignal?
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
        case .still, .small, .across, .page, .later:
            made.orderFrontRegardless()
            if shape == .later {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    MainActor.assumeIsolated { window?.orderOut(nil) }
                }
            }
            every(0.1) {
                isBright.toggle()
                window?.backgroundColor = colour(shape, bright: isBright)
            }
        }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { more(shape) } }
        source.resume()
        signals = source
        DispatchQueue.main.asyncAfter(deadline: .now() + 400) { exit(0) }
        app.run()
    }

    private static func more(_ shape: Shape) {
        guard shape == .base else {
            window?.orderFrontRegardless()
            return
        }
        let made = NSWindow(
            contentRect: CGRect(x: 100, y: 450, width: 300, height: 150),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        made.isReleasedWhenClosed = false
        made.level = .floating
        made.backgroundColor = colour(.base, bright: true)
        made.orderFrontRegardless()
        extra = made
    }

    private static func colour(_ shape: Shape, bright: Bool) -> NSColor {
        shape == .base
            ? NSColor(srgbRed: 0, green: 0, blue: bright ? 1 : 0.9, alpha: 1)
            : NSColor(srgbRed: bright ? 1 : 0.95, green: 0, blue: bright ? 1 : 0.95, alpha: 1)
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

func picture(with filter: SCContentFilter, of display: SCDisplay) async -> Points? {
    await withCheckedContinuation { reply in
        SCScreenshotManager.captureSampleBuffer(
            contentFilter: filter,
            configuration: configuration(display)
        ) { buffer, _ in
            reply.resume(
                returning: buffer.flatMap(CMSampleBufferGetImageBuffer).flatMap(Points.read)
            )
        }
    }
}

func filter(
    _ display: SCDisplay,
    including programs: [Process],
    except others: [Process]
) async throws -> (made: SCContentFilter, excepted: Int) {
    let content = try await content()
    let included = Set(programs.map(\.processIdentifier))
    let excepted = Set(others.map(\.processIdentifier))
    let windows = content.windows.filter {
        excepted.contains($0.owningApplication?.processID ?? 0)
    }
    let made = SCContentFilter(
        display: display,
        including: content.applications.filter { included.contains($0.processID) },
        exceptingWindows: windows
    )
    return (made, windows.count)
}

func end(_ process: Process?) async {
    guard let process, process.isRunning else { return }
    process.terminate()
    for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
}

struct Step: Sendable {
    enum Change: Sendable { case none, start, startDuring, startLater, reveal, own, quit }
    enum Wish: Sendable { case shown, all, hidden, grown, open }

    var includesSecond = false
    var excepts = false
    var includesFirst = true
    var before = Change.none
    var updates = true
    var wish = Wish.open

    var countsFromTheEvent: Bool { !updates && wish != .open }
}

let steps = [
    Step(wish: .shown),
    Step(excepts: true, wish: .hidden),
    Step(includesSecond: true, excepts: true, wish: .hidden),
    Step(excepts: true, wish: .hidden),
    Step(before: .start, updates: false),
    Step(excepts: true, wish: .hidden),
    Step(excepts: true, before: .startDuring),
    Step(excepts: true, wish: .hidden),
    Step(excepts: true, before: .startLater, wish: .hidden),
    Step(before: .reveal, updates: false, wish: .hidden),
    Step(before: .own, updates: false, wish: .grown),
    Step(before: .quit, updates: false, wish: .hidden),
    Step(excepts: true, includesFirst: false),
    Step(includesFirst: false),
    Step(includesSecond: true, includesFirst: false, wish: .all),
]

func judge(_ step: Step, _ seen: Seen, _ shot: Points?, last: Points? = nil) -> Character {
    guard let shot, !seen.stopped else { return "C" }
    let isThere = seen.most >= Points.enough || shot.two >= Points.enough
    switch step.wish {
    case .open: return "-"
    case .shown: return isThere ? "A" : "C"
    case .all: return shot.two >= 9_000 ? "A" : "C"
    case .grown:
        if isThere { return "B" }
        guard let last, last.one >= Points.enough else { return "C" }
        return shot.one * 10 >= last.one * 13 ? "A" : "B"
    case .hidden:
        if isThere { return "B" }
        if step.before == .quit { return "A" }
        return seen.frames > 0 && seen.one == seen.frames && shot.one >= Points.enough ? "A" : "C"
    }
}

func settle(_ step: Step, _ frames: Frames) async throws -> Double {
    let start = ContinuousClock.now
    for _ in 0..<80 {
        try await Task.sleep(for: .milliseconds(250))
        let now = ContinuousClock.now
        guard now - start >= .seconds(1.5) else { continue }
        let last = frames.seen(since: now - .seconds(1), until: now)
        switch step.wish {
        case .open where now - start >= .seconds(3), .grown where now - start >= .seconds(3):
            return (now - start) / .seconds(1)
        case .shown where last.two > 0, .all where last.two > 0: return (now - start) / .seconds(1)
        case .hidden where last.most == 0 && (last.one > 0 || step.before == .quit):
            return (now - start) / .seconds(1)
        default: continue
        }
    }
    return 99
}

func measure(
    number: String,
    program: String,
    copy: String,
    isEarly: Bool
) async throws -> [Character] {
    var letters: [Character] = []
    guard let display = try await content().displays.first else {
        say("\(number) C1")
        return ["C"]
    }
    let empty = SCContentFilter(display: display, including: [], exceptingWindows: [])
    let before = await picture(with: empty, of: display)?.two ?? -1
    var running: [Process] = []
    do {
        if isEarly { running.append(try started(copy, .still)) }
        let first = try started(program, .base)
        if !isEarly { running.append(try started(copy, .still)) }
        guard try await listed(first) != nil, try await listed(running[0]) != nil else {
            for process in running + [first] { await end(process) }
            say("\(number) C2")
            return ["C"]
        }
        try await Task.sleep(for: .seconds(1))
        let frames = Frames()
        let stream = SCStream(
            filter: empty,
            configuration: configuration(display),
            delegate: frames
        )
        let queue = DispatchQueue(label: "frames")
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        say("\(number) before \(before)")
        var used = empty
        var last: Points?
        var excepted = 0
        for (index, step) in steps.enumerated() {
            let event = ContinuousClock.now
            switch step.before {
            case .none, .startDuring: break
            case .startLater:
                let new = try started(copy, .later)
                running.append(new)
                _ = try await listed(new)
                try await Task.sleep(for: .seconds(1))
            case .reveal: kill(running[3].processIdentifier, SIGUSR1)
            case .own: kill(first.processIdentifier, SIGUSR1)
            case .start:
                let new = try started(copy, .small)
                running.append(new)
                _ = try await listed(new)
            case .quit: await end(first)
            }
            let asked = ContinuousClock.now
            if step.updates {
                let next = try await filter(
                    display,
                    including: (step.includesFirst ? [first] : [])
                        + (step.includesSecond ? running : []),
                    except: step.excepts ? running : []
                )
                used = next.made
                excepted = next.excepted
                if step.before == .startDuring { running.append(try started(copy, .across)) }
                try await stream.updateContentFilter(used)
            }
            let took = (ContinuousClock.now - asked) / .milliseconds(1)
            let waited = try await settle(step, frames)
            let from = step.countsFromTheEvent ? event : ContinuousClock.now
            try await Task.sleep(for: .seconds(2))
            let seen = frames.seen(since: from, until: .now)
            let shot = await picture(with: used, of: display)
            let letter = judge(step, seen, shot, last: last)
            last = shot
            letters.append(letter)
            say(
                "\(number).\(index + 1) \(letter) \(Int(took)) \(Int(waited * 10)) \(seen.frames) \(seen.one) \(seen.two) "
                    + "\(seen.most) \(shot?.one ?? -1) \(shot?.two ?? -1)"
                    + " \(excepted)" + (seen.stopped ? " S" : "")
            )
        }
        try? await stream.stopCapture()
        await end(first)
    } catch {
        say("\(number) C3")
        letters.append("C")
    }
    for process in running { await end(process) }
    return letters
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
    let cases = [(program, true), (program, false), (copy, true), (copy, false)]
    var letters: [Character] = []
    for round in 1...rounds {
        for (index, item) in cases.enumerated() {
            do {
                letters += try await measure(
                    number: "\(round).\(index + 1)",
                    program: program,
                    copy: item.0,
                    isEarly: item.1
                )
            } catch {
                say("\(round).\(index + 1) C4")
                letters.append("C")
            }
        }
    }
    let result = letters.contains("B") ? "B" : letters.contains("C") ? "C" : "A"
    say("RESULT \(result)")
    return true
}

func check() -> Bool {
    let one = Points.made(blue: 240, red: 110).flatMap(Points.read)
    let two = Points.made(blue: 214, red: 230).flatMap(Points.read)
    let none = Points.made(blue: 128, red: 128).flatMap(Points.read)
    let checks = [
        one?.one == 100 && one?.two == 0,
        two?.one == 0 && two?.two == 100,
        none?.one == 0 && none?.two == 0,
        steps.count == 15,
        steps.indices.filter { steps[$0].countsFromTheEvent } == [9, 10, 11],
        judge(steps[1], Seen(frames: 9, one: 9), Points(one: 90)) == "A",
        judge(steps[1], Seen(frames: 9, one: 9, two: 1, most: 40), Points(one: 90)) == "B",
        judge(steps[1], Seen(frames: 9, one: 9), Points(one: 90, two: 40)) == "B",
        judge(steps[1], Seen(), Points(one: 90)) == "C",
        judge(steps[11], Seen(), Points()) == "A",
        judge(steps[10], Seen(), Points(one: 90), last: Points(one: 60)) == "A",
        judge(steps[10], Seen(), Points(one: 60), last: Points(one: 60)) == "B",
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
    exit(await run(program: words[1], copy: words[2], rounds: 1) ? 0 : 5)
}
exit(2)
