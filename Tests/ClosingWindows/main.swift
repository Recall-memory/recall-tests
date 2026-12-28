import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

setbuf(stdout, nil)

func isVirtual() -> Bool {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
}

func hostTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

func onMain(_ work: @escaping () -> Void) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, work)
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

enum Tint: String, CaseIterable, Sendable {
    case pink, green

    var color: NSColor {
        self == .pink
            ? NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
    }
}

final class Patch: NSView {
    let color: NSColor

    init(_ size: NSSize, _ color: NSColor) {
        self.color = color
        super.init(frame: NSRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

final class Shown: NSObject {
    static let size = NSSize(width: 260, height: 160)
    var base: NSWindow!
    var opened: NSWindow?
    var menu: NSMenu?
    var popover: NSPopover?

    func place(_ x: CGFloat, _ y: CGFloat, _ size: NSSize) -> NSRect {
        let top = NSScreen.screens[0].frame.maxY
        return NSRect(x: x, y: top - y - size.height, width: size.width, height: size.height)
    }

    func start() {
        base = NSWindow(
            contentRect: place(120, 120, NSSize(width: 420, height: 320)),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        base.backgroundColor = NSColor(white: 0.5, alpha: 1)
        base.isReleasedWhenClosed = false
        base.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    func open(_ kind: String, _ tint: Tint) {
        let color = tint.color
        switch kind {
        case "menu":
            let made = NSMenu()
            let item = NSMenuItem()
            item.view = Patch(Self.size, color)
            made.addItem(item)
            menu = made
            let point = place(160, 180, .zero).origin
            let timer = Timer(timeInterval: 0.001, repeats: false) { _ in
                made.popUp(positioning: nil, at: point, in: nil)
            }
            RunLoop.main.add(timer, forMode: .common)
        case "popover":
            let made = NSPopover()
            let holder = NSViewController()
            holder.view = Patch(Self.size, color)
            made.contentViewController = holder
            made.contentSize = Self.size
            made.behavior = .applicationDefined
            popover = made
            guard let view = base.contentView else { return }
            made.show(
                relativeTo: NSRect(x: 200, y: 300, width: 4, height: 4),
                of: view,
                preferredEdge: .minY
            )
        case "sheet":
            let made = window(color, style: [.titled])
            opened = made
            base.beginSheet(made)
        default:
            let made = window(color, style: [.titled, .closable, .miniaturizable])
            made.setFrameTopLeftPoint(place(150, 160, .zero).origin)
            opened = made
            made.makeKeyAndOrderFront(nil)
        }
    }

    func window(_ color: NSColor, style: NSWindow.StyleMask) -> NSWindow {
        let made = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        made.isReleasedWhenClosed = false
        made.contentView = Patch(Self.size, color)
        return made
    }

    func close() {
        menu?.cancelTracking()
        menu = nil
        popover?.close()
        popover = nil
        if let opened {
            if opened.sheetParent != nil { base.endSheet(opened) } else { opened.close() }
        }
        opened = nil
    }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Thread.detachNewThread {
            while let line = readLine() {
                let parts = line.split(separator: " ").map(String.init)
                onMain {
                    switch parts.first {
                    case "open": self.open(parts[1], Tint(rawValue: parts[2]) ?? .pink)
                    case "close": self.close()
                    case "shrink": self.opened?.miniaturize(nil)
                    case "back": self.opened?.deminiaturize(nil)
                    case "quit": exit(0)
                    default: break
                    }
                }
            }
            exit(0)
        }
        onMain { self.start() }
        app.run()
    }
}

enum Clock {
    static let bits = 10
    static let cell: CGFloat = 24
    static let step = 0.05

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let screen = NSScreen.screens[0].frame
        let window = NSWindow(
            contentRect: NSRect(
                x: screen.maxX - CGFloat(bits) * cell - 40,
                y: screen.minY + 140,
                width: CGFloat(bits) * cell,
                height: 2 * cell
            ),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .statusBar
        window.hasShadow = false
        let view = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        view.wantsLayer = true
        window.contentView = view
        let cells = (0..<(2 * bits)).map { index -> CALayer in
            let layer = CALayer()
            layer.frame = CGRect(
                x: CGFloat(index % bits) * cell,
                y: index < bits ? cell : 0,
                width: cell,
                height: cell
            )
            view.layer?.addSublayer(layer)
            return layer
        }
        window.orderFrontRegardless()
        let white = NSColor.white.cgColor
        let black = NSColor.black.cgColor
        let timer = Timer(timeInterval: step, repeats: true) { _ in
            let code = Int(hostTime() / step) & ((1 << bits) - 1)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for index in 0..<bits {
                let isSet = (code >> index) & 1 == 1
                cells[index].backgroundColor = isSet ? white : black
                cells[bits + index].backgroundColor = isSet ? black : white
            }
            CATransaction.commit()
            CATransaction.flush()
            print(code, hostTime())
        }
        RunLoop.main.add(timer, forMode: .common)
        app.run()
    }

    static func read(_ luma: Luma, at frame: CGRect) -> Int? {
        var code = 0
        for index in 0..<bits {
            let x = frame.minX + (CGFloat(index) + 0.5) * cell
            let top = luma.at(x, frame.minY + 0.5 * cell)
            let bottom = luma.at(x, frame.minY + 1.5 * cell)
            guard abs(Int(top) - Int(bottom)) > 120 else { return nil }
            if top > bottom { code |= 1 << index }
        }
        return code
    }
}

struct Luma {
    var base: UnsafePointer<UInt8>
    var stride: Int
    var width: Int
    var height: Int

    func at(_ x: CGFloat, _ y: CGFloat) -> UInt8 {
        base[min(max(Int(y), 0), height - 1) * stride + min(max(Int(x), 0), width - 1)]
    }
}

struct Picture: Sendable {
    var drawn: Double
    var arrived: Double
    var code: Int?
    var small: [UInt8] = []
}

struct Fields {
    static let leastShown = 0.05
    let before: [UInt8]
    let during: [UInt8]
    var cells: [Int]

    init?(_ before: Picture?, _ during: Picture?, among wanted: [Int], change: Int) {
        guard let before = before?.small, let during = during?.small,
            before.count == during.count, !before.isEmpty
        else { return nil }
        self.before = before
        self.during = during
        cells = wanted.filter { abs(Int(before[$0]) - Int(during[$0])) > change }
        guard cells.count >= 3 else { return nil }
    }

    mutating func keepOnlyWhatWentBack(by last: Picture?) -> Bool {
        guard let last = last?.small, last.count == before.count else { return false }
        cells = cells.filter { abs(Int(last[$0]) - Int(before[$0])) <= 3 }
        return cells.count >= 3
    }

    func shown(in picture: Picture) -> Double {
        guard picture.small.count == before.count else { return 0 }
        var all = 0
        var left = 0
        for cell in cells {
            all += abs(Int(during[cell]) - Int(before[cell]))
            left += abs(Int(picture.small[cell]) - Int(before[cell]))
        }
        return Double(left) / Double(max(all, 1))
    }

    func isShown(in picture: Picture) -> Bool { shown(in: picture) >= Self.leastShown }
}

final class Watch: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let across = 160
    static let down = 100
    static let columns = 50
    static let rows = 40
    static let corner = CGPoint(x: 80, y: 80)
    static let side = 10
    private let lock = NSLock()
    private var found: [Picture] = []
    private var isStopped = false
    private var stream: SCStream?
    let clock: CGRect
    let seesPage: Bool

    init(clock: CGRect, seesPage: Bool = false) {
        self.clock = clock
        self.seesPage = seesPage
    }

    static func colorCells(in area: CGRect) -> [Int] {
        (0..<(2 * columns * rows)).filter { index in
            let cell = index / 2
            let x = corner.x + (CGFloat(cell % columns) + 0.5) * CGFloat(side)
            let y = corner.y + (CGFloat(cell / columns) + 0.5) * CGFloat(side)
            return area.insetBy(dx: 12, dy: 12).contains(CGPoint(x: x, y: y))
        }
    }

    static func pageCells(in area: CGRect) -> [Int] {
        let screen = CGDisplayBounds(CGMainDisplayID())
        return (0..<(across * down)).filter { index in
            let x = (CGFloat(index % across) + 0.5) * screen.width / CGFloat(across)
            let y = (CGFloat(index / across) + 0.5) * screen.height / CGFloat(down)
            return area.contains(CGPoint(x: x, y: y))
        }
    }

    func start(_ display: SCDisplay, every: Double) async throws {
        let configuration = SCStreamConfiguration()
        configuration.width = display.width
        configuration.height = display.height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        configuration.minimumFrameInterval = CMTime(seconds: every, preferredTimescale: 600)
        configuration.queueDepth = 5
        configuration.showsCursor = false
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let made = SCStream(filter: filter, configuration: configuration, delegate: self)
        try made.addStreamOutput(
            self,
            type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "pictures-\(every)")
        )
        try await made.startCapture()
        stream = made
    }

    func stop() async { try? await stream?.stopCapture() }

    var stopped: Bool { lock.withLock { isStopped } }

    var pictures: [Picture] { lock.withLock { found } }

    func forget() { lock.withLock { found.removeAll() } }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { isStopped = true }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        let arrived = hostTime()
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
            let colorBase = CVPixelBufferGetBaseAddressOfPlane(image, 1)
        else { return }
        let luma = Luma(
            base: lumaBase.assumingMemoryBound(to: UInt8.self),
            stride: CVPixelBufferGetBytesPerRowOfPlane(image, 0),
            width: CVPixelBufferGetWidthOfPlane(image, 0),
            height: CVPixelBufferGetHeightOfPlane(image, 0)
        )
        var picture = Picture(
            drawn: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds,
            arrived: arrived
        )
        picture.code = Clock.read(luma, at: clock)
        if seesPage {
            for row in 0..<Self.down {
                for column in 0..<Self.across {
                    let x = (CGFloat(column) + 0.5) * CGFloat(luma.width) / CGFloat(Self.across)
                    let y = (CGFloat(row) + 0.5) * CGFloat(luma.height) / CGFloat(Self.down)
                    picture.small.append(luma.at(x, y))
                }
            }
        } else {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
            let colors = colorBase.assumingMemoryBound(to: UInt8.self)
            let width = CVPixelBufferGetWidthOfPlane(image, 1)
            let height = CVPixelBufferGetHeightOfPlane(image, 1)
            for row in 0..<Self.rows {
                for column in 0..<Self.columns {
                    let x = (Int(Self.corner.x) + column * Self.side + Self.side / 2) / 2
                    let y = (Int(Self.corner.y) + row * Self.side + Self.side / 2) / 2
                    let place = min(y, height - 1) * stride + 2 * min(x, width - 1)
                    picture.small.append(colors[place])
                    picture.small.append(colors[place + 1])
                }
            }
        }
        lock.withLock {
            found.append(picture)
            if seesPage, found.count > 400 { found.removeFirst(100) }
        }
    }
}

struct Listed: Sendable {
    var id: UInt32
    var process: Int32
    var frame: CGRect
}

func listed(_ option: CGWindowListOption) -> [Listed] {
    let rows = CGWindowListCopyWindowInfo(option, kCGNullWindowID) as? [[String: Any]] ?? []
    return rows.compactMap { row in
        guard let id = row[kCGWindowNumber as String] as? UInt32,
            let process = row[kCGWindowOwnerPID as String] as? Int32,
            let bounds = row[kCGWindowBounds as String] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: bounds)
        else { return nil }
        return Listed(id: id, process: process, frame: frame)
    }
}

