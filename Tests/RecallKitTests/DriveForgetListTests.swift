import Foundation
import RecallCore
import RecallDrive
import RecallStorage
import Testing

@testable import RecallKit

@Test func driveForgetMutationsRequireTheSameLock() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let lock = folder.appendingPathComponent(ProcessLock.driveForget.fileName)
    try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
    let queue = folder.appendingPathComponent(DriveForgetList.fileName)
    try Data("old.enc\n".utf8).write(to: queue)

    #expect(throws: StorageError.self) { try DriveForgetList.add(["new.enc"], in: folder) }
    #expect(throws: StorageError.self) { try DriveForgetList.remove(["old.enc"], in: folder) }
    #expect(try DriveForgetList.loadPending(in: folder) == ["old.enc"])
}

@Test func driveForgetPreservesConcurrentRequestsAcrossAcknowledgement() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try DriveForgetList.add(["done.enc", "retry.enc"], in: folder)
    let additions = (0..<6).map { "new-\($0).enc" }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try DriveForgetList.remove(["done.enc"], in: folder) }
        for name in additions {
            group.addTask { try DriveForgetList.add([name], in: folder) }
        }
        try await group.waitForAll()
    }

    let expected = Set(additions + ["retry.enc"])
    #expect(try DriveForgetList.loadPending(in: folder) == expected)
    try DriveForgetList.remove(expected, in: folder)
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
}

@Test func aDeleteSaysWhenCopiesStayOnGoogleDrive() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let deleter = RecentDeleter(
        database: database,
        mediaFolder: MediaFolder(dataDirectory: folder)
    )
    let start = Date(timeIntervalSinceNow: -3_600)
    func delete(from time: Date) throws -> DeletionReport {
        let file = AudioSegment(
            stream: .mic,
            file: "media/audio/2026-01-01/\(UUID().uuidString).m4a.enc",
            startedAt: time,
            endedAt: time.addingTimeInterval(1),
            bytes: 1
        )
        _ = try database.audioSegments.insert(file)
        return try deleter.delete(from: start.addingTimeInterval(-60), to: .distantFuture)
    }

    #expect(try !delete(from: start).driveCopiesStay)
    try GoogleDriveSwitch.set(true, in: folder)
    let queued = try delete(from: start)
    #expect(queued.summary.contains("is pending") && !queued.driveCopiesStay)

    #expect(try !DriveForgetList.turnOffIfEmpty(in: folder))
    #expect(DriveCopiesLeft.note(in: folder) == nil)
    try DriveForgetList.turnOffLeavingCopies(in: folder)
    #expect(!GoogleDriveSwitch.isOn(in: folder) && DriveCopiesLeft.note(in: folder) != nil)
    for text in [try delete(from: start).summary, try delete(from: start).plainSummary] {
        #expect(text.contains("Google Drive may still have copies"))
        #expect(text.contains("Manage apps") && !text.contains("is pending"))
        #expect(text.contains("also from another Mac") && text.contains("full backups"))
    }
    #expect(try !delete(from: Date(timeIntervalSinceNow: 2_592_000)).driveCopiesStay)
    let nothing = try deleter.delete(from: start.addingTimeInterval(-60), to: .distantFuture)
    #expect(!nothing.driveCopiesStay)

    for broken in ["?", "nan", ""] {
        try Data(broken.utf8).write(to: folder.appendingPathComponent(DriveCopiesLeft.fileName))
        #expect(try delete(from: Date(timeIntervalSinceNow: 2_592_000)).driveCopiesStay)
    }

    try GoogleDriveSwitch.set(true, in: folder)
    try Data("cut".utf8).write(to: folder.appendingPathComponent(DriveForgetList.fileName))
    try DriveForgetList.turnOffAfterDeletingCopies(in: folder)
    #expect(!GoogleDriveSwitch.isOn(in: folder) && DriveCopiesLeft.note(in: folder) == nil)
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
}

