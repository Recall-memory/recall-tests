import Foundation
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallStorage

private let fileBytes = 200_000

private struct BudgetFixture {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-budget-tests-\(UUID().uuidString)")
    let database: RecallDatabase
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: folder.appendingPathComponent(RecallDatabase.fileName).path
        )
    }

    func write(_ kind: MediaKind, at date: Date, fileExtension: String) throws -> String {
        let path = media.newRelativePath(kind: kind, date: date, fileExtension: fileExtension)
        let url = try media.url(for: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 7, count: fileBytes).write(to: url)
        return path
    }

    var media: MediaFolder { MediaFolder(dataDirectory: folder) }

    func hoursAgo(_ hours: Double) -> Date {
        now.addingTimeInterval(-hours * 60 * 60)
    }

    func addVideo(hoursAgo hours: Double) throws {
        let start = hoursAgo(hours)
        let path = try write(.video, at: start, fileExtension: "mov")
        _ = try database.video.insertSegment(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: start,
                endedAt: start.addingTimeInterval(300),
                bytes: fileBytes,
                width: 2,
                height: 2
            )
        )
    }

    @discardableResult
    func addAudio(hoursAgo hours: Double, transcribed: Bool = true) throws -> AudioSegment {
        let start = hoursAgo(hours)
        let path = try write(.audio, at: start, fileExtension: "m4a")
        let segment = try database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: path,
                startedAt: start,
                endedAt: start.addingTimeInterval(20),
                bytes: fileBytes
            )
        )
        if transcribed {
            try transcribe(segment)
        }
        return segment
    }

    func transcribe(_ segment: AudioSegment) throws {
        _ = try database.transcripts.insert(
            TranscriptRecord(
                audioSegmentID: segment.id,
                stream: .mic,
                startedAt: segment.startedAt,
                endedAt: segment.endedAt,
                text: ""
            )
        )
    }

    func addSpeech(hoursAgo hours: Double, text: String) throws {
        let start = hoursAgo(hours)
        _ = try database.transcripts.insert(
            TranscriptRecord(
                audioSegmentID: nil,
                stream: .mic,
                startedAt: start,
                endedAt: start.addingTimeInterval(20),
                text: text
            )
        )
    }

    func textRecords(olderThanHours hours: Double) throws -> Int {
        let end = hoursAgo(hours)
        let moments = try database.moments.moments(from: .distantPast, to: end).count
        let speech = try database.transcripts.segments(from: .distantPast, to: end).count
        return moments + speech
    }

    func addMoment(hoursAgo hours: Double, text: String) throws {
        try database.moments.insert(
            Moment(
                timestamp: hoursAgo(hours),
                appName: "Notes",
                bundleID: "com.apple.Notes",
                windowTitle: "Untitled",
                text: text,
                source: .accessibility
            )
        )
    }

    func addRecallWindow(hoursAgo hours: Double) throws -> String {
        let start = hoursAgo(hours)
        let shown = Moment(
            timestamp: start,
            appName: "Recall",
            bundleID: OwnApp.bundleID,
            windowTitle: "copy",
            text: "copy",
            source: .accessibility
        )
        try database.moments.insert(shown)
        let copy = try write(.video, at: start, fileExtension: "mp4")
        _ = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: copy,
                startedAt: start,
                endedAt: start.addingTimeInterval(60),
                bytes: fileBytes,
                width: 2,
                height: 2
            ),
            frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)],
            showing: [shown.id]
        )
        return copy
    }

    func total() throws -> Int64 {
        try database.purgeDeletedContent(textDeleted: false)
        return try StorageUsage.measure(dataDirectory: folder, database: database, now: now).sizes
            .total
    }

    func addLongText(moments count: Int, fromHoursAgo first: Double) throws {
        for index in 0..<count {
            try addMoment(
                hoursAgo: first - Double(index),
                text: "note \(index) " + String(repeating: "lorem ipsum \(index) ", count: 40)
            )
        }
    }

    func plan(budget: Int64, deletesOldText: Bool = false) throws -> BudgetPlan {
        try database.purgeDeletedContent(textDeleted: false)
        return try StorageBudget(
            database: database,
            mediaFolder: media,
            budget: budget,
            deletesOldText: deletesOldText
        ).plan(now: now)
    }

    func run(budget: Int64, deletesOldText: Bool = false) throws -> RetentionReport {
        try RetentionJob(
            database: database,
            mediaFolder: media,
            policy: RetentionPolicy(
                videoDays: 3_650,
                audioDays: 3_650,
                budgetBytes: budget,
                deletesOldTextWhenFull: deletesOldText
            )
        ).run(now: now)
    }
}

