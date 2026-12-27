import Foundation
import RecallCore
import Testing
import os

@testable import RecallAudio
@testable import RecallStorage

enum SpeechModelState: Sendable {
    case ready, missing, unreachable, downloading, listening, failing
}

private actor Model: TranscriptionEngine {
    nonisolated let tier = HardwareTier.light
    private var state: SpeechModelState
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var tries = 0

    init(_ state: SpeechModelState) { self.state = state }

    var isHoldingAClip: Bool { !waiting.isEmpty }

    func change(to state: SpeechModelState) { self.state = state }

    func load() {
        state = .ready
        let all = waiting
        waiting = []
        all.forEach { $0.resume() }
    }

    func prepare() async throws {
        tries += 1
        switch state {
        case .ready, .listening, .failing: return
        case .missing: throw TranscriptionError.modelUnavailable(model: "test", reason: "offline")
        case .unreachable:
            throw TranscriptionError.modelUnreachable(model: "test", reason: "offline")
        case .downloading: await withCheckedContinuation { waiting.append($0) }
        }
    }

    func transcribe(samples: [Float]) async throws -> [TranscriptSegment] {
        if state == .failing {
            throw TranscriptionError.modelUnavailable(model: "test", reason: "failed")
        }
        if state == .listening { await withCheckedContinuation { waiting.append($0) } }
        let seconds = Double(samples.count) / TestAudio.rate
        return [
            TranscriptSegment(start: 0, end: seconds, text: "\(Int(seconds.rounded())) seconds")
        ]
    }
}

private struct Rig {
    let context: CaptureContext
    let writer: RecallDatabase
    let model: Model
    let pipeline: TranscriptionPipeline
    let recorder: AudioRecorder
    let saver: AudioSegmentSaver
    let mic = FakeAudioInput()
    let clockJump = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    let recent: RecentClips
    let now = Date()

    init(_ state: SpeechModelState) throws {
        let base = try makeTestContext()
        let url = base.dataDirectory.appendingPathComponent("minute.db")
        let keys = InMemoryKeyStore()
        let database = try RecallDatabase(databaseURL: url, keyStore: keys)
        writer = try RecallDatabase(databaseURL: url, keyStore: keys)
        context = CaptureContext(
            config: base.config,
            hardware: base.hardware,
            database: database,
            mediaFiles: base.mediaFiles
        )
        model = Model(state)
        let work = base.dataDirectory.appendingPathComponent("work")
        saver = AudioSegmentSaver(
            database: writer,
            mediaFiles: base.mediaFiles,
            workFolder: work
        )
        pipeline = TranscriptionPipeline(
            engine: model,
            makeDiarizer: { _ in nil },
            database: database,
            storedAudio: EncryptedAudioReader(mediaFiles: base.mediaFiles),
            modelRetry: .milliseconds(20)
        )
        let steady = ContinuousClock.now
        recent = RecentClips(
            wallClock: { [now, clockJump] in now + clockJump.withLock { $0 } },
            steadyClock: { steady }
        )
        recorder = AudioRecorder(
            context: context,
            chunkHandler: pipeline,
            inputs: [.mic: mic, .system: FakeAudioInput()],
            options: AudioRecorderOptions(),
            timing: .fast,
            workFolder: work,
            watchesSleep: false,
            recentClips: recent
        )
    }

    @discardableResult
    func say(at second: Double, for seconds: Double, stream: AudioStream = .mic) throws
        -> AudioSegment
    {
        let clip = try saver.save(
            AudioChunk(
                stream: stream,
                startedAt: now + second,
                samples: TestAudio.tone(seconds: seconds, level: 0.3)
            )
        )
        try setWritten(clip.file, at: clip.endedAt)
        return clip
    }

