import Foundation
import RecallCore
import Testing

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

final class ScriptedDrive: DriveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(status: Int, location: String?, body: String)]
    private var methods: [String] = []
    private var names: [String] = []

    init(_ answers: [(status: Int, location: String?, body: String)]) {
        self.answers = answers
    }

    var calls: [String] { lock.withLock { methods } }
    var lastPathComponents: [String] { lock.withLock { names } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        answer(request)
    }

    func upload(for request: URLRequest, fromFile file: URL) async throws
        -> (Data, URLResponse)
    {
        answer(request)
    }

    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        let (body, response) = answer(request)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-download-\(UUID().uuidString)")
        try body.write(to: file)
        return (file, response)
    }

    private func answer(_ request: URLRequest) -> (Data, URLResponse) {
        lock.withLock {
            methods.append(request.httpMethod ?? "")
            names.append(request.url?.lastPathComponent ?? "")
            let next: (status: Int, location: String?, body: String) =
                answers.isEmpty ? (500, nil, "") : answers.removeFirst()
            let headers = next.location.map { ["Location": $0] } ?? [:]
            let response =
                HTTPURLResponse(
                    url: request.url ?? URL(fileURLWithPath: "/"),
                    statusCode: next.status,
                    httpVersion: nil,
                    headerFields: headers
                ) ?? URLResponse()
            return (Data(next.body.utf8), response)
        }
    }
}

private struct ArchiveFixture {
    let media = MediaFolder(
        dataDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-archive-tests-\(UUID().uuidString)")
    )

    func write(_ text: String) throws -> String {
        let path = media.newRelativePath(kind: .video, date: Date(), fileExtension: "mov")
        let url = try media.url(for: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url)
        return path
    }

    func archiver(_ drive: ScriptedDrive) -> MediaArchiver {
        MediaArchiver(
            drive: DriveClient(transport: drive, accessToken: { "t" }),
            mediaFolder: media
        )
    }
}