@Test(arguments: MediaKind.allCases, [false, true])
func cleanupKeepsReplacementMediaWhenAPlannedIDIsReused(kind: MediaKind, sweep: Bool) throws {
    let fixture = try BudgetFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    for hours in [48.0, 36] {
        switch kind {
        case .audio: try fixture.addAudio(hoursAgo: hours)
        case .video: try fixture.addVideo(hoursAgo: hours)
        }
    }
    let database = fixture.database
    if sweep {
        for file in try database.mediaFilePaths() {
            try Data([1]).write(to: fixture.media.url(for: file))
        }
    }
    let replacement = try fixture.write(
        kind,
        at: fixture.now,
        fileExtension: kind == .audio ? "m4a" : "mov"
    )
    UnsavedMedia.settle(replacement)
    let url = try fixture.media.url(for: replacement)
    try FileManager.default.setAttributes(
        [.modificationDate: fixture.hoursAgo(1)],
        ofItemAtPath: url.path
    )
    let table = kind == .audio ? "audio_segments" : "video_segments"
    let fields = kind == .audio ? "stream" : "display_id, width, height"
    try database.database.execute(
        """
        CREATE TEMP TRIGGER replace_second_clip AFTER DELETE ON \(table) WHEN OLD.id = 1
        BEGIN
            INSERT OR REPLACE INTO \(table) (id, file, started_at, ended_at, bytes, \(fields))
            SELECT id, '\(replacement)', started_at, ended_at, bytes, \(fields)
            FROM \(table) WHERE id = 2;
        END;
        """
    )

    if sweep {
        let report = try MediaSweep(database: database, mediaFolder: fixture.media)
            .run(now: fixture.now)
        #expect(report.errors.isEmpty)
        #expect(report.lost == 1)
    } else {
        let budget = try fixture.total() - Int64(fileBytes) * 3 / 2
        let plan = try fixture.plan(budget: budget)
        #expect(plan.audioSegments.count + plan.videoSegments.count == 2)
        let report = StorageBudget(
            database: database,
            mediaFolder: fixture.media,
            budget: budget,
            deletesOldText: false
        ).enforce(now: fixture.now)
        #expect(report.errors.isEmpty)
        #expect(report.audioSegments.count + report.videoSegments.count == 1)
    }
    #expect(try database.mediaFilePaths() == [replacement])
    #expect(FileManager.default.fileExists(atPath: url.path))
}

@Test func overBudgetDeletesTheOldestVideoFirstAndStopsUnder() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80, 60, 40] {
        try fixture.addVideo(hoursAgo: hours)
        try fixture.addAudio(hoursAgo: hours + 1)
    }
    try fixture.addMoment(hoursAgo: 12, text: "the oldest note about tea")
    let start = try fixture.total()

    let report = try fixture.run(budget: start - Int64(fileBytes) * 5 / 2)

    let budget = try #require(report.budget)
    #expect(budget.videoSegments.map(\.startedAt) == [100.0, 80, 60].map(fixture.hoursAgo))
    #expect(budget.audioSegments.isEmpty)
    #expect(!budget.isOver)
    #expect(try fixture.total() <= start - Int64(fileBytes) * 5 / 2)
    #expect(try fixture.database.moments.count() == 1)
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes))
}

@Test func whenVideoIsNotEnoughTheOldestAudioGoesNextAndTextStays() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80, 60, 40] {
        try fixture.addVideo(hoursAgo: hours)
        try fixture.addAudio(hoursAgo: hours + 1)
    }
    try fixture.addMoment(hoursAgo: 12, text: "the oldest note about tea")
    let start = try fixture.total()

    let report = try fixture.run(budget: start - Int64(fileBytes) * 11 / 2)

    let budget = try #require(report.budget)
    #expect(budget.videoSegments.count == 4)
    #expect(budget.audioSegments.map(\.startedAt) == [101.0, 81].map(fixture.hoursAgo))
    #expect(fixture.media.bytes(of: .audio) == Int64(fileBytes) * 2)
    #expect(try fixture.database.moments.count() == 1)
    #expect(report.summary.contains("Disk use"))
}

