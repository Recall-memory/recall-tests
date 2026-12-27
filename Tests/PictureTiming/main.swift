import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

enum Way: String, CaseIterable, Sendable { case close, minimize, quit }

@MainActor
enum Window {
    private static var window: NSWindow?
    private static var back: NSWindow?
    private static var source: DispatchSourceSignal?
    private static var isBright = false

    static func base(moves: Bool) {
        back = open(CGRect(x: 390, y: 230, width: 360, height: 320), title: "Back")
        back?.backgroundColor = .black
        back?.level = NSWindow.Level(rawValue: -1)
        let made = open(CGRect(x: 80, y: 260, width: 260, height: 200), title: "Base")
        made.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
        if moves {
            every(1.0 / 30) {
                isBright.toggle()
                window?.backgroundColor = NSColor(
                    srgbRed: 0,
                    green: 0,
                    blue: isBright ? 1 : 0.9,
                    alpha: 1
                )
            }
        }
        NSApplication.shared.run()
    }

    static func colored(_ way: Way) {
        let made = open(CGRect(x: 420, y: 260, width: 300, height: 220), title: "Color")
        made.backgroundColor = shade(bright: true)
        every(0.1) {
            isBright.toggle()
            window?.backgroundColor = shade(bright: isBright)
        }
        signal(SIGUSR1, SIG_IGN)
        let made2 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        made2.setEventHandler {
            MainActor.assumeIsolated {
                switch way {
                case .close: window?.close()
                case .minimize: window?.miniaturize(nil)
                case .quit: NSApplication.shared.terminate(nil)
                }
            }
        }
        made2.resume()
        source = made2
        NSApplication.shared.run()
    }

    private static func open(_ frame: CGRect, title: String) -> NSWindow {
        UserDefaults.standard.register(defaults: [
            "NSTreatUnknownArgumentsAsOpen": "NO", "ApplePersistenceIgnoreState": true,
        ])
        NSApplication.shared.setActivationPolicy(.regular)
        let made = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        made.isReleasedWhenClosed = false
        made.isRestorable = false
        made.title = title
        made.orderFrontRegardless()
        window = made
        DispatchQueue.main.asyncAfter(deadline: .now() + 1_500) { exit(0) }
        return made
    }