final class Looks: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: Set<Int32> = []
    private var known: [UInt32: Listed] = [:]
    private var came: [UInt32: Double] = [:]
    private var went: [UInt32: Double] = [:]
    private var isOver = false
    private(set) var slowest = 0.0

    func start() {
        Thread.detachNewThread { [self] in
            while !lock.withLock({ isOver }) {
                let began = hostTime()
                let all = listed([.optionOnScreenOnly])
                let ended = hostTime()
                lock.withLock {
                    slowest = max(slowest, ended - began)
                    let mine = all.filter { processes.contains($0.process) }
                    for window in mine {
                        if known[window.id] == nil { came[window.id] = began }
                        known[window.id] = window
                        went[window.id] = nil
                    }
                    let ids = Set(mine.map(\.id))
                    for id in known.keys where !ids.contains(id) {
                        went[id] = began
                        known[id] = nil
                    }
                }
                usleep(5_000)
            }
        }
    }

    func follow(_ process: Int32) { lock.withLock { _ = processes.insert(process) } }

    func finish() { lock.withLock { isOver = true } }

    var shown: [UInt32: Listed] { lock.withLock { known } }

    func cameAt(_ id: UInt32) -> Double? { lock.withLock { came[id] } }

    func wentAt(_ id: UInt32) -> Double? { lock.withLock { went[id] } }

    func waitForNew(beside old: Set<UInt32>, seconds: Double) -> [Listed] {
        let end = hostTime() + seconds
        while hostTime() < end {
            let new = shown.filter { !old.contains($0.key) }
            if !new.isEmpty {
                usleep(60_000)
                return shown.filter { !old.contains($0.key) }.map(\.value)
            }
            usleep(4_000)
        }
        return []
    }

    func waitForEnd(of ids: [UInt32], seconds: Double) -> Double? {
        let end = hostTime() + seconds
        while hostTime() < end {
            let times = ids.compactMap(wentAt)
            if times.count == ids.count { return times.max() }
            usleep(4_000)
        }
        return nil
    }
}

