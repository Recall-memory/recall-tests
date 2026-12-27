import Foundation
import RecallCore
import RecallTestSupport
import Testing
import os

@testable import RecallKit
@testable import RecallStorage

private let day: TimeInterval = 86_400

private struct SavedHistory {
    let folder = temporaryFolder()
    let keys = InMemoryKeyStore()
    let mediaKey = DatabaseKey.random()
    let now = Date()

    var file: URL { folder.appendingPathComponent(RecallDatabase.fileName) }
    var mediaFolder: MediaFolder { MediaFolder(dataDirectory: folder) }
    var media: LazyMediaFiles {
        LazyMediaFiles { [folder, mediaKey] in
            try EncryptedFileStore(
                dataDirectory: folder,
                key: mediaKey,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    }

    func open() throws -> RecallDatabase {
        try CaptureContext.openDatabase(in: folder, keyStore: keys, reopening: nil)
    }

    @discardableResult
    func record(_ age: TimeInterval, _ kind: MediaKind = .audio, in database: RecallDatabase?)
        throws -> String
    {
        let at = now - age
        let path = try media.store().write(
            Data(repeating: 7, count: 4_000),
            kind: kind,
            startedAt: at,
            fileExtension: kind == .audio ? "m4a" : "mp4"
        )
        let bytes = try EncryptedFileStore.size(of: mediaFolder.url(for: path))
        if kind == .audio {
            _ = try database?.audioSegments.insert(
                AudioSegment(
                    stream: .mic,
                    file: path,
                    startedAt: at,
                    endedAt: at + 30,
                    bytes: bytes
                )
            )
        } else {
            _ = try database?.insertVideo(
                VideoSegment(
                    displayID: 1,
                    file: path,
                    startedAt: at,
                    endedAt: at + 30,
                    bytes: bytes,
                    width: 64,
                    height: 36
                ),
                frames: [PendingFrame(capturedAt: at, offsetMilliseconds: 0)]
            )
        }
        try FileManager.default.setAttributes(
            [.creationDate: at, .modificationDate: at],
            ofItemAtPath: mediaFolder.url(for: path).path
        )
        return path
    }

    func fill() throws -> [String] {
        let database = try open()
        let paths = try [9.0, 5, 2].flatMap {
            try [record($0 * day, in: database), record($0 * day, .video, in: database)]
        }
        try FileManager.default.setAttributes(
            [.creationDate: now - 30 * day],
            ofItemAtPath: file.path
        )
        return paths
    }

    func loseDatabase(_ how: HistoryLoss) throws {
        for end in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + end) }
        switch how {
        case .missing, .replaced: try FileManager.default.removeItem(at: file)
        case .emptied: try FileHandle(forWritingTo: file).truncate(atOffset: 0)
        }
        if how == .replaced { try record(60, in: open()) }
    }

    func cleanUp(_ database: RecallDatabase, _ run: CleanupRun, at time: Date) throws {
        switch run {
        case .start:
            _ = try MediaSweep(database: database, mediaFolder: mediaFolder, mediaFiles: media)
                .run(now: time)
        case .retention: _ = try retain(database, at: time)
        }
    }

    @discardableResult
    func retain(
        _ database: RecallDatabase,
        _ policy: RetentionPolicy = RetentionPolicy(videoDays: 14, audioDays: 30),
        at time: Date
    ) throws -> RetentionReport {
        try RetentionJob(
            database: database,
            mediaFolder: mediaFolder,
            policy: policy,
            mediaFiles: media
        ).run(now: time)
    }

