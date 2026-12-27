import Foundation
import RecallCore
import Testing

@testable import RecallAudio
@testable import RecallKit
@testable import RecallScreen
@testable import RecallStorage

private final class CountedKeys: KeyStore, @unchecked Sendable {
    private let keys = InMemoryKeyStore()
    private(set) var reads = 0

    func readKey(named name: KeyName) throws -> Data? {
        reads += 1
        return try keys.readKey(named: name)
    }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        try keys.addKey(key, named: name)
    }
}

private struct Rig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-broken-saves-\(UUID().uuidString)")
    let keys = CountedKeys()
    let database: RecallDatabase
    let mediaFiles: LazyMediaFiles
    let now = Date()

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        let (folder, key) = (folder, DatabaseKey.random())
        mediaFiles = LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    }

    var media: MediaFolder { MediaFolder(dataDirectory: folder) }

    var waiting: Int { PendingMediaRows.count(in: media) }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func reopen() throws -> RecallDatabase {
        try RecallDatabase.open(in: folder, keyStore: keys)
    }

    func breakTheConnection() throws {
        let raw = database.database
        try raw.execute(
            """
            CREATE TABLE only_for_this_test (x BLOB);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40)
            INSERT INTO only_for_this_test SELECT randomblob(3000) FROM n;
            """
        )
        try damageAPage(of: "only_for_this_test")
        #expect(throws: StorageError.self) {
            try raw.execute("SELECT sum(length(hex(x))) FROM only_for_this_test")
        }
    }

    func damageAPage(of table: String) throws {
        let raw = database.database
        let find = try raw.prepare(
            """
            SELECT pageno, pgsize FROM dbstat WHERE name = '\(table)' AND pagetype = 'leaf'
            ORDER BY path LIMIT 1 OFFSET (
                SELECT count(*) / 2 FROM dbstat WHERE name = '\(table)' AND pagetype = 'leaf'
            )
            """
        )
        try #require(try find.step())
        let offset = (find.int64(at: 0) - 1) * find.int64(at: 1) + 100
        try find.reset()
        try raw.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let file = try FileHandle(
            forWritingTo: folder.appendingPathComponent(RecallDatabase.fileName)
        )
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: Data(repeating: 0xA5, count: 64))
        try file.close()
        try raw.execute("PRAGMA shrink_memory")
    }

    func pagesAreSaved(until second: Double) {
        database.moments.savedPages.looked(at: now + second, onSavedPage: true)
        database.moments.savedPages.lost()
    }

    var lost: Int { MediaLossLog(dataDirectory: folder).entries().count }

    func lock(_ file: String, _ isLocked: Bool) throws {
        try FileManager.default.setAttributes(
            [.immutable: isLocked],
            ofItemAtPath: media.root.appendingPathComponent(file).path
        )
    }

    func files() -> [String] {
        MediaSweep.files(under: media.root).filter {
            !($0 as NSString).lastPathComponent.hasPrefix(".")
        }
    }

    var saver: AudioSegmentSaver {
        AudioSegmentSaver(
            database: database,
            mediaFiles: mediaFiles,
            workFolder: folder.appendingPathComponent("work")
        )
    }

    func say(at second: Double, for seconds: Int = 1, with other: AudioSegmentSaver? = nil) throws {
        let samples = (0..<AudioChunk.transcriptionSampleRate * seconds).map {
            Float(sin(Double($0) / 20)) * 0.3
        }
        try (other ?? saver).save(
            AudioChunk(stream: .mic, startedAt: now + second, samples: samples)
        )
    }

    func film(
        at second: Double,
        showing copies: [UUID] = [],
        busyRetry: BusyRetry = .standard
    ) throws {
        var segment = ClosedSegment(
            displayID: 1,
            startedAt: now + second,
            endedAt: now + second + 20,
            width: 64,
            height: 36,
            movie: Data(repeating: 7, count: 64),
            frames: [
                KeptFrame(capturedAt: now + second + 1, offsetMilliseconds: 1_000),
                KeptFrame(capturedAt: now + second + 5, offsetMilliseconds: 5_000),
                KeptFrame(capturedAt: now + second + 18, offsetMilliseconds: 18_000),
            ]
        )
        segment.copies = copies
        try SegmentSaver(database: database, mediaFiles: mediaFiles, busyRetry: busyRetry)
            .save(segment)
    }

    func read(
        _ app: String,
        at second: Double,
        until last: Double? = nil,
        into other: RecallDatabase? = nil
    ) throws {
        var moment = moment(app, at: second)
        moment.updatedAt = last.map { now + $0 }
        try (other ?? database).moments.insert(moment)
    }

    func moment(_ app: String, at second: Double) -> Moment {
        Moment(
            timestamp: now + second,
            appName: app,
            bundleID: "com.example.\(app)",
            windowTitle: app,
            text: "a page in \(app)",
            source: .accessibility
        )
    }

    func sweep(_ database: RecallDatabase) throws -> MediaSweepReport {
        try MediaSweep(
            database: database,
            mediaFolder: media,
            playbackFolder: folder.appendingPathComponent("playback"),
            mediaFiles: mediaFiles
        ).run(now: now + 3_600)
    }

    func deleter(_ database: RecallDatabase) -> RecentDeleter {
        RecentDeleter(
            database: database,
            mediaFolder: media,
            playbackFolder: folder.appendingPathComponent("playback"),
            mediaFiles: mediaFiles
        )
    }
}