@Test func onlyTextOverBudgetKeepsTheTextAndSaysWhyNothingWasDeleted() throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)

    let report = try fixture.run(budget: 1_000)

    let budget = try #require(report.budget)
    #expect(budget.isOver)
    #expect(budget.textRecords == 0)
    #expect(try fixture.database.moments.count() == 200)
    #expect(budget.summary.contains("Nothing was deleted"))
    #expect(budget.summary.contains("storage.deleteOldTextWhenFull is off"))
    #expect(!budget.summary.contains("Recording continues"))
}

@Test func whenOnlyTextCanMeetTheBudgetNoVideoOrAudioIsDeleted() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 60, 2] {
        try fixture.addVideo(hoursAgo: hours)
        try fixture.addAudio(hoursAgo: hours + 1)
    }
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    let start = try fixture.total()
    let media = Int64(fileBytes) * 6

    let report = try fixture.run(budget: start - media)

    let budget = try #require(report.budget)
    #expect(budget.videoSegments.isEmpty)
    #expect(budget.audioSegments.isEmpty)
    #expect(budget.shortfall == .textIsKept(mediaBytes: Int64(fileBytes) * 4))
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes) * 3)
    #expect(fixture.media.bytes(of: .audio) == Int64(fileBytes) * 3)
    #expect(report.summary.contains("Nothing was deleted"))
    #expect(!report.summary.contains("Recording continues"))
    let plan = try fixture.plan(budget: start - media)
    let line = try #require(plan.statusLine)
    #expect(line.hasPrefix("Over budget:"))
    #expect(line.contains("deletes nothing"))
    #expect(line.contains("storage.deleteOldTextWhenFull is off"))
}

@Test func theLastDayAndAudioNotYetTranscribedAreNeverDeleted() throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 100)
    try fixture.addVideo(hoursAgo: 2)
    try fixture.addAudio(hoursAgo: 90)
    let waiting = try fixture.addAudio(hoursAgo: 80, transcribed: false)
    try fixture.addAudio(hoursAgo: 3)
    let start = try fixture.total()

    let report = try fixture.run(budget: start - Int64(fileBytes) * 2)

    let budget = try #require(report.budget)
    #expect(budget.videoSegments.map(\.startedAt) == [fixture.hoursAgo(100)])
    #expect(budget.audioSegments.map(\.startedAt) == [fixture.hoursAgo(90)])
    #expect(!budget.isOver)
    let audioLeft = try fixture.database.audioSegments.segments(
        from: .distantPast,
        to: .distantFuture
    )
    #expect(audioLeft.map(\.startedAt) == [80.0, 3].map(fixture.hoursAgo))
    try fixture.transcribe(waiting)
    #expect(try fixture.database.transcripts.count() == 3)
}

@Test func aBudgetTheLastDayAloneExceedsDeletesNothing() throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 100)
    for hours in [20.0, 10, 2] {
        try fixture.addVideo(hoursAgo: hours)
    }
    let start = try fixture.total()

    let report = try fixture.run(budget: start - Int64(fileBytes) * 2, deletesOldText: true)

    let budget = try #require(report.budget)
    #expect(budget.videoSegments.isEmpty)
    #expect(budget.textRecords == 0)
    #expect(budget.shortfall != nil)
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes) * 4)
    #expect(budget.summary.contains("last 24 hours"))
}

@Test func theTextSettingDeletesTheOldestTextUntilUnderBudget() throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    let start = try fixture.total()

    let line = try fixture.database.backupLine()
    let report = try fixture.run(budget: start / 2, deletesOldText: true)
    #expect(try fixture.database.recordedLine() == line)
    #expect(try !fixture.database.hasDeletionsWaitingForBackup())

    let budget = try #require(report.budget)
    #expect(budget.textRecords > 0)
    let left = try fixture.database.moments.moments(from: .distantPast, to: .distantFuture)
    #expect(left.count < 200)
    #expect(left.last?.timestamp == fixture.hoursAgo(1))
    #expect(left.first.map { $0.timestamp > fixture.hoursAgo(200) } == true)
}

@Test func theStorageLimitCountsThePinsThatGoWithTheOldestText() throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    try fixture.database.pins.insert(Pin(time: fixture.hoursAgo(201), app: "Notes", title: "Old"))
    try fixture.database.pins.insert(Pin(time: fixture.hoursAgo(1), app: "Notes", title: "New"))
    let half = try fixture.total() / 2

    let plan = try fixture.plan(budget: half, deletesOldText: true)
    #expect(plan.statusLine?.contains("the oldest text and its pins") == true)
    let report = try fixture.run(budget: half, deletesOldText: true)

    #expect(try fixture.database.pins.newest().map(\.title) == ["New"])
    #expect(report.pins == 0 && report.budget?.pins == 1)
    #expect(report.summary.contains(" text records, 1 pin, oldest first"))
}

