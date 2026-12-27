import ArgumentParser
import Foundation
import RecallStorage
import Testing

@testable import RecallCLI

@Test(arguments: ["", "-wal", "-shm"])
func deleteReportsAnUpgradeCopyWithoutThePrimaryDatabase(_ suffix: String) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let command = try DeleteCommand.parse(["--last", "5m", "--yes", "--data-dir", directory.path])

    try command.run()
    #expect(!files.fileExists(atPath: directory.path))
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    try command.run()

    let name = "recall.db-backup-20270113-080000" + suffix
    let marker = Data([1, 7, 5])
    let copy = directory.appendingPathComponent(name)
    try marker.write(to: copy)
    #expect(throws: ExitCode.failure) { try command.run() }
    #expect(try files.contentsOfDirectory(atPath: directory.path) == [name])
    #expect(try Data(contentsOf: copy) == marker)
}

@Test func aDeleteThatCannotOpenTheHistoryStillDropsWaitingRecordings() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-delete-unopened-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let files = try EncryptedFileStore(
        dataDirectory: folder,
        key: DatabaseKey.random(),
        playbackFolder: folder.appendingPathComponent("playback")
    )
    let now = Date()
    var urls: [URL] = []
    for age in [3_600.0, 60] {
        let start = now - age
        let file = try files.write(
            Data(repeating: 4, count: 4_000),
            kind: .video,
            startedAt: start,
            fileExtension: "mp4"
        )
        let url = folder.appendingPathComponent(file)
        let segment = VideoSegment(
            displayID: 1,
            file: file,
            startedAt: start,
            endedAt: start + 5,
            bytes: try EncryptedFileStore.size(of: url),
            width: 320,
            height: 192
        )
        try PendingMediaRows.keep(.video(segment, frames: []), in: files)
        try FileManager.default.setAttributes(
            [.modificationDate: start + 5],
            ofItemAtPath: url.path
        )
        urls.append(url)
    }
    let database = folder.appendingPathComponent(RecallDatabase.fileName)
    try Data(repeating: 7, count: 8_192).write(to: database)
    let keys = InMemoryKeyStore(key: DatabaseKey.random())

    #expect(throws: StorageError.self) {
        try DeleteCommand.open(in: folder, keyStore: keys, deletingSince: now - 300)
    }

    #expect(urls.map { FileManager.default.fileExists(atPath: $0.path) } == [true, false])
    #expect(PendingMediaRows.count(in: MediaFolder(dataDirectory: folder)) == 1)
}
