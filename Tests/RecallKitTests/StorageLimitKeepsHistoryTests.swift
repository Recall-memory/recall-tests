import Foundation
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallStorage

private let gigabyte: Int64 = 1_000_000_000

private struct History {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-limit-keeps-\(UUID().uuidString)")
    let database: RecallDatabase
    let media: MediaFolder
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let pieceBytes: Int64

    init(videoPerDay: Int64, days: Int) throws {
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: folder.appendingPathComponent(RecallDatabase.fileName).path
        )
        media = MediaFolder(dataDirectory: folder)
        pieceBytes = videoPerDay / 8
        for day in 0..<days {
            for piece in 0..<8 { try addVideo(at: Double(-day * 24 - piece - 1)) }
            try addAudio(at: Double(-day * 24) - 1.5)
            try addText(at: Double(-day * 24 - 2), "generated note from day \(day)")
        }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func date(_ hours: Double) -> Date { start.addingTimeInterval(hours * 3_600) }

    func sparse(_ kind: MediaKind, _ date: Date, _ bytes: Int64, _ type: String) throws
        -> String
    {
        let path = media.newRelativePath(kind: kind, date: date, fileExtension: type)
        let url = try media.url(for: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(bytes))
        try file.close()
        return path
    }

    func addVideo(at hours: Double, bytes: Int64? = nil) throws {
        let bytes = bytes ?? pieceBytes
        _ = try database.video.insertSegment(
            VideoSegment(
                displayID: 1,
                file: try sparse(.video, date(hours), bytes, "mov"),
                startedAt: date(hours),
                endedAt: date(hours).addingTimeInterval(300),
                bytes: Int(bytes),
                width: 2,
                height: 2
            )
        )
    }

    func addAudio(at hours: Double) throws {
        let segment = try database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: try sparse(.audio, date(hours), 9_000_000, "m4a"),
                startedAt: date(hours),
                endedAt: date(hours).addingTimeInterval(20),
                bytes: 9_000_000
            )
        )
        _ = try database.transcripts.insert(
            TranscriptRecord(
                audioSegmentID: segment.id,
                stream: .mic,
                startedAt: segment.startedAt,
                endedAt: segment.endedAt,
                text: "generated words"
            )
        )
    }

    func addText(at hours: Double, _ text: String) throws {
        try database.moments.insert(
            Moment(
                timestamp: date(hours),
                appName: "Notes",
                bundleID: "com.apple.Notes",
                windowTitle: "Generated",
                text: text,
                source: .accessibility
            )
        )
    }

    func videoFiles() throws -> Set<String> {
        let files = try database.video.segments(from: .distantPast, to: .distantFuture).map(\.file)
        return try Set(
            files.filter { FileManager.default.fileExists(atPath: try media.url(for: $0).path) }
        )
    }

    func audioCount() throws -> Int {
        try database.audioSegments.segments(from: .distantPast, to: .distantFuture).count
    }

    func textCount() throws -> Int {
        try database.moments.moments(from: .distantPast, to: .distantFuture).count
    }

    func used() throws -> Int64 {
        _ = try database.purgeDeletedContent(textDeleted: false)
        return try StorageUsage.measure(
            dataDirectory: folder,
            database: database,
            now: start,
            growth: false
        ).sizes.total
    }

    @discardableResult
    func clean(
        _ policy: RetentionPolicy = automatic(),
        at hours: Double = 0,
        after mark: CleanupMark? = nil,
        dryRun: Bool = false,
        keepsMedia: Bool = false,
        free: Int64?,
        meanwhile: @escaping @Sendable () -> Void = {}
    ) throws -> RetentionReport {
        try RetentionJob(
            database: database,
            mediaFolder: media,
            policy: policy,
            lastCleanup: mark,
            freeSpace: { _ in
                meanwhile()
                return free
            }
        ).run(now: date(hours), dryRun: dryRun, keepsMedia: keepsMedia)
    }

    @discardableResult
    func clean(
        _ schedule: inout RetentionSchedule,
        _ policy: RetentionPolicy = automatic(),
        at hours: Double,
        keepsMedia: Bool = false,
        free: Int64?
    ) throws -> RetentionReport {
        let report = try clean(
            policy,
            at: hours,
            after: schedule.mark,
            keepsMedia: keepsMedia,
            free: free
        )
        schedule.finished(report, startedAt: date(hours))
        return report
    }
}

private func automatic(oldText: Bool? = nil) -> RetentionPolicy { policy(nil, oldText: oldText) }