    func loose(_ path: String, age: TimeInterval) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 1, count: 4_000).write(to: url)
        try FileManager.default.setAttributes(
            [.creationDate: now - age, .modificationDate: now - age],
            ofItemAtPath: url.path
        )
        return url
    }

    func created(_ url: URL) throws -> Date {
        try #require(
            try FileManager.default.attributesOfItem(atPath: url.path)[.creationDate] as? Date
        )
    }

    func left(_ paths: [String]) -> Int {
        paths.count {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    func clean() { try? FileManager.default.removeItem(at: folder) }
}

enum HistoryLoss: CaseIterable, Sendable { case missing, emptied, replaced }
enum CleanupRun: CaseIterable, Sendable { case start, retention }

@Test(arguments: HistoryLoss.allCases, CleanupRun.allCases)
func cleanupKeepsTheRecordingsOfALostHistory(loss: HistoryLoss, cleanup: CleanupRun) throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try #require(history.left(paths) == 6)
    try history.loseDatabase(loss)

    let database = try history.open()
    let times: [TimeInterval] = [20 * 60, day, 3 * day]
    for later in times {
        try history.cleanUp(database, cleanup, at: history.now + later)
        #expect(history.left(paths) == 6, "\(loss), \(cleanup), \(Int(later / 60)) minutes later")
    }
}

@Test(arguments: CleanupRun.allCases)
func leftoversGoAfterEverythingWasDeletedOnPurpose(cleanup: CleanupRun) throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    let database = try history.open()
    _ = try database.deleteRecords(from: .distantPast, to: .distantFuture)
    try #require(history.left(paths) == 6)

    try history.cleanUp(database, cleanup, at: history.now + 60)

    #expect(history.left(paths) == 0)
}

@Test(arguments: HistoryLoss.allCases)
func onlyTheNewHistorysOwnLeftoversGo(loss: HistoryLoss) throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try history.loseDatabase(loss)
    let database = try history.open()
    let today = history.mediaFolder.newRelativePath(
        kind: .audio,
        date: Date(),
        fileExtension: "m4a"
    )
    let leftover = history.folder.appendingPathComponent(today)
    try FileManager.default.createDirectory(
        at: leftover.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("cut short".utf8).write(to: leftover)

    try history.cleanUp(database, .start, at: history.now + 20 * 60)

    #expect(!FileManager.default.fileExists(atPath: leftover.path))
    #expect(history.left(paths) == 6)
}

@Test func openingAnOldHistoryAgainKeepsItsAgeAndANewOneStartsNow() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    for _ in 0..<2 { _ = try history.open() }
    #expect(abs(try history.created(history.file).timeIntervalSince(history.now - 30 * day)) < 1)

    try history.loseDatabase(.emptied)
    #expect(try history.created(history.file) < history.now - 29 * day)
    _ = try history.open()
    #expect(try history.created(history.file) >= history.now - 1)
}

@Test func videoKeptOnlyOnThisMacSurvivesALostHistoryToo() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    let name = UUID().uuidString
    let local = try history.loose("coverage/media/local/2020-05-05/\(name).mp4.enc", age: 5 * day)
    let page = try history.loose("coverage/media/page/2020-05-05/\(name).cov.enc", age: 5 * day)
    try history.loseDatabase(.missing)
    let database = try history.open()

    try history.cleanUp(database, .start, at: history.now + day)

    #expect(FileManager.default.fileExists(atPath: local.path))
    #expect(FileManager.default.fileExists(atPath: page.path))
    #expect(
        EarlierRecordingsNote.find(in: database, dataDirectory: history.folder)?.count == 7
    )
}

@Test func aNewHistoryKnowsWhetherFilesFromBeforeItAreThere() throws {
    let history = SavedHistory()
    defer { history.clean() }
    func isThere(_ database: RecallDatabase) throws -> Bool {
        try EarlierHistory(database: database, folder: history.mediaFolder).hasUnlistedHistory()
    }
    let new = try history.open()
    #expect(try !isThere(new))
    _ = try history.loose("media/audio/notes.txt", age: -60)
    #expect(try !isThere(new))
    let page = try history.loose(
        "coverage/media/page/2020-05-05/\(UUID().uuidString).cov.enc",
        age: 5 * day
    )
    #expect(EarlierRecordingsNote.find(in: new, dataDirectory: history.folder) == nil)
    #expect(try isThere(new))

    let folder = page.deletingLastPathComponent().path
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
    }
    #expect(throws: (any Error).self) { try isThere(new) }
}