    private static func shade(bright: Bool) -> NSColor {
        NSColor(srgbRed: bright ? 1 : 0.95, green: 0, blue: bright ? 1 : 0.95, alpha: 1)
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

func hostTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

struct Spot: Sendable {
    var number: Int
    var frame: CGRect
}

func spots() -> [(process: Int32, spot: Spot)] {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { info in
        guard let number = info[kCGWindowNumber as String] as? Int,
            let process = info[kCGWindowOwnerPID as String] as? Int32,
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
        else { return nil }
        return (process, Spot(number: number, frame: frame))
    }
}

func isShown(_ number: Int) -> Bool { spots().contains { $0.spot.number == number } }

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

struct Picture: Sendable {
    static let enough = 20
    static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    var at: Double
    var drawn: Double?
    var isListed: Bool
    var points: Int
    var listTook = 0.0

    var isColored: Bool { points >= Self.enough }

    static func points(_ buffer: CVPixelBuffer, inside part: CGRect) -> Int? {
        guard CVPixelBufferGetPixelFormatType(buffer) == format else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let width = Double(CVPixelBufferGetWidthOfPlane(buffer, 1))
        let height = Double(CVPixelBufferGetHeightOfPlane(buffer, 1))
        let rows = Int(max(0, part.minY) * height)..<Int(min(1, part.maxY) * height)
        let columns = Int(max(0, part.minX) * width)..<Int(min(1, part.maxX) * width)
        var found = 0
        for y in rows {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in columns where row[2 * x] >= 165 && row[2 * x + 1] >= 165 { found += 1 }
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
                let inside = (160..<170).contains(x) && (100..<110).contains(y)
                row[2 * x] = inside ? blue : 128
                row[2 * x + 1] = inside ? red : 128
            }
        }
        return created
    }
}

final class Pictures: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Picture] = []
    private var target: (number: Int, part: CGRect)?
    private var isStopped = false

    func follow(_ number: Int, inside part: CGRect) {
        lock.withLock { target = (number, part) }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        let at = hostTime()
        guard type == .screen, let image = CMSampleBufferGetImageBuffer(sampleBuffer),
            let notes = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer,
                createIfNecessary: false
            ) as? [[SCStreamFrameInfo: Any]],
            notes.first?[.status] as? Int == SCFrameStatus.complete.rawValue
        else { return }
        let shown = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let target = lock.withLock { self.target }
        let isListed = target.map { isShown($0.number) } ?? false
        let took = hostTime() - at
        let points = target.flatMap { Picture.points(image, inside: $0.part) } ?? 0
        let drawn = shown.isFinite && shown <= at ? shown : nil
        lock.withLock {
            found.append(
                Picture(at: at, drawn: drawn, isListed: isListed, points: points, listTook: took)
            )
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { isStopped = true }
    }

    var all: [Picture] { lock.withLock { found } }
    func usualGap(or gap: Double, since start: Double) -> Double {
        let times = all.filter { $0.at > start }.suffix(9).map(\.at)
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        return gaps.count < 2 ? gap : max(middle(gaps), 0.02)
    }

    var stopped: Bool { lock.withLock { isStopped } }

    func waitForColor(since start: Double) async -> Double? {
        for _ in 0..<600 {
            let fits: (Picture) -> Bool = { $0.at > start && $0.isListed && $0.isColored }
            if let last = all.last(where: fits) { return last.at }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}

struct Outcome: Equatable, Sendable {
    var isUsable = false
    var inRow = 0
    var lateBy = 0.0
    var age = 0.0
    var drawnAfter = 0
    var drawnAfterBy = 0.0
    var drawnAfterLast = 0
    var rest = -1.0
    var crossed = false

    static func of(_ pictures: [Picture], asked: Double, last: Double? = nil, gone: Double?)
        -> Outcome
    {
        let wasThere = pictures.contains { $0.at < asked && $0.isListed && $0.isColored }
        let after = pictures.filter { $0.at >= asked && !$0.isListed }
        guard let gone, wasThere, !after.isEmpty else { return Outcome() }
        let late = after.filter(\.isColored)
        var made = Outcome(isUsable: true)
        made.inRow = (after.lastIndex { $0.isColored } ?? -1) + 1
        made.lateBy = late.map { $0.at - gone }.max() ?? 0
        made.age = late.compactMap { picture in picture.drawn.map { picture.at - $0 } }.max() ?? 0
        let over = late.compactMap(\.drawn).filter { $0 > gone }.map { $0 - gone }
        made.drawnAfter = over.count
        made.drawnAfterBy = over.max() ?? 0
        made.crossed = after.first?.drawn.map { $0 <= last ?? gone } ?? false
        made.drawnAfterLast = late.compactMap(\.drawn).count { $0 > last ?? gone }
        made.rest = pictures.first { $0.at > gone }.map { $0.at - gone } ?? -1
        return made
    }
}

struct Group: Sendable {
    var number: Int
    var gap: Double
    var moves: Bool
    var isBusy: Bool
    var runs: Int
}

let groups = [
    Group(number: 1, gap: 0.25, moves: true, isBusy: false, runs: 40),
    Group(number: 4, gap: 0.25, moves: true, isBusy: true, runs: 24),
    Group(number: 2, gap: 0.25, moves: false, isBusy: false, runs: 16),
    Group(number: 3, gap: 1, moves: true, isBusy: false, runs: 16),
]

func lead(_ run: Int, of runs: Int, gap: Double) -> Double {
    let part = Double(run / 2) / Double(runs / 2)
    return run % 2 == 0 ? part * min(gap, 0.12) : part * gap
}

func moment(after last: Double, gap: Double, lead: Double, delay: Double, now: Double) -> Double {
    var moment = last + gap - lead - delay
    while moment <= now { moment += gap }
    return moment
}

func started(_ program: String, _ words: [String]) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = words
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    return process
}