private func policy(_ limitGB: Double?, oldText: Bool? = nil) -> RetentionPolicy {
    var config = RecallConfig(
        dataDirectory: FileManager.default.temporaryDirectory,
        transcriptionTier: .heavy
    )
    config.storage.budgetGB = limitGB
    config.storage.deleteOldTextWhenFull = oldText
    return .resolve(config: config, hardware: .heavy)
}

@Test(arguments: [30, 5, 1, 0])
func aLowDiskDoesNotDeleteTheHistoryAlreadyThere(freeGB: Int64) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 13)
    defer { history.remove() }
    let before = try history.videoFiles()

    try history.clean(free: freeGB * gigabyte)

    #expect(try history.videoFiles() == before)
    #expect(try history.audioCount() == 13)
    #expect(try history.textCount() == 13)
}

@Test func aDiskThatIsFullForAnHourCostsNothing() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 13)
    defer { history.remove() }
    let before = try history.videoFiles()

    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: 200 * gigabyte)
    try history.clean(&schedule, at: 6, free: gigabyte)
    try history.clean(&schedule, at: 12, free: 200 * gigabyte)

    #expect(try history.videoFiles() == before)
}

@Test func aDiskThatStaysFullDoesNotWearTheHistoryAway() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 12)
    defer { history.remove() }
    let before = try history.videoFiles()

    var schedule = RetentionSchedule()
    for run in 0..<5 { try history.clean(&schedule, at: Double(run * 6), free: gigabyte) }

    #expect(try history.videoFiles() == before)
}

@Test func onALowDiskRecallStopsGrowing() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    let before = try history.videoFiles()
    let used = try history.used()
    var added = 0

    for run in 1...4 {
        for piece in 0..<2 {
            try history.addVideo(at: Double(run * 6 - piece - 1))
            added += 1
        }
        try history.clean(&schedule, at: Double(run * 6), free: gigabyte)
        #expect(try history.used() <= used + history.pieceBytes * 11 / 10)
    }

    let lost = before.subtracting(try history.videoFiles()).count
    #expect(before.count == 88)
    #expect(lost == added || lost == added - 1)
}

@Test(arguments: [nil, 20.0])
func playedRecordingsFromBeforeARestoreStayAndCostNoNewerOnes(limitGB: Double?) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 7)
    defer { history.remove() }
    try RestoredBackup(account: "made-up", backup: UUID(), restoredAt: history.date(-200))
        .save(in: history.folder)
    var schedule = RetentionSchedule()
    try history.clean(&schedule, policy(limitGB), at: 0, free: gigabyte)
    let newer = try history.videoFiles()
    #expect(newer.count == 56)
    for piece in 0..<8 { try history.addVideo(at: -210 - Double(piece)) }
    let played = try history.videoFiles().subtracting(newer)

    for run in 1...3 {
        try history.clean(&schedule, policy(limitGB), at: Double(run * 6), free: 0)
        #expect(try history.videoFiles() == newer.union(played))
    }
    var added = 0
    for run in 4...7 {
        for piece in 0..<2 {
            try history.addVideo(at: Double(run * 6 - piece - 1))
            added += 1
        }
        try history.clean(&schedule, policy(limitGB), at: Double(run * 6), free: 0)
        let left = try history.videoFiles()
        #expect(played.isSubset(of: left))
        #expect(newer.subtracting(left).count <= added)
    }
    #expect(try !newer.isSubset(of: history.videoFiles()))
}

@Test func textThatCannotBeDeletedDoesNotCostTheVideo() throws {
    let history = try History(videoPerDay: 160_000_000, days: 13)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    let before = try history.videoFiles()
    let used = try history.used()
    #expect(before.count == 104)
    var random = SystemRandomNumberGenerator()
    for note in 0..<100 {
        let words = (0..<8_000).map { _ in String(random.next() as UInt32, radix: 36) }
        try history.addText(at: 1 + Double(note) / 100, words.joined(separator: " "))
    }
    let added = try history.used() - used
    #expect(added > 5_000_000)

    try history.clean(&schedule, at: 6, free: gigabyte)

    #expect(try history.videoFiles() == before)
    #expect(try history.textCount() == 113)
}

@Test func oldTextAlsoStaysOnALowDiskWhenItMayBeDeleted() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 13)
    defer { history.remove() }
    let before = try history.videoFiles()

    try history.clean(automatic(oldText: true), free: gigabyte)

    #expect(try history.videoFiles() == before)
    #expect(try history.textCount() == 13)
}