final class Progress: @unchecked Sendable {
    static let shared = Progress()
    private let lock = NSLock()
    private var place = "the start"
    private var since = hostTime()

    func at(_ next: String) {
        lock.withLock {
            place = next
            since = hostTime()
        }
    }

    func watch(limit: Double) {
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 1)
                let (place, since) = self.lock.withLock { (self.place, self.since) }
                guard hostTime() - since > limit else { continue }
                print("STUCK for \(Int(limit)) s at: \(place)")
                exit(7)
            }
        }
    }
}

final class Program {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var text = ""

    init(_ arguments: [String]) throws {
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let more = String(decoding: handle.availableData, as: UTF8.self)
            guard let self, !more.isEmpty else { return }
            self.lock.withLock { self.text += more }
        }
        try process.run()
    }

    func say(_ line: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    var lines: [Substring] { lock.withLock { text.split(separator: "\n") } }

    func stop() {
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }
}

final class Load {
    private var hogs: [Process] = []

    func start() {
        for _ in 0..<(2 * ProcessInfo.processInfo.activeProcessorCount) {
            let hog = Process()
            hog.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
            hog.standardOutput = FileHandle.nullDevice
            try? hog.run()
            hogs.append(hog)
        }
    }

    func stop() {
        for hog in hogs where hog.isRunning { hog.terminate() }
        hogs.removeAll()
    }
}

