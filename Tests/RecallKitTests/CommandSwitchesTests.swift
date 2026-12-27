import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing
import os

@testable import RecallAudio
@testable import RecallKit

private final class HandMicrophone: AudioInput, @unchecked Sendable {
    private let deliver = OSAllocatedUnfairLock<(@Sendable (AudioSamples) -> Void)?>(
        initialState: nil
    )
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var starts: Int { count.withLock { $0 } }

    func permission() -> AudioPermission { .granted }

    func start(
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        deliver.withLock { $0 = onSamples }
        count.withLock { $0 += 1 }
    }

    func stop() async { deliver.withLock { $0 = nil } }

    func hear(_ level: Float, seconds: Double = 2) {
        let loud = Array(repeating: level, count: Int(seconds * 16_000))
        let piece = AudioSamples(
            samples: Array(repeating: 0, count: 480) + loud,
            startedAt: Date(),
            heardAt: .now
        )
        deliver.withLock { $0 }?(piece)
    }
}

private final class HeardLevels: AudioChunkHandler, Sendable {
    private let all = OSAllocatedUnfairLock(initialState: Set<Float>())
    var levels: Set<Float> { all.withLock { $0 } }
    func handle(_ chunk: AudioChunk) async throws {
        all.withLock { $0.formUnion(chunk.samples) }
    }
}

private struct TooManyLooks: Error {}

private final class Rig: Sendable {
    let context: CaptureContext
    let control: RecordingControl
    let switches: CommandSwitches
    let microphone = HandMicrophone()
    let system = HandMicrophone()
    let heard = HeardLevels()
    let recorder: AudioRecorder
    private let session: OSAllocatedUnfairLock<SessionProbe>
    private let looks = OSAllocatedUnfairLock(initialState: 0)

    init(streams: Set<AudioStream> = [.mic], folder existing: URL? = nil) throws {
        let folder =
            existing
            ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-command-switches-\(UUID().uuidString)")
        let key = Data(repeating: 7, count: DatabaseKey.byteCount)
        context = CaptureContext(
            config: RecallConfig(dataDirectory: folder),
            hardware: .heavy,
            database: try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore(key: key)),
            mediaFiles: LazyMediaFiles {
                try EncryptedFileStore(
                    dataDirectory: folder,
                    key: key,
                    playbackFolder: folder.appendingPathComponent("playback")
                )
            }
        )
        control = RecordingControl(dataDirectory: folder)
        let session = OSAllocatedUnfairLock(initialState: SessionProbe.unlocked)
        self.session = session
        let switches = CommandSwitches(
            control: control,
            session: { session.withLock { $0 } },
            display: { session.withLock { $0 } }
        )
        self.switches = switches
        recorder = AudioRecorder(
            context: context,
            chunkHandler: heard,
            inputs: [.mic: microphone, .system: system],
            options: AudioRecorderOptions(streams: streams),
            workFolder: folder.appendingPathComponent("work"),
            watchesSleep: false,
            isAway: { switches.soundAway || switches.soundPaused },
            isMicrophoneOff: { switches.microphoneOff },
            savedControl: { switches.soundState(callMode: streams.contains(.system)) }
        )
    }

    func lockScreen() { session.withLock { $0.screenLocked = true } }

    func unlockScreen() { session.withLock { $0.screenLocked = false } }

    func turnDisplay(asleep: Bool) { session.withLock { $0.displayAsleep = asleep } }

    func noteThatTheAppRan() throws {
        try Data("{}".utf8).write(to: AppStatusFile.url(in: context.dataDirectory))
    }

    func remove() { try? FileManager.default.removeItem(at: context.dataDirectory) }

    func record(
        _ streams: Set<AudioStream> = [.mic],
        during change: @escaping @Sendable () async throws -> Void
    ) async throws -> (stop: CommandSwitches.Stop?, status: String?) {
        try await switches.record(
            with: recorder,
            streams: streams,
            for: .seconds(3600),
            wait: { _ in
                let look = self.looks.withLock { looks in
                    looks += 1
                    return looks
                }
                if look == 1 { try await change() }
                if look > 3 { throw TooManyLooks() }
            }
        )
    }

    func recordToTheEnd(
        during change: @escaping @Sendable () async throws -> Void
    ) async throws -> (stop: CommandSwitches.Stop?, status: String?) {
        let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        return try await switches.record(
            with: recorder,
            streams: [.mic],
            for: .seconds(60),
            now: { time.withLock { $0 } },
            wait: { _ in
                try await change()
                time.withLock { $0 += .seconds(60) }
            }
        )
    }

    func hearSpeech(_ level: Float) async throws {
        microphone.hear(level)
        try await waitFor { await self.recorder.isHoldingAudio() }
        #expect(await recorder.isHoldingAudio())
    }
}

