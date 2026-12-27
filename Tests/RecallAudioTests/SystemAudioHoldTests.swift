import Foundation
import RecallCore
import Testing

@testable import RecallAudio

private let callApp = ListedApp(processID: 10, bundleID: "com.example.call")
private let player = ListedApp(processID: 20, bundleID: "com.example.player")
private let callLevel: Float = 0.2
private let playerLevel: Float = 0.5

struct SystemAudioRig {
    let testFolder: URL
    let clock: TestClock
    let survey: FakeSurvey
    let source: FakeSystemAudioSource
    let input: SystemAudioInput
    let windowEvents: FakeWindowEvents
    let timer: TestTimer
    let handler: CollectingHandler
    let recorder: AudioRecorder
    let mic: FakeAudioInput?
    let start: Date

    init(
        withMic: Bool = false,
        silence: AudioSilence = AudioSilence(bundleIDs: ["com.example.player"]),
        outputWatch: (any AudioOutputWatch)? = nil,
        alsoRunning: [ListedApp] = [],
        ledger: AudioHoldLedger = AudioHoldLedger(write: { _ in }),
        keepsSilence: Bool = true,
        speechCheck: (any SpeechCheck)? = nil,
        savedControl: @escaping @Sendable () -> RecordingState = { RecordingState(callMode: true) },
        isAway: @escaping @Sendable () -> Bool = { false },
        refuses: @escaping @Sendable (ContinuousClock.Instant) -> Bool = { _ in false }
    ) throws {
        start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let clock = TestClock(start)
        let survey = FakeSurvey(silence)
        let source = FakeSystemAudioSource(apps: [callApp], heard: { clock.heard(at: $0) })
        let windowEvents = FakeWindowEvents()
        self.windowEvents = windowEvents
        let timer = TestTimer()
        self.timer = timer
        input = SystemAudioInput(
            silencedApps: { await survey.answer() },
            source: source,
            savedControl: savedControl,
            windowEvents: windowEvents,
            runningApps: { source.listed + alsoRunning },
            now: { clock.instant },
            refreshInterval: nil,
            deadline: SurveyDeadline(sleep: { _ in await timer.wait() }),
            outputWatch: outputWatch,
            ledger: ledger
        )
        self.clock = clock
        self.survey = survey
        self.source = source
        handler = CollectingHandler()
        let context = try makeTestContext()
        testFolder = context.dataDirectory
        var inputs: [AudioStream: any AudioInput] = [.system: input]
        var streams: Set<AudioStream> = [.system]
        if withMic {
            let mic = FakeAudioInput(heard: { clock.heard(at: $0) })
            inputs[.mic] = mic
            streams.insert(.mic)
            self.mic = mic
        } else {
            mic = nil
        }
        recorder = AudioRecorder(
            context: context,
            chunkHandler: handler,
            inputs: inputs,
            options: AudioRecorderOptions(streams: streams, keepsSilence: keepsSilence),
            timing: .fast,
            workFolder: context.dataDirectory.appendingPathComponent("work"),
            watchesSleep: false,
            speechCheck: speechCheck,
            isAway: isAway,
            refuses: refuses,
            now: { clock.instant }
        )
    }

    func at(_ seconds: Double) -> Date {
        clock.wall(at: seconds)
    }

    func survey(at seconds: Double) async {
        clock.set(at(seconds))
        await input.refreshFilter()
    }

    func finish() async -> [AudioChunk] {
        survey.stopHanging()
        timer.releaseAll()
        await recorder.stop()
        await recorder.waitForChunkHandler()
        return handler.chunks.filter { $0.stream == .system }
    }
}

private func callState() -> RecordingState {
    RecordingState(callMode: true)
}

private func count(of level: Float, in chunks: [AudioChunk]) -> Int {
    chunks.reduce(0) { total, chunk in
        total + chunk.samples.filter { abs($0 - level) < 0.0001 }.count
    }
}

private let perSecond = AudioChunk.transcriptionSampleRate

