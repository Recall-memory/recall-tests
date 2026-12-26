import Foundation
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallStorage

private let full = StorageError.sqlite(code: 13, message: "database or disk is full")
private let clipBytes = 200_000
private let longClipBytes = 200_000_000
private struct Broken: Error {}

private final class Seen<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [Value] = []

    var values: [Value] { lock.withLock { kept } }

    func add(_ value: Value) { lock.withLock { kept.append(value) } }
}

private struct Rig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-full-disk-\(UUID().uuidString)")
    let database: RecallDatabase
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init(startedDaysAgo days: Double = 9_000) throws {
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        try HistoryStart.mark(database.fileURL, at: daysAgo(days))
    }

    var media: MediaFolder { MediaFolder(dataDirectory: folder) }

    func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 24 * 60 * 60) }

    func url(_ file: String) -> URL { folder.appendingPathComponent(file) }

    func record(
        _ kind: MediaKind,
        _ days: Double,
        bytes: Int = clipBytes,
        isListed: Bool = true
    ) throws -> String {
        let start = daysAgo(days)
        let end = start.addingTimeInterval(60)
        let path = media.newRelativePath(
            kind: kind,
            date: start,
            fileExtension: kind == .audio ? "m4a" : "mp4"
        )
        try FileManager.default.createDirectory(
            at: url(path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data([7]).write(to: url(path))
        let file = try FileHandle(forWritingTo: url(path))
        try file.truncate(atOffset: UInt64(bytes))
        try file.close()
        try FileManager.default.setAttributes(
            [.creationDate: start, .modificationDate: end],
            ofItemAtPath: url(path).path
        )
        guard isListed else { return path }
        switch kind {
        case .audio:
            _ = try database.audioSegments.insert(
                AudioSegment(
                    stream: .mic,
                    file: path,
                    startedAt: start,
                    endedAt: end,
                    bytes: bytes
                )
            )
        case .video:
            _ = try database.video.insertSegment(
                VideoSegment(
                    displayID: 1,
                    file: path,
                    startedAt: start,
                    endedAt: end,
                    bytes: bytes,
                    width: 2,
                    height: 2
                )
            )
        }
        return path
    }

    func ownWindow(_ days: Double) throws -> String {
        let start = daysAgo(days)
        let copy = Moment(
            timestamp: start,
            appName: "Recall",
            bundleID: OwnApp.bundleID,
            windowTitle: "Search",
            text: "a list",
            source: .accessibility
        )
        try database.moments.insert(copy)
        let path = try record(.video, days, isListed: false)
        _ = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: start,
                endedAt: start.addingTimeInterval(5),
                bytes: clipBytes,
                width: 2,
                height: 2
            ),
            frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)],
            showing: [copy.id]
        )
        return path
    }

    func text(_ days: Double) throws {
        try database.moments.insert(
            Moment(
                timestamp: daysAgo(days),
                appName: "Notes",
                bundleID: "com.apple.Notes",
                windowTitle: "Notes",
                text: "text from \(days) days ago",
                source: .accessibility
            )
        )
    }

    func policy(budget: Int64? = nil, isAutomatic: Bool = false) -> RetentionPolicy {
        RetentionPolicy(
            videoDays: 14,
            audioDays: 30,
            textDays: 90,
            budgetBytes: budget,
            deletesOldTextWhenFull: !isAutomatic,
            fitsFreeSpace: isAutomatic
        )
    }

    func job(
        _ policy: RetentionPolicy? = nil,
        after mark: CleanupMark? = nil,
        onRemoval: @escaping @Sendable () -> Void = {},
        beforeDeleting: @escaping @Sendable (RetentionJob.DeletionStep) throws -> Void = { _ in }
    ) -> RetentionJob {
        var job = RetentionJob(
            database: database,
            mediaFolder: media,
            policy: policy ?? self.policy(),
            lastCleanup: mark,
            freeSpace: { _ in 0 },
            onRemoval: onRemoval
        )
        job.beforeDeleting = beforeDeleting
        return job
    }

    func clean(
        _ policy: RetentionPolicy? = nil,
        after mark: CleanupMark? = nil,
        isFull: @escaping @Sendable () -> Bool = { false }
    ) throws -> RetentionReport {
        try job(policy, after: mark, beforeDeleting: { _ in if isFull() { throw full } })
            .run(now: now)
    }

    func cleanStaysFull(_ policy: RetentionPolicy? = nil) {
        #expect(throws: full) { try clean(policy) { true } }
    }

    func rows() throws -> Set<String> { try database.mediaFilePaths() }

    func onDisk(_ files: some Sequence<String>) -> Set<String> {
        Set(files.filter { FileManager.default.fileExists(atPath: url($0).path) })
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test func onAFullDiskTheOldestExpiredFileGoesFirst() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try [40.0, 35, 20, 16].map { try rig.record(.video, $0) }
    let sound = try rig.record(.audio, 31)
    let kept = try [rig.record(.video, 13), rig.record(.audio, 29)]
    for days in [1.0, 89, 91, 200] { try rig.text(days) }
    let all = old + [sound] + kept
    let steps = Seen<RetentionJob.DeletionStep>()
    let removals = Seen<Void>()

    let report = try rig.job(
        onRemoval: { removals.add(()) },
        beforeDeleting: { step in
            steps.add(step)
            if rig.onDisk(all).count == all.count { throw full }
            if step == .recordings(1) {
                #expect(rig.onDisk(all) == Set(all).subtracting([old[0]]))
            }
        }
    ).run(now: rig.now)

    #expect(
        steps.values == [
            .oldText, .recordings(1), .recordings(1), .recordings(4), .oldText, .everythingOld,
        ]
    )
    #expect(rig.onDisk(all) == Set(kept))
    #expect(try rig.rows() == Set(kept))
    #expect(try rig.database.moments.count() == 2)
    #expect(report.madeRoom)
    #expect(report.videoSegments.count == 4 && report.audioSegments.count == 1)
    #expect(report.filesDeleted == 5 && report.textRecords == 2)
    #expect(report.fileErrors.isEmpty)
    #expect(report.summary.contains("Deleted 1 audio files"))
    #expect(report.summary.contains("The disk was full"))
    #expect(!report.summary.contains("storage limit"))
    #expect(removals.values.count >= 3)
}