@Test func aRemovalWaitsWhileSignedInToAnotherAccount() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let time = Date(timeIntervalSince1970: 1_800_000_000)
    _ = try database.audioSegments.insert(
        AudioSegment(stream: .mic, file: "own.enc", startedAt: time, endedAt: time, bytes: 1)
    )
    try DriveForgetList.add(["gone.enc"], in: folder)
    func forget(_ names: [String]) async throws -> [String] {
        let rows = names.map { #"{"id":"\#($0)","name":"\#($0)"}"# }.joined(separator: ",")
        let drive = ScriptedDrive([(200, nil, #"{"files":[\#(rows)]}"#), (204, nil, "")])
        _ = try await MediaArchiver(
            drive: DriveClient(transport: drive, accessToken: { "t" }),
            mediaFolder: MediaFolder(dataDirectory: folder)
        ).forgetPending(knownTo: database)
        return drive.calls
    }

    for other in [[], ["other.enc"]] {
        #expect(try await forget(other) == ["GET"])
        #expect(DriveForgetList.pending(in: folder) == ["gone.enc"])
    }
    #expect(try await forget(["own.enc", "gone.enc"]) == ["GET", "DELETE"])
    #expect(DriveForgetList.pending(in: folder).isEmpty)
    try DriveForgetList.add(["never-sent.enc"], in: folder)
    #expect(try await forget(["own.enc"]) == ["GET"])
    #expect(DriveForgetList.pending(in: folder).isEmpty)
}

@Test(arguments: [true, false])
func deletingEveryCopyNeedsOneOfThisHistory(isOwn: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let time = Date(timeIntervalSince1970: 1_800_000_000)
    _ = try database.audioSegments.insert(
        AudioSegment(stream: .mic, file: "media/own.enc", startedAt: time, endedAt: time, bytes: 1)
    )
    let first = isOwn ? "media/own.enc" : "media/third.enc"
    let files = #"{"files":[{"id":"a","name":"\#(first)"},{"id":"b","name":"media/other.enc"}]}"#
    let drive = ScriptedDrive([(200, nil, files), (204, nil, ""), (204, nil, "")])
    let archiver = MediaArchiver(
        drive: DriveClient(transport: drive, accessToken: { "t" }),
        mediaFolder: MediaFolder(dataDirectory: folder)
    )
    #expect(try await archiver.deleteEveryCopy(ifAnyBelongsTo: database) == (isOwn ? 2 : 0))
    #expect(drive.calls == (isOwn ? ["GET", "DELETE", "DELETE"] : ["GET"]))
}

@Test func deletingEveryCopyGoesOnAfterItStoppedHalfway() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let time = Date(timeIntervalSince1970: 1_800_000_000)
    _ = try database.audioSegments.insert(
        AudioSegment(stream: .mic, file: "media/own.enc", startedAt: time, endedAt: time, bytes: 1)
    )
    let own = #"{"id":"own","name":"media/own.enc"}"#
    let drive = ScriptedDrive([
        (200, nil, #"{"files":[\#(own),{"id":"other","name":"media/other.enc"}]}"#),
        (204, nil, ""), (400, nil, ""),
        (200, nil, #"{"files":[\#(own)]}"#), (204, nil, ""),
    ])
    let archiver = MediaArchiver(
        drive: DriveClient(transport: drive, accessToken: { "t" }),
        mediaFolder: MediaFolder(dataDirectory: folder)
    )

    await #expect(throws: DriveError.self) {
        _ = try await archiver.deleteEveryCopy(ifAnyBelongsTo: database)
    }
    #expect(try await archiver.deleteEveryCopy(ifAnyBelongsTo: database) == 1)
    #expect(drive.lastPathComponents == ["files", "other", "own", "files", "own"])
}

@Test(arguments: [
    Data(), Data("retry.enc\n".utf8) + Data([0xff]), Data("retry.enc\ntruncated".utf8),
])
func driveForgetReadFailurePreservesQueueAndStopsBackup(_ malformed: Data) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let queue = folder.appendingPathComponent(DriveForgetList.fileName)
    try GoogleDriveSwitch.set(true, in: folder)
    try malformed.write(to: queue)
    let drive = ScriptedDrive([])
    let archiver = MediaArchiver(
        drive: DriveClient(transport: drive, accessToken: { "t" }),
        mediaFolder: MediaFolder(dataDirectory: folder)
    )

    #expect(throws: CocoaError.self) { try DriveForgetList.add(["new.enc"], in: folder) }
    #expect(throws: CocoaError.self) { try DriveForgetList.remove(["done.enc"], in: folder) }
    await #expect(throws: CocoaError.self) { try await archiver.forgetPending() }
    await #expect(throws: CocoaError.self) {
        try await archiver.backUp(database, finishedBefore: .distantFuture)
    }
    #expect(throws: CocoaError.self) { try DriveForgetList.turnOffIfEmpty(in: folder) }
    #expect(GoogleDriveSwitch.isOn(in: folder))
    #expect(drive.calls.isEmpty)
    #expect(try Data(contentsOf: queue) == malformed)
}