func finish(_ process: Process) {
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
}

func waitForSpot(of process: Process, width: Double) async -> Spot? {
    for _ in 0..<500 {
        let found = spots().first {
            $0.process == process.processIdentifier && abs($0.spot.frame.width - width) < 2
        }
        if let found { return found.spot }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return nil
}

func waitUntilGone(_ number: Int) async -> (last: Double, gone: Double)? {
    var last = hostTime()
    for _ in 0..<1_000 {
        let began = hostTime()
        if !isShown(number) { return (last, hostTime()) }
        last = began
        try? await Task.sleep(for: .milliseconds(3), tolerance: .zero)
    }
    return nil
}

func sleep(until moment: Double) async {
    let rest = moment - hostTime()
    if rest > 0 { try? await Task.sleep(for: .seconds(rest), tolerance: .zero) }
}

func middle(_ values: [Double], _ part: Double = 0.5) -> Double {
    guard !values.isEmpty else { return 0 }
    return values.sorted()[min(values.count - 1, Int(Double(values.count) * part))]
}

func say(_ line: String) {
    print("T " + line)
    fflush(stdout)
}

func ms(_ seconds: Double) -> Int { Int((seconds * 1_000).rounded()) }

func part(of frame: CGRect, on display: CGRect) -> CGRect {
    CGRect(
        x: (frame.minX - display.minX) / display.width,
        y: (frame.minY - display.minY) / display.height,
        width: frame.width / display.width,
        height: frame.height / display.height
    )
}

func trial(
    _ program: String,
    _ way: Way,
    lead: Double,
    gap: Double,
    delay: Double,
    display: CGRect,
    pictures: Pictures
) async -> (outcome: Outcome, delay: Double?) {
    guard let process = try? started(program, ["window", way.rawValue]) else {
        return (Outcome(), nil)
    }
    defer { finish(process) }
    guard let spot = await waitForSpot(of: process, width: 300) else { return (Outcome(), nil) }
    let start = hostTime()
    pictures.follow(spot.number, inside: part(of: spot.frame, on: display))
    guard let last = await pictures.waitForColor(since: start) else { return (Outcome(), nil) }
    try? await Task.sleep(for: .seconds(gap), tolerance: .zero)
    let latest = pictures.all.last?.at ?? last
    await sleep(
        until: moment(
            after: latest,
            gap: pictures.usualGap(or: gap, since: start),
            lead: lead,
            delay: delay,
            now: hostTime() + 0.01
        )
    )
    let asked = hostTime()
    kill(process.processIdentifier, SIGUSR1)
    let gone = await waitUntilGone(spot.number)
    try? await Task.sleep(for: .seconds(gap * 2 + 0.3))
    let mine = pictures.all.filter { $0.at > start }
    return (
        Outcome.of(mine, asked: asked, last: gone?.last, gone: gone?.gone),
        gone.map { $0.gone - asked }
    )
}

func report(_ name: String, _ outcomes: [Way: [Outcome]], _ delays: [Way: [Double]]) -> Int {
    var used = 0
    for way in Way.allCases {
        let all = outcomes[way] ?? []
        let usable = all.filter(\.isUsable)
        used += usable.count
        let rests = usable.map { ms($0.rest) }
        let numbers = [
            all.count,
            usable.count,
            rests.count { (0..<20).contains($0) },
            rests.count { (20..<50).contains($0) },
            rests.count { (50..<120).contains($0) },
            usable.count { $0.inRow >= 1 },
            usable.count { $0.inRow >= 2 },
            usable.map(\.inRow).max() ?? 0,
            ms(usable.map(\.lateBy).max() ?? 0),
            ms(usable.map(\.age).max() ?? 0),
            usable.reduce(0) { $0 + $1.drawnAfter },
            ms(usable.map(\.drawnAfterBy).max() ?? 0),
            usable.reduce(0) { $0 + $1.drawnAfterLast },
            ms(middle(delays[way] ?? [])),
            usable.count { $0.crossed },
        ]
        say("\(name) \(way.rawValue) " + numbers.map(String.init).joined(separator: " "))
    }
    return used
}

func measure(_ group: Group, program: String, until end: Double) async -> Int {
    let number = group.number
    Watch.shared.now("\(number) list")
    let content = try? await SCShareableContent.excludingDesktopWindows(
        false,
        onScreenWindowsOnly: false
    )
    guard let display = content?.displays.first,
        let base = try? started(program, ["base", group.moves ? "moves" : "still"])
    else {
        say("\(number) E1")
        return 0
    }
    var helpers = [base]
    defer { for helper in helpers { finish(helper) } }
    if group.isBusy {
        for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
            if let busy = try? started(program, ["busy"]) { helpers.append(busy) }
        }
    }
    guard await waitForSpot(of: base, width: 260) != nil else {
        say("\(number) E2")
        return 0
    }
    let configuration = SCStreamConfiguration()
    configuration.width = display.width / 2 * 2
    configuration.height = display.height / 2 * 2
    configuration.pixelFormat = Picture.format
    configuration.showsCursor = false
    configuration.queueDepth = 4
    configuration.minimumFrameInterval = CMTime(seconds: group.gap, preferredTimescale: 600)
    let pictures = Pictures()
    let stream = SCStream(
        filter: SCContentFilter(display: display, excludingWindows: []),
        configuration: configuration,
        delegate: pictures
    )
    let area = CGRect(
        x: display.frame.minX + 420,
        y: display.frame.maxY - 510,
        width: 300,
        height: 250
    )
    pictures.follow(0, inside: part(of: area, on: display.frame))
    Watch.shared.now("\(number) stream")
    do {
        try stream.addStreamOutput(
            pictures,
            type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "pictures")
        )
        try await stream.startCapture()
    } catch {
        say("\(number) E3")
        return 0
    }
    try? await Task.sleep(for: .seconds(2))
    let plain = pictures.all.map(\.points).max() ?? -1
    guard plain >= 0, plain < Picture.enough else {
        say("\(number) E4 \(plain)")
        return 0
    }
    var outcomes: [Way: [Outcome]] = [:]
    var delays: [Way: [Double]] = [:]
    for run in 0..<group.runs {
        for way in Way.allCases where hostTime() < end && !pictures.stopped {
            Watch.shared.now("\(number).\(run + 1) \(way.rawValue)")
            let result = await trial(
                program,
                way,
                lead: lead(run, of: group.runs, gap: group.gap),
                gap: group.gap,
                delay: middle(delays[way] ?? []),
                display: display.frame,
                pictures: pictures
            )
            outcomes[way, default: []].append(result.outcome)
            if let delay = result.delay { delays[way, default: []].append(delay) }
        }
        if run % 8 == 7, run + 1 < group.runs {
            _ = report("part \(number)", outcomes, delays)
        }
    }
    let used = report("\(number)", outcomes, delays)
    let all = pictures.all
    let ages = all.compactMap { picture in picture.drawn.map { picture.at - $0 } }
    let numbers = [
        all.count,
        all.count { $0.drawn == nil },
        ms(middle(ages)),
        ms(middle(ages, 0.95)),
        ms(ages.max() ?? 0),
        ms(middle(all.map(\.listTook))),
        ms(all.map(\.listTook).max() ?? 0),
        pictures.stopped ? 1 : 0,
        base.isRunning ? 1 : 0,
    ]
    say("\(number) all " + numbers.map(String.init).joined(separator: " "))
    let counts = Dictionary(grouping: ages.map(ms), by: { $0 }).mapValues(\.count)
    let shares = counts.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
    for start in stride(from: 0, to: shares.count, by: 20) {
        say(
            "\(number) ages " + shares[start..<min(start + 20, shares.count)].joined(separator: " ")
        )
    }
    let stopping = Task { try? await stream.stopCapture() }
    try? await Task.sleep(for: .seconds(1))
    stopping.cancel()
    return used
}