@Test func aCleanupWithRoomDoesNothingNew() throws {
    let rig = try Rig()
    defer { rig.remove() }
    _ = try rig.record(.video, 20)
    let steps = Seen<RetentionJob.DeletionStep>()

    let report = try rig.job(beforeDeleting: { steps.add($0) }).run(now: rig.now)

    #expect(steps.values == [.oldText, .everythingOld])
    #expect(!report.madeRoom && !report.summary.contains("The disk was full"))
}

@Test func aDiskThatStaysFullCostsAtMostTenExpiredFilesInOneRun() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try (0..<14).map { try rig.record(.video, 20 + Double($0)) }
    let kept = try rig.record(.video, 3)
    try rig.text(100)

    rig.cleanStaysFull()

    #expect(rig.onDisk(old + [kept]) == Set(old.prefix(4) + [kept]))
    #expect(try rig.rows() == Set(old + [kept]))
    #expect(try rig.database.moments.count() == 1)

    _ = try rig.clean()

    #expect(rig.onDisk(old + [kept]) == [kept])
    #expect(try rig.rows() == [kept])
    #expect(try rig.database.moments.count() == 0)
    #expect(MediaLossLog(dataDirectory: rig.folder).entries().isEmpty)
}

@Test func manyRecordingsGoInStepsAndBackToOneAtATimeWhenTheDiskFills() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try (0..<150).map { try rig.record(.video, 20 + Double($0) / 10) }
    let kept = try rig.record(.video, 13)
    let sizes = Seen<Int>()

    let report = try rig.job(beforeDeleting: { step in
        guard case .recordings(let count) = step else {
            if sizes.values.isEmpty { throw full }
            return
        }
        sizes.add(count)
        if count > 1, sizes.values.count < 4 { throw full }
    }).run(now: rig.now)

    #expect(sizes.values == [1, 100, 1, 100, 48])
    #expect(report.videoSegments.count == 150 && report.filesDeleted == 150)
    #expect(rig.onDisk(old + [kept]) == [kept])
}

@Test func onlyAFullDiskMakesRoom() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try [20.0, 21].map { try rig.record(.video, $0) }

    #expect(throws: Broken.self) {
        try rig.job(beforeDeleting: { _ in throw Broken() }).run(now: rig.now)
    }
    #expect(throws: full) {
        try rig.job(beforeDeleting: { _ in throw full }).run(now: rig.now, keepsMedia: true)
    }
    try GoogleDriveSwitch.set(true, in: rig.folder)
    rig.cleanStaysFull()

    #expect(rig.onDisk(old) == Set(old))
    #expect(try rig.rows() == Set(old))
    #expect(RetentionJob.isDiskFull(full))
    #expect(RetentionJob.isDiskFull(POSIXError(.ENOSPC)))
    #expect(RetentionJob.isDiskFull(CocoaError(.fileWriteOutOfSpace)))
    #expect(!RetentionJob.isDiskFull(POSIXError(.EIO)))
    #expect(!RetentionJob.isDiskFull(StorageError.sqlite(code: 5, message: "busy")))
}

