import CoreGraphics
import CoreVideo
import Foundation
import RecallCore
import RecallStorage
import Testing
import os

@testable import RecallAudio
@testable import RecallKit
@testable import RecallScreen

private final class LateMicrophone: AudioInput, @unchecked Sendable {
    private let lock = NSLock()
    private var onSamples: (@Sendable (AudioSamples) -> Void)?

    func permission() -> AudioPermission { .granted }

    func start(
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        lock.withLock { self.onSamples = onSamples }
    }

    func stop() async { lock.withLock { onSamples = nil } }

    func play(seconds: Double, from start: Date, quietFor quiet: Int = 0) {
        let samples = (0..<Int(seconds * 16_000)).map {
            $0 < quiet * 16_000 ? 0 : Float(sin(Double($0) * 0.2) * 0.3)
        }
        let heard = ContinuousClock.now + .seconds(start.timeIntervalSinceNow)
        lock.withLock { onSamples }?(
            AudioSamples(samples: samples, startedAt: start, heardAt: heard)
        )
    }
}

private actor LateScreen: FrameSource {
    private var onFrame: (@Sendable (ScreenFrame) -> Void)?

    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        self.onFrame = onFrame
    }

    private var holdsStop = false
    private var heldStop: CheckedContinuation<Void, Never>?

    var isStopping: Bool { heldStop != nil }

    func holdStop() { holdsStop = true }

    func endStop() {
        holdsStop = false
        heldStop?.resume()
        heldStop = nil
    }

    func stop() async {
        if holdsStop { await withCheckedContinuation { heldStop = $0 } }
        onFrame = nil
    }

    func show(_ shade: CGFloat, at moment: Date) throws {
        let buffer = try #require(
            PixelBuffers.make(width: 64, height: 64) { context in
                context.setFillColor(CGColor(gray: shade, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }
        )
        onFrame?(ScreenFrame(pixelBuffer: buffer, capturedAt: moment, displayID: 1))
    }
}

private final class PlainEncoder: VideoSegmentEncoder, @unchecked Sendable {
    let width: Int
    let height: Int

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    func append(_ pixelBuffer: CVPixelBuffer, at offset: TimeInterval) async throws -> Bool { true }
    func finish(at offset: TimeInterval) async throws -> Data { Data("movie".utf8) }
    func cancel() {}
}

private struct NoWords: AudioChunkHandler {
    func handle(_ chunk: AudioChunk) async throws {}
}

@MainActor
private final class MainQueueNotices: SystemStateSource {
    private var deliver: ((SystemEvent, SleepAcknowledgement?) -> Void)?
    private let locked: OSAllocatedUnfairLock<Bool>

    init(locked: OSAllocatedUnfairLock<Bool>) { self.locked = locked }

    func start(deliver: @escaping @MainActor (SystemEvent, SleepAcknowledgement?) -> Void) {
        self.deliver = deliver
    }

    func stop() { deliver = nil }

    func probe() -> SessionProbe {
        SessionProbe(screenLocked: locked.withLock { $0 }, onConsole: true, displayAsleep: false)
    }

    nonisolated func arrive(_ event: SystemEvent, at early: EarlyStop) {
        switch event {
        case .lock: locked.withLock { $0 = true }
        case .unlock: locked.withLock { $0 = false }
        case .sleep: early.sleepBegan()
        case .wake: early.sleepEnded()
        default: break
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver?(event, nil) } }
    }
}

private final class HeldMain: Sendable {
    private let entered = Signal()
    private let ending = DispatchSemaphore(value: 0)

    func hold() async {
        let (entered, ending) = (entered, ending)
        DispatchQueue.main.async {
            entered.send()
            ending.wait()
        }
        await entered.next()
    }

    func end() { ending.signal() }
}

private struct Earlier: Equatable {
    var sound: Bool
    var pictures: Int
    var texts: Int
}

private struct Saved {
    var sound: TimeInterval
    var pictures: Int
    var texts: Int
    var earlier: Earlier
}

private enum Trouble { case none, hang, hangUntilBack, slowStop, quit }

