import CoreVideo
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval

    init(_ seconds: TimeInterval) {
        self.seconds = seconds
    }

    var now: Date { lock.withLock { moment(seconds) } }

    func set(_ value: TimeInterval) {
        lock.withLock { seconds = value }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set(_ next: Bool) {
        lock.withLock { value = next }
    }
}

private final class WaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [UUID: (seconds: TimeInterval, resume: CheckedContinuation<Void, Never>)] =
        [:]
    private var cancelled: Set<UUID> = []

    var asked: [TimeInterval] { lock.withLock { waiting.values.map(\.seconds).sorted() } }

    func wait(_ seconds: TimeInterval) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyCancelled = lock.withLock { () -> Bool in
                    if cancelled.contains(id) { return true }
                    waiting[id] = (seconds, continuation)
                    return false
                }
                if alreadyCancelled { continuation.resume() }
            }
        } onCancel: {
            let held = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                cancelled.insert(id)
                return waiting.removeValue(forKey: id)?.resume
            }
            held?.resume()
        }
    }

    func release(_ matches: (TimeInterval) -> Bool = { _ in true }) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let ids = waiting.filter { matches($0.value.seconds) }.map(\.key)
            return ids.compactMap { waiting.removeValue(forKey: $0)?.resume }
        }
        for continuation in ready {
            continuation.resume()
        }
    }
}

private final class EncoderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var held: CheckedContinuation<Void, Never>?
    private var appends = 0
    private var appending = false
    private var finished = 0
    private var overlapped = false

    var isHolding: Bool { lock.withLock { held != nil } }
    var finishes: Int { lock.withLock { finished } }
    var finishedWhileAppending: Bool { lock.withLock { overlapped } }

    func append() async {
        let second = lock.withLock { () -> Bool in
            appends += 1
            appending = true
            return appends == 2
        }
        if second {
            await withCheckedContinuation { continuation in
                lock.withLock { held = continuation }
            }
        }
        lock.withLock { appending = false }
    }

    func finish() {
        lock.withLock {
            finished += 1
            if appending { overlapped = true }
        }
    }

    func letGo() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { held = nil }
            return held
        }
        continuation?.resume()
    }
}

private final class SlowAppendEncoder: VideoSegmentEncoder, @unchecked Sendable {
    let width: Int
    let height: Int
    private let log: EncoderLog

    init(width: Int, height: Int, log: EncoderLog) {
        self.width = width
        self.height = height
        self.log = log
    }

    func append(_ pixelBuffer: CVPixelBuffer, at offset: TimeInterval) async throws -> Bool {
        await log.append()
        return true
    }

    func finish(at offset: TimeInterval) async throws -> Data {
        log.finish()
        return Data("not a real movie".utf8)
    }

    func cancel() {}
}

private let settle = EarlySaveTiming().settle
private let recent = [moment(-1)...moment(600)]

private func isSettle(_ seconds: TimeInterval) -> Bool { seconds <= settle }

private func recorder(
    _ test: VisualTestFolder,
    clock: TestClock,
    gate: WaitGate,
    isAway: @escaping @Sendable () -> Bool = { false }
) -> FrameRecorder {
    FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { clock.now },
        makeEncoder: makeHEVCEncoder,
        isAway: isAway,
        earlySaveTiming: EarlySaveTiming(holdChecks: [20, 40], wait: { await gate.wait($0) })
    )
}

private func savedFrames(_ test: VisualTestFolder) throws -> [FrameRecord] {
    try test.context.database.video.frames(from: .distantPast, to: .distantFuture)
}

private func savedSegments(_ test: VisualTestFolder) throws -> [VideoSegment] {
    try test.context.database.video.segments(from: .distantPast, to: .distantFuture)
}

private func movingFrame(_ second: Double) -> ScreenFrame {
    squareFrame(x: Int(second) % 2 == 0 ? 0 : 150, at: second)
}