@Test func aLowDiskStillKeepsTheLargestAutomaticLimit() throws {
    let history = try History(videoPerDay: 4_800_000_000, days: 13)
    defer { history.remove() }

    try history.clean(free: gigabyte)

    let used = try history.used()
    #expect(used <= 50 * gigabyte && used > 50 * gigabyte - history.pieceBytes)
}

@Test(arguments: [200, 1])
func aLimitSetByHandIsFollowedWhateverTheFreeSpace(freeGB: Int64) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 13)
    defer { history.remove() }
    let before = try history.videoFiles()

    try history.clean(policy(50), free: freeGB * gigabyte)
    #expect(try history.videoFiles() == before)

    try history.clean(policy(20), free: freeGB * gigabyte)
    let used = try history.used()
    #expect(used <= 20 * gigabyte && used > 20 * gigabyte - history.pieceBytes)
}

@Test func whatIsPastItsDateStillGoesOnALowDisk() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 16)
    defer { history.remove() }

    try history.clean(free: gigabyte)

    #expect(try history.videoFiles().count == 14 * 8)
}

@Test func aRestartOnALowDiskDeletesNothing() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    for piece in 0..<4 { try history.addVideo(at: Double(5 - piece)) }
    let before = try history.videoFiles()

    try history.clean(at: 6, free: gigabyte)

    #expect(try history.videoFiles() == before)
}

@Test(arguments: [(0.0, 0), (40, 0), (-40, 16)])
func aWrongMarkCostsNoMoreThanWasRecordedSince(markedAt hours: Double, lost: Int) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    let before = try history.videoFiles()

    try history.clean(
        at: 6,
        after: CleanupMark(at: history.date(hours), used: 1),
        free: gigabyte
    )

    #expect(before.subtracting(try history.videoFiles()).count == lost)
}

@Test func whatExpiredMakesRoomForWhatWasAdded() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 14)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    for piece in 0..<4 { try history.addVideo(at: Double(23 - piece)) }

    let report = try history.clean(&schedule, at: 24, free: gigabyte)

    #expect(report.videoSegments.count == 8)
    #expect(report.budget?.videoSegments.isEmpty == true)
}

@Test func theMarkMovesUnlessACleanupHadNoPlan() {
    var schedule = RetentionSchedule()
    let first = Date(timeIntervalSince1970: 1_800_000_000)
    let later = first.addingTimeInterval(21_600)
    var report = RetentionReport(policy: automatic(), dryRun: false)
    schedule.finished(report, startedAt: first)
    #expect(schedule.mark == nil)

    report.budget = BudgetReport(budget: 90, before: 80, after: 80, deletesOldText: false)
    schedule.finished(report, startedAt: first)
    #expect(schedule.mark == CleanupMark(at: first, used: 80))

    report.budget = BudgetReport(budget: 90, before: 0, after: 0, deletesOldText: false)
    report.budget?.errors = ["database or disk is full"]
    schedule.finished(report, startedAt: later)
    report.budget = nil
    schedule.finished(report, startedAt: later)
    #expect(schedule.mark == CleanupMark(at: first, used: 80))

    report.budget = BudgetReport(budget: 80, before: 95, after: 95, deletesOldText: false)
    schedule.finished(report, startedAt: later)
    #expect(schedule.mark == CleanupMark(at: later, used: 80))

    report.budget?.errors = ["an old copy could not be deleted"]
    report.budget?.leftOver = 5
    schedule.finished(report, startedAt: later.addingTimeInterval(60))
    #expect(
        schedule.mark
            == CleanupMark(at: later.addingTimeInterval(60), used: 80, leftOver: 5)
    )
}

@Test func aLastingErrorAndAWrongSizeCostNoMoreThanWasRecorded() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 10)
    defer { history.remove() }
    let before = try history.videoFiles()
    var schedule = RetentionSchedule()
    var first = try history.clean(at: 0, free: gigabyte)
    first.budget?.after = gigabyte
    first.budget?.errors = ["an old copy could not be deleted"]
    schedule.finished(first, startedAt: history.date(0))
    #expect(schedule.mark?.used == gigabyte)

    for run in 1...4 {
        try history.addVideo(at: Double(run * 6) - 3)
        var report = try history.clean(at: Double(run * 6), after: schedule.mark, free: gigabyte)
        report.budget?.errors = ["an old copy could not be deleted"]
        schedule.finished(report, startedAt: history.date(Double(run * 6)))
    }

    #expect((3...4).contains(before.subtracting(try history.videoFiles()).count))
}