@Test func soundAndVideoRecordedWhileNothingCanBeSavedComeBackAtTheNextOpening() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()

    #expect(throws: StorageError.self) { try rig.say(at: -30) }
    #expect(throws: StorageError.self) { try rig.film(at: -20) }
    #expect(rig.database.failedSaves == 2)
    #expect(rig.files().count == 2)
    #expect(rig.waiting == 2)

    _ = try? rig.sweep(rig.database)
    #expect(rig.files().count == 2)
    #expect(rig.waiting == 2)

    let next = try rig.reopen()
    let report = try rig.sweep(next)
    #expect(report.recovered == 2)
    #expect(report.removed == 0 && report.lost == 0)
    #expect(rig.waiting == 0)
    let sound = try next.audioSegments.segments(from: .distantPast, to: .distantFuture)
    let video = try next.video.segments(from: .distantPast, to: .distantFuture)
    #expect(
        Set((sound.map(\.file) + video.map(\.file)).map { String($0.dropFirst(6)) })
            == Set(rig.files())
    )
    #expect(try next.video.frameCount() == 3)
}

@Test func videoOfRecallsOwnWindowIsStillDropped() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()

    #expect(throws: (any Error).self) { try rig.film(at: -20, showing: [UUID()]) }

    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
}

@Test func aFullDiskStillKeepsNoFile() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.database.database.execute("PRAGMA max_page_count = 1")

    var hasFailed = false
    for second in 0..<400 where !hasFailed {
        do { try rig.film(at: Double(second)) } catch { hasFailed = true }
    }

    #expect(hasFailed)
    #expect(rig.database.failedSaves == 0)
    let rows = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(rig.files().count == rows.count)
    #expect(rig.waiting == 0)
}

@Test func aHistoryThatOnlyRefusesWritesKeepsNoFile() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.database.database.execute("PRAGMA query_only = ON")

    #expect(throws: StorageError.self) { try rig.film(at: -20) }
    #expect(throws: StorageError.self) { try rig.say(at: -30) }

    #expect(rig.database.failedSaves == 2)
    #expect(!rig.database.isBroken)
    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
}

@Test func picturesFromAfterTheLastSavedPageAreLeftOut() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.read("Shown", at: -60, until: -39)
    try rig.breakTheConnection()
    rig.pagesAreSaved(until: -37)
    #expect(throws: StorageError.self) { try rig.film(at: -40) }

    let next = try rig.reopen()
    #expect(try rig.sweep(next).recovered == 1)

    let frames = try next.video.frames(from: .distantPast, to: .distantFuture)
    #expect(frames.map { $0.capturedAt.timeIntervalSince(rig.now).rounded() } == [-39])
    #expect(frames.allSatisfy { $0.momentRowID != nil })
}

@Test func videoFromAfterTheLastSavedPageIsDroppedAndCounted() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    rig.pagesAreSaved(until: -45)
    #expect(throws: StorageError.self) { try rig.film(at: -40) }

    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
    #expect(rig.lost == 1)
}

