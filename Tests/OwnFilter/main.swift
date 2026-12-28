import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

typealias Instant = ContinuousClock.Instant

enum Shape: String, CaseIterable, Sendable {
    case base, first, second, filler

    var frame: CGRect {
        switch self {
        case .base: CGRect(x: 100, y: 200, width: 300, height: 220)
        case .first: CGRect(x: 100, y: 20, width: 300, height: 150)
        case .second: CGRect(x: 500, y: 20, width: 300, height: 150)
        case .filler: CGRect(x: 850, y: 100, width: 24, height: 24)
        }
    }
}

@MainActor
enum Window {
    private static var windows: [NSWindow] = []
    private static var sources: [DispatchSourceSignal] = []
    private static var isBright = false
    private static var moves = 0

    static func run(_ shape: Shape, shift: CGPoint) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let count = shape == .filler ? 8 : 1
        for index in 0..<count {
            let window = made(
                shape.frame.offsetBy(dx: shift.x, dy: shift.y + CGFloat(index) * 30)
            )
            window.backgroundColor = colour(shape, bright: true)
            windows.append(window)
            window.orderFrontRegardless()
        }
        if shape == .first || shape == .second {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                MainActor.assumeIsolated { windows[0].orderOut(nil) }
            }
        }
        if shape != .filler {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in
                MainActor.assumeIsolated {
                    isBright.toggle()
                    for window in windows {
                        window.backgroundColor = colour(shape, bright: isBright)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
        on(SIGUSR1) { windows[0].orderFrontRegardless() }
        on(SIGUSR2) {
            windows[0].orderOut(nil)
            windows[0].setFrame(shape.frame.offsetBy(dx: shift.x, dy: shift.y), display: true)
            windows[0].title = ""
        }
        on(SIGWINCH) {
            moves += 1
            let step = CGFloat(moves % 5) * 12
            windows[0].setFrame(shape.frame.offsetBy(dx: shift.x + step, dy: shift.y), display: true)
            windows[0].title = "Page \(moves)"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1_500) { exit(0) }
        app.run()
    }

    private static func made(_ frame: CGRect) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.level = .floating
        window.animationBehavior = .none
        return window
    }

    private static func on(_ number: Int32, _ work: @escaping @MainActor @Sendable () -> Void) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { work() } }
        source.resume()
        sources.append(source)
    }

    private static func colour(_ shape: Shape, bright: Bool) -> NSColor {
        switch shape {
        case .base: NSColor(srgbRed: 0, green: 0, blue: bright ? 1 : 0.9, alpha: 1)
        case .first, .second:
            NSColor(srgbRed: bright ? 1 : 0.95, green: 0, blue: bright ? 1 : 0.95, alpha: 1)
        case .filler: NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        }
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

final class Frames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var found: [(at: Instant, points: Points)] = []
    private var isStopped = false

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        let time = Instant.now
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer),
            let points = Points.read(image)
        else { return }
        lock.withLock { found.append((at: time, points: points)) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { isStopped = true }
    }

    var stopped: Bool { lock.withLock { isStopped } }

    func since(_ start: Instant) -> [(at: Instant, points: Points)] {
        lock.withLock { found.filter { $0.at >= start } }
    }
}

enum Kind: Int, CaseIterable, Sendable { case old, new, newest }

struct Shot: Sendable {
    var kind: Kind
    var asked: Instant
    var took: Double?
    var points: Points?
}

final class Shots: @unchecked Sendable {
    static let mostWaiting = 4
    private let lock = NSLock()
    private var shots: [Shot] = []

    var waiting: Int { lock.withLock { shots.count { $0.took == nil } } }

    var all: [Shot] { lock.withLock { shots } }