@Test(arguments: ["full-backup-source.json", "full-backup.json", nil])
func aRecordingThatIsOnlyInTheBackupOutlivesTheCleanupForSpace(marker: String?) throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    try fixture.addVideo(hoursAgo: 150)
    func videos() throws -> [VideoSegment] {
        try fixture.database.video.segments(from: .distantPast, to: .distantFuture)
    }
    let file = try #require(try videos().first?.file)
    try fixture.media.delete(file)
    if let marker {
        let url = fixture.media.dataDirectory.appendingPathComponent(marker)
        try Data("{}".utf8).write(to: url)
    }
    let start = try fixture.total()

    if marker != nil {
        let some = try fixture.run(budget: start * 9 / 10, deletesOldText: true)
        #expect((some.budget?.textRecords ?? 0) > 0)
        #expect(try videos().map(\.file) == [file])
    }
    let report = try fixture.run(budget: start / 2, deletesOldText: true)
    let left = try fixture.database.moments.moments(from: .distantPast, to: .distantFuture)

    #expect(try videos().map(\.file) == (marker == nil ? [] : [file]))
    #expect((left.count >= 150) == (marker != nil))
    #expect(report.summary.contains("only in your Google Drive backup") == (marker != nil))
}

@Test(arguments: [true, false])
func aRestoreWithoutAReadableDateKeepsEveryRecordingForSpace(isRestored: Bool) throws {
    let fixture = try BudgetFixture()
    for hours in [150.0, 100] { try fixture.addVideo(hoursAgo: hours) }
    let start = try fixture.total()
    if isRestored {
        let url = fixture.media.dataDirectory.appendingPathComponent(RestoredBackup.fileName)
        try Data("{}".utf8).write(to: url)
    }

    let report = try fixture.run(budget: start - Int64(fileBytes) / 2)

    #expect(report.budget?.videoSegments.count == (isRestored ? 0 : 1))
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes) * (isRestored ? 2 : 1))
}

@Test(arguments: [true, false])
func theDateQuestionCountsRecordingsThatAreOnlyInTheBackup(hasBackup: Bool) throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 1_000)
    let segments = try fixture.database.video.segments(from: .distantPast, to: .distantFuture)
    try fixture.media.delete(try #require(segments.first).file)
    if hasBackup {
        let url = fixture.media.dataDirectory.appendingPathComponent(RestoredBackup.fileName)
        try Data("{}".utf8).write(to: url)
    }
    let old = try RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(videoDays: 14, audioDays: 30)
    ).oldRecordings(now: fixture.now)
    #expect(old.videos == (hasBackup ? 1 : 0))
    #expect(old.onlyInBackup == (hasBackup ? 1 : 0))
}

@Test func theDateQuestionNamesTheTextThatGoesOnceTheBackupsRecordingsAreGone() throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    try fixture.addVideo(hoursAgo: 150)
    let videos = try fixture.database.video.segments(from: .distantPast, to: .distantFuture)
    try fixture.media.delete(try #require(videos.first).file)
    try Data("{}".utf8).write(
        to: fixture.media.dataDirectory.appendingPathComponent(RestoredBackup.fileName)
    )
    let job = RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(
            videoDays: 5,
            audioDays: 5,
            budgetBytes: try fixture.total() / 2,
            deletesOldTextWhenFull: true
        )
    )

    let asked = try job.oldRecordings(now: fixture.now)
    let report = try job.run(now: fixture.now)

    #expect(asked.videos == 1 && asked.onlyInBackup == 1)
    #expect((report.budget?.textRecords ?? 0) > 0)
    #expect(asked.olderText)
}

@Test func videoThatWasNeverSentDoesNotHoldTheCleanupForSpace() throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    let start = fixture.hoursAgo(150)
    _ = try fixture.database.video.insertSegment(
        VideoSegment(
            displayID: 1,
            file: fixture.media.newRelativePath(kind: .video, date: start, fileExtension: "mp4"),
            startedAt: start,
            endedAt: start.addingTimeInterval(60),
            bytes: fileBytes,
            width: 64,
            height: 36
        )
    )
    try Data("{}".utf8).write(
        to: fixture.media.dataDirectory.appendingPathComponent(FullBackupState.fileName)
    )
    let report = try fixture.run(budget: try fixture.total() / 2, deletesOldText: true)
    #expect((report.budget?.textRecords ?? 0) > 0)
    #expect(!report.summary.contains("only in your Google Drive backup"))
}