struct Trial {
    var area: CGRect
    var asked: Double
    var ending: Double
    var went: Double
    var until = 0.0
    var stays = 0
}

func spread(_ values: [Double]) -> String {
    let sorted = values.sorted()
    guard let last = sorted.last else { return "none" }
    let middle = sorted[sorted.count / 2]
    let most = sorted[min(sorted.count - 1, sorted.count * 99 / 100)]
    return String(format: "middle %.3f, 99 of 100 %.3f, largest %.3f", middle, most, last)
}

func over(_ values: [Double]) -> String {
    [0.25, 0.5, 1.0].map { limit in "\(values.filter { $0 >= limit }.count) of \(limit) s" }
        .joined(separator: ", ")
}

final class Keys {
    private let source = CGEventSource(stateID: .hidSystemState)

    func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
    }

    func type(_ text: String) {
        for letter in text {
            let unit = Array(String(letter).utf16)
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: unit.count, unicodeString: unit)
                event?.post(tap: .cghidEventTap)
            }
            usleep(25_000)
        }
    }

    func mouse(_ kind: CGEventType, _ x: Double, _ y: Double, _ button: CGMouseButton = .left) {
        CGEvent(
            mouseEventSource: source,
            mouseType: kind,
            mouseCursorPosition: CGPoint(x: x, y: y),
            mouseButton: button
        )?.post(tap: .cghidEventTap)
        usleep(30_000)
    }
}

final class Test {
    private var programs: [Program] = []
    private let load = Load()
    private let looks = Looks()
    private let keys = Keys()

    func end() {
        load.stop()
        looks.finish()
        for program in programs { program.stop() }
    }