@Test(arguments: ["there", "missing"])
func aLinkedFolderLeavesOpenWhetherFilesFromBeforeAreThere(_ disk: String) throws {
    for path in ["media/audio", "coverage/media/local"] + (disk == "missing" ? ["coverage"] : []) {
        let history = SavedHistory()
        defer { history.clean() }
        let database = try history.open()
        let link = history.folder.appendingPathComponent(path)
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(
            at: link.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if disk == "there" { _ = try history.loose("disk/2020-05-05/a.m4a.enc", age: 5 * day) }
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: history.folder.appendingPathComponent("disk")
        )
        #expect(throws: (any Error).self) {
            try EarlierHistory(database: database, folder: history.mediaFolder).hasUnlistedHistory()
        }
    }
}

@Test func soundThatStillWaitsForTheHistoryIsNotNew() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let database = try history.open()
    try history.record(-60, in: nil)
    #expect(
        try EarlierHistory(database: database, folder: history.mediaFolder).hasUnlistedHistory()
    )
}

@Test func aDayThatGoesAwayDuringTheSearchLeavesTheAnswerOpen() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let database = try history.open()
    let day = try history.loose("media/audio/2020-05-05/a.m4a.enc", age: 5 * day)
        .deletingLastPathComponent()
    #expect(throws: (any Error).self) {
        try EarlierHistory(database: database, folder: history.mediaFolder).hasUnlistedHistory {
            if $0.path == day.path { try FileManager.default.removeItem(at: day) }
        }
    }
}

@Test(arguments: [
    "google-drive-on", "google-drive-forget", "media-lost.log", "discarded-video", "recall.db.old",
    "recall copy.db", "recall.db-purge-pending", "google-drive-kept", "full-backup.json",
    "full-backup-left", "full-backup-source.json", "restore-unfinished.json",
])
func whatOnlyAnOlderHistoryLeavesMakesTheAnswerOpen(_ name: String) throws {
    let history = SavedHistory()
    defer { history.clean() }
    let database = try history.open()
    #expect(
        try !OlderHistorySearch.finds(besides: database, in: history.folder, otherFolder: nil)
    )
    try Data().write(to: history.folder.appendingPathComponent(name))
    #expect(throws: (any Error).self) {
        try OlderHistorySearch.finds(besides: database, in: history.folder, otherFolder: nil)
    }
}

@Test(arguments: [
    "recall.db", "recall.db-backup-20200505-120000", "recall.db-wal",
    "media/audio/2020-05-05/a.m4a.enc", "coverage/media/local/2020-05-05/a.mp4.enc",
])
func aHistoryLeftInTheOtherFolderCounts(_ path: String) throws {
    let history = SavedHistory()
    let old = SavedHistory()
    defer {
        history.clean()
        old.clean()
    }
    let database = try history.open()
    func finds() throws -> Bool {
        try OlderHistorySearch.finds(besides: database, in: history.folder, otherFolder: old.folder)
    }
    #expect(try !finds())
    _ = try old.loose("media/my song.mp3", age: day)
    _ = try old.loose("recall.db-keys.lock", age: day)
    #expect(try !finds())
    let file = try old.loose(path, age: day)
    #expect(try finds())
    try FileManager.default.removeItem(at: file)
    #expect(try !finds())
    let linked = old.folder.appendingPathComponent("media/linked")
    try FileManager.default.createSymbolicLink(
        at: linked,
        withDestinationURL: history.folder
    )
    #expect(throws: (any Error).self) { try finds() }
}

@Test func aLinkBetweenBothFoldersIsOneFolder() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let database = try history.open()
    let link = history.folder.appendingPathExtension("link")
    defer { try? FileManager.default.removeItem(at: link) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: history.folder)
    #expect(try !OlderHistorySearch.finds(besides: database, in: history.folder, otherFolder: link))
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(
        at: link,
        withDestinationURL: history.folder.appendingPathExtension("missing")
    )
    #expect(throws: (any Error).self) {
        try OlderHistorySearch.finds(besides: database, in: history.folder, otherFolder: link)
    }
}