    func ask(_ kind: Kind, with filter: SCContentFilter, of display: SCDisplay) {
        let asked = Instant.now
        let index = lock.withLock {
            shots.append(Shot(kind: kind, asked: asked))
            return shots.count - 1
        }
        SCScreenshotManager.captureSampleBuffer(
            contentFilter: filter,
            configuration: configuration(display)
        ) { [self] buffer, _ in
            let took = (Instant.now - asked) / .milliseconds(1)
            let points = buffer.flatMap(CMSampleBufferGetImageBuffer).flatMap(Points.read)
            lock.withLock {
                shots[index].took = took
                shots[index].points = points
            }
        }
    }
}

func filter(
    _ display: SCDisplay,
    including programs: [Process],
    except others: [Process]
) async throws -> SCContentFilter {
    let content = try await content()
    let included = Set(programs.map(\.processIdentifier))
    let excepted = Set(others.map(\.processIdentifier))
    return SCContentFilter(
        display: display,
        including: content.applications.filter { included.contains($0.processID) },
        exceptingWindows: content.windows.filter {
            excepted.contains($0.owningApplication?.processID ?? 0)
        }
    )
}

func lowerLeft(of display: CGRect, mainHeight: Double) -> CGPoint {
    CGPoint(x: display.minX, y: mainHeight - display.maxY)
}

func started(_ program: String, _ shape: Shape, shift: CGPoint) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = ["window", shape.rawValue, "\(shift.x)", "\(shift.y)"]
    try process.run()
    return process
}

enum Case: String, CaseIterable, Sendable { case quiet, plain, moves, opens }

func processorTime() -> Double {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-axo", "time=,comm="]
    let output = Pipe()
    process.standardOutput = output
    guard (try? process.run()) != nil else { return -1 }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return seconds(in: String(decoding: data, as: UTF8.self))
}

func seconds(in list: String) -> Double {
    var total = 0.0
    for line in list.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { continue }
        let name = parts[1].split(separator: "/").last.map(String.init) ?? ""
        guard ["replayd", "WindowServer", "tool"].contains(name) else { continue }
        total += parts[0].split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
    }
    return total
}

struct Trial: Sendable {
    static let slowest = 150.0
    static let latest = 2_000.0

    var change = 0.0
    var late = 0.0
    var streamShowed = false
    var stopped = false
    var shots: [Shot] = []
    var part = Case.plain
    var processor = 0.0
    var listings: [Double] = []

    func shots(_ kind: Kind) -> [Shot] { shots.filter { $0.kind == kind } }

    static func shows(_ shot: Shot) -> Bool { (shot.points?.two ?? 0) >= Points.enough }

    static func isWhole(_ shot: Shot) -> Bool { (shot.points?.one ?? 0) >= Points.enough }

    var clean: Kind { part == .opens ? .newest : .new }

    func overlapping(from start: Instant) -> [Shot] {
        let end = start + .microseconds(Int(change * 1_000))
        return shots(clean).filter { shot in
            guard let took = shot.took, Self.isWhole(shot) else { return false }
            return shot.asked >= start
                && shot.asked + .microseconds(Int(took * 1_000)) <= end
        }
    }

    var isClear: Bool { final.isEmpty && own.isEmpty }

    var canRepeat: Bool { final.isEmpty && !own.isEmpty }

    var final: [String] {
        var reasons: [String] = []
        if stopped { reasons.append("stopped or not changed") }
        if late > Self.latest { reasons.append("late \(Int(late))") }
        let marked = shots(clean).count(where: Self.shows)
        if part != .quiet, marked > 0 { reasons.append("marked \(marked)") }
        return reasons
    }

    var own: [String] {
        guard part != .quiet else { return streamShowed ? [] : ["not there before"] }
        var reasons: [String] = []
        let mine = shots(clean)
        if !streamShowed { reasons.append("not there before") }
        if !shots(.old).contains(where: Self.shows) { reasons.append("not in the old ones") }
        if mine.count < 3 { reasons.append("only \(mine.count)") }
        let lost = mine.count { $0.took == nil }
        if lost > 0 { reasons.append("no answer \(lost)") }
        let partial = mine.count { $0.took != nil && !Self.isWhole($0) }
        if partial > 0 { reasons.append("not whole \(partial)") }
        return reasons
    }

