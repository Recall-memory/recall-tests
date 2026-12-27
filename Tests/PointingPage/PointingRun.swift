import AppKit
import CoreMedia
import Foundation
import RecallCore
import ScreenCaptureKit

@testable import RecallScreen
@testable import RecallStorage

final class ReleasedPictures: @unchecked Sendable {
    private let lock = NSLock()
    private var searched = 0
    private var unsearched = 0
    private var showing = 0
    private var vault = 0
    private var marked = 0
    private var last = ContinuousClock.now

    var seen: (searched: Int, unsearched: Int, showing: Int, vault: Int, marked: Int) {
        lock.withLock {
            (
                searched: searched, unsearched: unsearched, showing: showing, vault: vault,
                marked: marked
            )
        }
    }

    var age: Double { lock.withLock { (ContinuousClock.now - last) / .seconds(1) }
    }

    func look(_ frame: ScreenFrame) {
        let found = Samples.read(frame.pixelBuffer)
        lock.withLock {
            guard let found else {
                unsearched += 1
                return
            }
            searched += 1
            if found.vivid >= Samples.enough { showing += 1 }
            if found.green > 0 { vault += 1 }
            if frame.visibility.isLocalOnly { marked += 1 }
            last = .now
        }
    }
}

final class WatchedSource: FrameSource, @unchecked Sendable {
    private let source: ScreenCaptureFrameSource
    private let released: ReleasedPictures

    init(_ source: ScreenCaptureFrameSource, released: ReleasedPictures) {
        self.source = source
        self.released = released
    }

    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        let released = released
        try await source.start(
            settings: settings,
            onFrame: { frame in
                released.look(frame)
                onFrame(frame)
            },
            onStop: onStop
        )
    }

    func stop() async { await source.stop() }

    func leftOutNote() async -> String? { await source.leftOutNote() }

    func steadyCounts() async -> SteadyCounts? { await source.steadyCounts() }
}

final class WindowDiary: @unchecked Sendable {
    private let lock = NSLock()
    private let processID: Int32
    private let began: Date
    private var running = true
    private var known: Set<UInt32> = []
    private var opened: [(at: Double, size: String, titled: Bool)] = []
    private var title = ""
    private var titles = 0

    init(processID: Int32, start: Date) {
        self.processID = processID
        began = start
        for window in Self.list(processID) { known.insert(window.id) }
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                look()
                usleep(50_000)
            }
        }
    }

    private func look() {
        let windows = Self.list(processID)
        let at = Date().timeIntervalSince(began)
        lock.withLock {
            for window in windows where !known.contains(window.id) {
                known.insert(window.id)
                let size = "\(Int(window.frame.width))x\(Int(window.frame.height))"
                opened.append((at: at, size: size, titled: !window.title.isEmpty))
            }
            let largest = windows.max {
                $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
            }
            if let largest, largest.title != title {
                title = largest.title
                titles += 1
            }
        }
    }

    func stop() { lock.withLock { running = false } }

    var lines: [String] {
        lock.withLock {
            var sizes: [String: Int] = [:]
            for window in opened {
                sizes["\(window.size)\(window.titled ? " with a title" : "")", default: 0] += 1
            }
            let list = sizes.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(8)
                .map { "\($0.value) of \($0.key)" }.joined(separator: ", ")
            let times = opened.prefix(20).map { f($0.at) }.joined(separator: " ")
            return [
                "browser windows opened \(opened.count): \(list.isEmpty ? "none" : list)",
                "browser windows opened at \(times.isEmpty ? "-" : times)",
                "browser title seen changing \(max(0, titles - 1)) times",
            ]
        }
    }

    static func list(_ processID: Int32) -> [(id: UInt32, frame: CGRect, title: String)] {
        let all =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
            ?? []
        return all.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            else { return nil }
            return (id: id, frame: frame, title: window[kCGWindowName as String] as? String ?? "")
        }
    }
}