@Test func whatIsWrittenDuringACleanupCostsNothing() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    let before = try history.videoFiles()

    for start in 0..<3 {
        try history.clean(at: Double(start), free: gigabyte) {
            try? history.addVideo(at: Double(start) - 0.5)
        }
    }

    #expect(before.isSubset(of: try history.videoFiles()))
}

@Test func aSizeReadTooSmallCostsNothing() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    let before = try history.videoFiles()
    let folders = Set(
        try before.map { try history.media.url(for: $0).deletingLastPathComponent().path }
    )
    @Sendable func allow(_ permissions: Int) {
        for folder in folders {
            try? FileManager.default.setAttributes(
                [.posixPermissions: permissions],
                ofItemAtPath: folder
            )
        }
    }
    let whole = try history.used()
    allow(0)
    defer { allow(0o700) }
    #expect(try history.used() < whole / 2)

    try history.clean(free: gigabyte) { allow(0o700) }
    #expect(try history.videoFiles() == before)

    var schedule = RetentionSchedule()
    allow(0)
    try history.clean(&schedule, at: 0, free: gigabyte)
    allow(0o700)
    #expect(try #require(schedule.mark).used < whole / 2)
    try history.clean(&schedule, at: 6, free: gigabyte)
    #expect(try history.videoFiles() == before)
}

@Test(arguments: [(150_000_000, 12, 5), (90_000_000, 12, 3), (30_000_000, 5, 0)])
func whatIsLeftOverCountsTowardTheNextCleanup(added: Int64, runs: Int, lost: Int) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 10)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    let before = try history.videoFiles()
    let used = try history.used()

    for run in 1...runs {
        try history.addVideo(at: Double(run * 6) - 3, bytes: added)
        try history.clean(&schedule, at: Double(run * 6), free: gigabyte)
    }

    let gone = before.subtracting(try history.videoFiles()).count
    #expect(gone == lost)
    #expect(try history.used() <= used + history.pieceBytes + 5_000_000)
}

@Test func onlyWhatWasPlannedIsLeftOverWhenTheSizeChangesDuringACleanup() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    let used = try history.used()
    let before = try history.videoFiles()
    var schedule = RetentionSchedule()
    var report = RetentionReport(policy: automatic(), dryRun: false)
    report.budget = BudgetReport(
        budget: used / 2,
        before: used / 2 + 400_000_000,
        after: used,
        deletesOldText: false
    )
    report.budget?.keepsHistory = true
    report.budget?.leftOver = 50_000_000
    schedule.finished(report, startedAt: history.date(0))
    #expect(
        schedule.mark
            == CleanupMark(at: history.date(0), used: used / 2, leftOver: 50_000_000)
    )

    try history.addVideo(at: 5)
    let next = try history.clean(&schedule, at: 6, free: gigabyte)

    #expect(before.subtracting(try history.videoFiles()).count == 1)
    #expect(next.budget?.leftOver == 50_000_000)
}

@Test(arguments: [false, true])
func whatGoogleDriveHeldBackIsNotDeletedAllAtOnceLater(signsInAgain: Bool) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 9)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, keepsMedia: true, free: gigabyte)
    for run in 1...8 {
        for piece in 0..<2 { try history.addVideo(at: Double(run * 6 - piece - 1)) }
        let report = try history.clean(
            &schedule,
            at: Double(run * 6),
            keepsMedia: true,
            free: gigabyte
        )
        #expect(report.budget?.videoSegments.isEmpty == true)
        #expect(schedule.mark?.leftOver == 0)
    }
    let before = try history.videoFiles()
    #expect(before.count == 88)
    try history.addVideo(at: 53)

    if signsInAgain {
        let planned = try history.clean(
            at: 54,
            after: schedule.mark,
            dryRun: true,
            free: gigabyte
        )
        #expect(MediaArchiver.files(goingIn: planned).count == 1)
    } else {
        try history.clean(&schedule, at: 54, free: gigabyte)
        #expect(before.subtracting(try history.videoFiles()).count == 1)
    }
}

@Test func aBigImportOrAClockChangeCostsNoMoreThanWasRecorded() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    for piece in 0..<20 { try history.addVideo(at: -30.5 - Double(piece)) }
    try history.addVideo(at: 5)
    let imported = try history.videoFiles()

    try history.clean(&schedule, at: 6, free: gigabyte)
    #expect(imported.subtracting(try history.videoFiles()).count == 1)

    let kept = try history.videoFiles()
    let turnedBack = CleanupMark(at: history.date(-200), used: try history.used())
    try history.clean(at: 6, after: turnedBack, free: gigabyte)
    #expect(try history.videoFiles() == kept)
}