@Test func soundIsKeptOnlyUntilTheLastSavedPage() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    rig.pagesAreSaved(until: -24)
    #expect(throws: StorageError.self) { try rig.say(at: -30, for: 10) }
    #expect(throws: StorageError.self) { try rig.say(at: -20, for: 5) }
    #expect(rig.files().count == 1)
    #expect(rig.lost == 1)

    let next = try rig.reopen()
    #expect(try rig.sweep(next).recovered == 1)
    let kept = try next.audioSegments.segments(from: .distantPast, to: .distantFuture)
    #expect(kept.map { $0.startedAt.timeIntervalSince(rig.now).rounded() } == [-30])
    #expect(kept.map { $0.endedAt.timeIntervalSince(rig.now).rounded() } == [-24])
    let clip = try #require(kept.first)
    let sound = try EncryptedAudioReader(mediaFiles: rig.mediaFiles).samples(of: clip)
    #expect(abs(Double(sound.count) / Double(AudioChunk.transcriptionSampleRate) - 6) < 0.2)
}

@Test(arguments: [false, true])
func videoThatWaitedForABusyDatabaseKeepsEveryPictureAndLink(restarted: Bool) throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.read("Shown", at: -60, until: -59)
    let other = try rig.reopen()
    try rig.database.database.execute("PRAGMA busy_timeout = 0")
    try other.database.execute("BEGIN IMMEDIATE")
    rig.pagesAreSaved(until: -45)
    #expect(throws: StorageError.self) {
        try rig.film(at: -20, busyRetry: BusyRetry(attempts: 1) {})
    }
    try other.database.execute("ROLLBACK")
    #expect(rig.waiting == 1)
    #expect(rig.database.failedSaves == 0)
    #expect(rig.lost == 0)

    let next = restarted ? try rig.reopen() : rig.database
    #expect(try rig.sweep(next).recovered == 1)

    let frames = try next.video.frames(from: .distantPast, to: .distantFuture)
    #expect(frames.map { $0.momentRowID != nil } == [true, true, true])
}

@Test func soundThatWaitedForABusyDatabaseIsNotCut() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let other = try rig.reopen()
    try rig.database.database.execute("PRAGMA busy_timeout = 0")
    try other.database.execute("BEGIN IMMEDIATE")
    rig.pagesAreSaved(until: -28)
    var saver = rig.saver
    saver.busyRetry = BusyRetry(attempts: 1) {}
    #expect(throws: StorageError.self) { try rig.say(at: -30, for: 5, with: saver) }
    try other.database.execute("ROLLBACK")

    #expect(try rig.sweep(rig.database).recovered == 1)
    let kept = try rig.database.audioSegments.segments(from: .distantPast, to: .distantFuture)
    #expect(kept.map { $0.endedAt.timeIntervalSince(rig.now).rounded() } == [-25])
}

@Test func whatWasOnScreenWhileAPageWasLostDoesNotComeBack() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let screen = ScriptedScreen()
    let pipeline = CapturePipeline(
        provider: screen,
        store: rig.database.moments,
        exclusions: ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: []),
        clock: { screen.current?.capturedAt ?? rig.now }
    )
    func look(_ app: String, at second: Double) throws -> CaptureOutcome {
        screen.current = ScreenSnapshot(
            appName: app,
            bundleID: "com.example.\(app)",
            windowTitle: app,
            url: nil,
            text: "a page in \(app)",
            capturedAt: rig.now + second
        )
        return try pipeline.captureOnce()
    }
    _ = try look("Shown", at: -60)
    #expect(try look("Shown", at: -52) == .unchanged)
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try look("Hidden", at: -50) }
    #expect(try look("Shown", at: -45) == .unchanged)
    #expect(throws: StorageError.self) { try rig.film(at: -58) }
    #expect(throws: StorageError.self) { try rig.say(at: -56, for: 10) }

    let next = try rig.reopen()
    #expect(try rig.sweep(next).recovered == 2)

    let hidden = next.hiding(ShareFilter(bundleIDs: ["com.example.Hidden"], hosts: []))
    let given = try hidden.video.frames(from: .distantPast, to: .distantFuture)
    #expect(given.map { $0.capturedAt.timeIntervalSince(rig.now).rounded() } == [-57, -53])
    let sound = try next.audioSegments.segments(from: .distantPast, to: .distantFuture)
    #expect(sound.map { $0.endedAt.timeIntervalSince(rig.now).rounded() } == [-52])
}