@Test func archivingUploadsOnlyFilesThatAreNotOnDriveYet() async throws {
    let fixture = ArchiveFixture()
    let old = try fixture.write("already up")
    let new = try fixture.write("12345")
    let md5 = try DriveClient.md5(of: try fixture.media.url(for: new))
    let oldMD5 = try DriveClient.md5(of: try fixture.media.url(for: old))
    let listed = #"{"id":"a","name":"\#(old)","size":"10","md5Checksum":"\#(oldMD5)"}"#
    let drive = ScriptedDrive([
        (200, nil, #"{"files":[\#(listed)]}"#),
        (200, "https://www.googleapis.com/upload/drive/v3/files?upload_id=1", ""),
        (200, nil, #"{"id":"b","name":"\#(new)","size":"5","md5Checksum":"\#(md5)"}"#),
    ])

    let report = await fixture.archiver(drive).archive([old, new])

    #expect(report == ArchiveReport(uploaded: [new], alreadyThere: [old], errors: []))
    #expect(drive.calls == ["GET", "POST", "PUT"])
}

@Test func aCopyOnDriveThatDoesNotMatchIsNotTrusted() async throws {
    let fixture = ArchiveFixture()
    let file = try fixture.write("on this mac")
    let listed = #"{"id":"a","name":"\#(file)","size":"11","md5Checksum":"0"}"#
    let drive = ScriptedDrive([(200, nil, #"{"files":[\#(listed)]}"#)])

    let report = await fixture.archiver(drive).archive([file])

    #expect(report.alreadyThere.isEmpty)
    #expect(report.errors == ["\(file): the copy on Google Drive does not match"])
}

@Test func archivingStopsWhenDriveNeedsSignInAgain() async throws {
    let fixture = ArchiveFixture()
    let file = try fixture.write("12345")
    let drive = ScriptedDrive([(401, nil, "")])

    let report = await fixture.archiver(drive).archive([file])

    #expect(report.uploaded.isEmpty)
    #expect(report.errors == [DriveError.signedOut.description])
    #expect(drive.calls == ["GET"])
}

@Test func archivingStopsAtTheFirstUploadWhenDriveIsFull() async throws {
    let fixture = ArchiveFixture()
    let files = [try fixture.write("one"), try fixture.write("two")]
    let full = #"{"error":{"errors":[{"reason":"storageQuotaExceeded"}]}}"#
    let drive = ScriptedDrive([(200, nil, #"{"files":[]}"#), (403, nil, full)])

    let report = await fixture.archiver(drive).archive(files)

    #expect(report.uploaded.isEmpty)
    #expect(report.errors == [DriveError.driveFull.description])
    #expect(drive.calls == ["GET", "POST"])
}

@Test func onlyEncryptedMediaFilesAreUploaded() async {
    let fixture = ArchiveFixture()
    let drive = ScriptedDrive([(200, nil, #"{"files":[]}"#)])

    let report = await fixture.archiver(drive).archive(["media/video/day/plain.mov"])

    #expect(report.uploaded.isEmpty)
    #expect(report.errors == ["media/video/day/plain.mov: not an encrypted media file"])
    #expect(drive.calls == ["GET"])
}

@Test func theFilesToArchiveAreTheOnesTheRetentionRunWouldDelete() {
    let policy = RetentionPolicy(videoDays: 7, audioDays: 30)
    let day = Date(timeIntervalSince1970: 1_800_000_000)
    let video = VideoSegment(
        displayID: 1,
        file: "media/video/a",
        startedAt: day,
        endedAt: day,
        bytes: 1,
        width: 1,
        height: 1
    )
    let audio = AudioSegment(
        stream: .mic,
        file: "media/audio/b",
        startedAt: day,
        endedAt: day,
        bytes: 1
    )
    var report = RetentionReport(policy: policy, dryRun: true, videoSegments: [video])
    var budget = BudgetReport(budget: 1, before: 2, after: 1, deletesOldText: false)
    budget.audioSegments = [audio]
    report.budget = budget

    #expect(MediaArchiver.files(goingIn: report) == ["media/video/a", "media/audio/b"])
}

private struct ArchivingRetentionFixture {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-archiving-retention-\(UUID().uuidString)")
    let database: RecallDatabase
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let file: String

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        try HistoryStart.mark(database.fileURL, at: Date(timeIntervalSince1970: 1_600_000_000))
        let files = try EncryptedFileStore(
            dataDirectory: folder,
            key: DatabaseKey.random(),
            playbackFolder: folder.appendingPathComponent("playback")
        )
        let start = now.addingTimeInterval(-20 * 24 * 60 * 60)
        file = try files.write(
            Data("v".utf8),
            kind: .video,
            startedAt: start,
            fileExtension: "mov"
        )
        _ = try database.video.insertSegment(
            VideoSegment(
                displayID: 1,
                file: file,
                startedAt: start,
                endedAt: start.addingTimeInterval(60),
                bytes: 1,
                width: 2,
                height: 2
            )
        )
    }

    var media: MediaFolder { MediaFolder(dataDirectory: folder) }

    var job: RetentionJob {
        RetentionJob(
            database: database,
            mediaFolder: media,
            policy: RetentionPolicy(videoDays: 14, audioDays: 30)
        )
    }

    func archiver(_ drive: ScriptedDrive) -> MediaArchiver {
        MediaArchiver(
            drive: DriveClient(transport: drive, accessToken: { "t" }),
            mediaFolder: media
        )
    }

    var fileExists: Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path)
    }

    func copy(id: String, name: String? = nil) throws -> String {
        let url = try media.url(for: file)
        let size = try Data(contentsOf: url).count
        let md5 = try DriveClient.md5(of: url)
        let named = name ?? file
        return #"{"id":"\#(id)","name":"\#(named)","size":"\#(size)","md5Checksum":"\#(md5)"}"#
    }

    func offload(_ answers: [(status: Int, location: String?, body: String)]) async throws
        -> ArchiveReport
    {
        try await archiver(ScriptedDrive(answers)).offload(job, now: now).archive
    }
}

private let uploadStarted = (
    status: 200,
    location: Optional("https://www.googleapis.com/upload/drive/v3/files?upload_id=1"),
    body: ""
)

private func listing(_ copies: String..., next: String? = nil) -> String {
    let token = next.map { #","nextPageToken":"\#($0)""# } ?? ""
    return #"{"files":[\#(copies.joined(separator: ","))]\#(token)}"#
}

@Test func oldMediaLeavesThisMacOnlyOnceItIsOnDriveAndStaysListed() async throws {
    let fixture = try ArchivingRetentionFixture()
    let drive = ScriptedDrive([
        (200, nil, #"{"files":[]}"#),
        (200, "https://www.googleapis.com/upload/drive/v3/files?upload_id=1", ""),
        (200, nil, try fixture.copy(id: "b")),
        (200, nil, listing(try fixture.copy(id: "b"))),
    ])

    let result = try await fixture.archiver(drive).offload(fixture.job, now: fixture.now)

    #expect(result.archive.uploaded == [fixture.file])
    #expect(result.archive.offloaded == [fixture.file])
    #expect(result.retention.videoSegments.isEmpty)
    #expect(!fixture.fileExists)
    #expect(try fixture.database.video.segments(from: .distantPast, to: fixture.now).count == 1)

    let again = try await fixture.archiver(ScriptedDrive([])).offload(fixture.job, now: fixture.now)
    #expect(again.archive == ArchiveReport())
}

@Test func oldMediaStaysWhenDriveCannotTakeIt() async throws {
    let fixture = try ArchivingRetentionFixture()
    let drive = ScriptedDrive([(500, nil, "")])

    let result = try await fixture.archiver(drive).offload(fixture.job, now: fixture.now)

    #expect(!result.archive.errors.isEmpty)
    #expect(result.archive.offloaded.isEmpty)
    #expect(fixture.fileExists)
    #expect(try fixture.database.video.segments(from: .distantPast, to: fixture.now).count == 1)
}

@Test func backingUpCopiesFinishedRecordingsAndKeepsThemOnThisMac() async throws {
    let fixture = try ArchivingRetentionFixture()
    let drive = ScriptedDrive([
        (200, nil, #"{"files":[]}"#),
        (200, "https://www.googleapis.com/upload/drive/v3/files?upload_id=1", ""),
        (200, nil, try fixture.copy(id: "b")),
    ])

    let report = try await fixture.archiver(drive)
        .backUp(fixture.database, finishedBefore: fixture.now)

    #expect(report.uploaded == [fixture.file])
    #expect(report.offloaded.isEmpty)
    #expect(fixture.fileExists)
}

@Test func backingUpSkipsCopiesAlreadyOnDriveAndRecordingsStillGoing() async throws {
    let fixture = try ArchivingRetentionFixture()
    let drive = ScriptedDrive([(200, nil, listing(try fixture.copy(id: "a")))])
    let started = fixture.now.addingTimeInterval(-20 * 24 * 60 * 60)

    let report = try await fixture.archiver(drive)
        .backUp(fixture.database, finishedBefore: fixture.now)
    let early = try await fixture.archiver(ScriptedDrive([]))
        .backUp(fixture.database, finishedBefore: started.addingTimeInterval(30))

    #expect(report.alreadyThere == [fixture.file])
    #expect(drive.calls == ["GET"])
    #expect(early == ArchiveReport())
}

private enum BadCopy: CaseIterable {
    case wrongSize, wrongContent, duplicated, noChecksum
}

@Test(arguments: BadCopy.allCases)
private func backingUpReportsABadCopyAndChangesNothing(_ bad: BadCopy) async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let url = try fixture.media.url(for: fixture.file)
    let before = try Data(contentsOf: url)
    let md5 = try DriveClient.md5(of: url)
    let good = try fixture.copy(id: "a")
    let page =
        switch bad {
        case .wrongSize:
            listing(good.replacingOccurrences(of: "\"\(before.count)\"", with: "\"1\""))
        case .wrongContent:
            listing(good.replacingOccurrences(of: md5, with: String(repeating: "0", count: 32)))
        case .duplicated:
            listing(good, try fixture.copy(id: "b"))
        case .noChecksum:
            listing(good.replacingOccurrences(of: md5, with: ""))
        }
    let drive = ScriptedDrive([(200, nil, page), (200, nil, page)])
    let archiver = fixture.archiver(drive)

    for _ in 1...2 {
        let report = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)
        #expect(report.alreadyThere.isEmpty)
        #expect(report.uploaded.isEmpty)
        #expect(report.errors.count == 1)
        #expect(report.errors.first?.hasPrefix(fixture.file) == true)
        #expect(report.badCopies == [fixture.file])
    }
    #expect(drive.calls == ["GET", "GET"])
    #expect(try Data(contentsOf: url) == before)
}

@Test func backingUpChecksContentOnceAndAgainWhenTheFileChanges() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let url = try fixture.media.url(for: fixture.file)
    let page = listing(try fixture.copy(id: "a"))
    let drive = ScriptedDrive(Array(repeating: (200, nil, page), count: 4))
    let archiver = fixture.archiver(drive)
    func backUp(limit: Int) async throws -> ArchiveReport {
        try await archiver.backUp(fixture.database, finishedBefore: fixture.now, limit: limit)
    }

    let waiting = try await backUp(limit: 0)
    #expect(waiting.alreadyThere.isEmpty)
    #expect(waiting.unchecked == [fixture.file])
    #expect(waiting.errors.isEmpty)
    #expect(try await backUp(limit: 1).alreadyThere == [fixture.file])
    #expect(try await backUp(limit: 0).alreadyThere == [fixture.file])

    var changed = try Data(contentsOf: url)
    changed[changed.count - 1] ^= 1
    let handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: changed)
    try handle.close()
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
        ofItemAtPath: url.path
    )

    let after = try await backUp(limit: 1)
    #expect(after.alreadyThere.isEmpty)
    #expect(after.badCopies == [fixture.file])
    #expect(try Data(contentsOf: url) == changed)
}

@Test func backingUpRecoversOnceTheCopyOnDriveIsRight() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let good = try fixture.copy(id: "a")
    let drive = ScriptedDrive([
        (200, nil, listing(good, try fixture.copy(id: "b"))),
        (500, nil, ""),
        (200, nil, listing(good)),
    ])
    let archiver = fixture.archiver(drive)

    let bad = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)
    await #expect(throws: DriveError.http(status: 500)) {
        try await archiver.backUp(fixture.database, finishedBefore: fixture.now)
    }
    let fixed = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)

    #expect(bad.badCopies == [fixture.file])
    #expect(fixed.alreadyThere == [fixture.file])
    #expect(fixed.badCopies.isEmpty && fixed.errors.isEmpty)
    #expect(drive.calls == ["GET", "GET", "GET"])
    #expect(fixture.fileExists)
}

@Test func offloadReadsTheFileAgainInsteadOfTrustingTheSavedChecksum() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let url = try fixture.media.url(for: fixture.file)
    let modified = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    let page = listing(try fixture.copy(id: "a"))
    let drive = ScriptedDrive(Array(repeating: (200, nil, page), count: 4))
    let archiver = fixture.archiver(drive)
    _ = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)

    var changed = try Data(contentsOf: url)
    changed[changed.count - 1] ^= 1
    let handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: changed)
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    #expect(try SavedChecksum.read(for: url) != nil)

    let report = try await archiver.offload(fixture.job, now: fixture.now).archive

    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): the copy on Google Drive does not match"])
    #expect(try Data(contentsOf: url) == changed)
}