@Test func aStillScreenIsSavedEncryptedWhenAskedAndThenWritesNothingMore() async throws {
    let test = try VisualTestFolder()
    try test.context.database.moments.insert(
        Moment(
            timestamp: moment(1),
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "Plan",
            text: "plan",
            source: .accessibility
        )
    )
    let clock = TestClock(60)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    let still = squareFrame(x: 0, at: 0)
    await frames.handle(still)

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    await save.value

    let segment = try #require(try savedSegments(test).first)
    #expect(segment.startedAt == moment(0))
    #expect(segment.endedAt > moment(0))
    #expect(segment.endedAt < moment(60))
    let frame = try #require(try savedFrames(test).first)
    #expect(frame.capturedAt == moment(0))
    let rowID = try test.context.database.moments.rowID(atOrBefore: moment(1))
    #expect(rowID != nil)
    #expect(frame.momentRowID == rowID)
    let raw = try Data(contentsOf: test.folder.appendingPathComponent(segment.file))
    #expect(raw.range(of: Data("ftyp".utf8)) == nil)
    #expect(try test.files().read(segment.file).range(of: Data("ftyp".utf8)) != nil)

    for second in 61...660 {
        clock.set(Double(second))
        await frames.handle(
            ScreenFrame(
                pixelBuffer: still.pixelBuffer,
                capturedAt: moment(Double(second)),
                displayID: still.displayID
            )
        )
    }
    await frames.stop()

    let counts = await frames.frameCounts()
    #expect(counts.kept == 1)
    #expect(counts.segmentsSaved == 1)
    #expect(try savedFrames(test).count == 1)
}

private func everyWindowRecorder(_ test: VisualTestFolder, clock: TestClock, gate: WaitGate)
    async throws -> FrameRecorder
{
    let frames = recorder(test, clock: clock, gate: gate)
    var state = RecordingState()
    state.visualTrial = VisualTrial(saveEveryWindow: true)
    await frames.apply(state)
    try await frames.start()
    return frames
}

private func everyWindowFrame(_ second: Double, x: Int = 0) -> ScreenFrame {
    var frame = squareFrame(x: x, at: second)
    frame.visibility = .everyWindow
    return frame
}

private func files(of test: VisualTestFolder) throws -> [[Date]] {
    let reader = CoverageReader(database: test.context.database, files: test.context.mediaFiles)
    return try reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
        .map { [$0.capturedAt, $0.movie.startedAt, $0.movie.endedAt] }
}

@Test(arguments: [-1.0, 30])
func aStillScreenIsShownUpToTheEarlySaveAndPhotographedAgain(from start: Double) async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let gate = WaitGate()
    let frames = try await everyWindowRecorder(test, clock: clock, gate: gate)
    let still = everyWindowFrame(0)
    await frames.handle(still)

    let save = try #require(await frames.saveBuffered(capturedIn: [moment(start)...moment(60)]))
    await save.value
    #expect(try files(of: test) == [[moment(0), moment(0), moment(60)]])
    let missed = try #require(await frames.missed)
    #expect(missed.isDue(on: still.displayID, at: .now + .seconds(2)))

    clock.set(200)
    await frames.handle(everyWindowFrame(62))
    await frames.stop()
    #expect(
        try files(of: test) == [
            [moment(0), moment(0), moment(60)], [moment(62), moment(62), moment(200)],
        ]
    )
}

@Test func replayLeftOpenOnAStillScreenKeepsShowingIt() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(0)
    let frames = try await everyWindowRecorder(test, clock: clock, gate: WaitGate())
    for round in 0..<12 {
        let second = Double(round * 20)
        clock.set(second)
        var still = everyWindowFrame(second)
        still.origin = round == 0 ? .stream : .snapshot
        await frames.handle(still)
        clock.set(second + 15)
        let asked = [moment(second - 15)...moment(second + 15)]
        let save = try #require(await frames.saveBuffered(capturedIn: asked))
        await save.value
        #expect(try files(of: test).last?.last == moment(second + 15))
    }
    await frames.stop()
}