@Test func upgradeCopiesStillGoFirstOnALowDisk() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    let before = try history.videoFiles()
    let copy = history.folder.appendingPathComponent(
        "recall.db-backup-" + backupStamp(history.date(-24))
    )
    try Data(repeating: 1, count: 1_000_000).write(to: copy)

    let report = try history.clean(free: gigabyte)

    #expect(!FileManager.default.fileExists(atPath: copy.path))
    #expect(report.budget?.backups == [copy.lastPathComponent])
    #expect(report.summary.contains("Deleted 1 database copy from before an upgrade"))
    #expect(try history.videoFiles() == before)
}

@Test func theNoteSaysWhatTheLimitDeletedAndWhatToDo() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 13)
    defer { history.remove() }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    func note(_ report: RetentionReport) -> String? {
        report.limitNote(calendar: calendar, locale: Locale(identifier: "en_US"))
    }
    func expected(_ report: RetentionReport, _ advice: String, above: Int) throws -> String {
        let newest = try #require(report.budget?.videoSegments.map(\.startedAt).max())
        let day = calendar.component(.day, from: newest)
        return "Recall reached its storage limit and deleted video from January \(day) and "
            + "earlier. To keep more, \(advice)set storage.budgetGB above \(above) in "
            + "config.json and reopen Recall."
    }

    var schedule = RetentionSchedule()
    #expect(note(try history.clean(&schedule, at: 0, free: gigabyte)) == nil)
    #expect(schedule.limitNote == nil)
    for piece in 0..<4 { try history.addVideo(at: Double(5 - piece)) }
    let low = try history.clean(&schedule, at: 6, free: gigabyte)
    #expect(try note(low) == expected(low, "free up space, or ", above: 37))
    let short = try #require(note(low).map(RetentionReport.withoutAdvice))
    #expect(short.hasSuffix(" and earlier.") && short.contains("deleted video from January"))

    #expect(schedule.limitNote?.contains("To keep more, free up space, or set") == true)
    var failed = low
    failed.budget = BudgetReport(
        budget: 50 * gigabyte,
        before: 0,
        after: 0,
        deletesOldText: false
    )
    schedule.finished(failed, startedAt: history.date(7))
    #expect(schedule.limitNote?.contains("To keep more, free up space, or set") == true)
    try history.clean(&schedule, at: 12, free: 200 * gigabyte)
    #expect(schedule.limitNote?.contains("deleted video from") == true)
    #expect(schedule.limitNote?.contains("To keep more, set storage.budgetGB above 50") == true)

    let byHand = try history.clean(policy(20), at: 6, free: gigabyte)
    #expect(try note(byHand) == expected(byHand, "", above: 20))
}

@Test func theNoteNamesSoundAndTextAndStaysAwayWithoutADeletion() throws {
    let day = Date(timeIntervalSince1970: 1_800_000_000)
    var report = RetentionReport(policy: automatic(), dryRun: false)
    report.budget = BudgetReport(budget: 90, before: 95, after: 95, deletesOldText: true)
    #expect(report.limitNote() == nil)

    report.videoSegments = [
        VideoSegment(
            displayID: 1,
            file: "a",
            startedAt: day,
            endedAt: day,
            bytes: 1,
            width: 2,
            height: 2
        )
    ]
    #expect(report.limitNote() == nil)

    report.budget?.newestDeleted = day
    report.budget?.audioSegments = [
        AudioSegment(stream: .mic, file: "b", startedAt: day, endedAt: day, bytes: 1)
    ]
    #expect(report.limitNote()?.contains("deleted sound from") == true)
    report.budget?.textRecords = 1
    #expect(report.limitNote()?.contains("deleted sound and text from") == true)
    report.budget?.videoSegments = report.videoSegments
    #expect(report.limitNote()?.contains("deleted video, sound and text from") == true)
    report.budget?.dryRun = true
    #expect(report.limitNote() == nil)
}

@Test func aDryRunSaysWhatACleanupWithTheSameMarkDeletes() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    for piece in 0..<4 { try history.addVideo(at: Double(5 - piece)) }

    var mark = try #require(schedule.mark)
    mark.used -= 100_000_000

    let planned = try history.clean(at: 6, after: mark, dryRun: true, free: gigabyte)
    let done = try history.clean(at: 6, after: mark, free: gigabyte)

    #expect(planned.budget?.videoSegments.map(\.file) == done.budget?.videoSegments.map(\.file))
    #expect(done.budget?.videoSegments.count == 4)
}

