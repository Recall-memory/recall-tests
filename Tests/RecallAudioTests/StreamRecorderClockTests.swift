import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallAudio

private struct MicRig {
    let context: CaptureContext
    let mic: FakeAudioInput
    let recorder: AudioRecorder

    init(
        timing: RetryTiming = .fast,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) throws {
        context = try makeTestContext()
        mic = FakeAudioInput()
        recorder = AudioRecorder(
            context: context,
            chunkHandler: CollectingHandler(),
            inputs: [.mic: mic],
            options: AudioRecorderOptions(streams: [.mic]),
            timing: timing,
            workFolder: context.dataDirectory.appendingPathComponent("work"),
            watchesSleep: false,
            now: now
        )
    }

    var segments: [AudioSegment] {
        (try? context.database.audioSegments.segments(from: .distantPast, to: .distantFuture))
            ?? []
    }
}

private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now
    private let step: Duration

    init(step: Duration) {
        self.step = step
    }

    var now: ContinuousClock.Instant {
        lock.withLock {
            current += step
            return current
        }
    }
}

final class RetryWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var delays: [TimeInterval] = []
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func wait(_ delay: TimeInterval) async {
        let ready = lock.withLock {
            delays.append(delay)
            let count = delays.count
            defer { watchers.removeAll { $0.count <= count } }
            return watchers.filter { $0.count <= count }.map(\.continuation)
        }
        ready.forEach { $0.resume() }
    }

    func requested(_ count: Int) async -> [TimeInterval] {
        await withCheckedContinuation { continuation in
            let done = lock.withLock {
                if delays.count >= count { return true }
                watchers.append((count, continuation))
                return false
            }
            if done { continuation.resume() }
        }
        return lock.withLock { delays }
    }
}

private func retryDelays(steadyTimeBetweenReads step: Duration) async throws -> [TimeInterval] {
    let clock = SteppingClock(step: step)
    let waits = RetryWaits()
    var timing = RetryTiming(afterInterruption: 1, afterFailure: 5, longest: 60)
    timing.quickRestarts = 0
    timing.wait = { await waits.wait($0) }
    let rig = try MicRig(timing: timing, now: { clock.now })
    try await rig.recorder.start()
    rig.mic.interrupt()
    _ = await waits.requested(1)
    await rig.mic.started(times: 2)

    rig.mic.pushInOnePiece(TestAudio.syllables(seconds: 1), startingAt: Date())
    rig.mic.interrupt()
    let delays = await waits.requested(2)
    await rig.recorder.stop()
    return delays
}

@Test func aWallClockSetBackAfterADeleteDoesNotDiscardNewAudio() async throws {
    let rig = try MicRig()
    try await rig.recorder.start()
    rig.mic.push(TestAudio.syllables(seconds: 3), startingAt: Date() - 3)
    await rig.recorder.discardBuffered()

    rig.mic.push(
        TestAudio.syllables(seconds: 4),
        startingAt: Date().addingTimeInterval(-3_600),
        heardAt: .now
    )
    await rig.recorder.stop()

    let segment = try #require(rig.segments.first)
    #expect(rig.segments.count == 1)
    #expect(abs(segment.endedAt.timeIntervalSince(segment.startedAt) - 4) < 0.1)
}

@Test func audioHeardBeforeADeleteIsDroppedEvenIfItsWallTimeIsLater() async throws {
    let rig = try MicRig()
    try await rig.recorder.start()
    let heardBefore = ContinuousClock.now - .seconds(5)
    await rig.recorder.discardBuffered()

    rig.mic.push(
        TestAudio.syllables(seconds: 4),
        startingAt: Date().addingTimeInterval(3_600),
        heardAt: heardBefore
    )
    await rig.recorder.stop()

    #expect(rig.segments.isEmpty)
}

@Test func failuresAreForgottenAfterThirtySecondsOfSteadyRecording() async throws {
    let delays = try await retryDelays(steadyTimeBetweenReads: .seconds(31))
    #expect(delays == [1, 1])
}

@Test func failuresAreKeptWithinThirtySecondsOfSteadyRecording() async throws {
    let delays = try await retryDelays(steadyTimeBetweenReads: .seconds(14))
    #expect(delays == [1, 10])
}
