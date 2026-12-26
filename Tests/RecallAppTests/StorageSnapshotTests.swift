import Foundation
import RecallTestSupport
import Testing

@testable import RecallApp

@MainActor
@Test func storageSnapshotCountsDatabaseFilesAndLocalMedia() async throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let files = [
        "recall.db": 100,
        "recall.db-wal": 20,
        "recall.db-shm": 3,
        "recall.db-backup-20260101-120000": 40,
        "media/video/day/first": 50,
        "media/video/day/second": 15,
        "media/audio/day/first": 9,
        "coverage/media/local/day/first": 30,
        "coverage/media/page/day/first": 4,
        "unrelated": 1_000,
    ]
    for (name, count) in files {
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0, count: count).write(to: file)
    }

    let model = SettingsModel(dataDirectory: folder, usage: { nil }, handle: { _ in })
    let snapshot = try await model.storage()

    #expect(snapshot.database == 163)
    #expect(snapshot.video == 99)
    #expect(snapshot.audio == 9)
    #expect(snapshot.total == 271)
}

@Test func storageSnapshotDoesNotCreateMissingFiles() async throws {
    let folder = temporaryFolder()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let snapshot = try await StorageSnapshot.measure(in: folder)
    #expect(snapshot.total == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
}

@Test func storageSnapshotRejectsLinkedMediaFolders() async throws {
    let folder = temporaryFolder()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createSymbolicLink(
        at: folder.appendingPathComponent("media"),
        withDestinationURL: folder
    )
    await #expect(throws: CocoaError.self) {
        try await StorageSnapshot.measure(in: folder)
    }
}

@Test func storageSnapshotWarnsOnlyForKnownLowSpace() {
    func warns(_ available: Int64?) -> Bool {
        StorageSnapshot(database: 0, video: 0, audio: 0, available: available).lowSpace
    }
    #expect(!warns(nil))
    #expect(warns(0))
    #expect(warns(9_999_999_999))
    #expect(!warns(10_000_000_000))
}
