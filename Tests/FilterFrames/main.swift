import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

typealias Instant = ContinuousClock.Instant

struct NotClear: Error {}

enum Shape: String, Sendable {
    case steady, marked, unnamed, turning, filler

    var frame: CGRect {
        switch self {
        case .steady: CGRect(x: 100, y: 200, width: 300, height: 220)
        case .marked: CGRect(x: 500, y: 200, width: 300, height: 220)
        case .unnamed: CGRect(x: 100, y: 20, width: 300, height: 150)
        case .turning: CGRect(x: 100, y: 200, width: 300, height: 220)
        case .filler: CGRect(x: 850, y: 100, width: 24, height: 24)
        }
    }

    func colour(bright: Bool) -> NSColor {
        let level = bright ? 1 : 0.95
        switch self {
        case .steady: return NSColor(srgbRed: 0, green: 0, blue: level, alpha: 1)
        case .marked: return NSColor(srgbRed: level, green: 0, blue: level, alpha: 1)
        case .unnamed: return NSColor(srgbRed: level, green: 0, blue: 0, alpha: 1)
        case .turning: return NSColor(srgbRed: 0, green: level, blue: 0, alpha: 1)
        case .filler: return NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        }
    }
}

@MainActor
enum Window {
    private static var windows: [NSWindow] = []
    private static var sources: [DispatchSourceSignal] = []
    private static var isBright = false

    static func run(_ shape: Shape, shift: CGVector) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        for index in 0..<(shape == .filler ? 8 : 1) {
            let window = NSWindow(
                contentRect: shape.frame.offsetBy(
                    dx: shift.dx,
                    dy: shift.dy + CGFloat(index) * 30
                ),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.hasShadow = false
            window.level = .floating
            window.animationBehavior = .none
            window.backgroundColor = shape.colour(bright: true)
            windows.append(window)
            window.orderFrontRegardless()
        }
        if shape != .filler {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
                MainActor.assumeIsolated {
                    isBright.toggle()
                    for window in windows {
                        window.backgroundColor = shape.colour(bright: isBright)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
        on(SIGUSR1) { windows[0].orderFrontRegardless() }
        on(SIGUSR2) { windows[0].orderOut(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1_500) { exit(0) }
        app.run()
    }

    private static func on(_ number: Int32, _ work: @escaping @MainActor @Sendable () -> Void) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { work() } }
        source.resume()
        sources.append(source)
    }
}

struct Points: Sendable {
    static let enough = 200
    static let trace = 4
    static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    var one = 0
    var two = 0
    var three = 0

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
                if blue >= 150, red >= 150 { found.two += 1 }
                if blue <= 125, red >= 150 { found.three += 1 }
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
                let inside = (100..<120).contains(x) && (50..<60).contains(y)
                row[2 * x] = inside ? blue : 128
                row[2 * x + 1] = inside ? red : 128
            }
        }
        return created
    }
}

struct Seen: Sendable {
    var at: Instant
    var points: Points?
}

final class Frames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Seen] = []
    private var isStopped = false

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        let time = Instant.now
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let points = Points.read(image)
        lock.withLock { found.append(Seen(at: time, points: points)) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { isStopped = true }
    }

    var stopped: Bool { lock.withLock { isStopped } }

    func take() -> [Seen] {
        lock.withLock {
            defer { found = [] }
            return found
        }
    }
}

struct Block: Sendable {
    var changes: [(from: Instant, to: Instant)] = []
    var frames: [Seen] = []

    var isClear: Bool {
        frames.allSatisfy { frame in
            frame.points.map { $0.two < Points.trace && $0.three < Points.trace } ?? false
        }
    }

    var inside: Int {
        frames.count { frame in
            changes.contains { $0.from <= frame.at && frame.at <= $0.to }
        }
    }

    var bare: Int { frames.count { ($0.points?.one ?? 0) < Points.enough } }

    var times: [Int] {
        changes.map { Int(($0.to - $0.from) / Duration.milliseconds(1)) }.sorted()
    }

    static func shows(
        _ wanted: KeyPath<Points, Int>,
        without other: KeyPath<Points, Int>,
        in frames: [Seen]
    ) -> Bool {
        let points = frames.compactMap(\.points)
        return points.contains { $0[keyPath: wanted] >= Points.enough }
            && points.allSatisfy { $0[keyPath: other] < Points.trace }
    }
}

func content() async throws -> SCShareableContent {
    try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
}

func started(_ program: String, _ words: [String]) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = words
    try process.run()
    return process
}

func isListed(_ process: Process) async throws -> Bool {
    for _ in 0..<40 {
        let id = process.processIdentifier
        if try await content().windows.contains(where: { $0.owningApplication?.processID == id }) {
            return true
        }
        try await Task.sleep(for: .milliseconds(250))
    }
    return false
}

func tell(_ process: Process, _ number: Int32) { kill(process.processIdentifier, number) }