@Test func backingUpDoesNotClaimAFileItCannotRead() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let path = try fixture.media.url(for: fixture.file).path
    let page = listing(try fixture.copy(id: "a"))
    let archiver = fixture.archiver(ScriptedDrive([(200, nil, page), (200, nil, page)]))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)

    let unreadable = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    let readable = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)

    #expect(unreadable.alreadyThere.isEmpty && unreadable.badCopies.isEmpty)
    #expect(unreadable.unchecked == [fixture.file])
    #expect(unreadable.errors.count == 1)
    #expect(readable.alreadyThere == [fixture.file])
    #expect(readable.unchecked.isEmpty && readable.errors.isEmpty)
}

@Test func backingUpReadsTheFileAgainWhenItsChecksumIsNotSavedOrIsDamaged() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let url = try fixture.media.url(for: fixture.file)
    let page = listing(try fixture.copy(id: "a"))
    let archiver = fixture.archiver(
        ScriptedDrive(Array(repeating: (200, nil, page), count: 3))
    )
    try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
    let unsaved = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)
    #expect(unsaved.alreadyThere == [fixture.file])
    #expect(try SavedChecksum.read(for: url) == nil)

    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    let damaged = Array("damaged".utf8)
    #expect(setxattr(url.path, SavedChecksum.attribute, damaged, damaged.count, 0, 0) == 0)
    let waiting = try await archiver.backUp(
        fixture.database,
        finishedBefore: fixture.now,
        limit: 0
    )
    #expect(waiting.unchecked == [fixture.file])
    let checked = try await archiver.backUp(fixture.database, finishedBefore: fixture.now)
    #expect(checked.alreadyThere == [fixture.file])
    #expect(try SavedChecksum.read(for: url) == DriveClient.md5(of: url))
}

@Test func backingUpFinishesCheckingALibraryAcrossRuns() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let start = fixture.now.addingTimeInterval(-24 * 60 * 60)
    let path = fixture.media.newRelativePath(kind: .video, date: start, fileExtension: "mov")
    let url = try fixture.media.url(for: path)
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("newer".utf8).write(to: url)
    _ = try fixture.database.video.insertSegment(
        VideoSegment(
            displayID: 1,
            file: path,
            startedAt: start,
            endedAt: start.addingTimeInterval(60),
            bytes: 5,
            width: 2,
            height: 2
        )
    )
    let md5 = try DriveClient.md5(of: url)
    let newer = #"{"id":"n","name":"\#(path)","size":"5","md5Checksum":"\#(md5)"}"#
    let page = listing(try fixture.copy(id: "a"), newer)
    let archiver = fixture.archiver(ScriptedDrive([(200, nil, page), (200, nil, page)]))

    let first = try await archiver.backUp(fixture.database, finishedBefore: fixture.now, limit: 1)
    let second = try await archiver.backUp(fixture.database, finishedBefore: fixture.now, limit: 1)

    #expect(first.alreadyThere == [path])
    #expect(first.unchecked == [fixture.file])
    #expect(Set(second.alreadyThere) == [path, fixture.file])
    #expect(second.unchecked.isEmpty)
}

@Test func backingUpClaimsNothingWhenTheListingFails() async throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let first = listing(try fixture.copy(id: "a"), next: "2")
    let drive = ScriptedDrive([(200, nil, first), (500, nil, "")])

    await #expect(throws: DriveError.http(status: 500)) {
        try await fixture.archiver(drive)
            .backUp(fixture.database, finishedBefore: fixture.now)
    }
    #expect(drive.calls == ["GET", "GET"])
    #expect(fixture.fileExists)
}

