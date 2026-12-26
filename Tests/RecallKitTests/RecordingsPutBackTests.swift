import Foundation
import RecallCore
import RecallTestSupport
import Testing

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

private let hour: TimeInterval = 3_600
private let day: TimeInterval = 86_400

private final class PutBackKeys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private let store = InMemoryKeyStore()

    func readKey(named name: KeyName) throws -> Data? {
        try lock.withLock { try store.readKey(named: name) }
    }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        try lock.withLock { try store.addKey(key, named: name) }
    }
}

private enum RestoringRecall {
    case older, thisOne
}

private struct RestoredMac {
    let root = temporaryFolder("recall-put-back")
    let now = Date()
    let listed: String
    let after: [String]
    let database: RecallDatabase

    var folder: URL { root.appendingPathComponent("new", isDirectory: true) }
    var media: MediaFolder { MediaFolder(dataDirectory: folder) }
    var source: URL { folder.appendingPathComponent(RestoredBackup.fileName) }

    static func write(_ store: EncryptedFileStore, _ kind: MediaKind, at start: Date) throws
        -> String
    {
        let file = try store.write(
            Data(repeating: 7, count: 4_000),
            kind: kind,
            startedAt: start,
            fileExtension: kind == .audio ? "m4a" : "mp4"
        )
        UnsavedMedia.settle(file)
        try date(store.folder.url(for: file), start)
        return file
    }

    static func date(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes(
            [.creationDate: date, .modificationDate: date],
            ofItemAtPath: url.path
        )
    }