struct PointingPlan: Sendable {
    var label: String
    var kind: PageKind
    var way: Way
    var delay: Double
    var go: String
    var bundleID: String

    var steady: Bool { way.isSteady }
    var isEvery: Bool { way == .every }
    var isMadeUp: Bool { bundleID == PointingRun.madeUp }
}

enum PointingRun {
    static let madeUp = "test.example.browser"
    static let hole = 2.0
    static let steadyHole = 1.6
    static let mostLost = 0.02
    static let hasTwin = ProcessInfo.processInfo.environment["PERF_TWIN"] == "1"

    static func unfiltered(_ display: SCDisplay, inside area: CGRect? = nil) async -> Samples? {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = display.width / 4 * 2
        configuration.height = display.height / 4 * 2
        configuration.pixelFormat = PixelFormat.screen
        configuration.showsCursor = false
        return await withCheckedContinuation { reply in
            SCScreenshotManager.captureSampleBuffer(
                contentFilter: filter, configuration: configuration
            ) { buffer, _ in
                reply.resume(
                    returning: buffer.flatMap(CMSampleBufferGetImageBuffer).flatMap {
                        Samples.read($0, inside: area)
                    }
                )
            }
        }
    }

    static func wait(
        for display: SCDisplay, until isRight: @Sendable (Samples) -> Bool
    ) async throws -> Int? {
        for _ in 0..<40 {
            if let found = await unfiltered(display), isRight(found) { return found.vivid }
            try await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    static func context(_ folder: URL) throws -> CaptureContext {
        let key = DatabaseKey.random()
        var config = RecallConfig(dataDirectory: folder, transcriptionTier: .heavy)
        config.exclusions.bundleIDs.insert(Vault.bundleID)
        return CaptureContext(
            config: config,
            hardware: .heavy,
            database: try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()),
            mediaFiles: LazyMediaFiles { try EncryptedFileStore(dataDirectory: folder, key: key) }
        )
    }

    static func run(_ plan: PointingPlan) async throws -> Bool {
        let label = plan.label
        _ = await MainActor.run { NSApplication.shared }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            say(
                "\(label) NOT ALLOWED: screen \(CGPreflightScreenCaptureAccess()), "
                    + "accessibility \(AXIsProcessTrusted())"
            )
            return false
        }
        guard
            let browser = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == plan.bundleID
            }),
            BrowserDetection.shared.kind(
                processID: browser.processIdentifier, bundleID: plan.bundleID
            ) == .browser
        else {
            say("\(label) THE BROWSER IS NOT RUNNING OR NOT SEEN AS ONE")
            return false
        }
        let content = try await SCShareableContent.everything()
        guard let display = content.displays.first else { throw FrameSourceError.noDisplays }
        if plan.isMadeUp {
            guard let shown = try await wait(for: display, until: { $0.vivid >= Samples.enough })
            else {
                say("\(label) THE SEARCH DID NOT FIND THE OPEN SMALL WINDOW")
                return false
            }
            say("\(label) control: open small window \(shown) samples")
        } else {
            let area = Pointer.page(of: browser.processIdentifier)
            let place = area.map { Pointer.row(in: $0.area) }.map { row in
                CGRect(
                    x: (row.minX - display.frame.minX) / display.frame.width,
                    y: (row.minY - display.frame.minY) / display.frame.height,
                    width: row.width / display.frame.width,
                    height: row.height / display.frame.height
                )
            }
            let colours = await unfiltered(display, inside: place)?.colours.count ?? 0
            say(
                "\(label) page \(area?.found ?? "not found"), \(colours) colours in the row: "
                    + (colours >= 6 ? "DRAWN" : "NOT DRAWN")
            )
        }
        guard SlowFilter.shared.install(seconds: plan.delay, early: false) else {
            say("\(label) COULD NOT WATCH FILTER CHANGES")
            return false
        }
        let root = ProcessInfo.processInfo.environment["PERF_DIR"] ?? NSTemporaryDirectory()
        let folder = URL(fileURLWithPath: root).appendingPathComponent("point-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try context(folder)
        let released = ReleasedPictures()
        let detection = BrowserDetection(config: context.config)
        let frames = FrameRecorder(
            context: context,
            source: WatchedSource(
                ScreenCaptureFrameSource(detection: detection), released: released
            ),
            frontWindow: AccessibilityFrontWindowCheck(
                exclusions: context.config.exclusions, detection: detection
            )
        )
        var state = RecordingState()
        state.visualTrial = VisualTrial(
            steadySampling: plan.steady, saveEveryWindow: plan.isEvery
        )
        await frames.apply(state)
        let lead = Date().addingTimeInterval(Moves.lead)
        let start = ContinuousClock.now + .seconds(Moves.lead)
        try "\(lead.timeIntervalSince1970)".write(
            toFile: plan.go, atomically: true, encoding: .utf8
        )
        var hidden = 0
        if plan.isMadeUp {
            guard let none = try await wait(for: display, until: { $0.vivid < Samples.enough })
            else {
                say("\(label) THE SEARCH FOUND A SMALL WINDOW WHEN NONE WAS OPEN")
                return false
            }
            hidden = none
        }
        LossDiary.shared.open()
        try await frames.start()
        let isSteady = await frames.trialInEffect.steadySampling
        let isCapturing = await frames.capturing
        let ticks = await frames.source.steadyCounts() != nil
        guard isCapturing, isSteady == plan.steady, ticks == plan.steady else {
            await frames.stop()
            say("\(label) NOT RECORDING AS ASKED: capturing \(isCapturing), steady \(isSteady)")
            return false
        }
        let late = max(0, (ContinuousClock.now - start) / .seconds(1))
        let diary = WindowDiary(processID: browser.processIdentifier, start: lead)
        var controls = (asked: 0, showing: 0, vault: 0)
        while Date().timeIntervalSince(lead) < Moves.length + Moves.tail {
            try await Task.sleep(for: .seconds(plan.kind == .vault ? 1 : 4))
            guard Date().timeIntervalSince(lead) < Moves.length else { continue }
            guard let found = await unfiltered(display) else { continue }
            controls.asked += 1
            if found.vivid >= Samples.enough { controls.showing += 1 }
            if found.green >= Samples.enough { controls.vault += 1 }
        }
        diary.stop()
        let isStillCapturing = await frames.capturing
        let lastAge = released.age
        let entries = LossDiary.shared.all
        let tally = await frames.ledger.snapshot
        let counts = await frames.frameCounts()
        let steadyLine = await frames.source.steadyCounts()?.line
        let note = await frames.source.leftOutNote()
        await frames.stop()
        for line in diary.lines { say("\(label) \(line)") }
        for line in tally.lines { say("\(label) Recall says: \(line)") }
        if let steadyLine { say("\(label) Recall says: \(steadyLine)") }
        if let note { say("\(label) Recall says: \(note)") }
        let slow = SlowFilter.shared.seen
        say(
            "\(label) filter changes \(slow.asked), failed \(slow.failed), seconds each "
                + "\(spread(slow.total)), of which macOS \(spread(slow.system))"
        )
        say(
            "\(label) small window control: none open \(hidden) samples, unfiltered pictures "
                + "\(controls.asked), of those showing one \(controls.showing)"
        )
        let seen = released.seen
        if plan.isMadeUp {
            say(
                "\(label) released pictures searched \(seen.searched), not searched "
                    + "\(seen.unsearched), SHOWING A SMALL WINDOW \(seen.showing)"
            )
        }
        for (reason, count) in changes(in: entries) { say("\(label) \(count) x \(reason)") }
        if late > 0 { say("\(label) STARTED \(f(late)) s LATE, the first phase is shorter") }
        report(label, entries: entries, start: start, steady: plan.steady)
        let results = Moves.phases.map { phase -> String in
            let found = measure(phase, entries: entries, start: start, steady: plan.steady)
            return "\(phase.name): saved \(found.saved), hole \(f(found.longest)) s, "
                + "lost \(f(found.lost)) s"
        }
        say(
            "\(label) RESULT kind \(plan.kind.rawValue) steady \(plan.steady ? "on" : "off") "
                + "delay \(f(plan.delay)) received \(tally.received) dropped \(tally.dropped) "
                + "saved \(counts.kept) filter_changes \(slow.asked) | "
                + results.joined(separator: " | ")
        )
        let all = measure(Moves.whole, entries: entries, start: start, steady: plan.steady)
        var wrong: [String] = []
        if tally.received == 0 { wrong.append("nothing received") }
        if !isStillCapturing || lastAge > 25 { wrong.append("recording ended early") }
        if late > 0 { wrong.append("started late") }
        if seen.unsearched > 0 || seen.searched < 60 { wrong.append("too few pictures searched") }
        if plan.isEvery {
            let limit = Moves.length * mostLost + (hasTwin ? plan.delay + 6 : 0)
            if all.lost > limit { wrong.append("lost \(f(all.lost)), the limit is \(f(limit))") }
            if seen.marked != seen.searched {
                wrong.append("\(seen.searched - seen.marked) pictures without the mark")
            }
            if seen.vault > 0 { wrong.append("THE LEFT-OUT APP IS IN \(seen.vault) PICTURES") }
            if plan.isMadeUp, plan.kind.opensSmallWindows, seen.showing == 0 {
                wrong.append("the small window is in no picture")
            }
        }
        if plan.kind == .vault, controls.vault < 10 {
            wrong.append("the left-out app was seen only \(controls.vault) times without a filter")
        }
        let isVault = plan.kind == .vault
        let least =
            plan.kind == .apps || (isVault && (!plan.isEvery || (plan.delay >= 14 && !hasTwin)))
            ? 4 : hasTwin ? 2 : 0
        if slow.asked < least {
            wrong.append("only \(slow.asked) filter changes")
        }
        say(
            "\(label) VERDICT \(wrong.isEmpty ? "GOOD" : "WRONG: " + wrong.joined(separator: "; ")) "
                + "| lost \(f(all.lost)) of \(Int(Moves.length)), longest \(f(all.longest)) s, marked "
                + "\(seen.marked) of \(seen.searched), left-out app in \(seen.vault) pictures and "
                + "\(controls.vault) of \(controls.asked) unfiltered ones"
        )
        return wrong.isEmpty
    }

    static func changes(in entries: [LossDiary.Entry]) -> [(String, Int)] {
        let counts = Dictionary(
            entries.filter { $0.kind == .change }.map { ($0.reason, 1) }, uniquingKeysWith: +
        )
        return counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(12)
            .map { ($0.key, $0.value) }
    }

    struct Found {
        var saved = 0
        var longest = 0.0
        var lost = 0.0
        var reasons: [String: Double] = [:]
        var notes: [String: Int] = [:]
        var longestStart = 0.0
    }

    static func measure(
        _ phase: Phase, entries: [LossDiary.Entry], start: ContinuousClock.Instant,
        steady: Bool = false
    ) -> Found {
        let from = start + .seconds(phase.from)
        let to = start + .seconds(phase.to)
        let mine = entries.filter { $0.at >= from && $0.at < to }
        let saved = entries.filter { $0.kind == .saved }.map(\.at).sorted()
        var found = Found()
        found.saved = saved.count { $0 >= from && $0 < to }
        for entry in mine where entry.kind.isLoss {
            found.notes["\(entry.kind.rawValue): \(entry.reason)", default: 0] += 1
        }
        let first = saved.last { $0 < from } ?? from
        let last = saved.first { $0 >= to } ?? to
        let edges = [first] + saved.filter { $0 >= from && $0 < to } + [last]
        for (one, next) in zip(edges, edges.dropFirst()) where next > one {
            let gap = (next - one) / .seconds(1)
            let share = (min(next, to) - max(one, from)) / (next - one)
            if gap > found.longest {
                found.longest = gap
                found.longestStart = (one - start) / .seconds(1)
            }
            guard gap > (steady ? steadyHole : hole) else { continue }
            let lost = (steady ? gap.rounded() - 1 : gap - 1) * share
            found.lost += lost
            let notes = entries.filter { entry in
                guard entry.kind.isLoss, entry.at > one, entry.at < next else { return false }
                guard entry.kind == .unneeded else { return true }
                return entry.at - one > .milliseconds(900) && next - entry.at > .milliseconds(900)
            }
            guard !notes.isEmpty else {
                found.reasons["no picture came", default: 0] += lost
                continue
            }
            for note in notes {
                found.reasons["\(note.kind.rawValue): \(note.reason)", default: 0] +=
                    lost / Double(notes.count)
            }
        }
        return found
    }

    static func report(
        _ label: String, entries: [LossDiary.Entry], start: ContinuousClock.Instant, steady: Bool
    ) {
        for phase in Moves.phases {
            let found = measure(phase, entries: entries, start: start, steady: steady)
            let reasons = found.reasons.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                .map { "\(f($0.value)) s \($0.key)" }.joined(separator: ", ")
            let notes = found.notes.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                .map { "\($0.value) \($0.key)" }.joined(separator: ", ")
            say(
                "\(label) phase \(phase.name) \(f(phase.to - phase.from, 0)) s: saved "
                    + "\(found.saved), longest hole \(f(found.longest)) s from "
                    + "\(f(found.longestStart)) s, lost \(f(found.lost)) s"
                    + (reasons.isEmpty ? "" : ": \(reasons)")
            )
            if !notes.isEmpty { say("\(label) phase \(phase.name) notes: \(notes)") }
        }
    }

    static func check() -> Bool {
        let start = ContinuousClock.now
        func entry(_ kind: LossDiary.Kind, _ reason: String, _ at: Double) -> LossDiary.Entry {
            LossDiary.Entry(kind: kind, reason: reason, at: start + .seconds(at))
        }
        let phase = Phase(name: "made up", from: 0, to: 10)
        let found = measure(
            phase,
            entries: [
                entry(.saved, "stream", 0.5), entry(.saved, "stream", 1.5),
                entry(.dropped, "window appeared", 2.5), entry(.dropped, "filter changing", 3.5),
                entry(.saved, "stream", 5.5), entry(.saved, "stream", 6.5),
                entry(.saved, "snapshot", 9), entry(.saved, "stream", 11),
                entry(.change, "HIDES", 7), entry(.change, "HIDES", 7.5),
            ],
            start: start
        )
        let none = measure(phase, entries: [], start: start)
        let beats = [0.5, 1.5, 5.5, 6.5, 9, 11].map { entry(.saved, "stream", $0) }
        let steady = measure(phase, entries: beats, start: start, steady: true)
        let even = measure(
            phase, entries: (0..<12).map { entry(.saved, "stream", Double($0) + 0.3) },
            start: start, steady: true
        )
        func near(_ one: Double?, _ other: Double) -> Bool { abs((one ?? -1) - other) < 0.001 }
        let good =
            found.saved == 5 && near(found.longest, 4) && near(found.longestStart, 1.5)
            && near(found.lost, 4.5) && near(found.reasons["dropped: window appeared"], 1.5)
            && near(found.reasons["dropped: filter changing"], 1.5)
            && near(found.reasons["no picture came"], 1.5) && found.notes.count == 2
            && near(steady.lost, 5.5) && near(even.lost, 0) && even.saved == 10
            && none.saved == 0 && near(none.longest, 10) && near(none.lost, 9)
        say("pointcheck holes: longest \(f(found.longest)), lost \(f(found.lost))")
        return good
    }
}