private func renewingRecorder(
    _ test: VisualTestFolder,
    clock: TestClock,
    renewal: WaitGate,
    locked: Flag = Flag()
) async throws -> FrameRecorder {
    let frames = FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { clock.now },
        makeEncoder: makeHEVCEncoder,
        isAway: { locked.isSet },
        earlySaveTiming: EarlySaveTiming(wait: { _ in }, waitToRenew: { await renewal.wait($0) })
    )
    var state = RecordingState()
    state.visualTrial = VisualTrial(saveEveryWindow: true)
    await frames.apply(state)
    try await frames.start()
    return frames
}

@Test func aStillScreenGetsANewFileAndPictureAfterFiveMinutes() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(0)
    let renewal = WaitGate()
    let frames = try await renewingRecorder(test, clock: clock, renewal: renewal)
    await frames.handle(everyWindowFrame(0))
    clock.set(299)
    await frames.handle(everyWindowFrame(299, x: 150))
    try await waitUntil { renewal.asked == [302] }

    clock.set(302)
    renewal.release()
    try await waitUntil { renewal.asked == [30] }
    #expect(await frames.missed?.isDue(on: 1, at: .now + .seconds(2)) == true)
    #expect(await frames.openSegments.count == 1)
    #expect(try files(of: test).isEmpty)

    clock.set(312)
    await frames.handle(everyWindowFrame(312, x: 150))
    try await waitUntil { renewal.asked == [302] }
    clock.set(320)
    await frames.stop()
    #expect(renewal.asked.isEmpty)
    #expect(
        try files(of: test) == [
            [moment(0), moment(0), moment(312)], [moment(299), moment(0), moment(312)],
            [moment(312), moment(312), moment(320)],
        ]
    )
}

@Test func aStillScreenKeepsItsOldPictureUntilANewOneComes() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(0)
    let renewal = WaitGate()
    let frames = try await renewingRecorder(test, clock: clock, renewal: renewal)
    await frames.handle(everyWindowFrame(0))
    try await waitUntil { renewal.asked == [302] }
    for second in [302.0, 332, 362] {
        clock.set(second)
        await frames.missed?.reset()
        renewal.release()
        try await waitUntil { renewal.asked == [30] }
        #expect(await frames.missed?.isDue(on: 1, at: .now + .seconds(2)) == true)
    }
    clock.set(400)
    await frames.stop()
    #expect(try files(of: test) == [[moment(0), moment(0), moment(400)]])
}

@Test func aStillScreenIsAskedForAgainAfterAnEarlySave() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let renewal = WaitGate()
    let frames = try await renewingRecorder(test, clock: clock, renewal: renewal)
    await frames.handle(everyWindowFrame(0))
    let save = try #require(await frames.saveBuffered(capturedIn: [moment(30)...moment(60)]))
    await save.value
    try await waitUntil { renewal.asked == [30] }

    await frames.missed?.reset()
    renewal.release()
    try await waitUntil { renewal.asked == [30] }
    #expect(await frames.missed?.isDue(on: 1, at: .now + .seconds(2)) == true)

    clock.set(95)
    await frames.handle(everyWindowFrame(95))
    try await waitUntil { renewal.asked == [302] }
    await frames.stop()
    #expect(renewal.asked.isEmpty)
}

@Test func aLockedMacIsNotAskedForANewPicture() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(0)
    let renewal = WaitGate()
    let locked = Flag()
    let frames = try await renewingRecorder(test, clock: clock, renewal: renewal, locked: locked)
    await frames.handle(everyWindowFrame(0))
    try await waitUntil { renewal.asked == [302] }
    clock.set(302)
    locked.set(true)
    renewal.release()
    try await waitUntil { renewal.asked == [30] }
    #expect(await frames.missed?.isDue(on: 1, at: .now + .seconds(2)) == false)
    #expect(await frames.openSegments.count == 1)
    await frames.stop()
}