@Test func theTextSettingRemembersARecallWindowOnDriveWhenTheListIsDamaged() throws {
    let fixture = try BudgetFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    try fixture.addLongText(moments: 200, fromHoursAgo: 230)
    let copy = try fixture.addRecallWindow(hoursAgo: 2)
    try GoogleDriveSwitch.set(true, in: fixture.folder)
    let list = fixture.folder.appendingPathComponent(DriveForgetList.fileName)
    let damaged = Data("truncated".utf8)
    try damaged.write(to: list)

    let report = try fixture.run(budget: fixture.total() * 9 / 10, deletesOldText: true)

    let budget = try #require(report.budget)
    #expect(budget.textRecords > 0)
    #expect(try !fixture.database.mediaFilePaths().contains(copy))
    #expect(budget.errors.contains { $0.contains("until it can read its list") })
    #expect(try Data(contentsOf: list) == damaged)
    try FileManager.default.removeItem(at: list)
    #expect(try DriveForgetList.loadPending(in: fixture.folder) == [copy])
}

@Test(arguments: [false, true])
func aCleanupThatCannotCommitKeepsItsRecallWindowOnDrive(forSpace: Bool) throws {
    let fixture = try BudgetFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    try fixture.addLongText(moments: 200, fromHoursAgo: 230)
    let copy = try fixture.addRecallWindow(hoursAgo: forSpace ? 2 : 190)
    try GoogleDriveSwitch.set(true, in: fixture.folder)
    let budget = try fixture.total() * 9 / 10
    try fixture.database.database.execute(
        """
        CREATE TABLE parents (id INTEGER PRIMARY KEY);
        CREATE TABLE children (
            parent INTEGER REFERENCES parents(id) DEFERRABLE INITIALLY DEFERRED
        );
        CREATE TRIGGER stuck AFTER DELETE ON moments BEGIN INSERT INTO children VALUES (1); END;
        """
    )

    if forSpace {
        let report = try fixture.run(budget: budget, deletesOldText: true)
        #expect(try #require(report.budget).errors.contains { $0.contains("FOREIGN KEY") })
    } else {
        let job = RetentionJob(
            database: fixture.database,
            mediaFolder: fixture.media,
            policy: RetentionPolicy(videoDays: 3_650, audioDays: 3_650, textDays: 9)
        )
        #expect(throws: StorageError.self) { try job.run(now: fixture.now) }
    }

    #expect(try fixture.database.moments.count() == 201)
    #expect(try fixture.database.mediaFilePaths().contains(copy))
    #expect(try FileManager.default.fileExists(atPath: fixture.media.url(for: copy).path))
    #expect(try !DriveForgetList.hasUnsureNotes(in: fixture.folder))
    #expect(try DriveForgetList.loadPending(in: fixture.folder).isEmpty)
}

@Test func aMostlyAudioHistoryOverBudgetLosesOnlyItsOldestText() throws {
    let fixture = try BudgetFixture()
    for index in 0..<3 {
        try fixture.addMoment(
            hoursAgo: 600 - Double(index),
            text: "note \(index) " + String(repeating: "lorem ipsum \(index) ", count: 40)
        )
    }
    for index in 0..<400 {
        try fixture.addSpeech(
            hoursAgo: 500 - Double(index),
            text: "speech \(index) " + String(repeating: "dolor sit amet \(index) ", count: 40)
        )
    }
    let before = try fixture.textRecords(olderThanHours: 24)
    let start = try fixture.total()

    let report = try fixture.run(budget: start * 9 / 10, deletesOldText: true)

    let budget = try #require(report.budget)
    let after = try fixture.textRecords(olderThanHours: 24)
    #expect(budget.textRecords > 3)
    #expect(budget.textRecords == before - after)
    #expect(budget.textRecords <= before / 3)
    #expect(try fixture.textRecords(olderThanHours: 200) > 0)
}