    func setWritten(_ file: String, at date: Date) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: date],
            ofItemAtPath: context.dataDirectory.appendingPathComponent(file).path
        )
    }

    @discardableResult
    func hear(at second: Double, for seconds: Double, stream: AudioStream = .mic) throws
        -> AudioSegment
    {
        let clip = try say(at: second, for: seconds, stream: stream)
        recent.add(clip)
        return clip
    }

    func start() async throws {
        try await recorder.start()
        try #require(await eventually(within: 300) { !recent.missesClipsFromBefore })
    }

    func lostSound() -> OSAllocatedUnfairLock<[ClosedRange<Date>]> {
        let lost = OSAllocatedUnfairLock<[ClosedRange<Date>]>(initialState: [])
        recorder.onLostSound { range in lost.withLock { $0.append(range) } }
        return lost
    }

    func resume() async { await recorder.apply(RecordingState()) }

    func afterARestart() -> (model: Model, pipeline: TranscriptionPipeline) {
        let model = Model(.ready)
        return (
            model,
            TranscriptionPipeline(
                engine: model,
                makeDiarizer: { _ in nil },
                database: writer,
                storedAudio: EncryptedAudioReader(mediaFiles: context.mediaFiles)
            )
        )
    }

    func pause() async { await recorder.apply(RecordingState(paused: true)) }

    func clips() throws -> [AudioSegment] {
        try writer.audioSegments.segments(from: .distantPast, to: .distantFuture)
    }

    func starts() throws -> [Double] {
        try clips().map { $0.startedAt.timeIntervalSince(now).rounded() }.sorted()
    }

    func texts() throws -> [String] {
        try writer.transcripts.segments(from: .distantPast, to: .distantFuture)
            .sorted { $0.startedAt < $1.startedAt }.map(\.text)
    }

    func files() -> Set<String> {
        let root = context.dataDirectory.appendingPathComponent("media")
        return Set(
            (FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? [])
                .filter { $0.hasSuffix(".m4a.enc") || $0.hasSuffix(".row") }
                .map { "media/\($0)" }
        )
    }

    func close() async {
        await model.load()
        await recorder.stop()
        await recorder.waitForChunkHandler()
        await pipeline.waitUntilIdle()
        try? FileManager.default.removeItem(at: context.dataDirectory)
    }
}

final class HeldDatabase: Sendable {
    private let held = OSAllocatedUnfairLock(initialState: false)
    private let letGo = DispatchSemaphore(value: 0)

    init(_ database: RecallDatabase) {
        Thread.detachNewThread { [held, letGo] in
            database.database.locked {
                held.withLock { $0 = true }
                _ = letGo.wait(timeout: .now() + 900)
            }
        }
    }

    func isHeld() async -> Bool { await eventually(within: 300) { self.held.withLock { $0 } } }

    func waitUntilHeld(atMost seconds: Double) {
        let end = Date() + seconds
        while !held.withLock({ $0 }), Date() < end { Thread.sleep(forTimeInterval: 0.005) }
    }

    func release() { letGo.signal() }
}

private func breakTheConnection(of database: RecallDatabase, at url: URL) throws {
    let raw = database.database
    try raw.execute(
        """
        CREATE TABLE only_for_this_test (x BLOB);
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40)
        INSERT INTO only_for_this_test SELECT randomblob(3000) FROM n;
        """
    )
    let find = try raw.prepare(
        """
        SELECT pageno, pgsize FROM dbstat
        WHERE name = 'only_for_this_test' AND pagetype = 'leaf' LIMIT 1 OFFSET 20
        """
    )
    try #require(try find.step())
    let offset = (find.int64(at: 0) - 1) * find.int64(at: 1) + 100
    try find.reset()
    try raw.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    let file = try FileHandle(forWritingTo: url)
    try file.seek(toOffset: UInt64(offset))
    try file.write(contentsOf: Data(repeating: 0xA5, count: 64))
    try file.close()
    try raw.execute("PRAGMA shrink_memory")
    #expect(throws: StorageError.self) {
        try raw.execute("SELECT sum(length(hex(x))) FROM only_for_this_test")
    }
}

struct PauseDeletesTheLastMinuteTests {
    @Test(arguments: [false, true])
    func aPauseDropsSoundThatWasKeptBecauseNothingCouldBeSaved(stopped: Bool) async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        try breakTheConnection(
            of: rig.context.database,
            at: rig.context.dataDirectory.appendingPathComponent("minute.db")
        )
        let saver = AudioSegmentSaver(
            database: rig.context.database,
            mediaFiles: rig.context.mediaFiles,
            workFolder: rig.context.dataDirectory.appendingPathComponent("work"),
            recentClips: rig.recent
        )
        for second in [-100.0, -30] {
            let chunk = AudioChunk(
                stream: .mic,
                startedAt: rig.now + second,
                samples: TestAudio.tone(seconds: 5, level: 0.3)
            )
            #expect(throws: StorageError.self) { try saver.save(chunk) }
        }
        #expect(rig.files().count == 4)
        if stopped { await rig.recorder.stop() }