@Test func backingUpDeletesCopiesOfRecordingsDeletedWhileDriveIsOn() async throws {
    let fixture = try ArchivingRetentionFixture()
    try GoogleDriveSwitch.set(true, in: fixture.folder)
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
    let deletion = try deleter.delete(from: .distantPast, to: .distantFuture)
    #expect(deletion.summary.contains("1 video record and 0 frames."))
    #expect(deletion.summary.contains("Removal of matching copies on Google Drive is pending."))
    #expect(!deletion.hasFailures)
    #expect(deletion.summary.contains("Copies shared outside Recall are unaffected."))
    #expect(!deletion.summary.contains(fixture.file))
    #expect(DriveForgetList.pending(in: fixture.folder) == [fixture.file])
    let listed = #"{"id":"a","name":"\#(fixture.file)","size":"1","md5Checksum":"0"}"#
    let drive = ScriptedDrive([(200, nil, #"{"files":[\#(listed)]}"#), (204, nil, "")])

    let report = try await fixture.archiver(drive)
        .backUp(fixture.database, finishedBefore: fixture.now)

    #expect(report.forgotten == [fixture.file])
    #expect(drive.calls == ["GET", "DELETE"])
    #expect(DriveForgetList.pending(in: fixture.folder).isEmpty)
}

@Test func deletionOnlyReportsDriveWorkThatWasQueued() throws {
    let fixture = try ArchivingRetentionFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
    try GoogleDriveSwitch.set(true, in: fixture.folder)

    let empty = try deleter.delete(from: fixture.now, to: .distantFuture)
    #expect(!empty.summary.contains("Google Drive"))
    #expect(empty.fileErrors.isEmpty)
    #expect(!empty.driveCopiesMayRemain)

    try FileManager.default.createDirectory(
        at: fixture.folder.appendingPathComponent(DriveForgetList.fileName),
        withIntermediateDirectories: false
    )
    let failed = try deleter.delete(from: .distantPast, to: .distantFuture)
    #expect(!failed.summary.contains("is pending"))
    #expect(failed.hasFailures)
    #expect(failed.fileErrors.contains { $0.contains("Google Drive") })
    #expect(failed.driveCopiesMayRemain)
}

@Test func backingUpKeepsANameToForgetUntilItsCopyIsGone() async throws {
    let fixture = try ArchivingRetentionFixture()
    try DriveForgetList.add([fixture.file], in: fixture.folder)
    let listed = #"{"id":"a","name":"\#(fixture.file)","size":"1","md5Checksum":"0"}"#
    let drive = ScriptedDrive([(200, nil, #"{"files":[\#(listed)]}"#), (500, nil, "")])

    let report = try await fixture.archiver(drive)
        .backUp(fixture.database, finishedBefore: fixture.now)

    #expect(report.forgotten.isEmpty)
    #expect(report.uploaded.isEmpty)
    #expect(DriveForgetList.pending(in: fixture.folder) == [fixture.file])
}

@Test func offloadKeepsMediaWhenOneListingPageHasTwoCopies() async throws {
    let fixture = try ArchivingRetentionFixture()
    let page = listing(try fixture.copy(id: "a"), try fixture.copy(id: "b"))

    let report = try await fixture.offload([(200, nil, page)])

    #expect(report.offloaded.isEmpty)
    #expect(report.alreadyThere.isEmpty)
    #expect(report.errors == ["\(fixture.file): \(RestoreError.severalOnDrive(fixture.file))"])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTwoListingPagesEachHaveACopy() async throws {
    let fixture = try ArchivingRetentionFixture()
    let first = listing(try fixture.copy(id: "a"), next: "2")
    let second = listing(try fixture.copy(id: "b"))

    let report = try await fixture.offload([(200, nil, first), (200, nil, second)])

    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): \(RestoreError.severalOnDrive(fixture.file))"])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheCopyOnDriveHasNoID() async throws {
    let fixture = try ArchivingRetentionFixture()

    let report = try await fixture.offload([(200, nil, listing(try fixture.copy(id: "")))])

    #expect(report.offloaded.isEmpty)
    #expect(
        report.errors == ["\(fixture.file): \(RestoreError.incompleteOnDrive(fixture.file))"]
    )
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheUploadedCopyHasNoID() async throws {
    let fixture = try ArchivingRetentionFixture()
    let drive = ScriptedDrive([
        (200, nil, listing()),
        uploadStarted,
        (200, nil, try fixture.copy(id: "")),
    ])

    let report = try await fixture.archiver(drive).offload(fixture.job, now: fixture.now).archive

    #expect(report.uploaded.isEmpty)
    #expect(report.offloaded.isEmpty)
    #expect(
        report.errors == ["\(fixture.file): \(RestoreError.incompleteOnDrive(fixture.file))"]
    )
    #expect(drive.calls == ["GET", "POST", "PUT"])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheUploadComesBackWithAnotherName() async throws {
    let fixture = try ArchivingRetentionFixture()

    let report = try await fixture.offload([
        (200, nil, listing()),
        uploadStarted,
        (200, nil, try fixture.copy(id: "b", name: "media/other.enc")),
    ])

    #expect(report.uploaded.isEmpty)
    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): \(RestoreError.notOnDrive(fixture.file))"])
    #expect(fixture.fileExists)
}

@Test func offloadRemovesMediaWhenDriveHasExactlyOneValidCopy() async throws {
    let fixture = try ArchivingRetentionFixture()
    let page = listing(try fixture.copy(id: "a"))
    let drive = ScriptedDrive([(200, nil, page), (200, nil, page)])

    let report = try await fixture.archiver(drive).offload(fixture.job, now: fixture.now).archive

    #expect(report.alreadyThere == [fixture.file])
    #expect(report.offloaded == [fixture.file])
    #expect(report.errors.isEmpty)
    #expect(drive.calls == ["GET", "GET"])
    #expect(!fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheCopyIsGoneRightBeforeRemoving() async throws {
    let fixture = try ArchivingRetentionFixture()

    let report = try await fixture.offload([
        (200, nil, listing()),
        uploadStarted,
        (200, nil, try fixture.copy(id: "b")),
        (200, nil, listing()),
    ])

    #expect(report.uploaded == [fixture.file])
    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): \(RestoreError.notOnDrive(fixture.file))"])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenASecondCopyAppearsRightBeforeRemoving() async throws {
    let fixture = try ArchivingRetentionFixture()

    let report = try await fixture.offload([
        (200, nil, listing()),
        uploadStarted,
        (200, nil, try fixture.copy(id: "b")),
        (200, nil, listing(try fixture.copy(id: "b"), try fixture.copy(id: "c"))),
    ])

    #expect(report.uploaded == [fixture.file])
    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): \(RestoreError.severalOnDrive(fixture.file))"])
    #expect(fixture.fileExists)
}

@Test func restoringRefusesACopyWithNoID() async throws {
    let fixture = try ArchivingRetentionFixture()
    let page = listing(try fixture.copy(id: ""))
    try FileManager.default.removeItem(at: try fixture.media.url(for: fixture.file))
    let restorer = MediaRestorer(
        drive: DriveClient(transport: ScriptedDrive([(200, nil, page)]), accessToken: { "t" }),
        mediaFolder: fixture.media
    )

    await #expect(throws: RestoreError.incompleteOnDrive(fixture.file)) {
        try await restorer.restore(fixture.file)
    }
}