func configuration(_ display: SCDisplay) -> SCStreamConfiguration {
    let made = SCStreamConfiguration()
    made.width = display.width / 4 * 2
    made.height = display.height / 4 * 2
    made.pixelFormat = Points.format
    made.showsCursor = false
    made.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    return made
}

func filter(
    _ display: SCDisplay,
    in content: SCShareableContent,
    including programs: [Process],
    except others: [Process]
) throws -> SCContentFilter {
    let included = Set(programs.map(\.processIdentifier))
    let excepted = Set(others.map(\.processIdentifier))
    let windows = content.windows.filter {
        excepted.contains($0.owningApplication?.processID ?? 0)
    }
    guard Set(windows.compactMap { $0.owningApplication?.processID }) == excepted else {
        throw NotClear()
    }
    return SCContentFilter(
        display: display,
        including: content.applications.filter { included.contains($0.processID) },
        exceptingWindows: windows
    )
}

struct Screens {
    var displays: [SCDisplay]
    var streams: [SCStream] = []
    var frames: [Frames] = []
    var programs: [Process]

    init(_ displays: [SCDisplay], including programs: [Process], except others: [Process])
        async throws
    {
        self.displays = displays
        self.programs = programs
        let listed = try await content()
        for display in displays {
            let output = Frames()
            let stream = SCStream(
                filter: try filter(display, in: listed, including: programs, except: others),
                configuration: configuration(display),
                delegate: output
            )
            try stream.addStreamOutput(
                output,
                type: .screen,
                sampleHandlerQueue: DispatchQueue(label: "frames")
            )
            try await stream.startCapture()
            streams.append(stream)
            frames.append(output)
        }
    }

    func change(except others: [Process], adding more: [Process] = []) async throws
        -> (from: Instant, to: Instant)
    {
        let listed = try await content()
        let filters = try displays.map {
            try filter($0, in: listed, including: programs + more, except: others)
        }
        var time = (from: Instant.now, to: Instant.now)
        for (stream, filter) in zip(streams, filters) {
            time.from = .now
            try await stream.updateContentFilter(filter)
            time.to = .now
        }
        return time
    }

    func stop() async {
        for stream in streams { try? await stream.stopCapture() }
    }
}

struct Round {
    static let blocks = 4
    nonisolated(unsafe) static var hasBegun = false
    static let changes = 60

    var name: String
    var screens: Screens
    var marked: Process
    var unnamed: Process
    var turning: Process

    var second: Frames { screens.frames[1] }

    func control() async throws {
        _ = try await screens.change(except: [])
        let withWindow = try await later()
        guard Block.shows(\.two, without: \.three, in: withWindow) else { throw NotClear() }
        _ = try await screens.change(except: [marked], adding: [unnamed])
        let withProgram = try await later()
        guard Block.shows(\.three, without: \.two, in: withProgram) else { throw NotClear() }
        _ = try await screens.change(except: [marked])
        try await Task.sleep(for: .seconds(2.5))
        _ = second.take()
    }

    private func later() async throws -> [Seen] {
        try await Task.sleep(for: .seconds(2.5))
        _ = second.take()
        try await Task.sleep(for: .seconds(1))
        return second.take()
    }

    func block(_ number: Int) async throws -> Block {
        Self.hasBegun = true
        var block = Block()
        for index in 0..<Self.changes {
            let isOpening = index.isMultiple(of: 2)
            tell(turning, isOpening ? SIGUSR1 : SIGUSR2)
            try await Task.sleep(for: .milliseconds(Int.random(in: 60...600)))
            block.changes.append(
                try await screens.change(except: isOpening ? [marked, turning] : [marked])
            )
        }
        try await Task.sleep(for: .seconds(2.5))
        block.frames = second.take()
        guard !screens.frames.contains(where: \.stopped), block.isClear else { throw NotClear() }
        let times = block.times
        say(
            "\(name).\(number) \(block.changes.count) \(times[times.count / 2]) "
                + "\(times[times.count - 1]) \(block.frames.count) \(block.inside) \(block.bare)"
        )
        return block
    }
}

func end(_ process: Process) async {
    guard process.isRunning else { return }
    process.terminate()
    for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
}