    func line(_ kind: Kind, during: Bool, from start: Instant) -> String {
        let end = start + .milliseconds(Int(change))
        let mine = shots(kind).filter { ($0.asked < end) == during }
        let times = mine.compactMap(\.took).sorted()
        guard !times.isEmpty else { return "0" }
        return "\(mine.count) \(Int(times[times.count / 2])) \(Int(times[times.count - 1])) "
            + "\(times.count { $0 > Self.slowest })"
    }
}

struct NotClear: Error {
    var reason: String
    var canRepeat = false
    var isFinding = false
}

final class Notes: @unchecked Sendable {
    static let shared = Notes()
    static let mostRepeats = 10
    private let lock = NSLock()
    private var repeats = 0

    func add(_ line: String) {
        guard let path = ProcessInfo.processInfo.environment["NOTES"] else { return }
        lock.withLock {
            guard let file = FileHandle(forWritingAtPath: path) else { return }
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: Data((line + "\n").utf8))
            try? file.close()
        }
    }

    func mayRepeat() -> Bool {
        lock.withLock {
            repeats += 1
            return repeats <= Self.mostRepeats
        }
    }
}

final class Lists: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Double] = []
    private var isOver = false

    var all: [Double] { lock.withLock { times } }

    var over: Bool { lock.withLock { isOver } }

    func finish() { lock.withLock { isOver = true } }

    func add(_ time: Double) { lock.withLock { times.append(time) } }

    func fill(while change: Finish) async {
        while !change.failed, change.at == nil {
            let asked = Instant.now
            let answered = (try? await content()) != nil
            add(answered ? (Instant.now - asked) / .milliseconds(1) : -1)
            try? await Task.sleep(for: .milliseconds(200))
        }
        finish()
    }
}

final class Tally: @unchecked Sendable {
    static let shared = Tally()
    static let enough = 300
    private let lock = NSLock()
    private var overlaps = 0
    private var slow = 0

    func add(_ shots: [Shot]) {
        lock.withLock {
            overlaps += shots.count
            slow += shots.count { ($0.took ?? 0) > Trial.slowest }
        }
    }

    var isEnough: Bool { lock.withLock { overlaps >= Self.enough } }

    var line: String { lock.withLock { "\(overlaps) \(slow)" } }
}

func tell(_ process: Process, _ number: Int32) { kill(process.processIdentifier, number) }