@Test func anExcludedAppThatAppearsMidStreamIsNeverSaved() async throws {
    let rig = try SystemAudioRig()
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 3, from: rig.at(0))
    await rig.survey(at: 3)

    rig.source.play(
        [callApp.processID: callLevel, player.processID: playerLevel],
        seconds: 1.5,
        from: rig.at(3)
    )
    rig.source.setApps([callApp, player])
    await rig.survey(at: 4.5)
    rig.source.play(
        [callApp.processID: callLevel, player.processID: playerLevel],
        seconds: 3.5,
        from: rig.at(4.5)
    )
    await rig.survey(at: 8)

    let chunks = await rig.finish()
    let saved = chunks.reduce(0) { $0 + $1.samples.count }
    #expect(count(of: callLevel + playerLevel, in: chunks) == 0)
    #expect(chunks.allSatisfy { $0.samples.allSatisfy { abs($0 - callLevel) < 0.0001 } })
    #expect(count(of: callLevel, in: chunks) == saved)
    #expect(saved == Int(4.5 * Double(perSecond)))
    #expect(rig.source.filters.last == .leavingOut([player.processID]))
}

@Test func allowedSystemAudioWaitsForASurveyThenArrivesWholeAndInOrder() async throws {
    let rig = try SystemAudioRig()
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play(
        [callApp.processID: callLevel],
        seconds: 5,
        from: rig.at(0),
        step: { Float($0) * 0.001 }
    )
    #expect(rig.input.heldSeconds > 4.9)
    #expect(await rig.recorder.isHoldingAudio() == false)

    await rig.survey(at: 2)
    #expect(abs(rig.input.heldSeconds - 3) < 0.01)
    await rig.survey(at: 5)
    #expect(rig.input.heldSeconds == 0)

    let chunks = await rig.finish()
    #expect(chunks.count == 1)
    let samples = chunks.flatMap(\.samples)
    #expect(samples.count == 5 * perSecond)
    #expect(chunks.first?.startedAt == rig.at(0))
    #expect(samples == samples.sorted())
}

@Test func pauseDropsHeldSystemAudio() async throws {
    let rig = try SystemAudioRig()
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 2, from: rig.at(0))
    await rig.recorder.apply(RecordingState(paused: true, callMode: true))
    #expect(rig.input.heldSeconds == 0)

    rig.clock.set(rig.at(3))
    await rig.recorder.apply(callState())
    rig.source.play([callApp.processID: 0.3], seconds: 2, from: rig.at(3))
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(count(of: callLevel, in: chunks) == 0)
    #expect(count(of: 0.3, in: chunks) == 2 * perSecond)
}

@Test func deleteDropsHeldSystemAudio() async throws {
    let rig = try SystemAudioRig()
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 2, from: rig.at(0))
    await rig.recorder.discardBuffered()
    #expect(rig.input.heldSeconds == 0)
    await rig.survey(at: 2)

    let chunks = await rig.finish()
    #expect(chunks.isEmpty)
}

@Test func theMicrophoneDoesNotWaitForTheSurvey() async throws {
    let rig = try SystemAudioRig(withMic: true)
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.mic?.push(TestAudio.syllables(seconds: 3), startingAt: Date())
    rig.source.play([callApp.processID: callLevel], seconds: 3, from: rig.at(0))

    await rig.recorder.stop()
    await rig.recorder.waitForChunkHandler()
    let mic = rig.handler.chunks.filter { $0.stream == .mic }
    #expect(mic.reduce(0) { $0 + $1.samples.count } == 3 * perSecond)
    #expect(rig.handler.chunks.filter { $0.stream == .system }.isEmpty)
}

@Test func heldSystemAudioIsBoundedWhenNoSurveyComes() {
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let heard = ContinuousClock.now
    var held = HeldSystemAudio(keptFrom: heard)
    var trimmed: TimeInterval = 0
    for index in 0..<150 {
        trimmed +=
            held.hold(
                AudioSamples(
                    samples: Array(repeating: 0.2, count: perSecond / 10),
                    startedAt: start.addingTimeInterval(Double(index) / 10),
                    heardAt: heard + .milliseconds(100 * index)
                )
            )[.holdFull] ?? 0
    }
    #expect(held.heldSeconds <= HeldSystemAudio.longestHold / .seconds(1))
    #expect(abs(trimmed - 5) < 0.001)
    let released = held.release(surveyedAt: heard + .seconds(15)).released
    #expect(released.first?.startedAt == start.addingTimeInterval(5))
}