@Test func aFolderOnePercentOverBudgetLosesAFewOldRecordsNotEverySpeechRowBeforeThem() throws {
    let fixture = try BudgetFixture()
    for index in 0..<400 {
        try fixture.addSpeech(
            hoursAgo: 600 - Double(index),
            text: "speech \(index) " + String(repeating: "dolor sit amet \(index) ", count: 40)
        )
    }
    for index in 0..<50 {
        try fixture.addMoment(
            hoursAgo: 100 - Double(index),
            text: "note \(index) " + String(repeating: "lorem ipsum \(index) ", count: 40)
        )
    }
    let start = try fixture.total()

    let report = try fixture.run(budget: start * 99 / 100, deletesOldText: true)

    let budget = try #require(report.budget)
    let moments = try fixture.database.moments.moments(from: .distantPast, to: .distantFuture)
    let speech = try fixture.database.transcripts.segments(from: .distantPast, to: .distantFuture)
    #expect(budget.textRecords > 0)
    #expect(budget.textRecords <= 45)
    #expect(moments.count == 50)
    #expect(speech.count == 400 - budget.textRecords)
    #expect(speech.first?.startedAt == fixture.hoursAgo(600 - Double(budget.textRecords)))
}

@Test func underBudgetDeletesNothing() throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 1)
    try fixture.addAudio(hoursAgo: 1)

    let report = try fixture.run(budget: 1_000_000_000)

    #expect(report.budget?.videoSegments.isEmpty == true)
    #expect(report.budget?.audioSegments.isEmpty == true)
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes))
}

@Test func sizesAreSplitByStoreAndCountOnlyTheirOwnFiles() throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 2)
    try fixture.addAudio(hoursAgo: 2)
    try fixture.addAudio(hoursAgo: 3)
    try fixture.addMoment(hoursAgo: 2, text: "a short note")

    let usage = try StorageUsage.measure(
        dataDirectory: fixture.folder,
        database: fixture.database,
        now: fixture.now
    )

    #expect(usage.sizes.video == Int64(fileBytes))
    #expect(usage.sizes.audio == Int64(fileBytes) * 2)
    #expect(usage.sizes.text > 0)
    #expect(usage.sizes.vectors > 0)
    let perDay = try #require(usage.perDay)
    #expect(perDay.audio == Int64(fileBytes) * 2 * 24 / 3)
    #expect(perDay.video == Int64(fileBytes) * 24 / 3)
}

@Test func growthNeedsAnHourOfHistory() {
    var recent = RecentRows()
    recent.oldest = Date(timeIntervalSince1970: 1_000)
    recent.videoBytes = 500

    let young = StorageUsage.growth(
        StoreSizes(),
        recent: recent,
        now: Date(timeIntervalSince1970: 1_000 + 1_800)
    )

    #expect(young == nil)
    let usage = StorageUsage(sizes: StoreSizes(text: 1))
    #expect(usage.lines(budget: nil).last?.contains("not enough") == true)
}

@Test func statusLinesShowEachStoreTheTotalAndTheDaysLeft() {
    let usage = StorageUsage(
        sizes: StoreSizes(
            text: 24_100_000,
            vectors: 8_000_000,
            video: 1_200_000_000,
            audio: 300_000_000
        ),
        perDay: StoreSizes(
            text: 3_000_000,
            vectors: 1_000_000,
            video: 850_000_000,
            audio: 46_000_000
        )
    )

    let lines = usage.lines(budget: 50_000_000_000)

    #expect(
        lines == [
            "Disk use:      text 24.1 MB, vectors 8.0 MB, video 1.2 GB, audio 300.0 MB, "
                + "total 1.5 GB of 50.0 GB budget",
            "Growth:        about 900.0 MB a day (text 3.0 MB, vectors 1.0 MB, video 850.0 MB, "
                + "audio 46.0 MB), budget reached in about 53 days",
        ]
    )
}

@Test func theRetentionRunRemovesDatabaseBackupsOlderThanAWeek() throws {
    let fixture = try BudgetFixture()
    var names: [String] = []
    for days in [8.0, 2] {
        let date = fixture.now.addingTimeInterval(-days * 86_400)
        let name = "recall.db-backup-" + backupStamp(date)
        try Data("x".utf8).write(to: fixture.folder.appendingPathComponent(name))
        names.append(name)
    }

    let dry = try RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(videoDays: 14, audioDays: 30)
    ).run(now: fixture.now, dryRun: true)
    let report = try fixture.run(budget: 1_000_000_000)

    #expect(dry.backups == [names[0]])
    #expect(report.backups == [names[0]])
    #expect(report.summary.contains("Deleted 1 database backups older than 7 days"))
    let left = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
    #expect(!left.contains(names[0]))
    #expect(left.contains(names[1]))
}

func backupStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter.string(from: date)
}

private func writeBackup(in fixture: BudgetFixture, daysAgo days: Double, bytes: Int) throws
    -> String
{
    let name = "recall.db-backup-" + backupStamp(fixture.now.addingTimeInterval(-days * 86_400))
    try Data(repeating: 1, count: bytes).write(to: fixture.folder.appendingPathComponent(name))
    try Data(repeating: 1, count: 10).write(
        to: fixture.folder.appendingPathComponent(name + "-wal")
    )
    return name
}