func measure(program: String, other: String, isLoaded: Bool) async throws
    -> (changes: Int, inside: Int)
{
    let displays = try await content().displays.sorted { $0.frame.minX < $1.frame.minX }
    guard displays.count == 2 else { throw NotClear() }
    let top = CGDisplayBounds(CGMainDisplayID()).height
    let shifts = displays.map {
        [String(Double($0.frame.minX)), String(Double(top - $0.frame.maxY))]
    }
    var running: [Process] = []
    var hidden: [Process] = []
    do {
        let unnamed = try started(other, ["window", Shape.unnamed.rawValue] + shifts[1])
        hidden.append(unnamed)
        let steady = try started(program, ["window", Shape.steady.rawValue] + shifts[1])
        running.append(steady)
        let marked = try started(program, ["window", Shape.marked.rawValue] + shifts[1])
        running.append(marked)
        let turning = try started(program, ["window", Shape.turning.rawValue] + shifts[0])
        running.append(turning)
        if isLoaded {
            for index in 0..<40 {
                let shift = shifts[index % 2]
                running.append(try started(program, ["window", Shape.filler.rawValue] + shift))
            }
        }
        for process in running + hidden {
            guard try await isListed(process) else { throw NotClear() }
        }
        let screens = try await Screens(displays, including: running, except: [marked])
        if isLoaded {
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
                running.append(try started(program, ["busy"]))
            }
        }
        let round = Round(
            name: isLoaded ? "2" : "1",
            screens: screens,
            marked: marked,
            unnamed: unnamed,
            turning: turning
        )
        var total = (changes: 0, inside: 0)
        for number in 1...Round.blocks {
            try await round.control()
            let block = try await round.block(number)
            total.changes += block.changes.count
            total.inside += block.inside
        }
        try await round.control()
        await screens.stop()
        for process in running + hidden { await end(process) }
        return total
    } catch {
        for process in running + hidden { await end(process) }
        throw error
    }
}

func say(_ line: String) {
    print("W " + line)
    fflush(stdout)
}

func run(program: String, other: String) async -> Bool {
    _ = await MainActor.run { NSApplication.shared }
    do {
        guard CGPreflightScreenCaptureAccess() else { throw NotClear() }
        var total = (changes: 0, inside: 0)
        for isLoaded in [false, true] {
            let part = try await measure(program: program, other: other, isLoaded: isLoaded)
            total.changes += part.changes
            total.inside += part.inside
        }
        let isEnough = total.changes >= 300 && total.inside >= 300
        say("RESULT \(isEnough ? "A" : "few") \(total.changes) \(total.inside)")
        return true
    } catch {
        say("RESULT \(Round.hasBegun ? "C" : "S")")
        return false
    }
}

func check() -> Bool {
    let one = Points.made(blue: 240, red: 110).flatMap(Points.read)
    let two = Points.made(blue: 202, red: 222).flatMap(Points.read)
    let three = Points.made(blue: 90, red: 240).flatMap(Points.read)
    let green = Points.made(blue: 44, red: 32).flatMap(Points.read)
    let now = Instant.now
    func seen(_ points: Points?, after seconds: Double = 0) -> Seen {
        Seen(at: now + .milliseconds(Int(seconds * 1_000)), points: points)
    }
    let clean = seen(Points(one: 900))
    let marked = seen(Points(one: 900, two: Points.enough))
    let unnamed = seen(Points(one: 900, three: Points.enough))
    let changes = [(from: now, to: now + .seconds(1))]
    let timed = Block(
        changes: changes,
        frames: [seen(Points(one: 900), after: 0.5), seen(Points(), after: 1.5)]
    )
    let checks = [
        one?.one == 200 && one?.two == 0 && one?.three == 0,
        two?.one == 0 && two?.two == 200 && two?.three == 0,
        three?.one == 0 && three?.two == 0 && three?.three == 200,
        green?.one == 0 && green?.two == 0 && green?.three == 0,
        Block(frames: [clean, clean]).isClear,
        !Block(frames: [clean, seen(Points(one: 900, two: Points.trace))]).isClear,
        !Block(frames: [clean, seen(Points(one: 900, three: Points.trace))]).isClear,
        !Block(frames: [clean, seen(nil)]).isClear,
        timed.inside == 1,
        timed.bare == 1,
        timed.times == [1_000],
        Block.shows(\.two, without: \.three, in: [clean, marked]),
        !Block.shows(\.three, without: \.two, in: [clean, marked]),
        !Block.shows(\.two, without: \.three, in: [clean, marked, unnamed]),
        Block.shows(\.three, without: \.two, in: [clean, unnamed]),
        !Block.shows(\.two, without: \.three, in: [seen(Points(two: Points.enough - 1))]),
    ]
    say("check \(checks.count { $0 }) of \(checks.count)")
    return checks.allSatisfy { $0 }
}

let words = Array(CommandLine.arguments.dropFirst())
if words == ["check"] { exit(check() ? 0 : 4) }
if words == ["size"] {
    let place = CGDisplayBounds(CGMainDisplayID())
    print("\(Int(place.width)) \(Int(place.height))")
    exit(0)
}
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
    print("Only for GitHub's Macs: it opens windows and records the screen.")
    exit(3)
}
if words.count == 4, words[0] == "window", let shape = Shape(rawValue: words[1]) {
    Window.run(shape, shift: CGVector(dx: Double(words[2]) ?? 0, dy: Double(words[3]) ?? 0))
} else if words == ["busy"] {
    let limit = Instant.now + .seconds(1_500)
    while Instant.now < limit, getppid() != 1 {}
    exit(0)
} else if words.count == 3, words[0] == "run" {
    exit(await run(program: words[1], other: words[2]) ? 0 : 5)
}
exit(2)