@Test func aPictureBeingEncodedDuringAnEarlySaveIsTakenAgain() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let gate = WaitGate()
    let log = EncoderLog()
    let frames = FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { clock.now },
        makeEncoder: { width, height in SlowAppendEncoder(width: width, height: height, log: log) },
        earlySaveTiming: EarlySaveTiming(holdChecks: [20, 40], wait: { await gate.wait($0) })
    )
    var state = RecordingState()
    state.visualTrial = VisualTrial(saveEveryWindow: true)
    await frames.apply(state)
    try await frames.start()
    await frames.handle(everyWindowFrame(0))
    let second = Task { await frames.handle(everyWindowFrame(3, x: 150)) }
    try await waitUntil { log.isHolding }
    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    log.letGo()
    await second.value
    await save.value

    clock.set(62)
    await frames.handle(everyWindowFrame(62, x: 150))
    #expect(await frames.frameCounts().kept == 3)
    await frames.stop()
}

@Test func aLateCheckLeavesTheFileToTheStopWhenTheMacIsLocked() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(2)
    let gate = WaitGate()
    let locked = Flag()
    let frames = recorder(test, clock: clock, gate: gate, isAway: { locked.isSet })
    var state = RecordingState()
    state.visualTrial = VisualTrial(saveEveryWindow: true)
    await frames.apply(state)
    try await frames.start()
    await frames.handle(everyWindowFrame(0))
    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    await frames.handle(everyWindowFrame(1, x: 150))
    gate.release(isSettle)
    await save.value
    #expect(await frames.openSegments.count == 1)

    locked.set(true)
    clock.set(400)
    for wait in [20.0, 20, 5] {
        try await waitUntil { gate.asked == [wait] }
        gate.release()
    }
    try await waitUntil { gate.asked.isEmpty }
    #expect(await frames.openSegments.count == 1)
    await frames.stop()
}

@Test func anEarlySaveNeverReachesPastTheMomentItWasAskedFor() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(1)
    let gate = WaitGate()
    let frames = try await everyWindowRecorder(test, clock: clock, gate: gate)
    await frames.handle(everyWindowFrame(0))
    _ = try #require(await frames.saveBuffered(capturedIn: recent))
    clock.set(400)
    await frames.stop()
    #expect(try files(of: test) == [[moment(0), moment(0), moment(1)]])
}

@Test func aPictureThatWaitedEndsTheFileSavedBeforeIt() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(2)
    let gate = WaitGate()
    let frames = try await everyWindowRecorder(test, clock: clock, gate: gate)
    await frames.handle(everyWindowFrame(0))
    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    await frames.handle(everyWindowFrame(1, x: 150))
    clock.set(8)
    gate.release(isSettle)
    await save.value
    await frames.stop()
    #expect(
        try files(of: test) == [
            [moment(0), moment(0), moment(1)], [moment(1), moment(1), moment(8)],
        ]
    )
}

@Test func theRecorderDecidesHowLongASaveMayWaitAndHowManyPicturesDo() async throws {
    let test = try VisualTestFolder()
    let frames = try await everyWindowRecorder(test, clock: TestClock(1), gate: WaitGate())
    let displays = FrameInbox.activeDisplays()
    #expect(await frames.inbox?.capacity == 46 * displays)
    let first = await frames.patience.ticket()
    #expect(first())
    await frames.discardBuffered()
    #expect(!first())
    let second = await frames.patience.ticket()
    #expect(second())
    await frames.stop()
    #expect(!second())
    let timing = EarlySaveTiming()
    #expect(timing.checks(for: VisualTrial(saveEveryWindow: true)).last == 45)
}