@Test func aCopyFromBeforeAnUpgradeCountsWhenItIsOlderThanTheHistory() throws {
    let history = SavedHistory()
    defer { history.clean() }
    func isThere(_ database: RecallDatabase) throws -> Bool {
        try EarlierHistory(database: database, folder: history.mediaFolder).hasUnlistedHistory()
    }
    let files = FileManager.default
    let copy = history.folder.appendingPathComponent("recall.db-backup-20200505-120000")
    let first = try history.open()
    #expect(try !isThere(first))
    try files.copyItem(at: history.file, to: copy)
    try history.loseDatabase(.missing)
    let next = try history.open()
    #expect(try isThere(next))

    let newer = history.folder.appendingPathComponent("recall.db-backup-20900505-120000")
    try files.moveItem(at: copy, to: newer)
    #expect(try !isThere(next))

    for suffix in ["-wal", "-shm"] { try Data().write(to: URL(filePath: newer.path + suffix)) }
    #expect(try !isThere(next))
    try files.removeItem(at: newer)
    #expect(throws: (any Error).self) { try isThere(next) }
}

@Test(arguments: ["google-drive-on", "recall copy.db", "link", "media", "coverage"])
func whatCannotBeToldInTheOtherFolderLeavesTheAnswerOpen(_ name: String) throws {
    let history = SavedHistory()
    let old = SavedHistory()
    let link = history.folder.appendingPathExtension("link")
    defer {
        history.clean()
        old.clean()
        try? FileManager.default.removeItem(at: link)
    }
    let database = try history.open()
    try FileManager.default.createDirectory(at: old.folder, withIntermediateDirectories: true)
    var other = old.folder
    if name == "link" {
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old.folder)
        other = link
    } else if ["media", "coverage"].contains(name) {
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: old.folder.appendingPathComponent(name),
            withDestinationURL: link
        )
    } else {
        try Data().write(to: old.folder.appendingPathComponent(name))
    }
    #expect(throws: (any Error).self) {
        try OlderHistorySearch.finds(besides: database, in: history.folder, otherFolder: other)
    }
}

@Test func deleteRecentAlsoRemovesUnlistedRecordingsFromThatTime() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try history.loseDatabase(.missing)
    let database = try history.open()

    let report = try RecentDeleter(database: database, mediaFolder: history.mediaFolder)
        .delete(from: history.now - 6 * day, to: .distantFuture)

    #expect(report.filesDeleted == 4)
    #expect(report.summary.contains("Also deleted 4 recordings from an earlier history."))
    #expect(report.fileErrors.isEmpty)
    #expect(history.left(Array(paths.prefix(2))) == 2)
    #expect(history.left(paths) == 2)
}

@Test func deleteRecentGoesByTheTimeOfAnUnlistedRecordingNotItsFolder() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    let yesterday = history.mediaFolder.newRelativePath(
        kind: .video,
        date: history.now - day,
        fileExtension: "mp4"
    )
    let name = UUID().uuidString
    let crossing = try history.loose(yesterday, age: 60)
    let copied = try history.loose("media/video/2020-05-05/\(name).mp4.enc", age: 60)
    try history.loseDatabase(.missing)
    let database = try history.open()

    try RecentDeleter(database: database, mediaFolder: history.mediaFolder)
        .delete(from: history.now - 5 * 60, to: .distantFuture)

    #expect(!FileManager.default.fileExists(atPath: crossing.path))
    #expect(FileManager.default.fileExists(atPath: copied.path))
}

