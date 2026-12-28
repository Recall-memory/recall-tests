import Foundation
import RecallCore
import Testing

@testable import RecallAudio

private final class AwaySwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var away = false

    var isAway: Bool { lock.withLock { away } }

    func set(_ value: Bool) {
        lock.withLock { away = value }
    }
}

private enum Run {
    case audio(seconds: Double)
    case awayOnly
    case silent

    static let steady = Run.audio(seconds: 3)
    static let blip = Run.audio(seconds: 0.1)
}

private func restartWaits(stream: AudioStream = .mic, failingStarts: Int = 0, runs: [Run])
    async throws -> [TimeInterval]
{
    let waits = RetryWaits()
    let away = AwaySwitch()
    var timing = RetryTiming(afterInterruption: 1, afterFailure: 5, longest: 60, steadyAudio: 3)
    timing.wait = { await waits.wait($0) }
    let frozen = ContinuousClock.now
    let context = try makeTestContext()
    defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
    let input = FakeAudioInput(failingStarts: failingStarts)
    let recorder = AudioRecorder(
        context: context,
        chunkHandler: CollectingHandler(),
        inputs: [stream: input],
        options: AudioRecorderOptions(streams: [stream]),
        timing: timing,
        workFolder: context.dataDirectory.appendingPathComponent("work"),
        watchesSleep: false,
        isAway: { away.isAway },
        now: { frozen }
    )
    if stream == .system { await recorder.apply(RecordingState(callMode: true)) }
    try await recorder.start()
    for (index, run) in runs.enumerated() {
        let attempt = failingStarts + index + 1
        await input.started(times: attempt)
        switch run {
        case .audio(let seconds):
            input.push(TestAudio.syllables(seconds: seconds), startingAt: Date())
        case .awayOnly:
            away.set(true)
            input.push(TestAudio.syllables(seconds: 5), startingAt: Date())
            away.set(false)
        case .silent:
            break
        }
        input.interrupt()
        _ = await waits.requested(attempt)
    }
    await input.started(times: failingStarts + runs.count + 1)
    let delays = await waits.requested(failingStarts + runs.count)
    #expect(
        await eventually(within: 5) {
            await recorder.statusLine().hasPrefix("\(stream.rawValue) recording")
        }
    )
    await recorder.stop()
    return delays
}

@Suite(.timeLimit(.minutes(1))) struct MicRestartWaitTests {
    @Test func deviceChangesAfterSteadyAudioRestartAfterTheShortWait() async throws {
        let waits = try await restartWaits(runs: Array(repeating: .steady, count: 5))
        #expect(waits == [1, 1, 1, 1, 1])
    }

    @Test func systemAudioKeepsBackingOffEvenWhenSamplesArrive() async throws {
        let waits = try await restartWaits(
            stream: .system,
            runs: Array(repeating: .audio(seconds: 5), count: 5)
        )
        #expect(waits == [1, 10, 20, 40, 60])
    }

    @Test func twoMoreChangesRightAfterADeviceChangeRestartAfterTheShortWait() async throws {
        let waits = try await restartWaits(runs: [.steady, .audio(seconds: 0.5), .silent])
        #expect(waits == [1, 1, 1])
    }

    @Test func aFlappingDeviceThatDeliversOneShortBatchBacksOffAfterThreeShortWaits() async throws {
        let waits = try await restartWaits(runs: Array(repeating: .blip, count: 6))
        #expect(waits == [1, 1, 1, 10, 20, 40])
    }

    @Test func audioJustUnderTheSteadyMinimumKeepsBackingOff() async throws {
        let waits = try await restartWaits(runs: Array(repeating: .audio(seconds: 2.9), count: 5))
        #expect(waits == [1, 1, 1, 10, 20])
    }

    @Test func runsThatOnlyDeliverAwayGapsKeepBackingOff() async throws {
        let waits = try await restartWaits(runs: Array(repeating: .awayOnly, count: 5))
        #expect(waits == [1, 1, 1, 10, 20])
    }

    @Test func deviceChangesBeforeAnyAudioDoubleTheWaitAfterThreeShortOnes() async throws {
        let waits = try await restartWaits(runs: Array(repeating: .silent, count: 7))
        #expect(waits == [1, 1, 1, 10, 20, 40, 60])
    }

    @Test func failedStartsKeepDoublingUntilSteadyAudioArrives() async throws {
        let waits = try await restartWaits(failingStarts: 3, runs: [.steady])
        #expect(waits == [5, 10, 20, 1])
    }

    @Test func failedStartsThenABlipKeepDoubling() async throws {
        let waits = try await restartWaits(failingStarts: 3, runs: [.blip])
        #expect(waits == [5, 10, 20, 40])
    }

    @Test func aChangeRightAfterAFailedStartKeepsTheLongWait() async throws {
        let waits = try await restartWaits(failingStarts: 1, runs: [.blip, .blip])
        #expect(waits == [5, 10, 20])
    }

    @Test func blipsBackOffAndTheNextSteadyRunResetsTheWait() async throws {
        let waits = try await restartWaits(runs: [.steady, .blip, .blip, .blip, .steady, .blip])
        #expect(waits == [1, 1, 1, 10, 1, 1])
    }
}