@Test func aStricterFilterIsOnlyANewAppOrSilence() {
    #expect(SystemAudioFilter.leavingOut([1, 2]).leavesOutMore(than: .leavingOut([1])))
    #expect(!SystemAudioFilter.leavingOut([1]).leavesOutMore(than: .leavingOut([1, 2])))
    #expect(SystemAudioFilter.hearingNothing.leavesOutMore(than: .leavingOut([1])))
    #expect(!SystemAudioFilter.leavingOut([1]).leavesOutMore(than: .hearingNothing))
    #expect(!SystemAudioFilter.hearingNothing.leavesOutMore(than: .hearingNothing))
}

@Test func soundThatLeaksThroughWhileHearingNothingIsDroppedNotReleased() async throws {
    let rig = try SystemAudioRig()
    rig.survey.set(AudioSilence(bundleIDs: [], everything: true, reason: "a test"))
    try await rig.recorder.start()
    await rig.recorder.apply(callState())
    #expect(rig.source.filters.last == .hearingNothing)

    rig.source.push(Array(repeating: callLevel, count: 2 * perSecond), startingAt: rig.at(0))
    await rig.survey(at: 2)
    #expect(rig.input.heldSeconds == 0)
    await rig.survey(at: 4)

    let chunks = await rig.finish()
    #expect(count(of: callLevel, in: chunks) == 0)
}

@Test func aWindowThatOpenedInsideTheHoldDropsWhatWasHeardAfterIt() async throws {
    let rig = try SystemAudioRig()
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 1, from: rig.at(0))
    rig.clock.set(rig.at(1))
    rig.windowEvents.fire()
    rig.source.play([callApp.processID: playerLevel], seconds: 1, from: rig.at(1))
    await rig.survey(at: 2)
    #expect(rig.input.heldSeconds == 0)
    rig.source.play([callApp.processID: 0.3], seconds: 2, from: rig.at(2))
    await rig.survey(at: 4)

    let chunks = await rig.finish()
    #expect(count(of: callLevel, in: chunks) == perSecond)
    #expect(count(of: playerLevel, in: chunks) == 0)
    #expect(count(of: 0.3, in: chunks) == 2 * perSecond)
}

@Test func aSurveyThatHangsOrFailsDropsTheHoldAndSaysSo() async throws {
    let rig = try SystemAudioRig()
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 2, from: rig.at(0))
    rig.survey.hang()
    rig.timer.setFiresAtOnce(true)
    await rig.survey(at: 2)
    #expect(rig.input.heldSeconds == 0)
    #expect(rig.input.statusNote() == "silenced: the privacy check did not finish")
    #expect(await rig.recorder.statusLine().contains("the privacy check did not finish"))

    rig.survey.stopHanging()
    try #require(
        await eventually(within: 3) {
            rig.input.lock.withLock { !rig.input.surveyCalls.anyOverdue }
        }
    )
    rig.timer.setFiresAtOnce(false)
    rig.source.setListingFails(true)
    rig.source.play([callApp.processID: callLevel], seconds: 2, from: rig.at(2))
    await rig.survey(at: 4)
    #expect(rig.input.heldSeconds == 0)
    #expect(rig.input.statusNote() == "silenced: the privacy check failed")

    rig.source.setListingFails(false)
    rig.source.play([callApp.processID: 0.3], seconds: 2, from: rig.at(4))
    await rig.survey(at: 6)
    #expect(rig.input.statusNote() == nil)

    let chunks = await rig.finish()
    #expect(count(of: callLevel, in: chunks) == 0)
    #expect(count(of: 0.3, in: chunks) == 2 * perSecond)
}

@Test func onTheSpeechGatedPathAllowedSpeechIsReleasedAfterTheSurvey() async throws {
    let rig = try SystemAudioRig(keepsSilence: false)
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.push(TestAudio.syllables(seconds: 5), startingAt: rig.at(0))
    #expect(rig.input.heldSeconds > 4.9)
    await rig.survey(at: 5)
    #expect(rig.input.heldSeconds == 0)

    let chunks = await rig.finish()
    #expect(!chunks.isEmpty)
    #expect(chunks.first?.startedAt == rig.at(0))
}