@Test func withNothingExpiredToDeleteAFullDiskCostsNothing() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let kept = try [rig.record(.video, 13), rig.record(.audio, 29)]
    try rig.text(100)

    rig.cleanStaysFull(rig.policy(budget: 1))

    #expect(rig.onDisk(kept) == Set(kept))
    #expect(try rig.rows() == Set(kept))
    #expect(try rig.database.moments.count() == 1)
}

@Test func aFileThatCannotBeDeletedDoesNotStopTheNextOne() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let locked = try rig.record(.video, 30)
    let next = try rig.record(.video, 20)
    let folder = rig.url(locked).deletingLastPathComponent().path
    func allow(_ permissions: Int) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: folder
        )
    }
    try allow(0o500)
    defer { try? allow(0o700) }

    let report = try rig.clean { rig.onDisk([locked, next]).count == 2 }

    #expect(rig.onDisk([locked, next]) == [locked])
    #expect(report.fileErrors.contains { $0.contains(locked) })
    #expect(try rig.rows().isEmpty)
}

@Test func aRecordingKeptOnlyOnThisMacNeverGoesFirst() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let local = try rig.record(.video, 25)
    let ordinary = try rig.record(.video, 20)
    let sealed = try CoverageFiles(dataDirectory: rig.folder).folder
        .url(for: #require(CoverageFiles.localPath(forWitness: local)))
    try FileManager.default.createDirectory(
        at: sealed.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data([1]).write(to: sealed)
    try FileManager.default.removeItem(at: rig.url(local))

    #expect(throws: full) {
        try rig.job(beforeDeleting: { _ in throw full })
            .cleanFullDisk(now: rig.now, stopsWhenHeld: false, after: full)
    }

    #expect(rig.onDisk([ordinary]).isEmpty)
    #expect(FileManager.default.fileExists(atPath: sealed.path))
    #expect(try rig.rows() == [local, ordinary])
}

@Test func theStorageLimitWaitsAfterAFullDisk() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let kept = try (2..<12).map { try rig.record(.video, Double($0)) }
    let old = try rig.record(.video, 20)
    try rig.text(5)
    let policy = rig.policy(budget: 1)

    let first = try rig.clean(policy) { rig.onDisk([old]) == [old] }

    #expect(first.madeRoom && first.budget == nil && first.policy == policy)
    #expect(first.summary.contains("The storage limit waits until the next cleanup."))
    #expect(rig.onDisk(kept + [old]) == Set(kept))
    #expect(try rig.database.moments.count() == 1)

    let next = try rig.clean(policy)

    #expect(next.budget != nil)
    #expect(rig.onDisk(kept).count < kept.count)
}

@Test(arguments: [true, false])
func withNoRoomLeftOnlyWhatIsPastItsDateGoes(hasMark: Bool) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let kept = try (2..<12).map { try rig.record(.video, Double($0), bytes: longClipBytes) }
    let old = try (0..<5).map {
        try rig.record(.video, 20 + Double($0), bytes: longClipBytes)
    }
    let all = kept + old
    let used = Int64(all.count * longClipBytes)
    let mark = hasMark ? CleanupMark(at: rig.daysAgo(0.25), used: used) : nil
    let policy = rig.policy(budget: 150_000_000_000, isAutomatic: true)

    let first = try rig.clean(policy, after: mark) { rig.onDisk(all).count == all.count }

    #expect(first.madeRoom)
    for _ in 1...3 {
        #expect(rig.onDisk(all) == Set(kept))
        #expect(try rig.rows() == Set(kept))
        let next = try rig.clean(policy, after: mark)
        let size = try #require(next.budget).after
        #expect(size > RetentionPolicy.smallestFittedBudget)
    }
}

@Test func recordingsFromAnEarlierHistoryAreNeverPickedToMakeRoom() throws {
    let rig = try Rig(startedDaysAgo: 40)
    defer { rig.remove() }
    let own = try (0..<14).map { try rig.record(.video, 20 + Double($0)) }
    let fresh = try rig.record(.video, 3)
    let earlier = try [60.0, 70, 80].map { try rig.record(.audio, $0, isListed: false) }
    var policy = rig.policy()
    policy.audioDays = 90

    rig.cleanStaysFull(policy)

    #expect(rig.onDisk(own).count == own.count - RetentionJob.mostFilesFirst)
    #expect(rig.onDisk(earlier) == Set(earlier))

    _ = try rig.clean(policy)

    #expect(rig.onDisk(own + [fresh] + earlier) == Set([fresh] + earlier))
    #expect(try rig.rows() == [fresh])
}

