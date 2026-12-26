import Foundation
import RecallCore
import Testing

@testable import RecallStorage

private struct SweepFixture {
    let folder: URL
    let keyStore = InMemoryKeyStore()
    let database: RecallDatabase
    let files: EncryptedFileStore
    let playback: URL
    let now = Date()

    init() throws {
        folder = try makeTemporaryFolder("media-sweep")
        database = try RecallDatabase.open(in: folder, keyStore: keyStore)
        try HistoryStart.mark(database.fileURL, at: Date(timeIntervalSince1970: 1_600_000_000))
        files = try EncryptedFileStore(
            dataDirectory: folder,
            key: DatabaseKey.random(),
            playbackFolder: folder.appendingPathComponent("playback")
        )
        playback = folder.appendingPathComponent("playback")
        try FileManager.default.createDirectory(at: playback, withIntermediateDirectories: true)
    }

    var sweep: MediaSweep {
        MediaSweep(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: folder),
            playbackFolder: playback
        )
    }

    func mediaFile(withRow: Bool) throws -> String {
        let path = try files.write(
            Data("audio".utf8),
            kind: .audio,
            startedAt: now,
            fileExtension: "m4a"
        )
        if withRow {
            _ = try database.audioSegments.insert(
                AudioSegment(stream: .mic, file: path, startedAt: now, endedAt: now, bytes: 5)
            )
        } else {
            UnsavedMedia.settle(path)
        }
        return path
    }

    func looseFile(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: url)
    }

    func age(_ url: URL, by seconds: TimeInterval) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-seconds)],
            ofItemAtPath: url.path
        )
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}

@Test func sweepRemovesOldOrphansPartialsAndPlaybackCopies() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let kept = fixture.folder.appendingPathComponent(try fixture.mediaFile(withRow: true))
    let orphan = fixture.folder.appendingPathComponent(try fixture.mediaFile(withRow: false))
    let partial = orphan.deletingLastPathComponent().appendingPathComponent(".x.m4a.enc.partial")
    let plain = fixture.playback.appendingPathComponent("old.m4a")
    try fixture.looseFile(partial)
    try fixture.looseFile(plain)
    for url in [kept, orphan, partial, plain] {
        try fixture.age(url, by: 3_600)
    }

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(fixture.exists(kept))
    #expect(!fixture.exists(orphan))
    #expect(!fixture.exists(partial))
    #expect(!fixture.exists(plain))
    #expect(report.removed == 3)
    #expect(report.errors.isEmpty)
}

@Test func sweepLeavesYoungFilesThatMayStillBeInUse() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let orphan = fixture.folder.appendingPathComponent(try fixture.mediaFile(withRow: false))
    let partial = orphan.deletingLastPathComponent().appendingPathComponent(".y.m4a.enc.partial")
    let plain = fixture.playback.appendingPathComponent("now.mov")
    try fixture.looseFile(partial)
    try fixture.looseFile(plain)

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(fixture.exists(orphan))
    #expect(fixture.exists(partial))
    #expect(fixture.exists(plain))
    #expect(report.removed == 0)
}

@Test func filesThatADeleteLeftWithoutRowsGoAtALaterCleanup() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let paths = [try fixture.mediaFile(withRow: true), try fixture.mediaFile(withRow: true)]
    paths.forEach { UnsavedMedia.settle($0) }
    let old = fixture.folder.appendingPathComponent(paths[0])
    let recent = fixture.folder.appendingPathComponent(paths[1])
    try fixture.age(old, by: MediaSweep.minimumAge + 60)
    try fixture.age(recent, by: 0)
    let deleted = try fixture.database.deleteRecords(
        from: fixture.now - 3_600,
        to: .distantFuture
    )
    #expect(deleted.audioSegments.count == 2)
    #expect(fixture.exists(old) && fixture.exists(recent))

    #expect(try fixture.sweep.run(now: fixture.now).removed == 1)
    #expect(!fixture.exists(old) && fixture.exists(recent))
    let later = fixture.now + MediaSweep.minimumAge + 60
    #expect(try fixture.sweep.run(now: later).removed == 1)
    #expect(!fixture.exists(recent))
}