@Test func onTheSpeechGatedPathPauseDropsHeldSpeech() async throws {
    let rig = try SystemAudioRig(keepsSilence: false)
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.push(TestAudio.syllables(seconds: 2), startingAt: rig.at(0))
    await rig.recorder.apply(RecordingState(paused: true, callMode: true))
    #expect(rig.input.heldSeconds == 0)
    rig.clock.set(rig.at(3))
    await rig.recorder.apply(callState())
    rig.source.push(TestAudio.syllables(seconds: 2), startingAt: rig.at(3))
    await rig.survey(at: 5)

    let chunks = await rig.finish()
    #expect(!chunks.isEmpty)
    #expect(chunks.allSatisfy { $0.startedAt >= rig.at(3) })
    #expect(chunks.reduce(0) { $0 + $1.samples.count } <= 2 * perSecond)
}

@Test func onTheSpeechGatedPathDeleteDropsHeldSpeech() async throws {
    let rig = try SystemAudioRig(keepsSilence: false)
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.push(TestAudio.syllables(seconds: 2), startingAt: rig.at(0))
    await rig.recorder.discardBuffered()
    #expect(rig.input.heldSeconds == 0)
    await rig.survey(at: 2)

    let chunks = await rig.finish()
    #expect(chunks.isEmpty)
}

private final class AwayFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var away = false

    var value: Bool { lock.withLock { away } }

    func set(_ value: Bool) { lock.withLock { away = value } }
}

@Test func heldSystemAudioReleasedAfterTheSessionLocksIsDropped() async throws {
    let away = AwayFlag()
    let rig = try SystemAudioRig(isAway: { away.value })
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 3, from: rig.at(0))
    #expect(rig.input.heldSeconds > 2.9)
    away.set(true)
    await rig.survey(at: 3)

    let chunks = await rig.finish()
    #expect(chunks.isEmpty)
}

private final class LockTime: @unchecked Sendable {
    private let lock = NSLock()
    private var from: ContinuousClock.Instant?

    func set(_ moment: ContinuousClock.Instant) { lock.withLock { from = moment } }

    func refuses(_ heard: ContinuousClock.Instant) -> Bool {
        lock.withLock { from.map { heard >= $0 } ?? false }
    }
}

@Test func heldSystemAudioIsSplitAtALockTheAppHasNotHandled() async throws {
    let locked = LockTime()
    let rig = try SystemAudioRig(refuses: { locked.refuses($0) })
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.play([callApp.processID: callLevel], seconds: 5, from: rig.at(0))
    #expect(rig.input.heldSeconds > 4.9)
    locked.set(rig.clock.heard(at: rig.at(2.95)))
    await rig.survey(at: 5)
    let savedBeforeTheAppAnswers = await eventually { !rig.handler.chunks.isEmpty }
    #expect(savedBeforeTheAppAnswers)

    let chunks = await rig.finish()
    #expect(chunks.count == 1)
    #expect(count(of: callLevel, in: chunks) == 3 * perSecond)
    #expect(chunks.first?.startedAt == rig.at(0))
    #expect(chunks.first?.startsNewStretch == false)
}

@Test func onTheSpeechGatedPathSpeechThatLeaksWhileHearingNothingIsDropped() async throws {
    let rig = try SystemAudioRig(keepsSilence: false)
    rig.survey.set(AudioSilence(bundleIDs: [], everything: true, reason: "a test"))
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.push(TestAudio.syllables(seconds: 2), startingAt: rig.at(0))
    await rig.survey(at: 2)
    #expect(rig.input.heldSeconds == 0)
    await rig.survey(at: 4)

    let chunks = await rig.finish()
    #expect(chunks.isEmpty)
}

@Test func onTheSpeechGatedPathAWindowInsideTheHoldDropsSpeechHeardAfterIt() async throws {
    let rig = try SystemAudioRig(keepsSilence: false)
    try await rig.recorder.start()
    await rig.recorder.apply(callState())

    rig.source.push(TestAudio.syllables(seconds: 1), startingAt: rig.at(0))
    rig.clock.set(rig.at(1))
    rig.windowEvents.fire()
    rig.source.push(TestAudio.syllables(seconds: 3), startingAt: rig.at(1))
    await rig.survey(at: 4)
    #expect(rig.input.heldSeconds == 0)

    let chunks = await rig.finish()
    #expect(chunks.allSatisfy { $0.startedAt.addingTimeInterval($0.duration) <= rig.at(1.001) })
}