@Suite(.timeLimit(.minutes(4))) struct CommandSwitchesTests {
    @Test func aRunningRecordingEndsAtPauseAndDropsWhatItHeld() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())

        let result = try await rig.record {
            try await rig.hearSpeech(0.7)
            try rig.control.write(RecordingState(paused: true))
            rig.microphone.hear(0.5)
        }

        #expect(result.stop == .paused)
        #expect(result.status != nil)
        #expect(rig.heard.levels.isDisjoint(with: [0.5, 0.7]))
    }

    @Test func aPauseThatEndedBeforeTheNextLookStillEndsTheRecording() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())

        let result = try await rig.record {
            try await rig.hearSpeech(0.7)
            try rig.control.write(RecordingState(paused: true))
            rig.microphone.hear(0.5)
            try rig.control.write(RecordingState())
            rig.microphone.hear(0.3)
        }

        #expect(result.stop == .paused)
        #expect(rig.heard.levels.isDisjoint(with: [0.3, 0.5, 0.7]))
    }

    @Test func aRunningRecordingEndsAtTheLockAndKeepsWhatCameBefore() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())

        let result = try await rig.record {
            try await rig.hearSpeech(0.7)
            rig.lockScreen()
            rig.microphone.hear(0.5)
        }

        #expect(result.stop == .locked)
        #expect(rig.heard.levels.contains(0.7))
        #expect(!rig.heard.levels.contains(0.5))
    }

    @Test func aLockThatEndedBeforeTheNextLookStillEndsTheRecording() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())

        let result = try await rig.record {
            rig.lockScreen()
            rig.microphone.hear(0.5)
            rig.unlockScreen()
            rig.microphone.hear(0.3)
        }

        #expect(result.stop == .locked)
        #expect(rig.heard.levels.isDisjoint(with: [0.3, 0.5]))
    }

    @Test func aPausedOrLockedRecallNeverOpensTheMicrophone() async throws {
        for paused in [true, false] {
            let rig = try Rig()
            defer { rig.remove() }
            try rig.control.write(RecordingState(paused: paused))
            if !paused { rig.lockScreen() }

            let result = try await rig.record {}

            #expect(result.stop == (paused ? .paused : .locked))
            #expect(result.status == nil)
            #expect(rig.microphone.starts == 0)
        }
    }

    @Test func aMicrophoneSwitchedOffEndsAMicrophoneRecording() async throws {
        var off = RecordingState()
        off.microphoneEnabled = false
        let choice = off
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())

        let result = try await rig.record {
            try rig.control.write(choice)
            rig.microphone.hear(0.5)
        }

        #expect(result.stop == .microphoneOff)
        #expect(!rig.heard.levels.contains(0.5))
    }

    @Test func aMicrophoneSwitchedOffStaysClosedWhileSystemSoundIsRecorded() async throws {
        var off = RecordingState()
        off.microphoneEnabled = false
        let rig = try Rig(streams: [.mic, .system])
        defer { rig.remove() }
        try rig.control.write(off)

        let result = try await rig.record([.mic, .system]) { rig.lockScreen() }

        #expect(result.stop == .locked)
        #expect(rig.microphone.starts == 0)
        #expect(rig.system.starts == 1)
    }

    @Test(arguments: ["nothing", "resumed", "call mode"])
    func aFolderTheAppNeverUsedStillRecords(choice: String) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        switch choice {
        case "resumed":
            try rig.control.update { $0.paused = true }
            #expect(rig.switches.screenStop == .paused)
            try rig.control.update { $0.paused = false }
        case "call mode":
            try rig.control.update { $0.callMode = true }
        default:
            break
        }
        let next = try Rig(folder: rig.context.dataDirectory)

        let result = try await next.recordToTheEnd { try await next.hearSpeech(0.7) }

        #expect(result.stop == nil)
        #expect(next.heard.levels.contains(0.7))
    }

    @Test func aFolderTheAppUsedWithoutSavedSwitchesCountsAsPaused() throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.noteThatTheAppRan()
        #expect(rig.switches.screenStop == .paused)
        let status = AppStatusFile.url(in: rig.context.dataDirectory)
        try FileManager.default.removeItem(at: status)
        #expect(rig.switches.screenStop == .paused)
        try rig.noteThatTheAppRan()
        try rig.control.update { $0.paused = false }
        #expect(rig.switches.screenStop == nil)
        #expect(rig.switches.microphoneOff)
    }

    @Test func switchesThatVanishDuringACommandCountAsPaused() throws {
        for appRan in [false, true] {
            let rig = try Rig()
            defer { rig.remove() }
            if appRan { try rig.noteThatTheAppRan() }
            try rig.control.write(RecordingState())
            #expect(rig.switches.screenStop == nil)
            try FileManager.default.removeItem(at: rig.control.fileURL)
            #expect(rig.switches.screenStop == .paused)
            if appRan {
                let status = AppStatusFile.url(in: rig.context.dataDirectory)
                try FileManager.default.removeItem(at: status)
            }
            #expect(rig.switches.screenStop == .paused)
        }
    }

    @Test func aTimedPauseHoldsUntilItsEnd() throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState(paused: true, pausedUntil: .distantFuture))
        #expect(rig.switches.screenStop == .paused)
        try rig.control.write(RecordingState(paused: true, pausedUntil: .distantPast))
        #expect(rig.switches.screenStop == nil)
    }

    @Test func aPauseTheAppCouldNotSaveCounts() throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())
        let signal = UnsavedPauseSignal(dataDirectory: rig.context.dataDirectory)
        signal.isOn = true
        defer { signal.isOn = false }
        #expect(rig.switches.screenStop == .paused)
        #expect(rig.switches.soundState(callMode: true).paused)
    }

    @Test func switchesThatCannotBeReadCountAsPaused() throws {
        let rig = try Rig()
        defer { rig.remove() }
        try Data("{".utf8).write(to: rig.control.fileURL)
        #expect(rig.switches.screenStop == .paused)
        #expect(rig.switches.microphoneOff)
    }

    @Test func aDeleteDuringTheRecordingDropsTheOpenSound() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.control.write(RecordingState())

        let result = try await rig.record {
            try await rig.hearSpeech(0.7)
            try rig.control.write(RecordingState(discardBuffersRequestedAt: Date()))
            rig.lockScreen()
        }

        #expect(result.stop == .locked)
        #expect(!rig.heard.levels.contains(0.7))
    }

    @Test func screensAreNotSavedWhilePausedLockedOrAsleep() throws {
        let rig = try Rig()
        defer { rig.remove() }
        let pipeline = CapturePipeline(
            provider: FakeSnapshotProvider([
                makeSnapshot("before the pause", title: "One"),
                makeSnapshot("after the pause", title: "Two"),
                makeSnapshot("after the lock", title: "Three"),
            ]),
            store: rig.context.database.moments,
            exclusions: .defaults
        )
        let settings = CommandSettings(
            directory: rig.context.dataDirectory,
            list: rig.context.exclusions
        )
        pipeline.follow(rig.switches, settings: settings)
        try rig.control.write(RecordingState())

        #expect(try saves(pipeline.captureOnce(with: settings)))
        try rig.control.write(RecordingState(paused: true))
        #expect(try pipeline.captureOnce(with: settings) == .nothingOnScreen)
        try rig.control.write(RecordingState())
        #expect(try saves(pipeline.captureOnce(with: settings)))
        rig.lockScreen()
        #expect(try pipeline.captureOnce(with: settings) == .nothingOnScreen)
        rig.unlockScreen()
        rig.turnDisplay(asleep: true)
        #expect(rig.switches.screenStop == .displayAsleep)
        #expect(rig.switches.audioEpoch != nil)
        #expect(try pipeline.captureOnce(with: settings) == .nothingOnScreen)
        rig.turnDisplay(asleep: false)
        #expect(try saves(pipeline.captureOnce(with: settings)))
    }

    private func saves(_ outcome: CaptureOutcome) -> Bool {
        if case .saved = outcome { true } else { false }
    }
}