@Test func picturesOfALostPageBehindRecallDoNotComeBack() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let screen = ScriptedScreen()
    let pipeline = CapturePipeline(
        provider: screen,
        store: rig.database.moments,
        exclusions: ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: []),
        clock: { screen.time }
    )
    func look(_ app: String?, at second: Double) throws -> CaptureOutcome {
        screen.time = rig.now + second
        screen.isRecallInFront = app == nil
        screen.current = app.map {
            ScreenSnapshot(
                appName: $0,
                bundleID: "com.example.\($0)",
                windowTitle: $0,
                url: nil,
                text: "a page in \($0)",
                capturedAt: rig.now + second
            )
        }
        return try pipeline.captureOnce()
    }
    _ = try look("Shown", at: -60)
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try look("Hidden", at: -50) }
    _ = try look(nil, at: -45)
    pipeline.stopLooking()
    pipeline.startLooking()
    _ = try look(nil, at: -25)

    #expect(throws: StorageError.self) { try rig.film(at: -44) }

    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
}

@Test(arguments: [false, true])
func whatIsRecordedBeforeTheFirstLookDoesNotComeBack(afterAPause: Bool) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.read("Shown", at: -60)
    let screen = ScriptedScreen()
    screen.time = rig.now - 42
    let pipeline = CapturePipeline(
        provider: screen,
        store: rig.database.moments,
        exclusions: ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: []),
        clock: { screen.time }
    )
    let source = ScreenTextSource(pipeline: pipeline, interval: 3_600, isTrusted: { false })
    try await source.start()
    if afterAPause {
        await source.apply(RecordingState(paused: true))
        await source.apply(RecordingState())
    }
    try rig.breakTheConnection()

    #expect(throws: StorageError.self) { try rig.film(at: -40) }
    #expect(throws: StorageError.self) { try rig.say(at: -40, for: 5) }
    await source.stop()

    #expect(rig.files().isEmpty)
    #expect(rig.lost == 2)
}

@Test(arguments: [1, 3])
func whatIsRecordedWhileScreenTextCannotStartDoesNotComeBack(tries: Int) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.read("Shown", at: -60)
    try rig.breakTheConnection()
    let screen = ScriptedScreen()
    screen.time = rig.now - 42
    let pipeline = CapturePipeline(
        provider: screen,
        store: rig.database.moments,
        exclusions: ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: []),
        clock: { screen.time }
    )
    let source = ScreenTextSource(pipeline: pipeline, interval: 2)
    for _ in 0..<tries {
        await source.apply(RecordingState(paused: true))
        await #expect(throws: StorageError.self) { try await source.start() }
        await source.apply(RecordingState())
    }

    #expect(throws: StorageError.self) { try rig.film(at: -40) }
    #expect(throws: StorageError.self) { try rig.say(at: -40, for: 5) }

    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
    #expect(rig.lost == 2)
}

@Test(arguments: [false, true])
func onlySoundThatIsWholeCountsAsKept(cut: Bool) throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    if cut { rig.pagesAreSaved(until: -24) }
    var isKept = false
    #expect(throws: StorageError.self) {
        try rig.saver.save(
            AudioChunk(
                stream: .mic,
                startedAt: rig.now - 30,
                samples: Array(repeating: 0.1, count: AudioChunk.transcriptionSampleRate * 10)
            ),
            onKept: { isKept = true }
        )
    }
    #expect(rig.waiting == 1)
    #expect(isKept == !cut)
}

@Test func aDeleteThatHitsDamageDropsWaitingFilesOnAConnectionThatStillAnswers() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let other = try rig.reopen()
    try rig.database.database.execute("PRAGMA busy_timeout = 0")
    try other.database.execute("BEGIN IMMEDIATE")
    #expect(throws: StorageError.self) {
        try rig.film(at: -20, busyRetry: BusyRetry(attempts: 1) {})
    }
    try other.database.execute("ROLLBACK")
    try rig.database.pins.insert(Pin(time: rig.now - 10, app: "Notes", title: "A pin"))
    try rig.database.database.execute(
        """
        PRAGMA writable_schema = ON;
        UPDATE sqlite_master SET rootpage =
            (SELECT rootpage FROM sqlite_master WHERE type = 'index' AND tbl_name = 'moments' LIMIT 1)
            WHERE type = 'table' AND name = 'pins';
        PRAGMA writable_schema = OFF;
        PRAGMA schema_version = 987654;
        """
    )

    do {
        _ = try rig.deleter(rig.database).delete(from: rig.now - 300, to: .distantFuture)
        Issue.record("The delete worked on a damaged table")
    } catch {
        #expect(RecallDatabase.isCorrupt(error))
    }

    #expect(!rig.database.isBroken)
    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
}

