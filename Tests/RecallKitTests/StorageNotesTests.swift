import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

private func temporaryDataFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-storage-notes-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

@Test func statusSaysNothingExtraWhenStorageIsSettled() throws {
    let folder = try temporaryDataFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(StorageNotes.lines(in: folder, purgePending: false).isEmpty)
    #expect(!StorageNotes.isRemovingVideo(in: folder))
}

@Test func statusSaysAScrubIsStillPending() throws {
    let folder = try temporaryDataFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let lines = StorageNotes.lines(in: folder, purgePending: true)
    #expect(lines.count == 1)
    #expect(lines.first?.hasPrefix("Scrub pending: ") == true)
}

@Test func statusSaysThatTheOldArchiveHoldsEverything() throws {
    let folder = try temporaryDataFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data().write(to: folder.appendingPathComponent("google-drive-on"))
    try Data("d".utf8).write(to: folder.appendingPathComponent("recall.db-backup-20260601-120000"))
    let lines = StorageNotes.lines(in: folder, purgePending: false)
    #expect(lines.first?.contains("deletes nothing by age or space until you turn it off") == true)
    #expect(lines.last?.contains("Recall keeps them until you turn that off.") == true)

    #expect(try DriveForgetList.turnOffIfEmpty(in: folder))
    let after = StorageNotes.lines(in: folder, purgePending: false)
    #expect(after.first?.contains("Google Drive may still have copies") == true)
    #expect(after.last?.contains("Recall keeps them until") == false)
}

@Test func statusSaysMediaWaitsForItsRowAndWhenMediaWasLost() throws {
    let folder = try temporaryDataFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let files = try EncryptedFileStore(
        dataDirectory: folder,
        key: DatabaseKey.random(),
        playbackFolder: folder.appendingPathComponent("playback")
    )
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let path = try files.write(Data("a".utf8), kind: .audio, startedAt: now, fileExtension: "m4a")
    try PendingMediaRows.keep(
        .audio(AudioSegment(stream: .mic, file: path, startedAt: now, endedAt: now, bytes: 1)),
        in: files
    )
    MediaLossLog(dataDirectory: folder).record(2, at: now)

    let lines = StorageNotes.lines(in: folder, purgePending: false)

    #expect(lines.count == 2)
    #expect(lines.first?.hasPrefix("Media waiting: 1 recording saved to disk") == true)
    #expect(lines.last?.hasPrefix("Media lost:    2 recordings cut short or never saved") == true)
}

@Test func statusSaysADiscardedVideoIsStillBeingRemoved() throws {
    let folder = try temporaryDataFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let markers = folder.appendingPathComponent("discarded-video", isDirectory: true)
    try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
    try Data().write(to: markers.appendingPathComponent("2027-01-15.\(UUID().uuidString)"))
    let lines = StorageNotes.lines(in: folder, purgePending: false)
    #expect(lines.count == 1)
    #expect(lines.first?.hasPrefix("Video leaving: 1 recording") == true)
    #expect(StorageNotes.isRemovingVideo(in: folder))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: markers.path)
    defer {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: markers.path
        )
    }
    let unread = StorageNotes.lines(in: folder, purgePending: false)
    #expect(unread.first?.hasPrefix("Video leaving: Recall cannot read") == true)
    #expect(StorageNotes.isRemovingVideo(in: folder))
}