@Test func anActiveScreenKeepsRecordingAndTheTwoSegmentsMeet() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(7)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    for second in [0.0, 3, 6] {
        await frames.handle(movingFrame(second))
    }

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    #expect(try savedFrames(test).isEmpty)

    clock.set(14)
    await frames.handle(movingFrame(13))
    gate.release(isSettle)
    await save.value
    #expect(try savedFrames(test).map(\.capturedAt) == [moment(0), moment(3), moment(6)])

    clock.set(17)
    await frames.handle(movingFrame(16))
    await frames.stop()

    let segments = try savedSegments(test)
    #expect(segments.map(\.startedAt) == [moment(0), moment(13)])
    #expect(segments.first?.endedAt == moment(13))
    #expect(try savedFrames(test).map(\.capturedAt) == [0, 3, 6, 13, 16].map { moment($0) })
    #expect(await frames.frameCounts().kept == 5)
}

@Test func framesThatClearTheHoldLaterAreSavedOnceWithoutNewerOnes() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(10)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))
    await frames.handle(movingFrame(3))

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    await save.value
    #expect(try savedFrames(test).count == 2)

    await frames.handle(movingFrame(6))
    await frames.handle(movingFrame(9))
    #expect(try savedFrames(test).count == 2)

    clock.set(13)
    await frames.handle(movingFrame(12))
    try await waitUntil { (try? savedFrames(test).count) == 4 }
    #expect(try savedFrames(test).map(\.capturedAt) == [0, 3, 6, 9].map { moment($0) })
    #expect(try savedSegments(test).last?.endedAt == moment(12))

    clock.set(16)
    await frames.handle(movingFrame(15))
    gate.release()
    try await Task.sleep(for: .milliseconds(100))
    #expect(try savedFrames(test).count == 4)
    #expect(await frames.frameCounts().segmentsSaved == 2)

    await frames.stop()
    #expect(try savedFrames(test).count == 6)
    #expect(try savedSegments(test).count == 3)
}

@Test func aStillScreenBehindTheHoldIsSavedWhenTheHoldWindowEnds() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(10)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()

    #expect(await frames.saveBuffered(capturedIn: recent) == nil)
    await frames.handle(movingFrame(6))
    #expect(try savedFrames(test).isEmpty)

    clock.set(20)
    try await waitUntil { gate.asked.contains { !isSettle($0) } }
    gate.release { !isSettle($0) }
    try await waitUntil { (try? savedFrames(test).count) == 1 }
    #expect(try savedFrames(test).map(\.capturedAt) == [moment(6)])

    clock.set(40)
    await frames.handle(movingFrame(25))
    try await Task.sleep(for: .milliseconds(100))
    #expect(try savedFrames(test).count == 1)
    await frames.stop()
}

@Test func discardingWhileAnEarlySaveWaitsSavesNothing() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(1)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    await frames.discardBuffered()
    gate.release()
    await save.value

    #expect(try savedFrames(test).isEmpty)
    #expect(test.allFiles().allSatisfy { $0.hasPrefix("recall.db") })

    await frames.handle(squareFrame(x: 40, at: 0.5))
    clock.set(6)
    await frames.handle(squareFrame(x: 150, at: 5))
    gate.release()
    try await Task.sleep(for: .milliseconds(100))
    #expect(try savedFrames(test).isEmpty)
    #expect(await frames.frameCounts().segmentsSaved == 0)
    await frames.stop()
}

@Test func pausingWhileAnEarlySaveWaitsSavesNothing() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(1)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    await frames.apply(RecordingState(paused: true))
    gate.release()
    await save.value

    #expect(try savedFrames(test).isEmpty)
    #expect(test.allFiles().allSatisfy { $0.hasPrefix("recall.db") })
    #expect(await frames.saveBuffered(capturedIn: recent) == nil)
    await frames.stop()
}