private func saved(_ trouble: Trouble, _ event: SystemEvent) async throws -> Saved {
    let hangs = trouble == .hang || trouble == .hangUntilBack
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-late-lock-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = DatabaseKey.random()
    let context = CaptureContext(
        config: RecallConfig(dataDirectory: folder),
        hardware: .heavy,
        database: try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()),
        mediaFiles: LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    )
    let isLocked = OSAllocatedUnfairLock(initialState: false)
    let early = EarlyStop { isLocked.withLock { $0 } }
    let gate = AwayGate(early: early)
    let (mic, screen, notices, main) = (
        LateMicrophone(), LateScreen(), await MainQueueNotices(locked: isLocked), HeldMain()
    )
    let sound = AudioRecorder(
        context: context,
        chunkHandler: NoWords(),
        inputs: [.mic: mic],
        options: AudioRecorderOptions(streams: [.mic]),
        workFolder: folder.appendingPathComponent("work"),
        watchesSleep: false,
        isAway: gate.audioCheck,
        refuses: { early.refuses($0) }
    )
    let pictures = FrameRecorder(
        context: context,
        source: screen,
        frontWindow: NoFrontWindowCheck(),
        segmentDuration: 300,
        now: { Date() },
        makeEncoder: { PlainEncoder(width: $0, height: $1) },
        displaysAwake: { true },
        isAway: { gate.isAway || early.isClosed }
    )
    let locked = Date()
    let (pipeline, store) = try makePipeline([
        makeSnapshot("meadow", title: "Before", at: locked.timeIntervalSince1970 - 3),
        makeSnapshot("harbour", title: "After", at: locked.timeIntervalSince1970 + 3),
    ])
    let text = ScreenTextSource(
        pipeline: pipeline,
        interval: 3600,
        isTrusted: { true },
        isAway: { gate.isAway || early.isClosed }
    )
    let coordinator = try await MainActor.run {
        let control = RecordingControl(dataDirectory: folder.appendingPathComponent("control"))
        try control.write(RecordingState())
        let coordinator = LifecycleCoordinator(
            gate: gate,
            control: control,
            lockCheckStore: MemoryLockCheckStore(),
            builds: FakeBuild()
        )
        coordinator.sources = LiveSources(
            sources: [
                AwayAwareSource(wrapping: text, gate: gate),
                AwayAwareSource(wrapping: sound, gate: gate),
                AwayAwareSource(wrapping: pictures, gate: gate),
            ],
            stopWait: { _ in throw CancellationError() }
        )
        coordinator.attach(notices)
        coordinator.startSources()
        return coordinator
    }
    await coordinator.idle()
    try await waitFor { await text.statusLine().hasPrefix("recording") }
    mic.play(seconds: 5, from: locked.addingTimeInterval(-5), quietFor: 1)
    try await screen.show(0.1, at: locked.addingTimeInterval(-4))
    try await waitFor { await sound.isHoldingAudio() }
    try await waitFor { await pictures.frameCounts().seen == 1 }

    defer { if hangs { main.end() } }
    if hangs { await main.hold() }
    if trouble == .slowStop || trouble == .quit { await screen.holdStop() }
    if trouble == .quit {
        await MainActor.run {
            coordinator.detach()
            coordinator.stopSources()
        }
        try await waitFor { await screen.isStopping }
    }
    notices.arrive(event, at: early)
    if hangs || trouble == .quit { try await waitFor { early.refuses(.now) } }
    if trouble == .none {
        try await waitFor { gate.audioEpoch == nil }
        await coordinator.idle()
    }
    if trouble == .slowStop {
        try await waitFor { gate.audioEpoch == nil }
        try await waitFor { await screen.isStopping }
    }
    if trouble == .hangUntilBack {
        notices.arrive(event == .lock ? .unlock : .wake, at: early)
        try await waitFor { !early.refuses(.now) }
    }
    let after = Date()
    for step in 0..<100 {
        mic.play(seconds: 0.1, from: after.addingTimeInterval(Double(step) / 10))
    }
    try await screen.show(0.9, at: locked.addingTimeInterval(2))
    if hangs { try await waitFor { await pictures.frameCounts().seen == 2 } }
    if await text.statusLine() != "stopped" { _ = await text.tick() }
    if trouble == .hang {
        try await waitFor {
            try context.database.audioSegments.segments(
                from: .distantPast,
                to: .distantFuture
            ).count == 1
        }
    }
    if hangs {
        main.end()
        if trouble == .hang { try await waitFor { gate.audioEpoch == nil } }
        await MainActor.run {}
        await coordinator.idle()
    }
    if trouble == .slowStop || trouble == .quit {
        await screen.endStop()
        await coordinator.idle()
    }
    await MainActor.run { coordinator.stopSources() }
    await coordinator.idle()

    let clips = try context.database.audioSegments.segments(
        from: .distantPast,
        to: .distantFuture
    )
    return Saved(
        sound: clips.map { $0.endedAt.timeIntervalSince(locked) }.max() ?? 0,
        pictures: try context.database.video.frames(from: locked, to: .distantFuture).count,
        texts: try store.search("harbour").count,
        earlier: Earlier(
            sound: clips.contains { $0.startedAt < locked.addingTimeInterval(-3.5) }
                && clips.contains { $0.endedAt > locked.addingTimeInterval(-0.5) },
            pictures: try context.database.video.frames(from: .distantPast, to: locked).count,
            texts: try store.search("meadow").count
        )
    )
}

@Suite(.serialized)
struct LateLockTests {
    @Test(arguments: [SystemEvent.lock, .sleep])
    func nothingFromAfterIsSavedWhenTheAppAnswers(_ event: SystemEvent) async throws {
        try await expectNothing(.none, event)
    }

    @Test(arguments: [SystemEvent.lock, .sleep])
    func nothingFromAfterIsSavedWhenTheAppHangs(_ event: SystemEvent) async throws {
        try await expectNothing(.hang, event)
    }

    @Test(arguments: [SystemEvent.lock, .sleep])
    func nothingFromAfterIsSavedWhenVideoStopsSlowly(_ event: SystemEvent) async throws {
        try await expectNothing(.slowStop, event)
    }

    @Test(arguments: [SystemEvent.lock, .sleep])
    func recordingGoesOnWhenTheMacIsBackWhileTheAppHangs(_ event: SystemEvent) async throws {
        let saved = try await saved(.hangUntilBack, event)
        #expect(saved.sound > 9)
        #expect(saved.pictures == 1)
        #expect(saved.texts == 1)
        #expect(saved.earlier == Earlier(sound: true, pictures: 1, texts: 1))
    }

    @Test func nothingFromAfterALockIsSavedWhileRecallQuits() async throws {
        try await expectNothing(.quit, .lock)
    }

    private func expectNothing(_ trouble: Trouble, _ event: SystemEvent) async throws {
        let saved = try await saved(trouble, event)
        #expect(saved.sound < 0.5)
        #expect(saved.pictures == 0)
        #expect(saved.texts == 0)
        #expect(saved.earlier == Earlier(sound: true, pictures: 1, texts: 1))
    }
}