func trial(
    number: String,
    screens: Screens,
    named: [Process],
    first: Process,
    second: Process,
    part: Case
) async throws {
    let display = screens.display
    let frames = screens.frames
    tell(first, SIGUSR2)
    tell(second, SIGUSR2)
    let old = try await filter(display, including: named, except: [])
    try await screens.update(including: named, except: [])
    try await Task.sleep(for: .seconds(2.5))
    tell(first, SIGUSR1)
    try await Task.sleep(for: .milliseconds(600))
    let shots = Shots()
    var result = Trial()
    result.part = part
    let new = try await filter(display, including: named, except: [first])
    let changes = try await screens.filters(including: named, except: [first])
    let processor = processorTime()
    let start = Instant.now
    result.streamShowed = frames.since(start - .milliseconds(400)).contains {
        $0.points.two >= Points.enough
    }
    let ended = Finish()
    Task {
        do {
            try await screens.apply(changes)
            ended.set(.now)
        } catch {
            ended.fail()
        }
    }
    let lists = Lists()
    if part == .moves { Task { await lists.fill(while: ended) } } else { lists.finish() }
    var newest: SCContentFilter?
    var turn = 0
    while !ended.failed,
        ended.at.map({ .now - $0 < .seconds(2.5) }) ?? (.now - start < .seconds(30))
    {
        if part == .opens, newest == nil, .now - start >= .milliseconds(300) {
            tell(second, SIGUSR1)
            let asked = Instant.now
            newest = try await filter(display, including: named, except: [first, second])
            if ended.at == nil { lists.add((.now - asked) / .milliseconds(1)) }
        }
        if part == .moves { tell(first, SIGWINCH) }
        if part != .quiet, shots.waiting < Shots.mostWaiting {
            switch turn % 3 {
            case 0: shots.ask(.old, with: old, of: display)
            default:
                if let newest {
                    shots.ask(.newest, with: newest, of: display)
                } else {
                    shots.ask(.new, with: new, of: display)
                }
            }
            turn += 1
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    for _ in 0..<50 where shots.waiting > 0 || !lists.over {
        try await Task.sleep(for: .milliseconds(100))
    }
    let end = ended.at ?? .now
    result.change = (end - start) / .milliseconds(1)
    result.processor = processorTime() - processor
    result.shots = shots.all
    result.listings = lists.all.sorted()
    result.stopped = frames.stopped || ended.at == nil
    if part != .opens {
        let last = frames.since(start).last { $0.points.two >= Points.enough }
        result.late = last.map { ($0.at - end) / .milliseconds(1) } ?? -99_999
    }
    guard result.isClear else {
        throw NotClear(
            reason: (result.final + result.own).joined(separator: ", ")
                + " | change \(Int(result.change)) shots "
                + Kind.allCases.map { "\(result.shots($0).count)" }.joined(separator: " "),
            canRepeat: result.canRepeat,
            isFinding: !result.final.isEmpty
        )
    }
    let overlapping = result.overlapping(from: start)
    Tally.shared.add(overlapping)
    say(
        "\(number) \(part.rawValue) \(Int(result.change)) \(Int(result.late)) "
            + "\(Int(result.processor * 1_000)) "
            + "\(result.listings.count) "
            + "\(Int(result.listings.first ?? -1)) \(Int(result.listings.last ?? -1)) "
            + "\(overlapping.count) | "
            + Kind.allCases.map {
                result.line($0, during: true, from: start) + " / "
                    + result.line($0, during: false, from: start)
            }.joined(separator: " | ")
    )
}

final class Screens: @unchecked Sendable {
    struct Screen {
        var display: SCDisplay
        var stream: SCStream
        var frames: Frames
    }

    let screens: [Screen]
    let chosen: Int

    init(_ displays: [SCDisplay], chosen: Int, including programs: [Process]) async throws {
        var made: [Screen] = []
        for display in displays {
            let frames = Frames()
            let stream = SCStream(
                filter: try await filter(display, including: programs, except: []),
                configuration: configuration(display),
                delegate: frames
            )
            try stream.addStreamOutput(
                frames,
                type: .screen,
                sampleHandlerQueue: DispatchQueue(label: "frames")
            )
            try await stream.startCapture()
            made.append(Screen(display: display, stream: stream, frames: frames))
        }
        screens = made
        self.chosen = chosen
    }

    var display: SCDisplay { screens[chosen].display }

    var frames: Frames { screens[chosen].frames }

    func filters(including programs: [Process], except others: [Process]) async throws
        -> [SCContentFilter]
    {
        var made: [SCContentFilter] = []
        for screen in screens {
            made.append(try await filter(screen.display, including: programs, except: others))
        }
        return made
    }

    func apply(_ filters: [SCContentFilter]) async throws {
        for (screen, filter) in zip(screens, filters) {
            try await screen.stream.updateContentFilter(filter)
        }
    }

    func update(including programs: [Process], except others: [Process]) async throws {
        try await apply(try await filters(including: programs, except: others))
    }

    func stop() async {
        for screen in screens { try? await screen.stream.stopCapture() }
    }
}

final class Finish: @unchecked Sendable {
    private let lock = NSLock()
    private var time: Instant?
    private var isFailed = false

    var at: Instant? { lock.withLock { time } }

    var failed: Bool { lock.withLock { isFailed } }

    func fail() { lock.withLock { isFailed = true } }

    func set(_ now: Instant) { lock.withLock { time = now } }
}

func repeating(
    _ number: String,
    _ part: Case,
    most: Int = 3,
    _ work: () async throws -> Void
) async throws {
    for turn in 1...most {
        do {
            try await work()
            return
        } catch let error as NotClear {
            Notes.shared.add("\(number) \(part.rawValue) try \(turn): \(error.reason)")
            guard error.canRepeat, turn < most, Notes.shared.mayRepeat() else { throw error }
        }
    }
}

func checkVisible(_ process: Process, _ name: String, on screens: Screens) async throws {
    for _ in 0..<3 {
        tell(process, SIGUSR1)
        try await Task.sleep(for: .milliseconds(1_000))
        let showed = screens.frames.since(.now - .milliseconds(400)).contains {
            $0.points.two >= Points.enough
        }
        tell(process, SIGUSR2)
        try await Task.sleep(for: .milliseconds(1_000))
        let isGone = screens.frames.since(.now - .milliseconds(400)).allSatisfy {
            $0.points.two < Points.enough
        }
        if showed, isGone { return }
    }
    throw NotClear(reason: "\(name) isn't visible on this screen, or doesn't go")
}

func measure(program: String, fillers count: Int, on chosen: Int, trials: Int) async throws
    -> Int
{
    let displays = try await content().displays.sorted { $0.frame.minX < $1.frame.minX }
    guard displays.indices.contains(chosen) else { throw NotClear(reason: "no such screen") }
    let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
    let shift = lowerLeft(of: displays[chosen].frame, mainHeight: mainHeight)
    Notes.shared.add(
        "screens \(displays.map(\.frame)), main \(mainHeight) high, windows from \(shift)"
    )
    var running: [Process] = []
    do {
        let base = try started(program, .base, shift: shift)
        running.append(base)
        let first = try started(program, .first, shift: shift)
        running.append(first)
        let second = try started(program, .second, shift: shift)
        running.append(second)
        for _ in 0..<count { running.append(try started(program, .filler, shift: shift)) }
        for process in running {
            guard try await listed(process) != nil else {
                throw NotClear(reason: "a program isn't listed")
            }
        }
        let screens = try await Screens(displays, chosen: chosen, including: running)
        let all = try await content()
        let name = "\(count).\(chosen + 1)"
        say("load \(name) \(displays.count) \(all.applications.count) \(all.windows.count)")
        try await checkVisible(first, "first", on: screens)
        try await checkVisible(second, "second", on: screens)
        for index in 0..<trials {
            let number = "\(name).\(index + 1)"
            let part = Case.allCases[index % Case.allCases.count]
            try await repeating(number, part) {
                try await trial(
                    number: number,
                    screens: screens,
                    named: running,
                    first: first,
                    second: second,
                    part: part
                )
            }
        }
        await screens.stop()
    } catch {
        for process in running { await end(process) }
        throw error
    }
    for process in running { await end(process) }
    return trials
}

func content() async throws -> SCShareableContent {
    try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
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

func end(_ process: Process?) async {
    guard let process, process.isRunning else { return }
    process.terminate()
    for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
}

func say(_ line: String) {
    print("W " + line)
    fflush(stdout)
}

func run(program: String) async -> Bool {
    _ = await MainActor.run { NSApplication.shared }
    guard CGPreflightScreenCaptureAccess() else {
        say("0")
        return false
    }
    do {
        let screens = try await content().displays.count
        var rounds = [(0, 0, 8), (40, 0, 42), (40, 0, 42)]
        if screens > 1 { rounds.append((40, 1, 60)) }
        var done = 0
        for (fillers, chosen, trials) in rounds {
            done += try await measure(
                program: program,
                fillers: fillers,
                on: chosen,
                trials: trials
            )
        }
        say("RESULT \(Tally.shared.isEnough ? "A" : "few") \(done) \(Tally.shared.line)")
        return true
    } catch {
        Notes.shared.add("ended: \(error)")
        say((error as? NotClear)?.isFinding == true ? "RESULT C" : "RESULT S")
        return false
    }
}

func check() -> Bool {
    let one = Points.made(blue: 240, red: 110).flatMap(Points.read)
    let two = Points.made(blue: 214, red: 230).flatMap(Points.read)
    let now = Instant.now
    let clean = Shot(kind: .new, asked: now, took: 40, points: Points(one: 90))
    let marked = Shot(kind: .new, asked: now, took: 40, points: Points(one: 90, two: 90))
    let empty = Shot(kind: .new, asked: now, took: 40, points: Points())
    let lost = Shot(kind: .new, asked: now)
    let control = Shot(kind: .old, asked: now, took: 40, points: Points(one: 90, two: 90))
    let newest = Shot(kind: .newest, asked: now, took: 40, points: Points(one: 90))
    func isClear(
        _ shots: [Shot],
        showed: Bool = true,
        late: Double = -50,
        _ part: Case = .plain
    ) -> Bool {
        Trial(late: late, streamShowed: showed, shots: shots, part: part).isClear
    }
    let during = Shot(
        kind: .new,
        asked: now + .milliseconds(100),
        took: 40,
        points: Points(one: 90)
    )
    let across = Shot(
        kind: .new,
        asked: now + .milliseconds(980),
        took: 40,
        points: Points(one: 90)
    )
    let overlap = Trial(change: 1_000, shots: [during, across, empty, lost, control])
    func canRepeat(
        _ shots: [Shot],
        showed: Bool = true,
        late: Double = -50,
        stopped: Bool = false,
        _ part: Case = .plain
    ) -> Bool {
        Trial(late: late, streamShowed: showed, stopped: stopped, shots: shots, part: part)
            .canRepeat
    }
    let checks = [
        lowerLeft(of: CGRect(x: 0, y: 0, width: 1920, height: 1080), mainHeight: 1080)
            == CGPoint(x: 0, y: 0),
        lowerLeft(of: CGRect(x: 1920, y: 0, width: 1024, height: 768), mainHeight: 1080)
            == CGPoint(x: 1920, y: 312),
        canRepeat([clean, clean, control]),
        canRepeat([clean, clean, clean]),
        canRepeat([clean, clean, lost, control]),
        canRepeat([clean, clean, empty, control]),
        canRepeat([clean, clean, clean, control], showed: false),
        canRepeat([marked, newest, newest, control], .opens),
        !canRepeat([clean, clean, clean, control]),
        !canRepeat([clean, marked, control]),
        !canRepeat([marked, lost, control], showed: false),
        !canRepeat([clean, control], late: 2_001),
        !canRepeat([clean, control], stopped: true),
        !canRepeat([], late: 2_001, .quiet),
        !canRepeat([], stopped: true, .quiet),
        overlap.overlapping(from: now).count == 1,
        one?.one == 100 && one?.two == 0,
        two?.one == 0 && two?.two == 100,
        isClear([clean, clean, clean, control]),
        !isClear([clean, clean, marked, control]),
        !isClear([clean, clean, clean]),
        !isClear([clean, clean, clean, control], showed: false),
        !isClear([clean, clean, clean, control], late: 2_001),
        !isClear([clean, clean, empty, control]),
        !isClear([clean, clean, lost, control]),
        isClear([marked, newest, newest, newest, control], .opens),
        !isClear([clean, clean, clean, control], .opens),
        isClear([], .quiet),
        !isClear([], showed: false, .quiet),
        canRepeat([], showed: false, .quiet),
        !isClear([], late: 2_001, .quiet),
        seconds(in: "0:01.50 /usr/libexec/replayd\n 1:00.25 /x/WindowServer\n9:00.00 /x/other")
            == 61.75,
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
    Window.run(shape, shift: CGPoint(x: Double(words[2]) ?? 0, y: Double(words[3]) ?? 0))
} else if words.count == 2, words[0] == "run" {
    exit(await run(program: words[1]) ? 0 : 5)
}
exit(2)