@Test func upgradeCopiesAndUnmergedWritesCountTowardDiskUse() throws {
    let fixture = try BudgetFixture()
    try fixture.addMoment(hoursAgo: 30, text: "a note")
    let before = try fixture.total()
    _ = try writeBackup(in: fixture, daysAgo: 2, bytes: 5_000)
    let usage = try StorageUsage.measure(
        dataDirectory: fixture.folder,
        database: fixture.database,
        now: fixture.now
    )

    let notes = StorageNotes.lines(in: fixture.folder, purgePending: false)
    let line = try #require(notes.first { $0.hasPrefix("Backup:") })
    #expect(line.contains("local time"))
    #expect(line.contains("recall delete"))
    #expect(usage.sizes.backups == 5_010)
    #expect(usage.sizes.journal <= DatabaseUpgrade.journalBytes(in: fixture.folder))
    #expect(usage.sizes.total >= before + 5_010)
    #expect(usage.lines(budget: nil)[0].contains("copies from before an upgrade"))
}

@Test func anOverBudgetRunDeletesUpgradeCopiesBeforeAnyRecording() throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 100)
    try fixture.addVideo(hoursAgo: 50)
    let start = try fixture.total()
    let name = try writeBackup(in: fixture, daysAgo: 2, bytes: fileBytes)

    let dry = try RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(videoDays: 3_650, audioDays: 3_650, budgetBytes: start)
    ).run(now: fixture.now, dryRun: true)
    let report = try fixture.run(budget: start)

    #expect(dry.budget?.backups == [name])
    #expect(dry.budget?.videoSegments.isEmpty == true)
    let budget = try #require(report.budget)
    #expect(budget.backups == [name])
    #expect(budget.videoSegments.isEmpty)
    #expect(budget.summary.contains("Deleted 1 database copy from before an upgrade"))
    #expect(!budget.isOver)
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes) * 2)
    let left = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
    #expect(!left.contains { $0.hasPrefix("recall.db-backup-") })
}

@Test func aDryRunAfterUpgradeCopiesSkipsVideoTheAgeLimitAlreadyDeletes() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80, 60] {
        try fixture.addVideo(hoursAgo: hours)
    }
    let start = try fixture.total()
    _ = try writeBackup(in: fixture, daysAgo: 2, bytes: fileBytes)

    let dry = try RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(
            videoDays: 4,
            audioDays: 3_650,
            budgetBytes: start - Int64(fileBytes) * 3 / 2
        )
    ).run(now: fixture.now, dryRun: true)

    #expect(dry.videoSegments.map(\.startedAt) == [fixture.hoursAgo(100)])
    let budget = try #require(dry.budget)
    #expect(budget.backups.count == 1)
    #expect(budget.videoSegments.map(\.startedAt) == [fixture.hoursAgo(80)])
}

@Test func aDryRunAfterUpgradeCopiesListsTheVideoTheRealRunDeletes() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80, 60] {
        try fixture.addVideo(hoursAgo: hours)
    }
    let start = try fixture.total()
    _ = try writeBackup(in: fixture, daysAgo: 2, bytes: fileBytes)
    let job = RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(
            videoDays: 4,
            audioDays: 3_650,
            budgetBytes: start - Int64(fileBytes) * 3 / 2
        )
    )

    let dry = try job.run(now: fixture.now, dryRun: true)
    let real = try job.run(now: fixture.now)

    #expect(dry.videoSegments.map(\.startedAt) == real.videoSegments.map(\.startedAt))
    let planned = try #require(dry.budget)
    let deleted = try #require(real.budget)
    #expect(!deleted.videoSegments.isEmpty)
    #expect(planned.videoSegments.map(\.startedAt) == deleted.videoSegments.map(\.startedAt))
}

@Test func theRetentionRunFitsTheBudgetToFreeDiskSpace() throws {
    let fixture = try BudgetFixture()
    try fixture.addVideo(hoursAgo: 100)
    let policy = RetentionPolicy(
        videoDays: 3_650,
        audioDays: 3_650,
        budgetBytes: 50_000_000_000,
        fitsFreeSpace: true
    )

    func run(free: Int64?) throws -> Int64? {
        try RetentionJob(
            database: fixture.database,
            mediaFolder: fixture.media,
            policy: policy,
            freeSpace: { _ in free }
        ).run(now: fixture.now, dryRun: true).budget?.budget
    }

    let fitted = try #require(try run(free: 8_000_000_000))
    #expect(fitted >= 2_000_000_000 && fitted < 2_010_000_000)
    #expect(try run(free: nil) == 50_000_000_000)
}