private func rigWithAFileThatCannotBeAdded() throws -> Rig {
    let rig = try Rig()
    try rig.database.inTransaction {
        for number in 0..<2_000 { try rig.read("App", at: Double(number - 3_000)) }
    }
    try rig.damageAPage(of: "moments")
    let second = try #require(
        stride(from: -3_000.0, to: -1_000, by: 5).first { second in
            guard let other = try? rig.reopen() else { return false }
            return (try? other.moments.rowID(atOrBefore: rig.now + second)) == nil
        }
    )
    #expect(throws: StorageError.self) { try rig.film(at: second - 3) }
    #expect(rig.waiting == 1)
    return rig
}

@Test func aFileThatCannotBeAddedLeavesTheNewHistoryUsable() throws {
    let rig = try rigWithAFileThatCannotBeAdded()
    defer { rig.remove() }

    let next = try rig.reopen()
    let report = try rig.sweep(next)

    #expect(report.recovered == 0)
    #expect(rig.waiting == 1)
    #expect(rig.files().count == 1)
    #expect(!next.isBroken)
    try rig.read("New", at: -10, into: next)
}

@Test func addingAWaitingFileDoesNotAskForTheKeyAgain() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try rig.say(at: -30) }
    let next = try rig.reopen()
    let reads = rig.keys.reads

    let report = try rig.sweep(next)

    #expect(report.recovered == 1)
    #expect(rig.keys.reads == reads)
}

@Test func aFileThatCannotBeTriedFirstWaits() throws {
    let rig = try rigWithAFileThatCannotBeAdded()
    defer { rig.remove() }
    let next = try rig.reopen()
    let other = try rig.reopen()
    try other.database.execute("BEGIN IMMEDIATE")
    let released = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: 2)
        try? other.database.execute("ROLLBACK")
        released.signal()
    }

    let report = PendingMediaRows.recover(
        into: next,
        files: try rig.mediaFiles.store(),
        busyRetry: BusyRetry(attempts: 1) {}
    )
    released.wait()

    #expect(report.recovered == 0)
    #expect(report.errors.count == 1)
    #expect(rig.waiting == 1)
    #expect(!next.isBroken)
}

@Test func aDeleteThatFailsStillDropsWhatWasKept() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try rig.say(at: -30) }
    #expect(throws: StorageError.self) { try rig.film(at: -20) }
    #expect(rig.waiting == 2)

    #expect(throws: (any Error).self) {
        try rig.deleter(rig.database).delete(from: rig.now - 300, to: .distantFuture)
    }

    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
    #expect(try rig.sweep(rig.reopen()).recovered == 0)
}

@Test func aFailedDeleteOfAnEarlierTimeLeavesWhatWasKept() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try rig.film(at: -20) }

    #expect(throws: (any Error).self) {
        try rig.deleter(rig.database).delete(from: rig.now - 900, to: rig.now - 600)
    }

    #expect(rig.waiting == 1)
    #expect(try rig.sweep(rig.reopen()).recovered == 1)
}

@Test func aFailedDeleteDropsEveryFileItCan() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try rig.say(at: -30) }
    let locked = try #require(rig.files().first)
    #expect(throws: StorageError.self) { try rig.film(at: -20) }
    #expect(throws: StorageError.self) { try rig.say(at: -10) }
    try rig.lock(locked, true)

    #expect(throws: (any Error).self) {
        try rig.deleter(rig.database).delete(from: rig.now - 300, to: .distantFuture)
    }
    try rig.lock(locked, false)

    #expect(rig.files() == [locked])
    #expect(rig.waiting == 0)
    #expect(try rig.sweep(rig.reopen()).recovered == 0)
}