@Test func sweepRemovesPlaybackCopiesOfEndedProcessesAndKeepsRunningOnes() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let ended = fixture.playback.appendingPathComponent("\(pid_t.max)_\(UUID().uuidString).mov")
    let own = fixture.playback.appendingPathComponent("\(getpid())_\(UUID().uuidString).mov")
    let other = fixture.playback.appendingPathComponent("\(getppid())_\(UUID().uuidString).mov")
    let unowned = fixture.playback
        .appendingPathComponent("12345678-1234-4234-8234-123456789012.mov")
    for url in [ended, own, other, unowned] {
        try fixture.looseFile(url)
    }

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(!fixture.exists(ended))
    #expect(fixture.exists(own))
    #expect(fixture.exists(other))
    #expect(fixture.exists(unowned))
    #expect(report.removed == 1)
    #expect(report.errors.isEmpty)
}

@Test func aLeftoverPartialFileDoesNotCountAsSavedMedia() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let media = MediaFolder(dataDirectory: fixture.folder)
    try fixture.looseFile(media.root.appendingPathComponent("audio/2026-11-29/.z.m4a.enc.partial"))

    #expect(media.hasFiles() == false)
}

@Test func eachDataFolderGetsItsOwnPlaybackFolder() throws {
    let key = DatabaseKey.random()
    let one = URL(fileURLWithPath: "/tmp/recall-a")
    let two = URL(fileURLWithPath: "/tmp/recall-b")
    let first = try EncryptedFileStore(dataDirectory: one, key: key).playbackFolder
    let second = try EncryptedFileStore(dataDirectory: two, key: key).playbackFolder
    #expect(first != second)
    #expect(first.deletingLastPathComponent().lastPathComponent == "recall-playback")
    #expect(second.deletingLastPathComponent().lastPathComponent == "recall-playback")
    #expect(try EncryptedFileStore(dataDirectory: one, key: key).playbackFolder == first)
}

@Test func theSweepEmptiesOnlyItsOwnDataFoldersPlaybackFolder() throws {
    let fixture = try SweepFixture()
    let database = fixture.database
    let one = URL(fileURLWithPath: "/tmp/recall-a")
    let two = URL(fileURLWithPath: "/tmp/recall-b")
    let sweep = MediaSweep(database: database, mediaFolder: MediaFolder(dataDirectory: one))
    let store = try EncryptedFileStore(dataDirectory: one, key: DatabaseKey.random())
    #expect(sweep.playbackFolder == store.playbackFolder)
    #expect(sweep.playbackFolder != EncryptedFileStore.playbackFolder(for: two))
}

private func pendingAudio(_ fixture: SweepFixture) throws -> (media: URL, sidecar: URL) {
    let path = try fixture.mediaFile(withRow: false)
    let media = fixture.folder.appendingPathComponent(path)
    let bytes = try EncryptedFileStore.size(of: media)
    let segment = AudioSegment(
        stream: .mic,
        file: path,
        startedAt: fixture.now,
        endedAt: fixture.now,
        bytes: bytes
    )
    try PendingMediaRows.keep(.audio(segment), in: fixture.files)
    let sidecar = fixture.folder.appendingPathComponent(PendingMediaRows.sidecarPath(for: path))
    return (media, sidecar)
}

@Test func aSweepWithoutTheKeyKeepsAMediaFileThatWaitsForItsRow() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let pending = try pendingAudio(fixture)
    try fixture.age(pending.media, by: 3_600)
    try fixture.age(pending.sidecar, by: 3_600)

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(fixture.exists(pending.media))
    #expect(fixture.exists(pending.sidecar))
    #expect(report.removed == 0)
    #expect(PendingMediaRows.count(in: MediaFolder(dataDirectory: fixture.folder)) == 1)
}

