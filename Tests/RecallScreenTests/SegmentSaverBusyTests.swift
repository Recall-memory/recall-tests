import Foundation
import RecallCore
import Testing

@testable import RecallScreen
@testable import RecallStorage

private struct BusyRig {
    let folder: URL
    let saver: RecallDatabase
    let writer: RecallDatabase
    let mediaFiles: LazyMediaFiles

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-busy-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let keyStore = InMemoryKeyStore()
        let url = folder.appendingPathComponent("recall.db")
        saver = try RecallDatabase(databaseURL: url, keyStore: keyStore)
        writer = try RecallDatabase(databaseURL: url, keyStore: keyStore)
        saver.database.setBusyTimeout(milliseconds: 0)
        let folder = folder
        let key = DatabaseKey.random()
        mediaFiles = LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    }

    var segment: ClosedSegment {
        ClosedSegment(
            displayID: 1,
            startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
            endedAt: Date(timeIntervalSinceReferenceDate: 800_000_300),
            width: 64,
            height: 36,
            movie: Data(repeating: 7, count: 64),
            frames: [
                KeptFrame(
                    capturedAt: Date(timeIntervalSinceReferenceDate: 800_000_010),
                    offsetMilliseconds: 10_000
                )
            ]
        )
    }

    func mediaFileCount() -> Int {
        let walker = FileManager.default.enumerator(
            atPath: folder.appendingPathComponent(MediaFolder.folderName).path
        )
        var count = 0
        while let path = walker?.nextObject() as? String {
            let isHidden = (path as NSString).lastPathComponent.hasPrefix(".")
            if walker?.fileAttributes?[.type] as? FileAttributeType == .typeRegular, !isHidden {
                count += 1
            }
        }
        return count
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
    }
}

@Test func aBusyDatabaseKeepsTheSegmentFile() throws {
    let rig = try BusyRig()
    defer { rig.cleanUp() }
    try rig.writer.database.execute("BEGIN IMMEDIATE")
    #expect(throws: StorageError.self) {
        try SegmentSaver(database: rig.saver, mediaFiles: rig.mediaFiles).save(rig.segment)
    }
    try rig.writer.database.execute("COMMIT")
    #expect(rig.mediaFileCount() == 1)
}

@Test func aBusyInsertIsTriedAgainAndSaved() throws {
    let rig = try BusyRig()
    defer { rig.cleanUp() }
    try rig.writer.database.execute("BEGIN IMMEDIATE")
    let writer = rig.writer
    let retry = BusyRetry(attempts: 3) { try? writer.database.execute("COMMIT") }
    let saved = try SegmentSaver(database: rig.saver, mediaFiles: rig.mediaFiles, busyRetry: retry)
        .save(rig.segment)
    #expect(saved.id != nil)
    #expect(rig.mediaFileCount() == 1)
}

@Test func onlyBusyAndLockedCountAsBusy() {
    #expect(BusyRetry.isBusy(StorageError.sqlite(code: 5, message: "")))
    #expect(BusyRetry.isBusy(StorageError.sqlite(code: 6, message: "")))
    #expect(BusyRetry.isBusy(StorageError.sqlite(code: 517, message: "")))
    #expect(!BusyRetry.isBusy(StorageError.sqlite(code: 19, message: "")))
    #expect(!BusyRetry.isBusy(StorageError.wrongKey))
}