func check() -> Bool {
    let color = Picture.made(blue: 214, red: 230)
    let plain = Picture.made(blue: 240, red: 110)
    let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
    let corner = CGRect(x: 0, y: 0, width: 0.4, height: 0.4)
    func picture(_ at: Double, _ drawn: Double, _ isListed: Bool, _ points: Int) -> Picture {
        Picture(at: at, drawn: drawn, isListed: isListed, points: points)
    }
    let there = picture(1, 0.99, true, 900)
    let clean = Outcome.of(
        [there, picture(2.2, 2.19, false, 0)],
        asked: 2,
        gone: 2.1
    )
    let one = Outcome.of(
        [there, picture(2.11, 2.05, false, 900), picture(2.4, 2.39, false, 0)],
        asked: 2,
        gone: 2.1
    )
    let two = Outcome.of(
        [there, picture(2.2, 2.05, false, 900), picture(2.4, 2.3, false, 900)],
        asked: 2,
        gone: 2.1
    )
    let checks = [
        color.flatMap { Picture.points($0, inside: whole) } == 100,
        color.flatMap { Picture.points($0, inside: corner) } == 0,
        plain.flatMap { Picture.points($0, inside: whole) } == 0,
        clean.isUsable && clean.inRow == 0 && ms(clean.rest) == 100,
        one.crossed && !clean.crossed,
        one.inRow == 1 && ms(one.lateBy) == 10 && ms(one.age) == 60 && one.drawnAfter == 0,
        two.inRow == 2 && ms(two.lateBy) == 300 && two.drawnAfter == 1,
        ms(two.drawnAfterBy) == 200,
        !Outcome.of([there], asked: 2, gone: 2.1).isUsable,
        !Outcome.of([picture(2.2, 2.1, false, 0)], asked: 2, gone: 2.1).isUsable,
        !Outcome.of([there, picture(2.2, 2.1, false, 0)], asked: 2, gone: nil).isUsable,
        lead(0, of: 48, gap: 0.25) == 0 && lead(1, of: 48, gap: 1) == 0,
        ms(lead(47, of: 48, gap: 0.25)) == 240 && ms(lead(46, of: 48, gap: 1)) == 115,
        ms(moment(after: 10, gap: 0.25, lead: 0.05, delay: 0.02, now: 10.1)) == 10_180,
        ms(moment(after: 10, gap: 0.25, lead: 0.05, delay: 0.5, now: 10.1)) == 10_200,
        middle([3, 1, 2]) == 2 && middle([]) == 0,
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
if words.count == 2, words[0] == "window", let way = Way(rawValue: words[1]) {
    Window.colored(way)
} else if words.count == 2, words[0] == "base" {
    Window.base(moves: words[1] == "moves")
} else if words == ["busy"] {
    let limit = hostTime() + 1_500
    var value = 1.0
    while hostTime() < limit {
        for _ in 0..<100_000 { value = (value * 1.000_1).remainder(dividingBy: 7) }
    }
    exit(value.isNaN ? 1 : 0)
} else if words.count == 4, words[0] == "run", let seconds = Double(words[2]) {
    _ = await MainActor.run { NSApplication.shared }
    guard CGPreflightScreenCaptureAccess() else {
        say("0")
        exit(5)
    }
    say("macOS " + ProcessInfo.processInfo.operatingSystemVersionString)
    let limit = hostTime() + seconds
    Watch.shared.begin()
    let first = next(words[3])
    for index in first..<max(first, groups.count) where hostTime() < limit {
        note(index + 1, in: words[3])
        let group = groups[index]
        let used = await measure(group, program: words[1], until: limit)
        say("\(group.number) used \(used) of \(group.runs * Way.allCases.count)")
    }
    say("END")
    exit(0)
}
exit(2)
