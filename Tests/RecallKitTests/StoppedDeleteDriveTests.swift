import Foundation
import RecallCore
import RecallProcessTestSupport
import Testing
import os

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

private enum StoppedDelete: CaseIterable, Sendable {
    case deleteRecent, windowVideoTooOld, textTooOld, storageLimit
}

private struct StoppedDeleteRig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-stopped-delete-\(UUID().uuidString)")
    let keys = InMemoryKeyStore()
    let database: RecallDatabase
    let media: MediaFolder
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let store: EncryptedFileStore

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        try HistoryStart.mark(database.fileURL, at: Date(timeIntervalSince1970: 1_600_000_000))
        media = MediaFolder(dataDirectory: folder)
        store = try EncryptedFileStore(
            dataDirectory: folder,
            key: DatabaseKey.random(),
            playbackFolder: folder.appendingPathComponent("playback")
        )
        try GoogleDriveSwitch.set(true, in: folder)
    }

    func text(hoursAgo: Double, app: String = "com.apple.Notes", words: Int = 1) throws -> UUID {
        let moment = Moment(
            timestamp: now.addingTimeInterval(-hoursAgo * 3_600),
            appName: app == OwnApp.bundleID ? "Recall" : "Notes",
            bundleID: app,
            windowTitle: "generated",
            text: (0..<words).map { "word\($0 * 7_919 % 90_000)" }.joined(separator: " "),
            source: .accessibility
        )
        try database.moments.insert(moment)
        return moment.id
    }

    func windowVideo(hoursAgo: Double) throws -> String {
        let start = now.addingTimeInterval(-hoursAgo * 3_600)
        let shown = try text(hoursAgo: hoursAgo, app: OwnApp.bundleID)
        let file = try store.write(
            Data(repeating: 1, count: 500),
            kind: .video,
            startedAt: start,
            fileExtension: "mp4"
        )
        _ = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: file,
                startedAt: start,
                endedAt: start.addingTimeInterval(5),
                bytes: 500,
                width: 2,
                height: 2
            ),
            frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)],
            showing: [shown]
        )
        return file
    }

    func prepare(_ way: StoppedDelete) throws -> (file: String, run: @Sendable () throws -> Void) {
        let (database, media, now) = (database, media, now)
        func cleanup(videoDays: Int, textDays: Int?) -> @Sendable () throws -> Void {
            let policy = RetentionPolicy(videoDays: videoDays, audioDays: 30, textDays: textDays)
            let job = RetentionJob(database: database, mediaFolder: media, policy: policy)
            return { _ = try job.run(now: now) }
        }
        switch way {
        case .deleteRecent:
            let file = try windowVideo(hoursAgo: 1)
            let deleter = RecentDeleter(database: database, mediaFolder: media)
            let start = now.addingTimeInterval(-7_200)
            return (file, { _ = try deleter.delete(from: start, to: .distantFuture) })
        case .windowVideoTooOld:
            return (try windowVideo(hoursAgo: 5 * 24), cleanup(videoDays: 8, textDays: nil))
        case .textTooOld:
            _ = try text(hoursAgo: 100 * 24)
            return (try windowVideo(hoursAgo: 10 * 24), cleanup(videoDays: 28, textDays: 90))
        case .storageLimit:
            for index in 0..<60 { _ = try text(hoursAgo: 48 + Double(index), words: 1_500) }
            let file = try windowVideo(hoursAgo: 1)
            _ = try database.purgeDeletedContent()
            let sizes = try StorageUsage.measure(
                dataDirectory: folder,
                database: database,
                now: now,
                growth: false
            ).sizes
            let limit = StorageBudget(
                database: database,
                mediaFolder: media,
                budget: sizes.total - sizes.text / 4,
                deletesOldText: true
            )
            return (file, { _ = limit.enforce(now: now) })
        }
    }

    func stopAfterTheDelete(of file: String, _ run: @escaping @Sendable () throws -> Void) throws
        -> URL?
    {
        let clock = ProcessInfo.processInfo
        let stopped = folder.deletingLastPathComponent()
            .appendingPathComponent("recall-stopped-delete-\(UUID().uuidString)")
        let ended = OSAllocatedUnfairLock<Result<Void, any Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        var isUsable = false
        defer { if !isUsable { try? FileManager.default.removeItem(at: stopped) } }
        isUsable = try ProcessLock.driveForget.held(in: folder) {
            var beforeTheDelete = clock.systemUptime
            Thread.detachNewThread {
                let result = Result { try run() }
                ended.withLock { $0 = result }
                done.signal()
            }
            try waitOnThisThread("the delete") {
                let now = clock.systemUptime
                guard try database.mediaFilePaths().contains(file) else { return true }
                beforeTheDelete = now
                return false
            }
            let copied = Result { try FileManager.default.copyItem(at: folder, to: stopped) }
            guard clock.systemUptime - beforeTheDelete < Self.sureItStillWaits else { return false }
            try copied.get()
            return true
        }
        do {
            guard done.wait(timeout: .now() + Self.hang) == .success,
                let result = ended.withLock({ $0 })
            else { throw NeverFinished() }
            try result.get()
        } catch {
            isUsable = false
            throw error
        }
        return isUsable ? stopped : nil
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    private struct NeverFinished: Error {}
    private static let hang: TimeInterval = 5 * 60
    private static let sureItStillWaits: TimeInterval = 25
}