@Test func deleteRecentAlsoRemovesUnlistedRecordingsFromGoogleDrive() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try history.loseDatabase(.missing)
    let database = try history.open()
    try GoogleDriveSwitch.set(true, in: history.folder)

    let report = try RecentDeleter(database: database, mediaFolder: history.mediaFolder)
        .delete(from: history.now - 6 * day, to: .distantFuture)

    #expect(DriveForgetList.pending(in: history.folder) == Set(paths.suffix(4)))
    #expect(report.summary.contains("copies on Google Drive is pending"))
    let note = EarlierRecordingsNote.find(in: database, dataDirectory: history.folder)
    #expect(note?.advice.hasPrefix("While Google Drive is on, they stay on this Mac. ") == true)
    #expect(note?.advice(settingsAreMissing: true) == note?.advice)
}

@Test func deleteRecentNotesUnlistedRecordingsWhenTheDriveListIsDamaged() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try history.loseDatabase(.missing)
    let database = try history.open()
    try GoogleDriveSwitch.set(true, in: history.folder)
    let list = history.folder.appendingPathComponent(DriveForgetList.fileName)
    try Data("truncated".utf8).write(to: list)

    let report = try RecentDeleter(database: database, mediaFolder: history.mediaFolder)
        .delete(from: history.now - 6 * day, to: .distantFuture)

    #expect(history.left(paths) == 2)
    #expect(report.fileErrors.contains { $0.contains("until it can read its list") })
    try FileManager.default.removeItem(at: list)
    #expect(try DriveForgetList.loadPending(in: history.folder) == Set(paths.suffix(4)))
}

@Test(arguments: HistoryLoss.allCases)
func aLostHistoryKeepsItsDriveCopies(loss: HistoryLoss) throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try GoogleDriveSwitch.set(true, in: history.folder)
    _ = try #require(try DriveForgetList.prepare(paths, in: history.folder))
    try history.loseDatabase(loss)
    let database = try history.open()

    for later in [0, day, 3 * day] {
        try DriveForgetList.settle(in: history.folder, with: database, now: history.now + later)
        for cleanup in CleanupRun.allCases {
            try history.cleanUp(database, cleanup, at: history.now + later)
        }
        #expect(try DriveForgetList.loadPending(in: history.folder).isEmpty)
        #expect(history.left(paths) == 6)
    }
    #expect(try !DriveForgetList.hasUnsureNotes(in: history.folder))
}

@Test func aFinishedDeleteStillReachesDriveWhenItsFilesAreLeft() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    let database = try history.open()
    try GoogleDriveSwitch.set(true, in: history.folder)
    _ = try database.deleteRecordsNotingMedia(
        from: .distantPast,
        to: .distantFuture,
        discardPendingIn: nil,
        beforeCommit: { _ = try? DriveForgetList.prepare($0.mediaFiles, in: history.folder) }
    )
    try #require(history.left(paths) == 6)

    try DriveForgetList.settle(in: history.folder, with: database)

    #expect(try DriveForgetList.loadPending(in: history.folder) == Set(paths))
}

@Test func aClockThatWasSetBackDoesNotCostTheRecordings() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    let ahead = history.now + 2 * 60 * 60
    let path = history.mediaFolder.newRelativePath(
        kind: .audio,
        date: ahead,
        fileExtension: "m4a"
    )
    let recording = try history.loose(path, age: -2 * 60 * 60)
    try history.loseDatabase(.missing)
    let database = try history.open()
    #expect(try history.created(history.file) > ahead)

    try history.cleanUp(database, .start, at: ahead + 60 * 60)

    #expect(FileManager.default.fileExists(atPath: recording.path))
}

@Test func unlistedRecordingsDoNotKeepRecallFromStartingAgain() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try history.loseDatabase(.missing)
    _ = try history.open()

    let recovery = StartupRecovery(dataDirectory: history.folder)
    let database = try CaptureContext.openDatabase(
        in: history.folder,
        keyStore: history.keys,
        reopening: recovery
    )

    #expect(try database.moments.count() == 0)
    #expect(history.left(paths) == 6)
}