@Test func offloadKeepsMediaWhenTheSecondListingFails() async throws {
    let fixture = try ArchivingRetentionFixture()

    let report = try await fixture.offload([
        (200, nil, listing(try fixture.copy(id: "a"))),
        (500, nil, ""),
    ])

    #expect(report.alreadyThere == [fixture.file])
    #expect(report.offloaded.isEmpty)
    #expect(report.errors == [DriveError.http(status: 500).description])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheRecheckedCopyHasAnotherSize() async throws {
    let fixture = try ArchivingRetentionFixture()
    let url = try fixture.media.url(for: fixture.file)
    let size = try Data(contentsOf: url).count + 1
    let md5 = try DriveClient.md5(of: url)
    let row = #"{"id":"a","name":"\#(fixture.file)","size":"\#(size)","md5Checksum":"\#(md5)"}"#

    let report = try await fixture.offload([
        (200, nil, listing(try fixture.copy(id: "a"))),
        (200, nil, listing(row)),
    ])

    #expect(report.alreadyThere == [fixture.file])
    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): the copy on Google Drive does not match"])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheRecheckedCopyHasAnotherChecksum() async throws {
    let fixture = try ArchivingRetentionFixture()
    let size = try Data(contentsOf: try fixture.media.url(for: fixture.file)).count
    let row = #"{"id":"a","name":"\#(fixture.file)","size":"\#(size)","md5Checksum":"0"}"#

    let report = try await fixture.offload([
        (200, nil, listing(try fixture.copy(id: "a"))),
        (200, nil, listing(row)),
    ])

    #expect(report.alreadyThere == [fixture.file])
    #expect(report.offloaded.isEmpty)
    #expect(report.errors == ["\(fixture.file): the copy on Google Drive does not match"])
    #expect(fixture.fileExists)
}

@Test func offloadKeepsMediaWhenTheCopyOnDriveIsEmptyOrHasNoChecksum() async throws {
    for isEmpty in [true, false] {
        let fixture = try ArchivingRetentionFixture()
        let url = try fixture.media.url(for: fixture.file)
        let realSize = try Data(contentsOf: url).count
        let realMD5 = try DriveClient.md5(of: url)
        let size = isEmpty ? 0 : realSize
        let md5 = isEmpty ? #","md5Checksum":"\#(realMD5)""# : ""
        let row = #"{"id":"a","name":"\#(fixture.file)","size":"\#(size)"\#(md5)}"#

        let report = try await fixture.offload([(200, nil, listing(row))])

        #expect(report.alreadyThere.isEmpty)
        #expect(report.offloaded.isEmpty)
        #expect(
            report.errors == ["\(fixture.file): \(RestoreError.incompleteOnDrive(fixture.file))"]
        )
        #expect(fixture.fileExists)
    }
}

@Test func restoringRefusesWhenTwoListingPagesEachHaveACopy() async throws {
    let fixture = try ArchivingRetentionFixture()
    let first = listing(try fixture.copy(id: "a"), next: "2")
    let second = listing(try fixture.copy(id: "b"))
    try FileManager.default.removeItem(at: try fixture.media.url(for: fixture.file))
    let drive = ScriptedDrive([(200, nil, first), (200, nil, second)])
    let restorer = MediaRestorer(
        drive: DriveClient(transport: drive, accessToken: { "t" }),
        mediaFolder: fixture.media
    )

    await #expect(throws: RestoreError.severalOnDrive(fixture.file)) {
        try await restorer.restore(fixture.file)
    }
    #expect(drive.calls == ["GET", "GET"])
}

@Test func forgettingDeletesOnlyTheCopiesOnTheForgetList() async throws {
    let fixture = ArchiveFixture()
    let folder = fixture.media.dataDirectory
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try DriveForgetList.add(["a.enc"], in: folder)
    let a = #"{"id":"a","name":"a.enc","size":"1","md5Checksum":"0"}"#
    let b = #"{"id":"b","name":"b.enc","size":"1","md5Checksum":"0"}"#
    let drive = ScriptedDrive([(200, nil, listing(a, b)), (204, nil, "")])

    let report = try await fixture.archiver(drive).forgetPending()

    #expect(report.forgotten == ["a.enc"])
    #expect(report.errors.isEmpty)
    #expect(drive.calls == ["GET", "DELETE"])
    #expect(drive.lastPathComponents.last == "a")
    #expect(DriveForgetList.pending(in: folder).isEmpty)
}

private let blankIDs = ["  ", "\\n\\t "]

@Test func offloadKeepsMediaWhenTheUploadAndTheListingBothGiveABlankID() async throws {
    for id in blankIDs {
        let fixture = try ArchivingRetentionFixture()
        let drive = ScriptedDrive([
            (200, nil, listing()),
            uploadStarted,
            (200, nil, try fixture.copy(id: id)),
            (200, nil, listing(try fixture.copy(id: id))),
        ])

        let result = try await fixture.archiver(drive).offload(fixture.job, now: fixture.now)
        let report = result.archive

        #expect(report.uploaded.isEmpty)
        #expect(report.offloaded.isEmpty)
        #expect(
            report.errors == ["\(fixture.file): \(RestoreError.incompleteOnDrive(fixture.file))"]
        )
        #expect(drive.calls == ["GET", "POST", "PUT"])
        #expect(fixture.fileExists)
    }
}