@Test func aDamagedPendingFileIsCountedLostAndThenSwept() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let pending = try pendingAudio(fixture)
    let handle = try FileHandle(forWritingTo: pending.media)
    try handle.truncate(atOffset: 10)
    try handle.close()
    try fixture.age(pending.media, by: 3_600)
    let files = fixture.files
    let sweep = MediaSweep(
        database: fixture.database,
        mediaFolder: MediaFolder(dataDirectory: fixture.folder),
        playbackFolder: fixture.playback,
        mediaFiles: LazyMediaFiles { files }
    )

    let report = try sweep.run(now: fixture.now)

    #expect(report.recovered == 0)
    #expect(report.lost == 1)
    #expect(!fixture.exists(pending.sidecar))
    #expect(!fixture.exists(pending.media))
    #expect(MediaLossLog(dataDirectory: fixture.folder).entries().count == 1)
    #expect(
        try fixture.database.audioSegments.segments(from: .distantPast, to: .distantFuture).isEmpty
    )
}

@Test func discardRemovesPendingMediaWrittenSinceTheStart() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let old = try pendingAudio(fixture)
    let recent = try pendingAudio(fixture)
    try fixture.age(old.media, by: 3_600)

    let removed = PendingMediaRows.discard(
        in: MediaFolder(dataDirectory: fixture.folder),
        writtenSince: fixture.now.addingTimeInterval(-600)
    )

    #expect(removed == 2)
    #expect(fixture.exists(old.media))
    #expect(fixture.exists(old.sidecar))
    #expect(!fixture.exists(recent.media))
    #expect(!fixture.exists(recent.sidecar))
}

@Test func aSavedClipCutShortBySleepOrPowerLossIsDroppedAndLogged() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let intact = try fixture.files.write(
        Data(repeating: 1, count: 4_000),
        kind: .audio,
        startedAt: fixture.now,
        fileExtension: "m4a"
    )
    let cut = try fixture.files.write(
        Data(repeating: 2, count: 4_000),
        kind: .audio,
        startedAt: fixture.now,
        fileExtension: "m4a"
    )
    for path in [intact, cut] {
        let size = try EncryptedFileStore.size(of: fixture.folder.appendingPathComponent(path))
        _ = try fixture.database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: path,
                startedAt: fixture.now,
                endedAt: fixture.now,
                bytes: size
            )
        )
    }
    let handle = try FileHandle(forWritingTo: fixture.folder.appendingPathComponent(cut))
    try handle.truncate(atOffset: 100)
    try handle.close()

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(report.lost == 1)
    #expect(fixture.exists(fixture.folder.appendingPathComponent(intact)))
    #expect(!fixture.exists(fixture.folder.appendingPathComponent(cut)))
    let left = try fixture.database.audioSegments.segments(from: .distantPast, to: .distantFuture)
    #expect(left.map(\.file) == [intact])
    #expect(MediaLossLog(dataDirectory: fixture.folder).entries().count == 1)
}

@Test func aVideoSegmentCutShortIsDroppedWithItsFrames() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let path = try fixture.files.write(
        Data(repeating: 3, count: 4_000),
        kind: .video,
        startedAt: fixture.now,
        fileExtension: "mp4"
    )
    let size = try EncryptedFileStore.size(of: fixture.folder.appendingPathComponent(path))
    _ = try fixture.database.insertVideo(
        VideoSegment(
            displayID: 1,
            file: path,
            startedAt: fixture.now,
            endedAt: fixture.now.addingTimeInterval(5),
            bytes: size,
            width: 320,
            height: 192
        ),
        frames: [PendingFrame(capturedAt: fixture.now, offsetMilliseconds: 0)]
    )
    let handle = try FileHandle(forWritingTo: fixture.folder.appendingPathComponent(path))
    try handle.truncate(atOffset: 64)
    try handle.close()

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(report.lost == 1)
    #expect(try fixture.database.video.segments(from: .distantPast, to: .distantFuture).isEmpty)
    #expect(try fixture.database.video.frames(from: .distantPast, to: .distantFuture).isEmpty)
}