        await rig.pause()

        let store = try rig.context.mediaFiles.store()
        let kept = PendingMediaRows.audio(
            startedFrom: rig.now - 200,
            to: rig.now,
            in: store
        )
        #expect(kept.map { $0.startedAt.timeIntervalSince(rig.now).rounded() } == [-100])
        #expect(rig.files().count == 2)
        await rig.close()
    }

    @Test func aPauseAfterRecordingHasStoppedStillDeletesTheLastMinute() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        for second in [-300.0, -100, -40, -10] { try rig.hear(at: second, for: 5) }
        await rig.recorder.stop()
        #expect(try rig.starts() == [-300, -100, -40, -10])
        #expect(rig.files().count == 4)

        await rig.pause()

        #expect(try rig.starts() == [-300, -100])
        #expect(rig.files() == Set(try rig.clips().map(\.file)))
        await rig.close()
    }

    @Test func aPauseAfterTheStopAlsoDeletesSoundThatWasNeverLookedUp() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let old = try rig.say(at: -200, for: 5)
        try rig.say(at: -20, for: 5)
        rig.recent.willAddFromBefore()
        await rig.recorder.stop()
        #expect(rig.files().count == 2)

        await rig.pause()

        #expect(rig.files() == [old.file])
        await rig.close()
    }

    @Test(arguments: [SpeechModelState.missing, .downloading], [AudioStream.mic, .system])
    func onlyWaitingClipsFromTheLastMinuteAreDeleted(
        _ state: SpeechModelState,
        stream: AudioStream
    ) async throws {
        let rig = try Rig(state)
        try await rig.start()
        for second in [-300.0, -100, -40, -10] { try rig.say(at: second, for: 5, stream: stream) }
        await rig.pipeline.catchUp()
        if state == .downloading {
            #expect(await eventually { await rig.model.isHoldingAClip })
        } else {
            await rig.pipeline.waitUntilIdle()
        }
        await rig.pause()
        #expect(try rig.starts() == [-300, -100])
        #expect(rig.files() == Set(try rig.clips().map(\.file)))
        await rig.model.load()
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts() == ["5 seconds", "5 seconds"])
        await rig.close()
    }

    @Test func aRecentClipHeldUpByTheDownloadIsDeletedToo() async throws {
        let rig = try Rig(.downloading)
        try await rig.start()
        try rig.say(at: -20, for: 5)
        await rig.pipeline.catchUp()
        #expect(await eventually { await rig.model.isHoldingAClip })
        await rig.pause()
        #expect(try rig.clips().isEmpty)
        #expect(rig.files().isEmpty)
        await rig.model.load()
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts().isEmpty)
        #expect(await rig.pipeline.counts().failed == 0)
        await rig.close()
    }

    @Test func aClipAcrossTheLineKeepsOnlyItsOlderPart() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let whole = try rig.say(at: -90, for: 60)
        await rig.pause()
        let part = try #require(try rig.clips().first)
        #expect(try rig.clips().count == 1)
        #expect(part.file != whole.file)
        #expect(rig.files() == [part.file])
        #expect(abs(part.startedAt.timeIntervalSince(whole.startedAt)) < 0.001)
        #expect(part.endedAt > rig.now - 60.01 && part.endedAt <= rig.now - 60)
        let sound = try EncryptedAudioReader(mediaFiles: rig.context.mediaFiles).samples(of: part)
        let length = part.endedAt.timeIntervalSince(part.startedAt)
        #expect(abs(Double(sound.count) / TestAudio.rate - length) < 0.2)
        await rig.model.load()
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts() == ["\(Int(length.rounded())) seconds"])
        await rig.close()
    }

    @Test func aClipAcrossTheLineThatCannotBeReadIsDeletedWhole() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let whole = try rig.say(at: -90, for: 60)
        try Data("broken".utf8).write(
            to: rig.context.dataDirectory.appendingPathComponent(whole.file)
        )
        await rig.pause()
        #expect(try rig.clips().isEmpty)
        #expect(rig.files().isEmpty)
        await rig.close()
    }

    @Test(arguments: [SpeechModelState.missing, .downloading])
    func olderClipsStillInLineAreKept(_ state: SpeechModelState) async throws {
        let rig = try Rig(state)
        try await rig.start()
        rig.mic.push(TestAudio.syllables(seconds: 155), startingAt: rig.now - 400)
        #expect(await eventually { (try? rig.clips().count) ?? 0 >= 4 })
        try rig.say(at: -10, for: 5)
        await rig.pause()
        let kept = try rig.clips()
        #expect(kept.count >= 4)
        #expect(kept.allSatisfy { $0.endedAt < rig.now - 200 })
        await rig.model.load()
        if state == .missing { await rig.pipeline.catchUp() }
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts().count == kept.count)
        #expect(try rig.clips() == kept)
        await rig.close()
    }

    @Test func aBusyDatabaseLosesTheSoundFirstAndItsRowsLater() async throws {
        let rig = try Rig(.missing)
        rig.context.database.database.setBusyTimeout(milliseconds: 0)
        try await rig.start()
        let old = try rig.say(at: -200, for: 5)
        try rig.say(at: -90, for: 60)
        try rig.say(at: -10, for: 5)
        try rig.writer.database.execute("BEGIN IMMEDIATE")
        await rig.pause()
        #expect(rig.files() == [old.file])
        try rig.writer.database.execute("COMMIT")
        await rig.pause()
        #expect(try rig.clips().map(\.file) == [old.file])
        #expect(rig.files() == [old.file])
        await rig.close()
    }

    @Test func theLastMinuteIsGoneBeforeAPauseWaitsForTheDatabase() async throws {
        let rig = try Rig(.missing)
        rig.context.database.database.setBusyTimeout(milliseconds: 30_000)
        try await rig.start()
        let whole = try rig.say(at: -90, for: 60)
        let recent = try rig.say(at: -10, for: 5)
        try rig.writer.database.execute("BEGIN IMMEDIATE")
        let pausing = Task { await rig.pause() }
        #expect(await eventually { rig.files().isDisjoint(with: [whole.file, recent.file]) })
        #expect(try rig.clips().count == 2)
        try rig.writer.database.execute("COMMIT")
        await pausing.value
        let kept = try rig.clips()
        #expect(kept.count == 1)
        #expect(rig.files() == Set(kept.map(\.file)))
        await rig.close()
    }

    @Test(arguments: [SpeechModelState.missing, .downloading], [-3_600.0, -10, 50, 3_600])
    func aClockThatJumpsKeepsNothingFromTheLastMinute(
        _ state: SpeechModelState,
        jump: Double
    ) async throws {
        let rig = try Rig(state)
        try await rig.start()
        let old = try rig.say(at: -400, for: 5)
        rig.mic.push(
            TestAudio.syllables(seconds: 10) + TestAudio.noise(seconds: 4, level: 0.0005),
            startingAt: rig.now - 15
        )
        #expect(await eventually { (try? rig.clips().count) == 2 })
        rig.clockJump.withLock { $0 = jump }
        await rig.pause()
        #expect(try rig.clips().map(\.file) == [old.file])
        #expect(rig.files() == [old.file])
        await rig.close()
    }

    @Test(arguments: [AudioStream.mic, .system])
    func aLongBacklogGetsItsWordsAfterResumeWithoutTheLastMinute(stream: AudioStream) async throws {
        let rig = try Rig(.unreachable)
        try await rig.start()
        for minute in 2...21 { try rig.say(at: Double(minute) * -60, for: 2, stream: stream) }
        try rig.say(at: -10, for: 5, stream: stream)
        await rig.pipeline.catchUp()
        #expect(await eventually { await rig.model.tries >= 3 })
        await rig.pause()
        let older: [Double] = (2...21).map { Double($0) * -60 }.sorted()
        #expect(try rig.starts() == older)
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts().isEmpty)
        await rig.model.load()
        await rig.recorder.apply(RecordingState())
        #expect(await eventually { (try? rig.texts().count) == 20 })
        #expect(try rig.texts() == Array(repeating: "2 seconds", count: 20))
        await rig.close()
    }

    @Test(arguments: [SpeechModelState.missing, .unreachable])
    func aPauseDoesNotTryAModelThatFailed(_ state: SpeechModelState) async throws {
        let rig = try Rig(state)
        try rig.say(at: -200, for: 5)
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        #expect(await rig.model.tries == 1)
        await rig.recorder.apply(RecordingState(paused: true))
        try await rig.start()
        await rig.pipeline.waitUntilIdle()
        #expect(await rig.model.tries == 1)
        #expect(try rig.starts() == [-200])
        await rig.close()
    }

    @Test func aModelThatLoadsForADeletedClipStillBringsBackOlderOnes() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        try rig.say(at: -200, for: 5, stream: .system)
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        await rig.model.change(to: .downloading)
        let recent = try rig.say(at: -10, for: 3)
        try await rig.pipeline.handle(
            AudioChunk(
                stream: .mic,
                startedAt: recent.startedAt,
                samples: TestAudio.tone(seconds: 3, level: 0.3),
                audioSegment: recent
            )
        )
        #expect(await eventually { await rig.model.isHoldingAClip })
        await rig.pause()
        await rig.model.load()
        await rig.pipeline.waitUntilIdle()
        await rig.recorder.apply(RecordingState())
        #expect(await eventually { (try? rig.texts()) == ["5 seconds"] })
        #expect(try rig.starts() == [-200])
        await rig.close()
    }

    @Test func aPauseDuringATimedRetryKeepsOnlyOlderSpeech() async throws {
        let rig = try Rig(.unreachable)
        try await rig.start()
        let old = try rig.say(at: -200, for: 5)
        try rig.say(at: -20, for: 5)
        await rig.pipeline.catchUp()
        #expect(await eventually { await rig.model.tries >= 3 })
        await rig.model.change(to: .downloading)
        #expect(await eventually { await rig.model.isHoldingAClip })
        await rig.pause()
        #expect(rig.files() == [old.file])
        await rig.model.load()
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts() == ["5 seconds"])
        #expect(try rig.clips().map(\.file) == [old.file])
        await rig.close()
    }

    @Test func aClipJustGettingItsWordsStaysAndTheNextOneGoes() async throws {
        let rig = try Rig(.listening)
        try await rig.start()
        let first = try rig.say(at: -20, for: 5)
        try rig.say(at: -10, for: 3)
        await rig.pipeline.catchUp()
        #expect(await eventually { await rig.model.isHoldingAClip })
        await rig.pause()
        #expect(rig.files() == [first.file])
        await rig.model.load()
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.texts() == ["5 seconds"])
        await rig.close()
    }

    @Test func clipsWaitingInARecoveryNoteFollowTheSameRule() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let store = try rig.context.mediaFiles.store()
        var notes: [String] = []
        for second in [-200.0, -10] {
            let file = try store.write(
                try AACFile.encode(TestAudio.tone(seconds: 5, level: 0.3)),
                kind: .audio,
                startedAt: rig.now + second,
                fileExtension: "m4a"
            )
            let clip = AudioSegment(
                stream: .mic,
                file: file,
                startedAt: rig.now + second,
                endedAt: rig.now + second + 5,
                bytes: 1
            )
            try PendingMediaRows.keep(.audio(clip), in: store)
            try rig.setWritten(file, at: clip.endedAt)
            notes.append(file)
        }
        let lost = rig.lostSound()
        await rig.pause()
        await rig.pause()
        let recent = (rig.now - 11)...(rig.now - 4)
        let ranges = lost.withLock { $0 }
        #expect(ranges.count == 1 && ranges.allSatisfy(recent.overlaps))
        #expect(rig.files() == [notes[0], PendingMediaRows.sidecarPath(for: notes[0])])
        await rig.close()
    }

    @Test func wordsAlreadySavedStay() async throws {
        let rig = try Rig(.ready)
        try await rig.start()
        try rig.say(at: -10, for: 5)
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        await rig.pause()
        #expect(try rig.starts() == [-10])
        #expect(try rig.texts() == ["5 seconds"])
        await rig.close()
    }

    @Test(
        .timeLimit(.minutes(20)),
        arguments: [SpeechModelState.missing, .downloading],
        [AudioStream.mic, .system]
    )
    func aHeldDatabaseKeepsNoSoundFromTheLastMinute(
        _ state: SpeechModelState,
        stream: AudioStream
    ) async throws {
        let rig = try Rig(state)
        try await rig.start()
        let old = try rig.hear(at: -200, for: 5, stream: stream)
        let recent = try rig.hear(at: -10, for: 3, stream: stream)
        try await rig.pipeline.handle(
            AudioChunk(
                stream: stream,
                startedAt: recent.startedAt,
                samples: TestAudio.tone(seconds: 3, level: 0.3),
                audioSegment: recent
            )
        )
        #expect(await eventually(within: 300) { await rig.model.tries >= 1 })
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files() == [old.file] })
        #expect(try rig.clips().count == 2)

        let restarted = rig.afterARestart()
        await restarted.pipeline.catchUp()
        await restarted.pipeline.waitUntilIdle()
        #expect(try rig.texts() == ["5 seconds"])

        await rig.model.load()
        database.release()
        await pausing.value
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        #expect(try rig.clips().map(\.file) == [old.file])
        #expect(try rig.texts() == ["5 seconds"])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)), arguments: [1, 3])
    func aHeldDatabaseStillKeepsTheOlderPartOfAClipAcrossTheLine(pauses: Int) async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let whole = try rig.hear(at: -90, for: 60)
        let lost = rig.lostSound()
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { !rig.files().contains(whole.file) })
        let more = (1..<pauses).map { _ in Task { await rig.pause() } }
        database.release()
        await pausing.value
        for pause in more { await pause.value }
        let part = try #require(try rig.clips().first)
        #expect(try rig.clips().count == 1)
        #expect(part.file != whole.file)
        #expect(rig.files() == [part.file])
        #expect(part.endedAt.timeIntervalSince(rig.now) > -60.01)
        let ranges = lost.withLock { $0 }
        #expect(ranges.count == 1)
        #expect(ranges.allSatisfy { abs($0.lowerBound.timeIntervalSince(part.endedAt)) < 0.01 })
        #expect(ranges.allSatisfy { abs($0.upperBound.timeIntervalSince(whole.endedAt)) < 0.01 })
        #expect(part.endedAt <= rig.now - 60)
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func aHeldDatabaseKeepsAClipThatIsGettingItsWords() async throws {
        let rig = try Rig(.listening)
        try await rig.start()
        let first = try rig.hear(at: -20, for: 5)
        let next = try rig.hear(at: -10, for: 3)
        await rig.pipeline.catchUp()
        #expect(await eventually(within: 300) { await rig.model.isHoldingAClip })
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { !rig.files().contains(next.file) })
        #expect(rig.files() == [first.file])
        await rig.model.load()
        database.release()
        await pausing.value
        await rig.pipeline.waitUntilIdle()
        #expect(rig.files() == [first.file])
        #expect(try rig.texts() == ["5 seconds"])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func twoQuickPausesBothDeleteTheirLastMinute() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let old = try rig.hear(at: -200, for: 5)
        try rig.hear(at: -10, for: 3)
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let first = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files() == [old.file] })
        let resuming = Task { await rig.resume() }
        #expect(await eventually(within: 300) { rig.mic.startCount == 2 })
        try rig.hear(at: -3, for: 2)
        #expect(rig.files().count == 2)
        let second = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files() == [old.file] })
        database.release()
        await first.value
        await resuming.value
        await second.value
        #expect(try rig.clips().map(\.file) == [old.file])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func aPauseRightAfterAStartFindsClipsFromBeforeIt() async throws {
        let rig = try Rig(.missing)
        let old = try rig.say(at: -200, for: 5)
        let recent = try rig.say(at: -10, for: 3)
        try await rig.start()
        #expect(
            await eventually(within: 300) {
                rig.recent.pausedSpeech().saved.map(\.file) == [recent.file]
            }
        )
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files() == [old.file] })
        database.release()
        await pausing.value
        #expect(try rig.clips().map(\.file) == [old.file])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)), arguments: [AudioStream.mic, .system])
    func aPauseAfterAStartWithAHeldDatabaseKeepsNoSoundFromTheLastMinute(
        stream: AudioStream
    ) async throws {
        let rig = try Rig(.missing)
        let old = try rig.say(at: -200, for: 5, stream: stream)
        try rig.say(at: -10, for: 3, stream: stream)
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        try await rig.recorder.start()
        let fresh = try rig.hear(at: -4, for: 2, stream: stream)
        #expect(rig.files().contains(fresh.file))
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files() == [old.file] })
        #expect(try rig.clips().count == 3)

        let restarted = rig.afterARestart()
        await restarted.pipeline.catchUp()
        await restarted.pipeline.waitUntilIdle()
        #expect(try rig.texts() == ["5 seconds"])

        database.release()
        await pausing.value
        #expect(try rig.clips().map(\.file) == [old.file])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func aStartDuringAPauseKeepsWhatThePauseKept() async throws {
        let rig = try Rig(.ready)
        try await rig.start()
        let spoken = try rig.hear(at: -10, for: 5)
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        await rig.pause()
        #expect(rig.files() == [spoken.file])

        let steady = ContinuousClock.now
        let recent = RecentClips(
            wallClock: { [now = rig.now] in now },
            steadyClock: { steady }
        )
        let next = AudioRecorder(
            context: rig.context,
            chunkHandler: rig.afterARestart().pipeline,
            inputs: [.mic: FakeAudioInput()],
            options: AudioRecorderOptions(),
            timing: .fast,
            workFolder: rig.context.dataDirectory.appendingPathComponent("next"),
            watchesSleep: false,
            recentClips: recent
        )
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        await next.apply(RecordingState(paused: true))
        let starting = Task { try await next.start() }
        #expect(await eventually(within: 300) { recent.missesClipsFromBefore })
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.files() == [spoken.file])
        database.release()
        try await starting.value
        #expect(rig.files() == [spoken.file])
        #expect(try rig.texts() == ["5 seconds"])
        await next.stop()
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func theOlderPartStaysWhenEarlierClipsCouldNotBeLookedUp() async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        try rig.hear(at: -90, for: 60)
        rig.recent.willAddFromBefore()
        await rig.pause()
        let part = try #require(try rig.clips().first)
        #expect(rig.files() == [part.file])
        await rig.pause()
        await rig.resume()
        await rig.pause()
        #expect(try rig.clips().map(\.file) == [part.file])
        #expect(rig.files() == [part.file])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func aClipWhoseTranscriptionFailedLosesItsSoundWhileTheDatabaseIsHeld() async throws {
        let rig = try Rig(.failing)
        try await rig.start()
        let old = try rig.hear(at: -200, for: 5)
        try rig.hear(at: -10, for: 3)
        await rig.pipeline.catchUp()
        await rig.pipeline.waitUntilIdle()
        #expect(await rig.pipeline.counts().failed >= 1)
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files() == [old.file] })
        database.release()
        await pausing.value
        #expect(try rig.clips().map(\.file) == [old.file])
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)), arguments: [0.0, -3_600, 3_600])
    func aClipStillBeingSavedLosesItsSoundAtOnce(clockJump: Double) async throws {
        let rig = try Rig(.missing)
        try await rig.start()
        let isPaused = OSAllocatedUnfairLock(initialState: false)
        let saver = AudioSegmentSaver(
            database: rig.context.database,
            mediaFiles: rig.context.mediaFiles,
            workFolder: rig.context.dataDirectory,
            recentClips: rig.recent
        )
        let chunk = AudioChunk(
            stream: .mic,
            startedAt: rig.now - 10,
            samples: TestAudio.tone(seconds: 5, level: 0.3)
        )
        let database = HeldDatabase(rig.context.database)
        try #require(await database.isHeld())
        let wasRefused = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        Thread.detachNewThread {
            let permission = AudioSavePermission(automatic: false) {
                !isPaused.withLock { $0 }
            }
            let saved = try? saver.save(chunk, permission: permission)
            wasRefused.withLock { $0 = saved == nil }
        }
        #expect(
            await eventually(within: 300) { rig.recent.pausedSpeech().beingSaved.count == 1 }
        )
        #expect(rig.files().count == 1)
        rig.clockJump.withLock { $0 = clockJump }
        isPaused.withLock { $0 = true }
        let pausing = Task { await rig.pause() }
        #expect(await eventually(within: 300) { rig.files().isEmpty })
        database.release()
        await pausing.value
        #expect(await eventually(within: 300) { wasRefused.withLock { $0 } == true })
        #expect(try rig.clips().isEmpty)
        #expect(rig.files().isEmpty)
        await rig.close()
    }

    @Test(.timeLimit(.minutes(20)))
    func aClipGettingItsWordsDuringAPauseStaysWholeOrGoes() async throws {
        for _ in 0..<12 {
            let rig = try Rig(.ready)
            try await rig.start()
            try rig.hear(at: -20, for: 2)
            try rig.hear(at: -10, for: 2, stream: .system)
            async let words: Void = rig.pipeline.catchUp()
            async let pausing: Void = rig.pause()
            _ = await (words, pausing)
            await rig.pipeline.waitUntilIdle()
            let clips = try rig.clips()
            #expect(rig.files() == Set(clips.map(\.file)))
            #expect(try rig.texts().count == clips.count)
            await rig.close()
        }
    }
}