@Test func manyRestartsOnAFullDiskDeleteNothingMore() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: 0)
    for piece in 0..<4 { try history.addVideo(at: Double(5 - piece)) }
    try history.clean(&schedule, at: 6, free: 0)
    let before = try history.videoFiles()

    for restart in 0..<6 {
        var restarted = RetentionSchedule()
        try history.clean(&restarted, at: 6 + Double(restart) / 10, free: 0)
    }

    #expect(try history.videoFiles() == before)
}

extension History {
    @discardableResult
    fileprivate func addUnlisted(_ count: Int, bytes: Int64) throws -> [URL] {
        let urls = try (0..<count).map { piece in
            let made = date(-72 - Double(piece))
            let kind = piece.isMultiple(of: 3) ? MediaKind.audio : .video
            let url = try media.url(for: sparse(kind, made, bytes, "mov"))
            try FileManager.default.setAttributes(
                [.creationDate: made, .modificationDate: made],
                ofItemAtPath: url.path
            )
            return url
        }
        try FileManager.default.setAttributes(
            [.creationDate: date(-60)],
            ofItemAtPath: folder.appendingPathComponent(RecallDatabase.fileName).path
        )
        return urls
    }
}

private func daysLeftAfterCleanups(
    unlisted count: Int,
    _ policy: RetentionPolicy,
    free: Int64
) throws -> (video: [Date], audio: [Date], text: [Date], unlisted: Bool) {
    let history = try History(videoPerDay: 1_600_000_000, days: 5)
    defer { history.remove() }
    let unlisted = count == 0 ? [] : try history.addUnlisted(count, bytes: 5 * gigabyte)
    var schedule = RetentionSchedule()
    for run in 0..<4 {
        let hours = Double(run * 6)
        if run > 0 {
            for piece in 1...3 { try history.addVideo(at: hours - Double(piece)) }
            try history.addAudio(at: hours - 1.5)
            try history.addText(at: hours - 2, "generated note from run \(run)")
        }
        let report = try history.clean(&schedule, policy, at: hours, free: free)
        #expect(report.earlierRecordings == count)
        #expect(report.budget?.errors == [])
    }
    let database = history.database
    return (
        try database.video.segments(from: .distantPast, to: .distantFuture)
            .map(\.startedAt).sorted(),
        try database.audioSegments.segments(from: .distantPast, to: .distantFuture)
            .map(\.startedAt).sorted(),
        try database.moments.moments(from: .distantPast, to: .distantFuture)
            .map(\.timestamp).sorted(),
        allThere(unlisted)
    )
}

@Test(arguments: [nil, 6.0, 20.0], [200, 1])
func newRecordingsStayTheSameWithOrWithoutUnlistedOnes(limitGB: Double?, freeGB: Int64) throws {
    let policy = policy(limitGB, oldText: true)
    let without = try daysLeftAfterCleanups(unlisted: 0, policy, free: freeGB * gigabyte)
    let with = try daysLeftAfterCleanups(unlisted: 12, policy, free: freeGB * gigabyte)

    #expect(with.video == without.video)
    #expect(with.audio == without.audio)
    #expect(with.text == without.text)
    #expect(with.unlisted)
    let isTight = limitGB == 6 || (limitGB == nil && freeGB == 1)
    #expect((without.video.count < 49) == isTight)
}

@Test func unlistedRecordingsThatCannotBeReadCostNothingNew() throws {
    let history = try History(videoPerDay: 1_600_000_000, days: 5)
    defer { history.remove() }
    let unlisted = try history.addUnlisted(12, bytes: 5 * gigabyte)
    let before = try history.videoFiles()
    let folders = Set(unlisted.map { $0.deletingLastPathComponent().path })
    func allow(_ permissions: Int) throws {
        for folder in folders {
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions],
                ofItemAtPath: folder
            )
        }
    }
    try allow(0)
    defer { try? allow(0o700) }

    let closed = try history.clean(policy(20, oldText: true), free: 200 * gigabyte)
    try allow(0o700)
    let open = try history.clean(policy(20, oldText: true), free: 200 * gigabyte)

    #expect(closed.budget?.before ?? .max < 20 * gigabyte)
    #expect(open.budget?.before ?? .max < 20 * gigabyte)
    #expect(open.earlierRecordings == 12)
    #expect(try history.videoFiles() == before)
    #expect(try history.audioCount() == 5)
    #expect(try history.textCount() == 5)
    #expect(allThere(unlisted))
}