@Test func offloadAndRestoreRefuseAListedCopyWithABlankID() async throws {
    for id in blankIDs {
        let fixture = try ArchivingRetentionFixture()
        let page = listing(try fixture.copy(id: id))

        let report = try await fixture.offload([(200, nil, page), (200, nil, page)])

        #expect(report.alreadyThere.isEmpty)
        #expect(report.offloaded.isEmpty)
        #expect(
            report.errors == ["\(fixture.file): \(RestoreError.incompleteOnDrive(fixture.file))"]
        )
        #expect(fixture.fileExists)

        try FileManager.default.removeItem(at: try fixture.media.url(for: fixture.file))
        let drive = ScriptedDrive([(200, nil, page)])
        let restorer = MediaRestorer(
            drive: DriveClient(transport: drive, accessToken: { "t" }),
            mediaFolder: fixture.media
        )
        await #expect(throws: RestoreError.incompleteOnDrive(fixture.file)) {
            try await restorer.restore(fixture.file)
        }
        #expect(drive.calls == ["GET"])
    }
}

private struct ForgetFixture {
    let archive = ArchiveFixture()
    var folder: URL { archive.media.dataDirectory }

    init(pending: [String]) throws {
        try FileManager.default.createDirectory(
            at: archive.media.dataDirectory,
            withIntermediateDirectories: true
        )
        try DriveForgetList.add(pending, in: archive.media.dataDirectory)
    }

    func forget(_ answers: [(status: Int, location: String?, body: String)]) async throws
        -> (report: ArchiveReport, drive: ScriptedDrive)
    {
        let drive = ScriptedDrive(answers)
        return (try await archive.archiver(drive).forgetPending(), drive)
    }
}

private func row(_ id: String, _ name: String) -> String {
    #"{"id":"\#(id)","name":"\#(name)","size":"1","md5Checksum":"0"}"#
}

@Test func forgettingKeepsANameUntilEveryCopyWithThatNameIsGone() async throws {
    for (first, second) in [(204, 500), (500, 204)] {
        let fixture = try ForgetFixture(pending: ["a.enc", "c.enc"])
        let page = listing(
            row("a1", "a.enc"),
            row("b1", "b.enc"),
            row("a2", "a.enc"),
            row("c1", "c.enc")
        )

        let (report, drive) = try await fixture.forget([
            (200, nil, page),
            (first, nil, ""),
            (second, nil, ""),
            (204, nil, ""),
        ])

        #expect(report.forgotten == ["a.enc", "c.enc"])
        #expect(report.errors == ["a.enc: \(DriveError.http(status: 500))"])
        #expect(drive.calls == ["GET", "DELETE", "DELETE", "DELETE"])
        #expect(drive.lastPathComponents == ["files", "a1", "a2", "c1"])
        #expect(DriveForgetList.pending(in: fixture.folder) == ["a.enc"])

        let left = first == 500 ? "a1" : "a2"
        let (retry, again) = try await fixture.forget([
            (200, nil, listing(row(left, "a.enc"), row("b1", "b.enc"))),
            (204, nil, ""),
        ])

        #expect(retry.forgotten == ["a.enc"])
        #expect(retry.errors.isEmpty)
        #expect(again.lastPathComponents == ["files", left])
        #expect(DriveForgetList.pending(in: fixture.folder).isEmpty)
    }
}

@Test func driveForgetTurnOffWaitsForDeletionsQueuedAfterTheSnapshot() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    try DriveForgetList.add(["first.enc"], in: folder)
    let snapshot = try DriveForgetList.loadPending(in: folder)
    let queued = try DriveForgetList.addIfEnabled(["late.enc"], in: folder)
    try DriveForgetList.remove(snapshot, in: folder)

    #expect(queued)
    let premature = try DriveForgetList.turnOffIfEmpty(in: folder)
    #expect(!premature)
    #expect(GoogleDriveSwitch.isOn(in: folder))
    #expect(try DriveForgetList.loadPending(in: folder) == ["late.enc"])

    try DriveForgetList.remove(["late.enc"], in: folder)
    let finished = try DriveForgetList.turnOffIfEmpty(in: folder, at: .distantFuture)
    #expect(finished)
    #expect(!GoogleDriveSwitch.isOn(in: folder))
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
    let deletion = try deleter.delete(from: .distantPast, to: .distantFuture)
    #expect(deletion.filesDeleted == 1)
    #expect(!deletion.hasFailures && deletion.driveCopiesStay)
    #expect(!deletion.summary.contains("is pending"))
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
}