    init(
        restoredBy recall: RestoringRecall = .older,
        stoppingFirstAt step: HistoryRestore.Step? = nil
    ) async throws {
        let old = root.appendingPathComponent("old", isDirectory: true)
        let keys = PutBackKeys()
        let source = try RecallDatabase.open(in: old, keyStore: keys)
        try HistoryStart.mark(source.fileURL, at: now - 30 * day)
        let store = try EncryptedFileStore.open(in: old, keyStore: keys)
        let made = now - 3 * day
        listed = try Self.write(store, .audio, at: made)
        _ = try source.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: listed,
                startedAt: made,
                endedAt: made + 30,
                bytes: 4_000
            )
        )
        let unlisted = try Self.write(store, .video, at: now - 5 * day)
        let drive = FakeGoogleDrive()
        let code = RecoveryCode()
        var backup = FullBackup(
            database: source,
            dataDirectory: old,
            keys: try RecoveryKeys(from: keys),
            connect: { drive.client }
        )
        backup.sleep = { _ in }
        try await backup.turnOn(code: code, now: now - 2 * day)
        _ = try await backup.run(now: now - 2 * day)
        let coverage = try EncryptedFileStore.open(
            in: CoverageFiles(dataDirectory: old).folder.dataDirectory,
            keyStore: keys
        )
        let video = try Self.write(store, .video, at: now - hour)
        let page = try #require(CoverageFiles.pagePath(forWitness: video))
        try coverage.write(Data("page".utf8), at: page)
        try Self.date(coverage.folder.url(for: page), now - hour)
        after = [
            unlisted, try Self.write(store, .audio, at: now - day), video,
            "\(CoverageFiles.folderName)/\(page)",
        ]

        let folder = root.appendingPathComponent("new", isDirectory: true)
        let newKeys = PutBackKeys()
        var restore = FullRestore(
            dataDirectory: folder,
            keyStore: newKeys,
            connect: { drive.client }
        )
        restore.sleep = { _ in }
        if let step {
            var stopping = restore
            stopping.reached = { if $0 == step { throw CocoaError(.userCancelled) } }
            await #expect(throws: CocoaError.self) { _ = try await stopping.run(code: code) }
        }
        _ = try await restore.run(code: code)
        database = try #require(try RecallDatabase.openExisting(in: folder, keyStore: newKeys))
        if recall == .older { try HistoryStart.mark(database.fileURL, at: now - 30 * day) }
        for name in [MediaFolder.folderName, CoverageFiles.folderName] {
            try FileManager.default.moveItem(
                at: old.appendingPathComponent(name),
                to: folder.appendingPathComponent(name)
            )
        }
    }

    func isThere(_ file: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path)
    }

    func sweep(after wait: TimeInterval = hour) throws -> MediaSweepReport {
        try MediaSweep(database: database, mediaFolder: media).run(now: now + wait)
    }

    func store(in directory: URL? = nil) throws -> EncryptedFileStore {
        try EncryptedFileStore(
            dataDirectory: directory ?? folder,
            key: DatabaseKey.random(),
            playbackFolder: root.appendingPathComponent("playback")
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct RecordingsPutBackTests {
    @Test func recordingsPutBackAfterARestoreStay() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        let report = try mac.sweep()
        #expect(report.removed == 0 && report.errors.isEmpty)
        #expect(mac.isThere(mac.listed))
        for file in mac.after { #expect(mac.isThere(file), "\(file)") }
    }

    @Test(
        arguments: [nil, .settingsSaved, .databasePlaced, .mediaKeySaved] as [HistoryRestore.Step?]
    )
    func aRecallThatGoesByTheDatabaseAloneKeepsThemToo(_ step: HistoryRestore.Step?) async throws {
        let mac = try await RestoredMac(restoredBy: .thisOne, stoppingFirstAt: step)
        defer { mac.remove() }
        let line = try #require(try mac.database.recordedLine())
        #expect(try mac.database.backupLine() == line)
        try FileManager.default.removeItem(at: mac.source)
        let report = try mac.sweep()
        #expect(report.removed == 0 && report.errors.isEmpty)
        #expect(mac.isThere(mac.listed))
        for file in mac.after { #expect(mac.isThere(file), "\(file)") }
    }

    @Test func recordingsCopiedBackWithoutTheirDatesStay() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        let store = try mac.store()
        let restoredAt = try #require(RestoredBackup.load(in: mac.folder)?.restoredAt)
        let copied =
            mac.after.dropFirst() + [
                try RestoredMac.write(store, .audio, at: mac.now + 25 * hour)
            ]
        for file in copied {
            try RestoredMac.date(mac.folder.appendingPathComponent(file), restoredAt + 60)
        }
        _ = try mac.sweep()
        for file in copied { #expect(mac.isThere(file), "\(file)") }
    }

    @Test func whatTheOldMacRecordedAfterTheRestoreStays() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        var source = try #require(RestoredBackup.load(in: mac.folder))
        source.restoredAt = mac.now - 10 * day
        try source.save(in: mac.folder)
        let other = mac.root.appendingPathComponent("other", isDirectory: true)
        let store = try mac.store(in: other)
        for isCopied in [true, false] {
            let file = try RestoredMac.write(store, .audio, at: mac.now - 2 * day)
            let (from, to) = (
                other.appendingPathComponent(file), mac.folder.appendingPathComponent(file)
            )
            try FileManager.default.createDirectory(
                at: to.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if isCopied {
                try FileManager.default.copyItem(at: from, to: to)
            } else {
                try FileManager.default.moveItem(at: from, to: to)
            }
            _ = try mac.sweep()
            #expect(mac.isThere(file), "copied \(isCopied)")
        }
        let own = try mac.store().write(
            Data("own".utf8),
            kind: .audio,
            startedAt: Date(),
            fileExtension: "m4a"
        )
        UnsavedMedia.settle(own)
        _ = try mac.sweep()
        #expect(!mac.isThere(own))
    }

    @Test(arguments: ["no date", "damaged"])
    func aRestoreWithoutAReadableDateKeepsThemToo(_ source: String) async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        if source == "no date" {
            var saved = try #require(RestoredBackup.load(in: mac.folder))
            saved.restoredAt = nil
            try saved.save(in: mac.folder)
        } else {
            try Data("{".utf8).write(to: mac.source)
        }
        let report = try mac.sweep()
        #expect(report.removed == 0)
        for file in mac.after { #expect(mac.isThere(file), "\(file)") }
    }

    @Test func whatTheRestoredMacLeavesBehindStillGoes() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        let later = mac.now + 4 * day
        let store = try mac.store()
        let left = try [MediaKind.audio, .video].map { try RestoredMac.write(store, $0, at: later) }
        let report = try mac.sweep(after: 5 * day)
        #expect(report.removed == 2)
        for file in left { #expect(!mac.isThere(file)) }
        for file in mac.after { #expect(mac.isThere(file), "\(file)") }
    }

    @Test(arguments: [14, 4])
    func aCleanupOnAFullDiskGoesByTheirAgeToo(videoDays: Int) async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        let full = StorageError.sqlite(code: 13, message: "database or disk is full")
        var job = RetentionJob(
            database: mac.database,
            mediaFolder: mac.media,
            policy: RetentionPolicy(videoDays: videoDays, audioDays: 2)
        )
        job.beforeDeleting = { step in
            if mac.isThere(mac.listed) { throw full }
            guard case .recordings = step else { return }
            for file in mac.after { #expect(mac.isThere(file), "\(file)") }
        }

        let report = try job.run(now: mac.now + hour)

        #expect(report.madeRoom && report.fileErrors.isEmpty)
        #expect(!mac.isThere(mac.listed))
        #expect(try mac.database.mediaFilePaths().isEmpty)
        #expect(mac.isThere(mac.after[0]) == (videoDays == 14))
        for file in mac.after.dropFirst() { #expect(mac.isThere(file), "\(file)") }
        #expect(report.earlierExpired == (videoDays == 14 ? 0 : 1))
    }

    @Test func theNoteNeverSuggestsLowerLimitsAfterARestore() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        func note() throws -> EarlierRecordingsNote {
            try #require(EarlierRecordingsNote.find(in: mac.database, dataDirectory: mac.folder))
        }
        let restored = try note()
        #expect(restored.count == 3 && restored.isRestored)
        #expect(!restored.advice.contains("retentionDays"))
        #expect(restored.advice.contains("until your time limit"))
        #expect(restored.advice(settingsAreMissing: true) == restored.advice)
        #expect(!restored.text.contains("goes missing"))
        #expect(restored.text.hasPrefix("3 recordings aren’t in this history"))
        try HistoryStart.mark(mac.database.fileURL, at: mac.now + day)
        let lost = try note()
        #expect(!lost.isRestored && lost.advice.contains("retentionDays"))
        #expect(lost.text.contains("goes missing") && lost.text.contains("from before"))
    }

    @Test func recordingsPutBackDoNotAnswerForTheDate() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        func jump() throws -> DateJump? {
            try CleanupDates.forget(in: mac.folder)
            return try RetentionJob(
                database: mac.database,
                mediaFolder: mac.media,
                policy: RetentionPolicy(videoDays: 14, audioDays: 30)
            ).dateJump(by: CleanupDates(dataDirectory: mac.folder), now: mac.now + 9 * day)
        }
        let with = try jump()
        for file in mac.after {
            try FileManager.default.removeItem(at: mac.folder.appendingPathComponent(file))
        }
        let without = try jump()
        #expect(with?.days == without?.days && with?.asks == without?.asks)
        #expect(with?.asks == true && with?.isRestored == true)

        _ = try mac.database.deleteRecords(from: .distantPast, to: .distantFuture)
        try mac.media.delete(mac.listed)
        #expect(try jump() == nil)
        let back = mac.folder.appendingPathComponent(mac.after[1])
        try Data("back".utf8).write(to: back)
        try RestoredMac.date(back, mac.now - day)
        #expect(try jump()?.asks == true)
    }

    @Test func deleteRecentStillRemovesThem() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        let report = try RecentDeleter(database: mac.database, mediaFolder: mac.media)
            .delete(from: mac.now - 2 * day, to: .distantFuture)
        #expect(report.fileErrors.isEmpty && report.earlierDeleted == 2)
        #expect(mac.after.map(mac.isThere) == [true, false, false, false])
        #expect(mac.isThere(mac.listed))
    }

    @Test func theTimeLimitStillRemovesThem() async throws {
        let mac = try await RestoredMac()
        defer { mac.remove() }
        let job = RetentionJob(
            database: mac.database,
            mediaFolder: mac.media,
            policy: RetentionPolicy(videoDays: 4, audioDays: 30)
        )
        let report = try job.run(now: mac.now + 60)
        #expect(report.earlierExpired == 1 && report.fileErrors.isEmpty)
        #expect(mac.after.map(mac.isThere) == [false, true, true, true])
    }
}