@Test func aLinkedVideoFolderCountsOnlyWhatTheHistoryLists() throws {
    let history = try History(videoPerDay: 1_600_000_000, days: 5)
    let elsewhere = history.folder.appendingPathExtension("elsewhere")
    defer {
        history.remove()
        try? FileManager.default.removeItem(at: elsewhere)
    }
    let unlisted = try history.addUnlisted(12, bytes: 5 * gigabyte)
    let place = history.media.root.appendingPathComponent(MediaKind.video.rawValue)
    try FileManager.default.moveItem(at: place, to: elsewhere)
    try FileManager.default.createSymbolicLink(at: place, withDestinationURL: elsewhere)
    let own = elsewhere.appendingPathComponent("holiday.mov")
    try Data(repeating: 1, count: 1_000).write(to: own)
    let made = history.date(-1_000)
    try FileManager.default.setAttributes(
        [.creationDate: made, .modificationDate: made],
        ofItemAtPath: own.path
    )
    let before = try history.videoFiles()
    #expect(before.count == 40)

    let roomy = try history.clean(policy(20), free: 200 * gigabyte)
    #expect(roomy.budget?.before ?? 0 > 8 * gigabyte)
    #expect(roomy.budget?.before ?? .max < 9 * gigabyte)
    #expect(roomy.earlierRecordings == 4)
    #expect(try history.videoFiles() == before)

    try history.clean(policy(6), free: 200 * gigabyte)
    #expect(try history.videoFiles().count == 29)
    try RecentDeleter(database: history.database, mediaFolder: history.media)
        .delete(from: made - 60, to: made + 60)
    #expect(allThere(unlisted + [own]))
}

private func allThere(_ urls: [URL]) -> Bool {
    urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
}

@Test(arguments: [nil, 20.0], [200, 1])
func unlistedRecordingsLargerThanTheLimitCostNothingNew(limitGB: Double?, freeGB: Int64) throws {
    let history = try History(videoPerDay: 1_600_000_000, days: 5)
    defer { history.remove() }
    let unlisted = try history.addUnlisted(12, bytes: 5 * gigabyte)
    let before = try history.videoFiles()
    #expect(try history.used() > 60 * gigabyte)

    var schedule = RetentionSchedule()
    for run in 0..<3 {
        let report = try history.clean(
            &schedule,
            policy(limitGB, oldText: true),
            at: Double(run * 6),
            free: freeGB * gigabyte
        )
        #expect(report.earlierRecordings == 12)
        #expect(report.budget?.before ?? .max < 20 * gigabyte)
        #expect(report.budget?.errors == [])
    }

    #expect(try history.videoFiles() == before)
    #expect(try history.audioCount() == 5)
    #expect(try history.textCount() == 5)
    #expect(allThere(unlisted))
}

@Test func unlistedRecordingsAreNotGrowth() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    var schedule = RetentionSchedule()
    try history.clean(&schedule, at: 0, free: gigabyte)
    let mark = try #require(schedule.mark)
    let before = try history.videoFiles()

    let unlisted = try history.addUnlisted(12, bytes: 5 * gigabyte)
    try history.clean(&schedule, at: 6, free: gigabyte)
    #expect(try history.videoFiles() == before)
    #expect(abs(try #require(schedule.mark).used - mark.used) < 10_000_000)

    for piece in 0..<2 { try history.addVideo(at: Double(11 - piece)) }
    try history.clean(&schedule, at: 12, free: gigabyte)
    #expect(before.subtracting(try history.videoFiles()).count <= 2)
    #expect(allThere(unlisted))

    let left = try history.videoFiles()
    for url in unlisted { try FileManager.default.removeItem(at: url) }
    try history.clean(&schedule, at: 18, free: gigabyte)
    #expect(left.subtracting(try history.videoFiles()).count <= 1)
}

@Test func theLastCopyOfALostHistoryStaysOnALowDisk() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 11)
    defer { history.remove() }
    try history.addUnlisted(2, bytes: gigabyte)
    let copy = history.folder.appendingPathComponent("recall.db-backup-20200101-080000")
    try Data(repeating: 1, count: 1_000_000).write(to: copy)
    let before = try history.videoFiles()

    let report = try history.clean(free: gigabyte)

    #expect(report.backups.isEmpty)
    #expect(report.budget?.backups == [])
    #expect(FileManager.default.fileExists(atPath: copy.path))
    #expect(try history.videoFiles() == before)
}

