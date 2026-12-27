import Foundation
import RecallCore
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallStorage

private let day: TimeInterval = 86_400
private let size = 400_000

private final class MovedKeys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private let store = InMemoryKeyStore()

    func readKey(named name: KeyName) throws -> Data? {
        try lock.withLock { try store.readKey(named: name) }
    }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        try lock.withLock { try store.addKey(key, named: name) }
    }
}

private struct MovedHistory {
    let root = temporaryFolder()
    let now = Date()
    let videos: [String]
    let database: RecallDatabase

    var folder: URL { root.appendingPathComponent("new", isDirectory: true) }
    var media: MediaFolder { MediaFolder(dataDirectory: folder) }
    var earlier: EarlierHistory { EarlierHistory(database: database, folder: media) }

    static func at(_ days: Double, before now: Date) -> Date {
        Date(timeIntervalSince1970: (now.timeIntervalSince1970 - days * day).rounded(.down))
    }

    init(manifestHasDate: Bool, begunDaysAgo age: Double = 30, backedUpDaysAhead ahead: Double = 0)
        async throws
    {
        let (old, disk) = (
            root.appendingPathComponent("old", isDirectory: true),
            root.appendingPathComponent("disk", isDirectory: true)
        )
        let keys = MovedKeys()
        let source = try RecallDatabase.open(in: old, keyStore: keys)
        let store = try EncryptedFileStore.open(in: old, keyStore: keys)
        var videos: [String] = []
        for age in [9.0, 5, 2] {
            let start = Self.at(age, before: now)
            let file = try store.write(
                Data(repeating: 7, count: size),
                kind: .video,
                startedAt: start,
                fileExtension: "mp4"
            )
            let url = try store.folder.url(for: file)
            _ = try source.video.insertSegment(
                VideoSegment(
                    displayID: 1,
                    file: file,
                    startedAt: start,
                    endedAt: start + 30,
                    bytes: try EncryptedFileStore.size(of: url),
                    width: 64,
                    height: 36
                )
            )
            try FileManager.default.setAttributes(
                [.creationDate: start + 30, .modificationDate: start + 30],
                ofItemAtPath: url.path
            )
            videos.append(file)
        }
        self.videos = videos
        try HistoryStart.mark(source.fileURL, at: Self.at(age, before: now))

        let secrets = try RecoveryKeys(from: keys)
        let code = RecoveryCode()
        let place = FolderBackupStore(folder: disk)
        var backup = HistoryBackup(
            database: source,
            dataDirectory: old,
            keys: secrets,
            lockedKeys: try secrets.locked(with: code),
            store: place
        )
        backup.freeBytes = { _ in 1 << 40 }
        _ = try await backup.run(now: now + ahead * day)
        if !manifestHasDate {
            let name = try #require(
                try await place.list().map(\.name).first { $0.hasSuffix("/manifest") }
            )
            let url = disk.appendingPathComponent(name)
            var manifest = try BackupManifest.open(Data(contentsOf: url), with: secrets)
            manifest.began = nil
            try manifest.sealed(with: secrets).write(to: url)
        }
        let folder = root.appendingPathComponent("new", isDirectory: true)
        let newKeys = MovedKeys()
        _ = try await HistoryRestore(store: place, dataDirectory: folder, keyStore: newKeys)
            .run(code: code)
        try RestoredBackup(account: "sample", backup: UUID(), restoredAt: Date()).save(in: folder)
        database = try #require(try RecallDatabase.openExisting(in: folder, keyStore: newKeys))
        try FileManager.default.copyItem(
            at: old.appendingPathComponent(MediaFolder.folderName),
            to: folder.appendingPathComponent(MediaFolder.folderName)
        )
    }

    func left() -> [Bool] {
        videos.map {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    func forgetRow(of file: String) throws {
        #expect(try database.video.deleteSegments(file: file).count == 1)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [true, false])
func aRestoredHistoryBeginsWithTheRestore(manifestHasDate: Bool) async throws {
    let history = try await MovedHistory(manifestHasDate: manifestHasDate)
    defer { history.remove() }
    let start = try #require(HistoryStart(of: history.database.fileURL)?.date)
    #expect(start > history.now - 1)
    #expect(try #require(history.earlier.startedAt) > start && history.earlier.beganWithRestore)
    #expect(try history.earlier.recordings().isEmpty)
    let line = try #require(try history.database.recordedLine())
    #expect(try history.database.backupLine() == line)
}

@Test(arguments: [0.0, 2])
func aLaterDateOfTheOldHistoryStaysOnlyIfItsBackupIsLaterToo(_ daysAhead: Double) async throws {
    let history = try await MovedHistory(
        manifestHasDate: true,
        begunDaysAgo: -1,
        backedUpDaysAhead: daysAhead
    )
    defer { history.remove() }
    let start = try #require(HistoryStart(of: history.database.fileURL)?.date)
    let isLater = start > MovedHistory.at(-0.5, before: history.now)
    #expect(isLater == (daysAhead > 0))
    let line = try #require(try history.database.recordedLine())
    #expect(try history.database.backupLine() == line)
}

@Test(arguments: [true, false])
func cleanupKeepsWhatIsUnlistedFromBeforeTheRestore(manifestHasDate: Bool) async throws {
    let history = try await MovedHistory(manifestHasDate: manifestHasDate)
    defer { history.remove() }
    try history.forgetRow(of: history.videos[1])
    #expect(try history.earlier.recordings().count == 1)

    let report = try MediaSweep(database: history.database, mediaFolder: history.media)
        .run(now: history.now)

    #expect(report.removed == 0 && report.errors.isEmpty)
    #expect(history.left() == [true, true, true])

    let deleted = try RecentDeleter(database: history.database, mediaFolder: history.media)
        .delete(from: history.now - 6 * day, to: history.now - 4 * day)
    #expect(deleted.earlierDeleted == 1)
    #expect(history.left() == [true, false, true])
}

@Test(arguments: [true, false])
func deleteRecentTreatsRestoredRecordingsAsItsOwn(manifestHasDate: Bool) async throws {
    let history = try await MovedHistory(manifestHasDate: manifestHasDate)
    defer { history.remove() }

    let report = try RecentDeleter(database: history.database, mediaFolder: history.media)
        .delete(from: history.now - 6 * day, to: .distantFuture)

    #expect(report.records.videoSegments.count == 2)
    #expect(report.filesDeleted == 2 && report.earlierDeleted == 0)
    #expect(history.left() == [true, false, false])
}

@Test(arguments: [true, false])
func theStorageLimitCountsRecordingsOfADatabasePutBack(manifestHasDate: Bool) async throws {
    let history = try await MovedHistory(manifestHasDate: manifestHasDate)
    defer { history.remove() }
    try FileManager.default.removeItem(
        at: history.folder.appendingPathComponent(RestoredBackup.fileName)
    )
    try HistoryStart.mark(history.database.fileURL, at: MovedHistory.at(30, before: history.now))
    try history.forgetRow(of: history.videos[2])
    #expect(try history.earlier.files().videoBytes >= Int64(3 * size))
    try history.database.purgeDeletedContent()
    let used = try StorageUsage.measure(
        dataDirectory: history.folder,
        database: history.database,
        now: history.now,
        growth: false
    ).sizes.total

    let report = StorageBudget(
        database: history.database,
        mediaFolder: history.media,
        budget: used - Int64(size / 2),
        deletesOldText: false
    ).enforce(now: history.now)

    #expect(report.errors.isEmpty)
    #expect(report.videoSegments.map(\.file) == [history.videos[0]])
    #expect(history.left() == [false, true, true])
}