@Test func goingAwayWhileAnEarlySaveWaitsSavesItLikeAnyOpenSegmentAndEndsTheRequest() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(1)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))

    _ = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    var away = RecordingState()
    away.screenAway = true
    await frames.apply(away)

    #expect(try savedFrames(test).map(\.capturedAt) == [moment(0)])
    #expect(gate.asked.isEmpty)
    #expect(await frames.saveBuffered(capturedIn: recent) == nil)

    await frames.apply(RecordingState())
    await frames.handle(squareFrame(x: 150, at: 0.5))
    clock.set(30)
    await frames.handle(squareFrame(x: 0, at: 25))
    try await Task.sleep(for: .milliseconds(100))
    #expect(try savedFrames(test).count == 1)
    await frames.stop()
}

@Test func aClearedFrameIsSavedWithinFiveSecondsOfItsCapture() async throws {
    let timing = EarlySaveTiming()
    #expect(timing.settle <= 5)
    #expect(timing.holdChecks.contains { $0 <= 5 })
    let longest = try #require(timing.checks(for: .off).last)
    #expect(longest == HeldFrames.longestHold)
    #expect(timing.spacing >= longest)

    let test = try VisualTestFolder()
    let clock = TestClock(0.5)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    let waits = gate.asked.filter(isSettle)
    #expect(waits.count == 1)
    #expect(abs((waits.first ?? 0) - (timing.settle - 0.5)) < 0.001)

    clock.set(timing.settle)
    gate.release(isSettle)
    await save.value
    #expect(try savedFrames(test).map(\.capturedAt) == [moment(0)])
    await frames.stop()
}

@Test func stoppingWhileAnEarlySaveWaitsSavesItAtOnce() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(1)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))

    _ = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    await frames.stop()

    #expect(try savedFrames(test).map(\.capturedAt) == [moment(0)])
    #expect(try savedSegments(test).count == 1)
    #expect(gate.asked.isEmpty)
}

@Test func repeatedRequestsShareOneSaveAndAreSpacedOut() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))
    await frames.handle(movingFrame(3))

    let first = try #require(await frames.saveBuffered(capturedIn: recent))
    let second = try #require(await frames.saveBuffered(capturedIn: recent))
    #expect(first == second)
    await first.value
    #expect(await frames.frameCounts().segmentsSaved == 1)

    clock.set(63)
    await frames.handle(movingFrame(62))
    let soon = await frames.saveBuffered(capturedIn: recent)
    await soon?.value
    #expect(await frames.frameCounts().segmentsSaved == 1)
    #expect(try savedFrames(test).count == 2)

    clock.set(75)
    let later = try #require(await frames.saveBuffered(capturedIn: recent))
    await later.value
    #expect(await frames.frameCounts().segmentsSaved == 2)
    #expect(try savedFrames(test).count == 3)
    await frames.stop()
}

@Test func nothingIsSavedEarlyWhilePausedAwayStoppedOrForOlderMoments() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let gate = WaitGate()
    let away = Flag()
    let frames = recorder(test, clock: clock, gate: gate, isAway: { away.isSet })
    #expect(await frames.saveBuffered(capturedIn: recent) == nil)

    try await frames.start()
    await frames.handle(movingFrame(0))
    #expect(await frames.saveBuffered(capturedIn: [moment(-900)...moment(-700)]) == nil)
    #expect(await frames.saveBuffered(capturedIn: [moment(70)...moment(90)]) == nil)
    #expect(await frames.saveBuffered(capturedIn: [moment(1)...moment(10)]) == nil)
    #expect(await frames.saveBuffered(capturedIn: []) == nil)

    away.set(true)
    #expect(await frames.saveBuffered(capturedIn: recent) == nil)
    away.set(false)
    #expect(try savedFrames(test).isEmpty)

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    await save.value
    #expect(try savedFrames(test).count == 1)
    await frames.stop()
}

@Test func aBlockedWindowIsNeverSavedEarly() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(10)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0), blockedBy: .privateWindow)

    #expect(await frames.saveBuffered(capturedIn: recent) == nil)
    clock.set(30)
    gate.release()
    try await Task.sleep(for: .milliseconds(100))
    await frames.stop()

    #expect(await frames.frameCounts().droppedForPrivacy == 1)
    #expect(try savedFrames(test).isEmpty)
    #expect(test.allFiles().allSatisfy { $0.hasPrefix("recall.db") })
}