@Test func statusCountsUnlistedRecordingsLikeTheCleanupAndSaysTheirSize() throws {
    let history = try History(videoPerDay: 1_600_000_000, days: 5)
    defer { history.remove() }
    try history.addUnlisted(12, bytes: 5 * gigabyte)
    let usage = try StorageUsage.measure(
        dataDirectory: history.folder,
        database: history.database,
        now: history.start
    )
    let counted = try StorageBudget.leavingOutEarlier(
        usage.sizes,
        in: history.database,
        mediaFolder: history.media,
        now: history.start
    )
    #expect(usage.sizes.total - counted.total == 60 * gigabyte)
    #expect(!automatic().keepsHistory(used: counted.total, free: 200 * gigabyte))

    let plan = try StorageBudget(
        database: history.database,
        mediaFolder: history.media,
        budget: 20 * gigabyte,
        deletesOldText: false
    ).plan(now: history.start, sizes: usage.sizes)
    #expect(plan.sizes == counted)
    let lines = usage.lines(budget: 20 * gigabyte, plan: plan)
    #expect(lines.contains { $0.hasPrefix("Not counted:   60.0 GB") })
    #expect(!lines.contains { $0.hasPrefix("Over budget") })

    let note = EarlierRecordingsNote.find(
        in: history.database,
        dataDirectory: history.folder
    )
    #expect(note?.text.contains("They use 60.0 GB") == true)
    #expect(note?.advice.contains("To free the space sooner") == true)
}

@Test func afterWaitingForTheDateALowDiskStillCostsNoMoreThanRecallAdded() throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 8)
    defer { history.remove() }
    let dates = CleanupDates(dataDirectory: history.folder)
    var schedule = RetentionSchedule()
    let steady = CleanupDates.Steady.now
    func jump(at hours: Double, after passed: Double) throws -> DateJump? {
        try RetentionJob(
            database: history.database,
            mediaFolder: history.media,
            policy: automatic(),
            lastCleanup: schedule.mark
        ).dateJump(
            by: dates,
            now: history.date(hours),
            steady: steady + .seconds(passed * 3_600)
        )
    }
    #expect(try jump(at: 0, after: 0) == nil)
    try history.clean(&schedule, at: 0, free: gigabyte)
    let before = try history.videoFiles()

    #expect(try jump(at: 120, after: 0)?.asks == false)
    for piece in 0..<4 { try history.addVideo(at: 120.5 + Double(piece)) }
    let added = 4 * history.pieceBytes
    #expect(try jump(at: 132, after: 12) != nil)
    #expect(try jump(at: 145, after: 25) != nil)
    for minute in 1...9 {
        let open = Double(minute) / 60
        #expect(try jump(at: 145 + open, after: 25 + open) != nil)
    }
    #expect(try jump(at: 145 + 11.0 / 60, after: 25 + 11.0 / 60) == nil)
    let report = try history.clean(&schedule, at: 145.2, free: gigabyte)

    let gone = try before.subtracting(history.videoFiles())
    #expect(!gone.isEmpty)
    #expect(Int64(gone.count) * history.pieceBytes <= added)
    #expect(report.videoSegments.isEmpty)
}

@Test(arguments: ["backup-staging/recall.db", "recall.db-backup-20260101-080000"])
func filesOfTheFullBackupMakeNoCleanupTakeMore(name: String) throws {
    let history = try History(videoPerDay: 2_800_000_000, days: 13)
    defer { history.remove() }
    let mark = CleanupMark(at: history.date(-96), used: try history.used() - 10 * gigabyte)
    let free = 80 * gigabyte
    let bytes = 8 * gigabyte
    let without = try #require(
        try history.clean(after: mark, dryRun: true, free: free).budget
    )
    #expect(!without.videoSegments.isEmpty)

    let file = history.folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    FileManager.default.createFile(atPath: file.path, contents: nil)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(bytes))
    try handle.close()
    if name.hasPrefix("recall.db-backup-") { try SafetyCopy.mark(file) }
    #expect(BackupSpace(in: history.folder).total == bytes)

    let with = try #require(
        try history.clean(after: mark, dryRun: true, free: free - bytes).budget
    )
    #expect(with.budget == without.budget)
    #expect(with.before == without.before)
    #expect(with.videoSegments == without.videoSegments)
    #expect(with.backups.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
}
