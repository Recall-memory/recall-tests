import AppKit
import Darwin
import Foundation
import RecallCore
import ScreenCaptureKit

@testable import RecallScreen
@testable import RecallStorage

@MainActor
enum LongStage {
    private static var page: NSWindow?
    private static let words = NSTextField(labelWithString: "0")
    private static var turn = 0

    static func run(quiet: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let screen = NSScreen.screens.first?.visibleFrame ?? .zero
        let made = NSWindow(
            contentRect: NSRect(
                x: screen.minX + 40, y: screen.minY + 20, width: min(1_000, screen.width - 80),
                height: min(560, screen.height - 60)
            ),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        made.isReleasedWhenClosed = false
        made.setAccessibilityDocument("http://127.0.0.1:8765/stripes.html")
        words.font = .systemFont(ofSize: 160)
        words.frame = NSRect(x: 40, y: 200, width: 900, height: 220)
        made.contentView?.addSubview(words)
        made.makeKeyAndOrderFront(nil)
        page = made
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !FileManager.default.fileExists(atPath: quiet) else { return }
                turn += 1
                words.stringValue = "\(turn)"
                if turn.isMultiple(of: 3) { page?.title = "Page \(turn)" }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        app.run()
    }
}

enum LongRun {
    static let quietMinutes = 12.0

    static func memory() -> Double {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? Double(usage.ri_phys_footprint) / 1_048_576 : -1
    }

    static func size(of folder: URL) -> Double {
        let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.fileSizeKey]
        )
        var total = 0
        while let file = walker?.nextObject() as? URL {
            total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return Double(total) / 1_048_576
    }

    static func thrownAway(in folder: URL) -> Int {
        let log = folder.appendingPathComponent("media-lost.log")
        return (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    static func run(minutes: Double, quiet: String) async throws -> Bool {
        _ = await MainActor.run { NSApplication.shared }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            say("long NOT ALLOWED")
            return false
        }
        guard let display = try await SCShareableContent.everything().displays.first,
            SlowFilter.shared.install(seconds: 4.1, early: false)
        else {
            say("long COULD NOT START")
            return false
        }
        let root = ProcessInfo.processInfo.environment["PERF_DIR"] ?? NSTemporaryDirectory()
        let folder = URL(fileURLWithPath: root).appendingPathComponent("long-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try PointingRun.context(folder)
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
        state.visualTrial = VisualTrial(steadySampling: true, saveEveryWindow: true)
        await frames.apply(state)
        LossDiary.shared.open()
        try await frames.start()
        guard await frames.capturing else {
            say("long NOT RECORDING")
            return false
        }
        try await Task.sleep(for: .seconds(5))
        let start = ContinuousClock.now
        var memories: [Double] = []
        var vaultWithoutFilter = 0
        var asked = 0

        func watch(minutes: Double, name: String) async throws {
            let from = ContinuousClock.now
            var next = 5.0
            while ContinuousClock.now - from < .seconds(minutes * 60) {
                try await Task.sleep(for: .seconds(3))
                if let found = await PointingRun.unfiltered(display) {
                    asked += 1
                    if found.green >= Samples.enough { vaultWithoutFilter += 1 }
                }
                let passed = (ContinuousClock.now - from) / .seconds(60)
                guard passed >= next else { continue }
                next += 5
                let now = memory()
                memories.append(now)
                let counts = await frames.frameCounts()
                say(
                    "long \(name) minute \(Int(passed)): kept \(counts.kept), files "
                        + "\(counts.localOnlySegmentsSaved), thrown away \(thrownAway(in: folder)), "
                        + "left-out app in \(released.seen.vault) pictures, memory "
                        + "\(f(now, 0)) MB, disk \(f(size(of: folder), 0)) MB"
                )
            }
        }

        try await watch(minutes: minutes, name: "steady")
        let end = (ContinuousClock.now - start) / .seconds(1)
        let steady = PointingRun.measure(
            Phase(name: "long", from: 0, to: end), entries: LossDiary.shared.all, start: start,
            steady: true
        )
        let changes = SlowFilter.shared.seen.asked
        state.visualTrial.steadySampling = false
        await frames.apply(state)
        try await watch(minutes: 3, name: "without steady")
        FileManager.default.createFile(atPath: quiet, contents: nil)
        try await watch(minutes: quietMinutes, name: "still screen")
        try FileManager.default.removeItem(atPath: quiet)
        try await watch(minutes: 2, name: "after the still screen")
        let isCapturing = await frames.capturing
        await frames.stop()

        let counts = await frames.frameCounts()
        let reader = CoverageReader(database: context.database, files: context.mediaFiles)
        let stored = try reader.localOnlyFrames(from: .distantPast, to: .distantFuture).count
        let unmarked = try context.database.video.frames(from: .distantPast, to: .distantFuture)
            .count
        let thrown = thrownAway(in: folder)
        let seen = released.seen
        let growth = (memories.last ?? 0) - (memories.first ?? 0)
        var wrong: [String] = []
        if steady.lost > end * PointingRun.mostLost { wrong.append("too many pictures lost") }
        if stored != counts.kept { wrong.append("\(counts.kept) kept but \(stored) stored") }
        if thrown > 0 { wrong.append("\(thrown) files thrown away") }
        if unmarked > 0 || seen.marked != seen.searched { wrong.append("pictures without the mark") }
        if seen.unsearched > 0 { wrong.append("pictures nobody could search") }
        if seen.vault > 0 { wrong.append("THE LEFT-OUT APP IS IN \(seen.vault) PICTURES") }
        if vaultWithoutFilter < 20 { wrong.append("the left-out app was hardly there") }
        if changes < Int(minutes) { wrong.append("only \(changes) filter changes") }
        if growth > 300 { wrong.append("memory grew by \(f(growth, 0)) MB") }
        if !isCapturing { wrong.append("recording ended early") }
        for (reason, seconds) in steady.reasons.sorted(by: { $0.value > $1.value }).prefix(8) {
            say("long lost \(f(seconds)) s: \(reason)")
        }
        say(
            "long VERDICT \(wrong.isEmpty ? "GOOD" : "WRONG: " + wrong.joined(separator: "; ")) | "
                + "lost \(f(steady.lost)) of \(f(end, 0)) s, longest \(f(steady.longest)) s, kept "
                + "\(counts.kept), stored \(stored), thrown away \(thrown), filter changes \(changes), "
                + "left-out app in \(seen.vault) of \(seen.searched) pictures and "
                + "\(vaultWithoutFilter) of \(asked) unfiltered ones, memory from "
                + "\(f(memories.first ?? 0, 0)) to \(f(memories.last ?? 0, 0)) MB, highest "
                + "\(f(memories.max() ?? 0, 0)) MB, disk \(f(size(of: folder), 0)) MB"
        )
        return wrong.isEmpty
    }
}