@Test(arguments: [false, true])
func incompleteDriveListingKeepsAllPendingNames(latePage: Bool) async throws {
    let fixture = try ForgetFixture(pending: ["a.enc", "b.enc"])
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    var answers: [(Int, String?, String)] = []
    if latePage {
        answers.append((200, nil, listing(row("a", "a.enc"), next: "p2")))
    }
    answers.append((200, nil, #"{"incompleteSearch":true,"files":[]}"#))
    let drive = ScriptedDrive(answers)
    await #expect(throws: DriveError.incompleteListing) {
        try await fixture.archive.archiver(drive).forgetPending()
    }
    #expect(drive.calls == (latePage ? ["GET", "GET"] : ["GET"]))
    #expect(DriveForgetList.pending(in: fixture.folder) == ["a.enc", "b.enc"])

    let (retry, complete) = try await fixture.forget([
        (200, nil, listing(row("a", "a.enc"), next: "p2")),
        (200, nil, listing(row("b", "b.enc"))),
        (204, nil, ""), (204, nil, ""),
    ])
    #expect(complete.calls == ["GET", "GET", "DELETE", "DELETE"])
    #expect(retry.errors.isEmpty)
    #expect(Set(retry.forgotten) == ["a.enc", "b.enc"])
    #expect(DriveForgetList.pending(in: fixture.folder).isEmpty)
}

@Test(arguments: ["", " ", "\\n\\t"])
func forgettingABlankDriveIDWaitsForAValidCopy(id: String) async throws {
    let fixture = try ForgetFixture(pending: ["a.enc"])
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let (failed, first) = try await fixture.forget([
        (200, nil, listing(row(id, "a.enc"))), (404, nil, ""),
    ])
    #expect(first.calls == ["GET"])
    #expect(failed.forgotten.isEmpty)
    #expect(failed.errors.count == 1)
    #expect(DriveForgetList.pending(in: fixture.folder) == ["a.enc"])

    let (retry, second) = try await fixture.forget([
        (200, nil, listing(row("a", "a.enc"))), (404, nil, ""),
    ])
    #expect(second.calls == ["GET", "DELETE"])
    #expect(retry.errors.isEmpty)
    #expect(DriveForgetList.pending(in: fixture.folder).isEmpty)
}

private func drivePage(_ files: String...) -> (Int, String?, String) {
    (200, nil, listing(files.enumerated().map { row("id\($0)", $1) }.joined(separator: ",")))
}

@Test(arguments: [Data(), Data("truncated".utf8), Data([0xff])])
func aDeleteOutlivesADamagedDriveList(_ damaged: Data) async throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    let list = folder.appendingPathComponent(DriveForgetList.fileName)
    try damaged.write(to: list)
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)

    let report = try deleter.delete(from: .distantPast, to: .distantFuture)

    #expect(!fixture.fileExists)
    #expect(try fixture.database.mediaFilePaths().isEmpty)
    #expect(report.fileErrors.contains { $0.contains("until it can read its list") })
    #expect(!report.summary.contains("is pending"))
    #expect(try Data(contentsOf: list) == damaged)
    let refused = ScriptedDrive([])
    await #expect(throws: CocoaError.self) {
        try await fixture.archiver(refused).backUp(fixture.database, finishedBefore: fixture.now)
    }
    #expect(refused.calls.isEmpty)
    #expect(throws: CocoaError.self) { try DriveForgetList.turnOffIfEmpty(in: folder) }

    try Data("older.enc\n".utf8).write(to: list, options: .atomic)
    #expect(try DriveForgetList.loadPending(in: folder) == ["older.enc", fixture.file])
    let drive = ScriptedDrive([
        drivePage("older.enc", fixture.file), (204, nil, ""), (500, nil, ""),
    ])
    let first = try await fixture.archiver(drive)
        .backUp(fixture.database, finishedBefore: fixture.now)
    #expect(first.forgotten == ["older.enc"])
    #expect(try DriveForgetList.loadPending(in: folder) == [fixture.file])
    let retry = ScriptedDrive([drivePage(fixture.file), (204, nil, "")])
    let second = try await fixture.archiver(retry)
        .backUp(fixture.database, finishedBefore: fixture.now)
    #expect(second.forgotten == [fixture.file])
    let isOff = try DriveForgetList.turnOffIfEmpty(in: folder)
    #expect(isOff)
}

@Test func aCrashRightAfterADeleteDoesNotForgetTheDriveCopy() async throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    _ = try fixture.database.deleteRecordsNotingMedia(
        from: .distantPast,
        to: .distantFuture,
        discardPendingIn: fixture.media,
        beforeCommit: { _ = try? DriveForgetList.prepare($0.mediaFiles, in: folder) }
    )
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
    let isOff = try DriveForgetList.turnOffIfEmpty(in: folder)
    #expect(!isOff)

    let drive = ScriptedDrive([drivePage(fixture.file), (204, nil, "")])
    let report = try await fixture.archiver(drive)
        .backUp(fixture.database, finishedBefore: fixture.now)
    #expect(report.forgotten == [fixture.file])
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
}

@Test func aDeleteThatNeverHappenedLeavesTheDriveCopy() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    let undone = try #require(try DriveForgetList.prepare([fixture.file], in: folder))
    try DriveForgetList.settle(in: folder, with: fixture.database)
    #expect(try DriveForgetList.hasUnsureNotes(in: folder))
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
    DriveForgetList.discard(undone, unlessGoneFrom: fixture.database)
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))

    _ = try DriveForgetList.prepare([fixture.file], in: folder)
    try DriveForgetList.settle(
        in: folder,
        with: fixture.database,
        now: Date().addingTimeInterval(DriveForgetList.staleAfter + 60)
    )
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
    #expect(fixture.fileExists)
}

@Test func aDeleteIsNotedWhenTheDriveLockCannotBeTaken() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    let lock = folder.appendingPathComponent(ProcessLock.driveForget.fileName)
    try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
    let report = try deleter.delete(from: .distantPast, to: .distantFuture)
    #expect(report.fileErrors.contains { $0.contains("tries again later") })
    #expect(!fixture.fileExists)
    #expect(try DriveForgetList.loadPending(in: folder) == [fixture.file])
}

@Test(.enabled(if: geteuid() != 0))
func aDeleteGoesAheadWhenItsDriveNoteCannotBeWritten() throws {
    let fixture = try ArchivingRetentionFixture()
    let apart = fixture.folder.appendingPathComponent("apart", isDirectory: true)
    let manager = FileManager.default
    defer {
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: apart.path)
        try? manager.removeItem(at: fixture.folder)
    }
    let copy = apart.appendingPathComponent(fixture.file)
    try manager.createDirectory(
        at: copy.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try manager.copyItem(at: fixture.media.url(for: fixture.file), to: copy)
    try GoogleDriveSwitch.set(true, in: apart)
    let deleter = RecentDeleter(
        database: fixture.database,
        mediaFolder: MediaFolder(dataDirectory: apart)
    )
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: apart.path)
    let report = try deleter.delete(from: .distantPast, to: .distantFuture)
    #expect(!manager.fileExists(atPath: copy.path))
    #expect(try fixture.database.mediaFilePaths().isEmpty)
    #expect(report.fileErrors.contains { $0.contains("they stay there") })
}

@Test(.enabled(if: geteuid() != 0))
func aDeleteThatIsRefusedLeavesTheRecordingAndItsDriveCopy() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    let manager = FileManager.default
    defer {
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? manager.removeItem(at: folder)
    }
    try GoogleDriveSwitch.set(true, in: folder)
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    #expect(throws: (any Error).self) {
        try deleter.delete(from: .distantPast, to: .distantFuture)
    }
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    #expect(fixture.fileExists)
    #expect(try fixture.database.mediaFilePaths() == [fixture.file])
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)
}