@Test func aDeleteOnAnotherConnectionDropsWhatWasKept() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try rig.say(at: -30) }
    #expect(throws: StorageError.self) { try rig.film(at: -20) }
    #expect(rig.waiting == 2)

    let command = RecentDeleter(
        database: try rig.reopen(),
        mediaFolder: rig.media,
        playbackFolder: rig.folder.appendingPathComponent("playback")
    )
    let report = try command.deleteLast(minutes: 5)

    #expect(!report.hasFailures)
    #expect(rig.files().isEmpty)
    #expect(rig.waiting == 0)
}

private final class LockedDuringARead {
    let rig: Rig
    let screen = ScriptedScreen()
    let pipeline: CapturePipeline
    private var isLocked = false

    init(breaksBefore: Bool) throws {
        let rig = try Rig()
        let screen = screen
        self.rig = rig
        pipeline = CapturePipeline(
            provider: screen,
            store: rig.database.moments,
            exclusions: ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: []),
            clock: { screen.time }
        )
        pipeline.isAway = { [unowned self] in isLocked }
        _ = try look("Shown", at: -60)
        #expect(try look("Shown", at: -52) == .unchanged)
        if breaksBefore { try rig.breakTheConnection() }
        screen.whileReading = { [unowned self] in isLocked = true }
        #expect(try look("Hidden", at: -50) == .nothingOnScreen)
        screen.whileReading = {}
        pipeline.stopLooking()
    }

    func look(_ app: String, at second: Double) throws -> CaptureOutcome {
        screen.time = rig.now + second
        screen.current = ScreenSnapshot(
            appName: app,
            bundleID: "com.example.\(app)",
            windowTitle: app,
            url: nil,
            text: "a page in \(app)",
            capturedAt: rig.now + second
        )
        return try pipeline.captureOnce()
    }

    func unlock(at second: Double) {
        isLocked = false
        screen.time = rig.now + second
        pipeline.startLooking()
    }

    func pictures(in database: RecallDatabase) throws -> [Double] {
        try database.video.frames(from: .distantPast, to: .distantFuture)
            .map { $0.capturedAt.timeIntervalSince(rig.now).rounded() }
    }

    func soundEnds(in database: RecallDatabase) throws -> [Double] {
        try database.audioSegments.segments(from: .distantPast, to: .distantFuture)
            .map { $0.endedAt.timeIntervalSince(rig.now).rounded() }
    }
}

@Test func aPageDroppedByALockCountsAsLost() throws {
    let lock = try LockedDuringARead(breaksBefore: true)
    let rig = lock.rig
    defer { rig.remove() }
    #expect(throws: StorageError.self) { try rig.film(at: -58) }
    #expect(throws: StorageError.self) { try rig.say(at: -56, for: 10) }

    let next = try rig.reopen()
    #expect(try rig.sweep(next).recovered == 2)
    #expect(try lock.pictures(in: next) == [-57, -53])
    #expect(try lock.soundEnds(in: next) == [-52])
}

@Test func anOrdinaryLockDuringAReadCutsNothing() throws {
    let lock = try LockedDuringARead(breaksBefore: false)
    let rig = lock.rig
    defer { rig.remove() }
    try rig.film(at: -58)
    try rig.say(at: -56, for: 10)
    lock.unlock(at: -30)
    try rig.film(at: -29)
    try rig.say(at: -29, for: 5)
    _ = try lock.look("Shown", at: -28)

    #expect(try lock.pictures(in: rig.database).sorted() == [-57, -53, -40, -28, -24, -11])
    #expect(try lock.soundEnds(in: rig.database).sorted() == [-46, -24])
    #expect(rig.waiting == 0 && rig.lost == 0)
}

@Test func aHistoryThatBreaksAfterAnUnlockKeepsWhatCameAfterIt() throws {
    let lock = try LockedDuringARead(breaksBefore: false)
    let rig = lock.rig
    defer { rig.remove() }
    lock.unlock(at: -30)
    _ = try lock.look("Shown", at: -26)
    _ = try lock.look("Shown", at: -12)
    try rig.breakTheConnection()
    #expect(throws: StorageError.self) { try rig.film(at: -28) }
    #expect(throws: StorageError.self) { try rig.say(at: -28, for: 5) }

    let next = try rig.reopen()
    #expect(try rig.sweep(next).recovered == 2)
    #expect(try lock.pictures(in: next) == [-27, -23])
    #expect(try lock.soundEnds(in: next) == [-23])
}