private struct StoppedHistory: Sendable {
    let folder: URL
    let file: String
    let key: Data
    let now: Date

    static func make(_ way: StoppedDelete) async throws -> StoppedHistory {
        for _ in 0..<5 {
            if let made = try await onOwnThread({ try attempt(way) }) { return made }
        }
        throw TooSlow()
    }

    private static func attempt(_ way: StoppedDelete) throws -> StoppedHistory? {
        let rig = try StoppedDeleteRig()
        defer { rig.remove() }
        let (file, run) = try rig.prepare(way)
        let key = try rig.keys.loadOrCreateKey()
        return try rig.stopAfterTheDelete(of: file, run).map {
            StoppedHistory(folder: $0, file: file, key: key, now: rig.now)
        }
    }

    private struct TooSlow: Error {}
}

private func onOwnThread<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value)
    async throws -> Value
{
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { continuation.resume(with: Result { try work() }) }
    }
}

@Test(arguments: StoppedDelete.allCases)
private func aDeleteThatStopsBeforeItAsksDriveStillRemovesTheCopy(_ way: StoppedDelete)
    async throws
{
    let stopped = try await StoppedHistory.make(way)
    defer { try? FileManager.default.removeItem(at: stopped.folder) }
    let file = stopped.file

    let keys = InMemoryKeyStore(key: stopped.key)
    let database = try RecallDatabase.open(in: stopped.folder, keyStore: keys)
    #expect(try !database.mediaFilePaths().contains(file))
    let copy = #"{"id":"a","name":"\#(file)","size":"1","md5Checksum":"0"}"#
    let drive = ScriptedDrive([(200, nil, #"{"files":[\#(copy)]}"#), (204, nil, "")])
    let report = try await MediaArchiver(
        drive: DriveClient(transport: drive, accessToken: { "t" }),
        mediaFolder: MediaFolder(dataDirectory: stopped.folder)
    ).forgetPending(knownTo: database)

    #expect(report.forgotten == [file])
    #expect(drive.calls == ["GET", "DELETE"])
    #expect(try DriveForgetList.loadPending(in: stopped.folder).isEmpty)
}

@Test(arguments: StoppedDelete.allCases)
private func aDeleteThatFailsAtItsEndTakesBackItsNoteForDrive(_ way: StoppedDelete) throws {
    let rig = try StoppedDeleteRig()
    defer { rig.remove() }
    let (file, run) = try rig.prepare(way)
    try rig.database.database.execute(
        """
        CREATE TABLE missing_in_this_test (id INTEGER PRIMARY KEY);
        CREATE TABLE only_for_this_test (
            id INTEGER REFERENCES missing_in_this_test(id) DEFERRABLE INITIALLY DEFERRED
        );
        CREATE TRIGGER stop_at_the_end AFTER DELETE ON video_segments
        BEGIN INSERT INTO only_for_this_test VALUES (1); END;
        """
    )

    if way == .storageLimit { try run() } else { #expect(throws: StorageError.self) { try run() } }

    #expect(try rig.database.mediaFilePaths().contains(file))
    #expect(try FileManager.default.fileExists(atPath: rig.media.url(for: file).path))
    #expect(try !DriveForgetList.hasUnsureNotes(in: rig.folder))
    #expect(try DriveForgetList.loadPending(in: rig.folder).isEmpty)
}

@Test(arguments: StoppedDelete.allCases)
private func aDeleteFinishesWithDriveOffEvenWhenTheSwitchCannotBeRead(_ way: StoppedDelete) throws {
    let rig = try StoppedDeleteRig()
    defer { try? FileManager.default.removeItem(at: rig.folder) }
    let (file, run) = try rig.prepare(way)
    let manager = FileManager.default
    let look = GoogleDriveSwitch.url(in: rig.folder)
    try manager.removeItem(at: look)
    try manager.createSymbolicLink(atPath: look.path, withDestinationPath: look.path)
    #expect(throws: (any Error).self) { try Data(contentsOf: look) }

    try run()

    #expect(try !rig.database.mediaFilePaths().contains(file))
    #expect(try !manager.fileExists(atPath: rig.media.url(for: file).path))
    #expect(!rig.database.hasPendingPurge)
    let names = try manager.contentsOfDirectory(atPath: rig.folder.path)
    #expect(!names.contains { $0.hasPrefix(DriveForgetList.fileName) })
}

@Test(.enabled(if: geteuid() != 0))
func lookingForDriveInAnUnreadableFolderCountsAsOffAndFailsNothing() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-unreadable-\(UUID().uuidString)")
    let manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? manager.removeItem(at: folder)
    }
    try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
    #expect(throws: (any Error).self) { try manager.contentsOfDirectory(atPath: folder.path) }

    #expect(try DriveForgetList.prepare(["clip"], in: folder).map { _ in "noted" } == nil)
    let drive = DriveForgetList.queue(["clip"], noted: nil, in: folder)

    #expect(!drive.isQueued)
    #expect(drive.errors.isEmpty)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    #expect(try manager.contentsOfDirectory(atPath: folder.path).isEmpty)
}