@Test func anUnreadableNoteStopsDriveBackups() async throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    for (suffix, damaged) in [("", "truncated"), (".new", "truncated"), ("", ""), (".new", "")] {
        let name = "google-drive-forget-\(UUID().uuidString)\(suffix)"
        let note = folder.appendingPathComponent(name)
        try Data(damaged.utf8).write(to: note)
        let drive = ScriptedDrive([])
        await #expect(throws: CocoaError.self) {
            try await fixture.archiver(drive).backUp(fixture.database, finishedBefore: fixture.now)
        }
        await #expect(throws: CocoaError.self) {
            try await fixture.archiver(drive).forgetPending(knownTo: fixture.database)
        }
        #expect(drive.calls.isEmpty)
        try FileManager.default.removeItem(at: note)
    }
}

@Test(arguments: ["", ".new"], ["truncated", ""])
func aDeleteSaysThatADamagedNoteHoldsUpEveryRemoval(suffix: String, damaged: String) throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    let note = folder.appendingPathComponent("google-drive-forget-\(UUID().uuidString)\(suffix)")
    try Data(damaged.utf8).write(to: note)
    let report = try RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
        .delete(from: .distantPast, to: .distantFuture)

    #expect(!fixture.fileExists)
    #expect(report.fileErrors.contains { $0.contains("until it can read its list") })
    #expect(!report.isComplete && report.driveCopiesMayRemain)
    #expect(!report.summary.contains("is pending"))
    try FileManager.default.removeItem(at: note)
    #expect(try DriveForgetList.loadPending(in: folder) == [fixture.file])
}

@Test func aNoteThatWentMissingIsWrittenAgainWhenTheListIsDamaged() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    let list = folder.appendingPathComponent(DriveForgetList.fileName)
    try Data("truncated".utf8).write(to: list)
    let note = try #require(try DriveForgetList.prepare([fixture.file], in: folder))
    DriveForgetList.discard(note, unlessGoneFrom: fixture.database)
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))

    let drive = DriveForgetList.queue([fixture.file], noted: note, in: folder)

    #expect(!drive.isQueued && drive.errors.count == 1)
    #expect(try DriveForgetList.loadNotes(in: folder) == [fixture.file])
}

@Test func deletingEveryCopyKnowsTheNamesOfACutOffDelete() async throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    _ = try fixture.database.deleteRecordsNotingMedia(
        from: .distantPast,
        to: .distantFuture,
        discardPendingIn: fixture.media,
        beforeCommit: { _ = try? DriveForgetList.prepare($0.mediaFiles, in: folder) }
    )
    let drive = ScriptedDrive([drivePage(fixture.file), (204, nil, "")])
    let deleted = try await fixture.archiver(drive).deleteEveryCopy(
        ifAnyBelongsTo: fixture.database
    )
    #expect(deleted == 1)
}

@Test func deletingEveryCopyAlsoEndsTheNotesOfDeletes() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    try GoogleDriveSwitch.set(true, in: folder)
    try DriveForgetList.save(["saved.enc"], in: folder)
    _ = try #require(try DriveForgetList.prepare(["unsure.enc"], in: folder))
    try DriveForgetList.turnOffAfterDeletingCopies(in: folder)
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))
    #expect(try DriveForgetList.loadPending(in: folder).isEmpty)

    try GoogleDriveSwitch.set(true, in: folder)
    try DriveForgetList.save(["saved.enc"], in: folder)
    try DriveForgetList.turnOffLeavingCopies(in: folder)
    #expect(try DriveForgetList.loadPending(in: folder) == ["saved.enc"])
}

@Test func aDeleteWithDriveOffLeavesNoNote() throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    let deleter = RecentDeleter(database: fixture.database, mediaFolder: fixture.media)
    #expect(try !deleter.delete(from: .distantPast, to: .distantFuture).hasFailures)
    let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(!left.contains { $0.hasPrefix(DriveForgetList.fileName) })
}

@Test(arguments: [true, false])
func cleanupOfARecallWindowOutlivesADamagedDriveList(keepsMedia: Bool) async throws {
    let fixture = try ArchivingRetentionFixture()
    let folder = fixture.folder
    defer { try? FileManager.default.removeItem(at: folder) }
    let day: TimeInterval = 86_400
    let start = fixture.now.addingTimeInterval(-10 * day)
    let shown = Moment(
        timestamp: start,
        appName: "Recall",
        bundleID: OwnApp.bundleID,
        windowTitle: "copy",
        text: "copy",
        source: .accessibility
    )
    try fixture.database.moments.insert(shown)
    try fixture.database.moments.insert(
        Moment(
            timestamp: fixture.now.addingTimeInterval(-40 * day),
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "original",
            text: "original",
            source: .accessibility
        )
    )
    let copy = fixture.media.newRelativePath(kind: .video, date: start, fileExtension: "mp4")
    let url = try fixture.media.url(for: copy)
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("copy".utf8).write(to: url)
    _ = try fixture.database.insertVideo(
        VideoSegment(
            displayID: 1,
            file: copy,
            startedAt: start,
            endedAt: start.addingTimeInterval(60),
            bytes: 4,
            width: 2,
            height: 2
        ),
        frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)],
        showing: [shown.id]
    )
    try GoogleDriveSwitch.set(true, in: folder)
    let list = folder.appendingPathComponent(DriveForgetList.fileName)
    let damaged = Data("truncated".utf8)
    try damaged.write(to: list)
    let job = RetentionJob(
        database: fixture.database,
        mediaFolder: fixture.media,
        policy: RetentionPolicy(
            videoDays: 14,
            audioDays: 30,
            textDays: keepsMedia ? 30 : nil
        )
    )

    _ = try job.run(now: fixture.now, dryRun: true, keepsMedia: keepsMedia)
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))
    #expect(try DriveForgetList.loadNotes(in: folder).isEmpty)

    let report = try job.run(now: fixture.now, keepsMedia: keepsMedia)

    #expect(try !fixture.database.mediaFilePaths().contains(copy))
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(fixture.fileExists == keepsMedia)
    #expect(report.fileErrors.contains { $0.contains("until it can read its list") })
    #expect(try Data(contentsOf: list) == damaged)
    #expect(try !DriveForgetList.hasUnsureNotes(in: folder))
    try FileManager.default.removeItem(at: list)
    #expect(try DriveForgetList.loadPending(in: folder) == [copy])
}