@Test func databaseCopiesFromBeforeALostHistoryGoAfterThirtyDays() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    let copy = "recall.db-backup-20200101-080000"
    let file = try history.loose(copy, age: 100 * day)
    try history.loseDatabase(.missing)
    let database = try history.open()
    let job = RetentionJob(
        database: database,
        mediaFolder: history.mediaFolder,
        policy: RetentionPolicy(videoDays: 14, audioDays: 30)
    )
    let media = history.mediaFolder.root
    let away = history.folder.appendingPathComponent("away")
    try FileManager.default.moveItem(at: media, to: away)
    let line = StorageNotes.lines(in: history.folder, purgePending: false, database: database)
        .first { $0.hasPrefix("Backup:") }
    #expect(line?.contains("Recall keeps them for 30 days after this history began") == true)

    #expect(try job.run(now: history.now + 29 * day, keepsMedia: true).backups.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
    try FileManager.default.moveItem(at: away, to: media)
    #expect(try job.run(now: history.now + 31 * day, keepsMedia: true).backups == [copy])
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(history.left(paths) == 6)
}

@Test func aClockThatIsBehindDoesNotCostTheDatabaseCopies() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    let made = Date() + 3 * day
    let copy = "recall.db-backup-" + backupStamp(made)
    let file = try history.loose(copy, age: 0)
    try history.loseDatabase(.missing)
    let database = try history.open()

    let report = try history.retain(database, at: made + 20 * day)

    #expect(report.backups.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(try history.retain(database, at: made + 31 * day).backups == [copy])
}

@Test func unlistedRecordingsStillFollowTheTimeLimits() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    try history.loseDatabase(.replaced)
    let database = try history.open()
    let policy = RetentionPolicy(videoDays: 3, audioDays: 7)

    let kept = try RetentionJob(
        database: database,
        mediaFolder: history.mediaFolder,
        policy: policy
    ).run(now: history.now, keepsMedia: true)
    #expect(kept.earlierExpired == 0)
    #expect(history.left(paths) == 6)

    let report = try history.retain(database, policy, at: history.now)
    #expect(report.earlierExpired == 3)
    #expect(report.earlierRecordings == 3)
    #expect(report.summary.contains("Deleted 3 recordings from an earlier history"))
    #expect(report.summary.contains("Kept 3 recordings from an earlier history"))
    #expect(history.left(paths) == 3)
}

@Test func anArchiveFileThatAppearsKeepsTheOtherUnlistedRecordingsAndTheDatabaseCopy() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    let copy = try history.loose("recall.db-backup-20200101-080000", age: 100 * day)
    try history.loseDatabase(.missing)
    let database = try history.open()
    let folder = history.folder

    let report = try RetentionJob(
        database: database,
        mediaFolder: history.mediaFolder,
        policy: RetentionPolicy(videoDays: 3, audioDays: 7),
        onRemoval: { try? GoogleDriveSwitch.set(true, in: folder) }
    ).runUnlessHeld(now: history.now + 40 * day)

    #expect(report.isHeld && report.earlierExpired == 1 && report.earlierRecordings == 5)
    #expect(report.backups.isEmpty && report.summary.contains("Then stopped"))
    #expect(history.left(paths) == 5)
    #expect(FileManager.default.fileExists(atPath: copy.path))
}

@Test func unlistedRecordingsNeverPushOutNewOnesOrTheLastDatabaseCopies() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    let backup = try history.loose("recall.db-backup-20200101-080000", age: 100 * day)
    try Data(repeating: 1, count: 1_000_000).write(to: backup)
    try history.loseDatabase(.missing)
    let database = try history.open()
    let new = try history.record(2 * day, in: database)
    let used = try StorageUsage.measure(dataDirectory: history.folder, database: database).sizes
    let policy = RetentionPolicy(videoDays: 30, audioDays: 30, budgetBytes: used.total - 500_000)

    let report = try history.retain(database, policy, at: history.now)

    #expect(report.budget?.isOver == false)
    #expect(report.backups.isEmpty)
    #expect(FileManager.default.fileExists(atPath: backup.path))
    #expect(history.left(paths) == 6)
    #expect(history.left([new]) == 1)
}