@Test func aSegmentWhoseInsertStayedBusyIsAddedAtTheNextSweep() throws {
    let rig = try BusyRig()
    defer { rig.cleanUp() }
    try rig.writer.database.execute("BEGIN IMMEDIATE")
    #expect(throws: StorageError.self) {
        try SegmentSaver(
            database: rig.saver,
            mediaFiles: rig.mediaFiles,
            busyRetry: .init(attempts: 2)
        )
        .save(rig.segment)
    }
    try rig.writer.database.execute("COMMIT")
    let sweep = MediaSweep(
        database: rig.writer,
        mediaFolder: MediaFolder(dataDirectory: rig.folder),
        playbackFolder: rig.folder.appendingPathComponent("playback"),
        mediaFiles: rig.mediaFiles
    )
    let report = try sweep.run(now: Date().addingTimeInterval(3600))
    #expect(report.recovered == 1)
    #expect(report.removed == 0)
    let saved = try rig.writer.video.segments(from: .distantPast, to: .distantFuture)
    #expect(saved.count == 1)
    #expect(saved.first?.width == 64)
    #expect(try rig.writer.video.frameCount() == 1)
    #expect(rig.mediaFileCount() == 1)
    #expect(PendingMediaRows.count(in: MediaFolder(dataDirectory: rig.folder)) == 0)
}

private final class Tries: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0

    func next() -> Int {
        lock.withLock {
            made += 1
            return made
        }
    }
}

private func localOnlyEvidence(for segment: ClosedSegment) -> SegmentEvidence {
    SegmentEvidence.kept(
        session: CaptureSessionID(),
        frames: segment.frames.map {
            SegmentEvidence.Kept(frame: $0, restriction: .localOnly(.addressUnknown))
        },
        endingAt: segment.endedAt
    )
}

@Test(arguments: [3, 99])
func aVideoKeptOnThisMacWaitsLongerForABusyDatabase(freeAfter: Int) throws {
    let rig = try BusyRig()
    defer { rig.cleanUp() }
    try rig.writer.database.execute("BEGIN IMMEDIATE")
    let writer = rig.writer
    let tries = Tries()
    let retry = BusyRetry(attempts: 2) {
        if tries.next() == freeAfter { try? writer.database.execute("COMMIT") }
    }
    let saver = SegmentSaver(database: rig.saver, mediaFiles: rig.mediaFiles, busyRetry: retry)
    let evidence = localOnlyEvidence(for: rig.segment)
    let losses = rig.folder.appendingPathComponent("media-lost.log")
    let isFreed = freeAfter < 99
    if isFreed {
        guard case .localOnly = try saver.save(rig.segment, evidence: evidence) else {
            Issue.record("The video was not kept on this Mac")
            return
        }
    } else {
        #expect(throws: StorageError.self) { try saver.save(rig.segment, evidence: evidence) }
        try writer.database.execute("COMMIT")
    }

    let reader = CoverageReader(database: rig.writer, files: rig.mediaFiles)
    let kept = try reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
    #expect(kept.count == (isFreed ? 1 : 0))
    let lines = (try? String(contentsOf: losses, encoding: .utf8))?.split(separator: "\n").count
    #expect((lines ?? 0) == (isFreed ? 0 : 1))
}

@Test func aStopOrADeleteEndsTheLongerWait() throws {
    let rig = try BusyRig()
    defer { rig.cleanUp() }
    try rig.writer.database.execute("BEGIN IMMEDIATE")
    let patience = SavePatience()
    patience.capture(true)
    let mayWait = patience.ticket()
    #expect(mayWait())
    let tries = Tries()
    let retry = BusyRetry(attempts: 2) { if tries.next() == 2 { patience.capture(false) } }
    let saver = SegmentSaver(database: rig.saver, mediaFiles: rig.mediaFiles, busyRetry: retry)
    #expect(throws: StorageError.self) {
        try saver.save(
            rig.segment,
            evidence: localOnlyEvidence(for: rig.segment),
            mayWaitLonger: mayWait
        )
    }
    try rig.writer.database.execute("COMMIT")
    #expect(tries.next() == 3)
    let losses = rig.folder.appendingPathComponent("media-lost.log")
    let lines = try String(contentsOf: losses, encoding: .utf8).split(separator: "\n")
    #expect(lines.count == 1)

    patience.capture(true)
    #expect(mayWait())
    patience.discarded()
    #expect(!mayWait())
    #expect(patience.ticket()())
}