@Test func aRestoredHistoryKeepsWhatIsNotPastItsDateOnAFullDisk() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try RestoredBackup(account: "made-up", backup: UUID(), restoredAt: rig.daysAgo(5))
        .save(in: rig.folder)
    let old = try [20.0, 21, 22].map { try rig.record(.video, $0) }
    let kept = try [2.0, 8, 10].map { try rig.record(.video, $0) }
    let onlyInBackup = try rig.record(.video, 9)
    let oldOnlyInBackup = try rig.record(.video, 30)
    for file in [onlyInBackup, oldOnlyInBackup] {
        try FileManager.default.removeItem(at: rig.url(file))
    }

    let report = try rig.clean { rig.onDisk(old).count == old.count }

    #expect(report.madeRoom)
    #expect(rig.onDisk(old + kept) == Set(kept))
    #expect(try rig.rows() == Set(kept + [onlyInBackup]))
}

@Test func aCopyFromBeforeAnUpgradeStaysInACleanupThatMetAFullDisk() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let copy = "recall.db-backup-\(DatabaseUpgrade.stamp(rig.daysAgo(20)))"
    try Data([1]).write(to: rig.url(copy))
    let old = try (0..<12).map { try rig.record(.video, 20 + Double($0)) }

    rig.cleanStaysFull()
    #expect(rig.onDisk([copy]) == [copy])

    let left = rig.onDisk(old).count
    let made = try rig.clean { rig.onDisk(old).count == left }
    #expect(made.madeRoom && made.backups.isEmpty)
    #expect(rig.onDisk(old).isEmpty && rig.onDisk([copy]) == [copy])

    let done = try rig.clean()
    #expect(done.backups == [copy])
    #expect(rig.onDisk([copy]).isEmpty)
}

@Test func recordingsOfRecallsOwnWindowsGoBeforeOthers() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try (0..<14).map { try rig.record(.video, 20 + Double($0)) }
    let ownWindow = try rig.ownWindow(9)

    rig.cleanStaysFull()

    #expect(rig.onDisk([ownWindow]).isEmpty)
    #expect(rig.onDisk(old).count == 5)
}

@Test func nothingElseGoesFirstWhileARecallWindowRecordingCannotGo() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try [20.0, 21].map { try rig.record(.video, $0) }
    let ownWindow = try rig.ownWindow(9)
    let folder = rig.url(ownWindow).deletingLastPathComponent().path
    func allow(_ permissions: Int) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: folder
        )
    }
    try allow(0o500)
    defer { try? allow(0o700) }

    rig.cleanStaysFull()

    #expect(rig.onDisk(old + [ownWindow]) == Set(old + [ownWindow]))
}

@Test func aCleanupThatFailsAfterMakingRoomStillTellsWhatIsOpen() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try rig.record(.video, 20)
    try rig.text(100)
    let removals = Seen<Void>()

    #expect(throws: full) {
        try rig.job(
            onRemoval: { removals.add(()) },
            beforeDeleting: { step in if step == .oldText { throw full } }
        ).run(now: rig.now)
    }

    #expect(rig.onDisk([old]).isEmpty)
    #expect(try rig.rows().isEmpty)
    #expect(try rig.database.moments.count() == 1)
    #expect(!removals.values.isEmpty)
}

@Test func whatWentBeforeTheDiskFilledUpIsNotDenied() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let old = try rig.record(.video, 20)
    try rig.text(100)

    let report = try rig.job(beforeDeleting: { step in
        if step == .everythingOld, rig.onDisk([old]) == [old] { throw full }
    }).run(now: rig.now)

    #expect(try rig.database.moments.count() == 0)
    #expect(report.summary.contains("What went before the disk filled up isn't counted."))
}

@Test(arguments: [nil, "", "a name"])
func aNoteThatCannotBeWrittenStaysAsItWasAndTheErrorHoldsNoPath(contents: String?) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let note = rig.database.purgeMarker
    if let contents { try Data(contents.utf8).write(to: note) }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.folder.path)
    defer {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: rig.folder.path
        )
    }

    #expect(throws: CocoaError(.fileWriteUnknown)) { try rig.database.markPurgePending() }

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.folder.path)
    #expect(rig.database.hasPendingPurge == (contents != nil))
    #expect((try? Data(contentsOf: note)) == contents.map { Data($0.utf8) })
}

@Test(arguments: [0o000, 0o400])
func aFolderThatCannotBeOpenedCostsNoRecordingOnAFullDisk(permissions: Int) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let kept = try rig.record(.video, 5)
    let old = try rig.record(.video, 20)
    let day = rig.url(kept).deletingLastPathComponent().path
    func allow(_ permissions: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: day)
    }
    defer { try? allow(0o700) }
    try allow(permissions)

    _ = try rig.clean { rig.onDisk([old]) == [old] }

    #expect(try rig.rows() == [kept])
    try allow(0o700)
    #expect(rig.onDisk([kept, old]) == [kept])
}