@Test func aDryRunShowsWhatTheBudgetWouldDeleteAndDeletesNothing() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80, 60] {
        try fixture.addVideo(hoursAgo: hours)
    }
    let start = try fixture.total()

    let report = try RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(
            videoDays: 3_650,
            audioDays: 3_650,
            budgetBytes: start - Int64(fileBytes) * 3 / 2
        )
    ).run(now: fixture.now, dryRun: true)

    let budget = try #require(report.budget)
    #expect(budget.dryRun)
    #expect(budget.videoSegments.map(\.startedAt) == [100.0, 80].map(fixture.hoursAgo))
    #expect(budget.summary.contains("Would delete 2 video files"))
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes) * 3)
}

@Test func deletingOldTextForTheBudgetAlsoRemovesTheFilesOfMediaInThatRange() throws {
    let fixture = try BudgetFixture()
    try fixture.addLongText(moments: 200, fromHoursAgo: 200)
    let start = fixture.hoursAgo(40)
    let path = try fixture.write(.video, at: start, fileExtension: "mov")
    _ = try fixture.database.video.insertSegment(
        VideoSegment(
            displayID: 1,
            file: path,
            startedAt: start,
            endedAt: fixture.hoursAgo(23.9),
            bytes: fileBytes,
            width: 2,
            height: 2
        )
    )
    try fixture.database.purgeDeletedContent(textDeleted: false)
    let sizes = try StorageUsage.measure(
        dataDirectory: fixture.folder,
        database: fixture.database,
        now: fixture.now
    ).sizes

    let report = try fixture.run(
        budget: sizes.total - (sizes.text + sizes.vectors) * 85 / 100,
        deletesOldText: true
    )

    let budget = try #require(report.budget)
    #expect(budget.textRecords > 0)
    #expect(budget.videoSegments.map(\.file) == [path])
    #expect(fixture.media.bytes(of: .video) == 0)
}

@Test func aFileThatCannotBeDeletedIsReportedAndTheRestOfTheReportKept() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80] {
        try fixture.addVideo(hoursAgo: hours)
    }
    let start = try fixture.total()
    let first = try #require(
        try fixture.database.video.segments(from: .distantPast, to: .distantFuture).first
    )
    let day = try fixture.media.url(for: first.file).deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: day.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: day.path)
    }

    let report = try fixture.run(budget: start - Int64(fileBytes) * 3 / 2)

    let budget = try #require(report.budget)
    #expect(budget.videoSegments.count == 2)
    #expect(budget.errors.count == 1)
    #expect(budget.summary.contains("It stopped on an error"))
}

@Test func uncheckpointedGrowthCountsOnlyOnceInTheBudget() throws {
    let fixture = try BudgetFixture()
    try fixture.addMoment(hoursAgo: 2, text: String(repeating: "garden ", count: 8_000))
    let usage = try StorageUsage.measure(
        dataDirectory: fixture.folder,
        database: fixture.database,
        growth: false
    )
    let main = fixture.folder.appendingPathComponent(RecallDatabase.fileName)
    let mainSize = try #require(try main.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    let journal = DatabaseUpgrade.journalBytes(in: fixture.folder)
    let live = usage.sizes.text + usage.sizes.vectors
    try #require(journal > 0)
    try #require(live > Int64(mainSize))
    #expect(usage.sizes.total == Int64(mainSize) + journal)
    #expect(usage.sizes.journal > 0)
}

@Test func aRunThatKeepsMediaDeletesNoRecordings() throws {
    let fixture = try BudgetFixture()
    for hours in [100.0, 80] {
        try fixture.addVideo(hoursAgo: hours)
    }
    let start = try fixture.total()
    let job = RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(
            videoDays: 3,
            audioDays: 3_650,
            budgetBytes: start - Int64(fileBytes) / 2
        )
    )

    let kept = try job.run(now: fixture.now, keepsMedia: true)

    #expect(kept.videoSegments.isEmpty)
    #expect(kept.budget?.videoSegments.isEmpty == true)
    #expect(fixture.media.bytes(of: .video) == Int64(fileBytes) * 2)
    #expect(try fixture.database.video.segments(from: .distantPast, to: fixture.now).count == 2)
}