    func run(_ plan: [String]) async throws -> Bool {
        _ = CGMainDisplayID()
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        guard let display = content.displays.first else { throw CocoaError(.featureUnsupported) }
        print(
            "DISPLAY \(display.width)x\(display.height), may post \(CGPreflightPostEventAccess())"
        )
        let clock = try Program(["clock"])
        programs.append(clock)
        try await Task.sleep(for: .seconds(3))
        let clockID = clock.process.processIdentifier
        guard let place = listed([.optionOnScreenOnly]).first(where: { $0.process == clockID })
        else {
            print("NO CLOCK")
            return false
        }
        looks.start()
        var isGood = true
        for entry in plan {
            let parts = entry.split(separator: "=").map(String.init)
            guard parts.count == 2, let times = Int(parts[1]) else { continue }
            let isBrowser = parts[0].contains(".")
            for isBusy in [false, true] {
                let fast = Watch(clock: place.frame, seesPage: isBrowser)
                let slow = Watch(clock: place.frame)
                let what = "\(parts[0]) \(isBusy ? "busy" : "idle")"
                Progress.shared.at("\(what), starting 30 a second")
                try await fast.start(display, every: 1.0 / 30)
                Progress.shared.at("\(what), starting 1 a second")
                try await slow.start(display, every: 1)
                Progress.shared.at("\(what), first pictures")
                try await Task.sleep(for: .seconds(2))
                let empty = fast.pictures
                let read = empty.filter { $0.code != nil }.count
                guard empty.count > 15, read > empty.count / 2 else {
                    print("NOT FIT: \(empty.count) pictures, clock read in \(read)")
                    return false
                }
                if isBusy { load.start() }
                try await Task.sleep(for: .seconds(1))
                let label = "\(parts[0]) \(isBusy ? "busy" : "idle")"
                let isDone =
                    isBrowser
                    ? try await browse(parts[0], times: times / 2, watch: fast, label: label)
                    : try await windows(
                        parts[0],
                        times: times / 2,
                        fast: fast,
                        slow: slow,
                        label: label
                    )
                load.stop()
                report(clock, fast.pictures, "\(label), 30 a second")
                report(clock, slow.pictures, "\(label), 1 a second")
                isGood = isGood && isDone && !fast.stopped && !slow.stopped
                Progress.shared.at("\(what), stopping 30 a second")
                await fast.stop()
                Progress.shared.at("\(what), stopping 1 a second")
                await slow.stop()
            }
        }
        print(String(format: "SLOWEST LOOK %.3f s", looks.slowest))
        return isGood
    }

    private func report(_ clock: Program, _ pictures: [Picture], _ label: String) {
        let commits = clock.lines.compactMap { line -> (code: Int, at: Double)? in
            let parts = line.split(separator: " ")
            guard parts.count == 2, let code = Int(parts[0]), let at = Double(parts[1]) else {
                return nil
            }
            return (code, at)
        }
        var old: [Double] = []
        var next = 0
        for picture in pictures {
            guard let code = picture.code else { continue }
            while next < commits.count, commits[next].at <= picture.drawn + 0.2 { next += 1 }
            var index = next - 1
            while index >= 0, commits[index].code != code, next - index < 400 { index -= 1 }
            guard index >= 0, commits[index].code == code, index + 1 < commits.count else {
                continue
            }
            old.append(max(0, picture.drawn - commits[index + 1].at))
        }
        let late = pictures.map { $0.arrived - $0.drawn }
        print("  PICTURES \(label): \(pictures.count)")
        print("    older than their time, \(old.count) read: \(spread(old)); \(over(old))")
        print("    arrive after their time: \(spread(late)); \(over(late))")
    }