@Test(arguments: [MediaKind.audio, .video])
func aBackedUpRecordingCutShortKeepsItsEntry(kind: MediaKind) throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    _ = try fixture.database.backupLine()
    let path = try fixture.files.write(
        Data(repeating: 4, count: 4_000),
        kind: kind,
        startedAt: fixture.now,
        fileExtension: kind == .audio ? "m4a" : "mp4"
    )
    let file = fixture.folder.appendingPathComponent(path)
    let size = try EncryptedFileStore.size(of: file)
    if kind == .audio {
        _ = try fixture.database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: path,
                startedAt: fixture.now,
                endedAt: fixture.now,
                bytes: size
            )
        )
    } else {
        _ = try fixture.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: fixture.now,
                endedAt: fixture.now.addingTimeInterval(5),
                bytes: size,
                width: 320,
                height: 192
            ),
            frames: [PendingFrame(capturedAt: fixture.now, offsetMilliseconds: 0)]
        )
    }
    _ = try fixture.sweep.run(now: fixture.now)
    #expect(fixture.exists(file))
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 64)
    try handle.close()

    let report = try fixture.sweep.run(now: fixture.now)

    #expect(report.lost == 1 && report.errors.isEmpty)
    #expect(MediaLossLog(dataDirectory: fixture.folder).entries().count == 1)
    #expect(!fixture.exists(file))
    #expect(try fixture.database.mediaFilePaths() == [path])
    let frames = try fixture.database.video.frames(from: .distantPast, to: .distantFuture)
    #expect(frames.count == (kind == .audio ? 0 : 1))
    #expect(try fixture.sweep.run(now: fixture.now) == MediaSweepReport())
    #expect(try fixture.database.mediaFilePaths() == [path])

    try fixture.database.removeBackupTables()
    let other = try fixture.mediaFile(withRow: true)
    try FileHandle(forWritingTo: fixture.folder.appendingPathComponent(other))
        .truncate(atOffset: 1)
    #expect(try fixture.sweep.run(now: fixture.now).lost == 1)
    #expect(try fixture.database.mediaFilePaths() == [path])
}

@Test func aPendingRowSavedByAnotherProcessMidRecoveryIsNotSavedTwice() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let path = try fixture.mediaFile(withRow: false)
    let bytes = try EncryptedFileStore.size(of: fixture.folder.appendingPathComponent(path))
    let row = MediaRow.audio(
        AudioSegment(
            stream: .mic,
            file: path,
            startedAt: fixture.now,
            endedAt: fixture.now,
            bytes: bytes
        )
    )
    try PendingMediaRows.keep(row, in: fixture.files)
    let other = try RecallDatabase(
        databaseURL: fixture.folder.appendingPathComponent(RecallDatabase.fileName),
        keyStore: fixture.keyStore
    )
    fixture.database.database.setBusyTimeout(milliseconds: 0)
    try other.database.execute("BEGIN IMMEDIATE")
    try other.insert(row)
    let otherCommits = BusyRetry(attempts: 2) { try? other.database.execute("COMMIT") }

    let report = PendingMediaRows.recover(
        into: fixture.database,
        files: fixture.files,
        busyRetry: otherCommits
    )

    #expect(report.recovered == 1)
    #expect(report.errors.isEmpty)
    let saved = try fixture.database.audioSegments.segments(from: .distantPast, to: .distantFuture)
    #expect(saved.map(\.file) == [path])
    #expect(PendingMediaRows.count(in: MediaFolder(dataDirectory: fixture.folder)) == 0)
}

@Test func aPendingVideoRowIsRecoveredWithItsFrames() throws {
    let fixture = try SweepFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let path = try fixture.files.write(
        Data(repeating: 4, count: 4_000),
        kind: .video,
        startedAt: fixture.now,
        fileExtension: "mp4"
    )
    let size = try EncryptedFileStore.size(of: fixture.folder.appendingPathComponent(path))
    let segment = VideoSegment(
        displayID: 1,
        file: path,
        startedAt: fixture.now,
        endedAt: fixture.now.addingTimeInterval(5),
        bytes: size,
        width: 320,
        height: 192
    )
    let frames = [PendingFrame(capturedAt: fixture.now, offsetMilliseconds: 0)]
    try PendingMediaRows.keep(.video(segment, frames: frames), in: fixture.files)

    let report = PendingMediaRows.recover(into: fixture.database, files: fixture.files)

    #expect(report.recovered == 1)
    #expect(report.errors.isEmpty)
    let saved = try fixture.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(saved.map(\.file) == [path])
    #expect(try fixture.database.video.frames(from: .distantPast, to: .distantFuture).count == 1)
}