@Test func aMomentWrittenWhileTheSaveSettlesStillGetsItsFrame() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(1)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await waitUntil { gate.asked.contains(where: isSettle) }
    #expect(try savedFrames(test).isEmpty)
    try test.context.database.moments.insert(
        Moment(
            timestamp: moment(1.5),
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "Plan",
            text: "plan",
            source: .accessibility
        )
    )
    clock.set(4)
    gate.release(isSettle)
    await save.value

    let rowID = try test.context.database.moments.rowID(atOrBefore: moment(2))
    #expect(rowID != nil)
    #expect(try savedFrames(test).first?.momentRowID == rowID)
    await frames.stop()
}

@Test func framesSavedEarlyAreRemovedByAnOrdinaryDelete() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let gate = WaitGate()
    let frames = recorder(test, clock: clock, gate: gate)
    try await frames.start()
    await frames.handle(movingFrame(0))
    await frames.handle(movingFrame(3))
    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    await save.value

    await frames.discardBuffered()
    let deleted = try test.context.database.deleteRecords(from: moment(-10), to: moment(100))

    #expect(deleted.frames == 2)
    #expect(deleted.videoSegments.count == 1)
    #expect(try savedFrames(test).isEmpty)
    #expect(try savedSegments(test).isEmpty)
    await frames.stop()
}

@Test func anEarlySaveAddsOneSegmentAndLosesNoFrame() async throws {
    let whole = try VisualTestFolder()
    let split = try VisualTestFolder()
    let clock = TestClock(30)
    let gate = WaitGate()
    let one = recorder(whole, clock: clock, gate: gate)
    let two = recorder(split, clock: clock, gate: gate)
    try await one.start()
    try await two.start()

    for second in 0..<20 {
        await one.handle(movingFrame(Double(second)))
        await two.handle(movingFrame(Double(second)))
    }
    let save = try #require(await two.saveBuffered(capturedIn: recent))
    await save.value
    for second in 32..<52 {
        clock.set(Double(second) + 1)
        await one.handle(movingFrame(Double(second)))
        await two.handle(movingFrame(Double(second)))
    }
    await one.stop()
    await two.stop()

    let single = await one.frameCounts()
    let double = await two.frameCounts()
    #expect(single.kept == 40)
    #expect(double.kept == 40)
    #expect(single.segmentsSaved == 1)
    #expect(double.segmentsSaved == 2)
    let together = try savedFrames(whole).map(\.capturedAt)
    let apart = try savedFrames(split).map(\.capturedAt)
    #expect(apart == together)
    #expect(double.bytesWritten < single.bytesWritten + 64 * 1_024)
}

@Test func anEarlySaveWaitsForAFrameThatIsStillBeingEncoded() async throws {
    let test = try VisualTestFolder()
    let clock = TestClock(60)
    let gate = WaitGate()
    let log = EncoderLog()
    let frames = FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { clock.now },
        makeEncoder: { width, height in SlowAppendEncoder(width: width, height: height, log: log) },
        earlySaveTiming: EarlySaveTiming(holdChecks: [20, 40], wait: { await gate.wait($0) })
    )
    try await frames.start()
    await frames.handle(movingFrame(0))
    let second = Task { await frames.handle(movingFrame(3)) }
    try await waitUntil { log.isHolding }

    let save = try #require(await frames.saveBuffered(capturedIn: recent))
    try await Task.sleep(for: .milliseconds(100))
    #expect(log.finishes == 0)

    log.letGo()
    await second.value
    await save.value
    #expect(log.finishes == 1)
    #expect(!log.finishedWhileAppending)
    #expect(try savedFrames(test).map(\.capturedAt) == [moment(0), moment(3)])
    await frames.stop()
}