@Test func theNoteSaysHowManyRecordingsAreNotListed() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    func note(_ database: RecallDatabase) -> EarlierRecordingsNote? {
        EarlierRecordingsNote.find(in: database, dataDirectory: history.folder)
    }
    #expect(note(try history.open()) == nil)
    try history.loseDatabase(.replaced)
    let database = try history.open()
    let found = try #require(note(database))
    #expect(found.count == 6)
    #expect(found.text.hasPrefix("6 recordings from before "))
    #expect(found.showsInMenu(at: found.since + 6 * day))
    #expect(!found.showsInMenu(at: found.since + 8 * day))
    #expect(EarlierRecordingsNote(count: 1, since: found.since).text.contains(" isn’t in this "))
    let lines = StorageNotes.lines(in: history.folder, purgePending: false, database: database)
    #expect(lines.contains { $0.hasPrefix("Not listed:    6 recordings") })
}

@Test func aRetriedDeleteCoversEarlierRecordingsAndFilesThatStillWait() throws {
    let history = SavedHistory()
    defer { history.clean() }
    let paths = try history.fill()
    let end = history.now - day
    let clicked = ContinuousClock.now
    let period = DeletionPeriod(minutes: 2 * 24 * 60, now: end, instant: clicked)
    let later = try history.record(day / 2, in: history.open())
    try history.loseDatabase(.missing)
    let database = try history.open()
    let newer = try history.record(day / 4, .video, in: database)
    func waiting(_ age: TimeInterval) throws -> String {
        let file = try history.record(age, in: nil)
        let at = history.now - age
        try PendingMediaRows.keep(
            .audio(
                AudioSegment(stream: .mic, file: file, startedAt: at, endedAt: at + 30, bytes: 1)
            ),
            in: history.media.store()
        )
        let saved = history.now - day / 2
        try FileManager.default.setAttributes(
            [.creationDate: saved, .modificationDate: saved],
            ofItemAtPath: history.mediaFolder.url(for: file).path
        )
        return file
    }
    let waitingInside = try waiting(1.5 * day)
    let waitingLater = try waiting(0.6 * day)
    let deleter = RecentDeleter(
        database: database,
        mediaFolder: history.mediaFolder,
        mediaFiles: history.media
    )
    try database.pins.insert(Pin(time: history.now - 2 * day, app: "Notes", title: "Fixture"))
    try database.database.execute(
        """
        CREATE TEMP TRIGGER stop_delete BEFORE DELETE ON pins
        BEGIN SELECT RAISE(ABORT, 'fixture abort'); END
        """
    )
    #expect(throws: StorageError.self) { try deleter.delete(period) }
    #expect(history.left(paths + [later, newer, waitingInside, waitingLater]) == 10)
    try database.database.execute("DROP TRIGGER stop_delete")

    let report = try deleter.retry(period, now: end + 600, instant: clicked + .seconds(600))

    #expect(report.earlierDeleted == 2)
    #expect(report.fileErrors.isEmpty)
    #expect(report.summary.contains("Also deleted 2 recordings from an earlier history."))
    #expect(history.left(Array(paths.prefix(4))) == 4)
    #expect(history.left(Array(paths.suffix(2))) == 0)
    #expect(history.left([waitingInside]) == 0)
    #expect(history.left([later, newer, waitingLater]) == 3)
}

@Test func removingEarlierRecordingsIsReported() throws {
    let history = SavedHistory()
    defer { history.clean() }
    _ = try history.fill()
    try history.loseDatabase(.missing)
    let database = try history.open()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    func clean(_ policy: RetentionPolicy) throws {
        _ = try RetentionJob(
            database: database,
            mediaFolder: history.mediaFolder,
            policy: policy,
            onRemoval: { calls.withLock { $0 += 1 } }
        ).run(now: history.now)
    }
    try clean(RetentionPolicy(videoDays: 14, audioDays: 30))
    #expect(calls.withLock { $0 } == 0)
    try clean(RetentionPolicy(videoDays: 3, audioDays: 30))
    #expect(calls.withLock { $0 } == 2)
}