    private func windows(
        _ kind: String,
        times: Int,
        fast: Watch,
        slow: Watch,
        label: String
    ) async throws -> Bool {
        var trials: [Trial] = []
        var failed = 0
        var early: [Double] = []
        var leaving: [Double] = []
        var later: [Int] = []
        var program: Program?
        for index in 0..<times {
            Progress.shared.at("\(label), window \(index)")
            let tint = Tint.allCases[index % 2]
            let beforeStart = hostTime()
            if program == nil {
                let made = try Program(["show"])
                programs.append(made)
                looks.follow(made.process.processIdentifier)
                program = made
                try await Task.sleep(for: .milliseconds(1_200))
            }
            guard let current = program else { break }
            let old = Set(looks.shown.keys)
            let asked = hostTime()
            current.say("open \(kind) \(tint.rawValue)")
            let new = looks.waitForNew(beside: old, seconds: 4)
            let ids = new.map(\.id)
            guard let first = new.first else {
                failed += 1
                current.say("close")
                try await Task.sleep(for: .milliseconds(1_300))
                continue
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 350...600)))
            if kind == "dock" {
                guard let time = try await returned(current, first, beside: old, fast) else {
                    failed += 1
                    current.say("close")
                    try await Task.sleep(for: .milliseconds(1_300))
                    continue
                }
                early.append(time.early)
                leaving.append(time.leaving)
            }
            let area = looks.shown.filter { ids.contains($0.key) }.map(\.value.frame)
                .max { $0.width * $0.height < $1.width * $1.height }
            let ending = hostTime()
            current.say(kind == "quit" ? "quit" : "close")
            guard let area, let went = looks.waitForEnd(of: ids, seconds: 4) else {
                failed += 1
                try await Task.sleep(for: .milliseconds(1_300))
                continue
            }
            var trial = Trial(
                area: area,
                asked: kind == "quit" ? beforeStart : asked,
                ending: ending,
                went: went
            )
            try await Task.sleep(for: .milliseconds(1_300))
            trial.until = hostTime()
            trial.stays = listed([.optionAll]).filter { ids.contains($0.id) }.count
            if trial.stays > 0, later.isEmpty {
                try await Task.sleep(for: .seconds(10))
                later.append(listed([.optionAll]).filter { ids.contains($0.id) }.count)
            }
            trials.append(trial)
            if kind == "quit" {
                current.stop()
                program = nil
            }
        }
        program?.say("quit")
        let quick = fast.pictures
        let pictures = quick + slow.pictures
        var lags: [Double] = []
        var arrivals: [Double] = []
        var unseen = 0
        for trial in trials {
            let fields = Fields(
                quick.last { $0.drawn < trial.asked },
                quick.last { $0.drawn < trial.ending },
                among: Watch.colorCells(in: trial.area),
                change: 40
            )
            guard let fields else {
                unseen += 1
                continue
            }
            let after = pictures.filter {
                $0.drawn > trial.went && $0.drawn < trial.until && fields.isShown(in: $0)
            }
            lags.append(after.map { $0.drawn - trial.went }.max() ?? 0)
            arrivals.append(after.map { $0.arrived - trial.went }.max() ?? 0)
        }
        print(
            "RESULT \(label): \(trials.count) closed, \(failed) failed, \(unseen) never seen open"
        )
        print("  still drawn after the first look without it: \(spread(lags)); \(over(lags))")
        print("  by arrival: \(spread(arrivals)); \(over(arrivals))")
        print(
            "  still exists after 1.3 s: \(trials.filter { $0.stays > 0 }.count), after 10 s more: \(later)"
        )
        if !early.isEmpty {
            print(
                "  still listed after it was sent to the Dock: \(spread(leaving)); \(over(leaving))"
            )
            let before = early.filter { $0 > 0 }
            print(
                "  drawn before the first look with it: \(before.count) of \(early.count), \(spread(before))"
            )
        }
        return lags.count >= times * 9 / 10
    }

    private func returned(
        _ program: Program,
        _ window: Listed,
        beside old: Set<UInt32>,
        _ watch: Watch
    ) async throws -> (early: Double, leaving: Double)? {
        let open = hostTime()
        program.say("shrink")
        guard let left = looks.waitForEnd(of: [window.id], seconds: 4) else { return nil }
        try await Task.sleep(for: .milliseconds(1_300))
        let asked = hostTime()
        program.say("back")
        let again = looks.waitForNew(beside: old, seconds: 4)
        try await Task.sleep(for: .milliseconds(900))
        let pictures = watch.pictures
        let fields = Fields(
            pictures.last { $0.drawn < asked },
            pictures.last { $0.drawn < open },
            among: Watch.colorCells(in: window.frame),
            change: 40
        )
        guard let fields, again.contains(where: { $0.id == window.id }),
            let at = looks.cameAt(window.id),
            let first = pictures.first(where: { $0.drawn >= asked && fields.isShown(in: $0) })
        else { return nil }
        return (at - first.drawn, left - open)
    }

    private func browse(
        _ name: String,
        times: Int,
        watch: Watch,
        label: String
    ) async throws -> Bool {
        let parts = name.split(separator: ".").map(String.init)
        guard let browser = try await browser(parts[0]) else {
            print("RESULT \(label): no \(parts[0]) here")
            return true
        }
        looks.follow(browser)
        try await Task.sleep(for: .seconds(1))
        var lags: [Double] = []
        var failed = 0
        var unseen = 0
        var unclear = 0
        var stays = 0
        var later: [Int] = []
        for index in 0..<times {
            Progress.shared.at("\(label), page \(index)")
            let old = Set(looks.shown.keys)
            let asked = hostTime()
            switch parts[1] {
            case "menu":
                keys.mouse(.mouseMoved, 500, 450)
                keys.mouse(.rightMouseDown, 500, 450, .right)
                keys.mouse(.rightMouseUp, 500, 450, .right)
            case "typing":
                keys.key(37, .maskCommand)
                keys.type("gar")
            default: keys.mouse(.mouseMoved, 160, 260)
            }
            let new = looks.waitForNew(beside: old, seconds: 4)
            try await Task.sleep(for: .milliseconds(400))
            let ids = new.map(\.id)
            let ending = hostTime()
            switch parts[1] {
            case "tip": keys.mouse(.mouseMoved, 700, 600)
            default:
                keys.key(53)
                if parts[1] == "typing" { keys.key(53) }
            }
            guard let first = new.first, let went = looks.waitForEnd(of: ids, seconds: 4) else {
                failed += 1
                try await Task.sleep(for: .seconds(1))
                continue
            }
            try await Task.sleep(for: .milliseconds(1_300))
            let pictures = watch.pictures
            let area = new.dropFirst().reduce(first.frame) { $0.union($1.frame) }
            var fields = Fields(
                pictures.last { $0.drawn < asked },
                pictures.last { $0.drawn < ending },
                among: Watch.pageCells(in: area),
                change: 10
            )
            if fields == nil {
                unseen += 1
            } else if fields?.keepOnlyWhatWentBack(by: pictures.last) != true {
                unclear += 1
            } else if let fields {
                let after = pictures.filter { $0.drawn > went && fields.isShown(in: $0) }
                lags.append(after.map { $0.drawn - went }.max() ?? 0)
            }
            if listed([.optionAll]).contains(where: { ids.contains($0.id) }) {
                stays += 1
                if later.isEmpty {
                    try await Task.sleep(for: .seconds(10))
                    later.append(listed([.optionAll]).filter { ids.contains($0.id) }.count)
                }
            }
        }
        print(
            "RESULT \(label): \(times) tried, \(failed) failed, \(unseen) not seen, \(unclear) unclear"
        )
        print("  still drawn after the first look without it: \(spread(lags)); \(over(lags))")
        print("  still exists after 1.3 s: \(stays), after 10 s more: \(later)")
        return lags.count >= times * 2 / 3
    }

    private func browser(_ name: String) async throws -> Int32? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("page-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = folder.appendingPathComponent("page.html")
        let lines = (1...40).map { "<p>Line \($0) about gardens and travel plans.</p>" }.joined()
        let text =
            "<!doctype html><meta charset=utf-8><title>Garden</title>"
            + "<style>body{font:16px system-ui;margin:20px}</style>"
            + "<div title='Garden tools' style='width:300px;height:220px;background:#ddd'></div>"
            + lines
        try text.write(to: page, atomically: true, encoding: .utf8)
        let isChrome = name == "chrome"
        let id = isChrome ? "com.google.Chrome" : "com.apple.Safari"
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
            running.activate()
            return running.processIdentifier
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments =
            isChrome
            ? [
                "-na", "Google Chrome", "--args", "--no-first-run", "--no-default-browser-check",
                "--user-data-dir=\(folder.path)/chrome", "--window-position=40,40",
                "--window-size=1000,700", page.absoluteString,
            ]
            : ["-a", "Safari", page.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try await Task.sleep(for: .seconds(8))
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first?
            .processIdentifier
    }
}

guard isVirtual(), ProcessInfo.processInfo.environment["CLOSING_WINDOWS"] == "1" else {
    print("Only for virtual Macs. Nothing was opened.")
    exit(3)
}
switch CommandLine.arguments.dropFirst().first {
case "show": Shown().run()
case "clock": Clock.run()
case "run":
    let plan = Array(CommandLine.arguments.dropFirst(2))
    Progress.shared.watch(limit: 90)
    let test = Test()
    Task.detached {
        var code: Int32 = 5
        do {
            if try await test.run(plan) { code = 0 }
        } catch {
            print("STOPPED \(error)")
            code = 6
        }
        test.end()
        print("ENDED \(code)")
        exit(code)
    }
    RunLoop.main.run()
default:
    print("Usage: tool run KIND=TIMES ...")
    exit(2)
}
