import Foundation
import RecallCore
import Testing
import os

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

private let day = Date(timeIntervalSince1970: 1_800_000_000)
private let later = day.addingTimeInterval(3_600)

private final class Keys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private let store = InMemoryKeyStore()

    func readKey(named name: KeyName) throws -> Data? {
        try lock.withLock { try store.readKey(named: name) }
    }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        try lock.withLock { try store.addKey(key, named: name) }
    }
}

private struct NoQuestion: Error {}

private final class Mac: @unchecked Sendable {
    let folder: URL
    let keys: Keys
    let database: RecallDatabase
    let drive: FakeGoogleDrive
    let code: RecoveryCode
    let media: EncryptedFileStore
    private let previous: Mac?

    init(drive: FakeGoogleDrive = FakeGoogleDrive()) throws {
        self.drive = drive
        code = RecoveryCode()
        keys = Keys()
        folder = Self.newFolder()
        previous = nil
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        media = try EncryptedFileStore.open(in: folder, keyStore: keys)
    }

    func startOver() throws -> Mac {
        for suffix in ["", "-wal", "-shm"] {
            let file = folder.appendingPathComponent(RecallDatabase.fileName + suffix)
            try? FileManager.default.removeItem(at: file)
        }
        _ = try RecallDatabase.open(in: folder, keyStore: keys)
        return try Mac(restored: folder, keys: keys, from: self)
    }

    private init(restored folder: URL, keys: Keys, from old: Mac) throws {
        self.folder = folder
        self.keys = keys
        previous = old.folder == folder ? old : nil
        drive = old.drive
        code = old.code
        database = try #require(try RecallDatabase.openExisting(in: folder, keyStore: keys))
        media = try EncryptedFileStore.open(in: folder, keyStore: keys)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private static func newFolder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-recordings-\(UUID().uuidString)", isDirectory: true)
    }

    @discardableResult
    func addSound(_ index: Int, lasting seconds: TimeInterval = 30) throws -> String {
        let start = day.addingTimeInterval(Double(index) * 60)
        let sound = Data("sound \(index)".utf8)
        let file = try media.write(
            sound,
            kind: .audio,
            startedAt: start,
            fileExtension: "m4a"
        )
        let url = folder.appendingPathComponent(file)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        _ = try database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: file,
                startedAt: start,
                endedAt: start.addingTimeInterval(seconds),
                bytes: try #require(size)
            )
        )
        return file
    }

    func addVideo() throws -> String {
        let file = try media.write(
            Data("video".utf8),
            kind: .video,
            startedAt: day,
            fileExtension: "mp4"
        )
        let url = folder.appendingPathComponent(file)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        _ = try database.video.insertSegment(
            VideoSegment(
                displayID: 1,
                file: file,
                startedAt: day,
                endedAt: day.addingTimeInterval(300),
                bytes: try #require(size),
                width: 100,
                height: 100
            )
        )
        return file
    }

    func cleanUp(on hardware: HardwareTier, at now: Date) throws {
        _ = try RetentionJob(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: folder),
            policy: .resolve(config: RecallConfig(dataDirectory: folder), hardware: hardware)
        ).run(now: now)
    }

    func deleteSound(_ index: Int) throws {
        _ = try RecentDeleter(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: folder)
        ).delete(
            from: day.addingTimeInterval(Double(index) * 60 - 1),
            to: day.addingTimeInterval(Double(index) * 60 + 31)
        )
    }

    func backup() throws -> FullBackup {
        let drive = drive
        var backup = FullBackup(
            database: database,
            dataDirectory: folder,
            keys: try RecoveryKeys(from: keys),
            connect: { drive.client }
        )
        backup.sleep = { _ in }
        return backup
    }

    func turnOn() async throws {
        try await backup().turnOn(code: code, now: day)
        _ = try await backup().run(now: later)
    }

    @discardableResult
    func copy(limit: Int = 500) async throws -> RecordingsReport {
        try await backup().copyRecordings(finishedBefore: later, limit: limit)
    }

    func questionBeforeRemoving(agreedTo agreed: OlderBackupExtras = OlderBackupExtras())
        async throws -> OlderBackupExtras
    {
        do {
            try await backup().removeOldMacsBackup(agreedTo: agreed)
        } catch FullBackupError.oldMacHoldsMore(let extras) {
            return extras
        }
        throw NoQuestion()
    }

    func state() throws -> FullBackupState? { try FullBackupState.load(in: folder) }

    func line() throws -> String { try #require(try database.currentBackupLine()).id.uuidString }

    func onDrive(in account: String = "first") throws -> Set<String> {
        let line = try line()
        return Set(
            drive.names(in: account).compactMap(RecordingName.init)
                .filter { $0.line.uuidString == line }.map(\.file)
        )
    }

    func cutShort(_ file: String) throws {
        let handle = try FileHandle(forWritingTo: folder.appendingPathComponent(file))
        defer { try? handle.close() }
        try handle.truncate(atOffset: 10)
    }

    func sweep() throws -> MediaSweepReport {
        try MediaSweep(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: folder),
            playbackFolder: folder.appendingPathComponent("playback")
        ).run(now: day.addingTimeInterval(86_400))
    }

    func has(_ file: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path)
    }

    func restored() async throws -> Mac {
        let folder = Self.newFolder()
        let keys = Keys()
        let drive = drive
        var restore = FullRestore(
            dataDirectory: folder,
            keyStore: keys,
            connect: { drive.client }
        )
        restore.sleep = { _ in }
        _ = try await restore.run(code: code)
        return try Mac(restored: folder, keys: keys, from: self)
    }

    func play(_ file: String) async throws -> Data {
        let player = try #require(try backup().player())
        _ = try await player.restore(file)
        return try media.read(file)
    }
}

@Suite struct FullBackupRecordingsTests {
    @Test func recordingsAreCopiedAndNothingLeavesTheMac() async throws {
        let mac = try Mac()
        let files = try (0..<6).map { try mac.addSound($0) }
        try await mac.turnOn()
        #expect(!GoogleDriveSwitch.isOn(in: mac.folder))
        #expect(try mac.onDrive().isEmpty)

        let first = try await mac.copy(limit: 4)
        #expect(first.uploaded == 4 && first.count.waiting == 2 && first.problem == nil)
        #expect(try mac.state()?.recordingsThrough == nil)
        #expect(try mac.onDrive() == Set(files.suffix(4)))
        let second = try await mac.copy()
        #expect(second.uploaded == 2 && second.count == RecordingsCount())
        #expect(try mac.state()?.completeThrough(now: later) == later)
        let third = try await mac.copy()
        #expect(third.uploaded == 0 && third.count == RecordingsCount())

        #expect(files.allSatisfy(mac.has))
        #expect(try mac.database.mediaFilePaths() == Set(files))
        #expect(!GoogleDriveSwitch.isOn(in: mac.folder))
    }

    @Test func nothingIsCopiedBeforeTheHistoryIsBackedUp() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        await #expect(throws: FullBackupError.off) { try await mac.copy() }
        try await mac.backup().turnOn(code: mac.code, now: day)
        #expect(try await mac.copy().count.waiting == 1)
        #expect(mac.drive.names().isEmpty)
    }

    @Test func aDeletedRecordingLeavesDriveAtTheNextRun() async throws {
        let mac = try Mac()
        let files = try (0..<3).map { try mac.addSound($0) }
        try await mac.turnOn()
        try await mac.copy()

        mac.drive.onRequest { _, _ in .offline }
        try mac.deleteSound(1)
        await #expect(throws: URLError.self) { try await mac.copy() }
        #expect(try mac.state()?.recordingsProblem == "Recall could not reach Google Drive.")
        mac.drive.onRequest { _, _ in nil }
        #expect(try mac.onDrive() == Set(files))
        let report = try await mac.copy()
        #expect(report.removed == 1 && report.problem == nil)
        #expect(try mac.onDrive() == [files[0], files[2]])
        #expect(try mac.state()?.recordingsProblem == nil)
    }

    @Test func aRecordingPastTheMacsLimitLeavesDriveToo() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        _ = try RetentionJob(
            database: mac.database,
            mediaFolder: MediaFolder(dataDirectory: mac.folder),
            policy: RetentionPolicy(videoDays: 14, audioDays: 30)
        ).run(now: day.addingTimeInterval(40 * 86_400))
        #expect(try mac.database.mediaFilePaths().isEmpty)
        try await mac.copy()
        #expect(try mac.onDrive().isEmpty)
    }

    @Test func aCopyWithOtherContentIsReplaced() async throws {
        let mac = try Mac()
        let file = try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        let name = try #require(mac.drive.files().first { $0.name.hasSuffix(file) })
        var wrong = name.data
        wrong[wrong.count / 2] ^= 1
        try await mac.drive.client.delete(id: name.id)
        mac.drive.add(name.name, wrong)

        let report = try await mac.copy()
        #expect(report.uploaded == 1 && report.count.waiting == 0)
        #expect(mac.drive.files().filter { $0.name == name.name }.map(\.data) == [name.data])
    }

    @Test func aRestoredMacPlaysWhatIsOnlyOnDriveAndThenKeepsItsOwnCopies() async throws {
        let old = try Mac()
        let files = try (0..<4).map { try old.addSound($0) }
        try await old.turnOn()
        try await old.copy()
        let oldNames = Set(old.drive.names())

        let new = try await old.restored()
        #expect(!GoogleDriveSwitch.isOn(in: new.folder))
        #expect(files.allSatisfy { !new.has($0) })
        #expect(try await new.play(files[0]) == Data("sound 0".utf8))

        try await new.turnOn()
        let report = try await new.copy()
        #expect(report.uploaded == 4 && report.count == RecordingsCount())
        #expect(try new.onDrive() == Set(files))
        #expect(oldNames.isSubset(of: old.drive.names()))
        #expect(try new.backup().hasOldMacsBackup())
    }

    @Test(arguments: [false, true])
    func anOldMacThatKeepsRunningRemovesWhatOnlyTheNewOneStillHas(
        newMacHasTurnedOn: Bool
    ) async throws {
        let old = try Mac()
        let video = try old.addVideo()
        try await old.turnOn()
        try await old.copy()
        #expect(try old.onDrive() == [video])
        let new = try await old.restored()
        if newMacHasTurnedOn { try await new.turnOn() }

        let nextWeek = day.addingTimeInterval(8 * 86_400)
        try old.cleanUp(on: .light, at: nextWeek)
        try await old.copy()
        try new.cleanUp(on: .light, at: nextWeek)

        #expect(try new.database.mediaFilePaths() == [video])
        #expect(!new.has(video))
        #expect(!new.drive.names().contains { $0.hasSuffix(video) })
        await #expect(throws: RestoreError.notOnDrive(video)) { try await new.play(video) }
    }

    @Test(arguments: [false, true])
    func theNewMacKeepsPlayingWhileTheOldOneIsQuitOrOnceItHasItsOwnCopies(
        oldMacIsQuit: Bool
    ) async throws {
        let old = try Mac()
        let video = try old.addVideo()
        try await old.turnOn()
        try await old.copy()
        let new = try await old.restored()
        if !oldMacIsQuit {
            try await new.turnOn()
            #expect(try await new.copy().count == RecordingsCount())
        }

        let nextWeek = day.addingTimeInterval(8 * 86_400)
        if !oldMacIsQuit {
            try old.cleanUp(on: .light, at: nextWeek)
            try await old.copy()
            #expect(try old.onDrive().isEmpty)
        }
        try new.cleanUp(on: .light, at: nextWeek)

        #expect(!new.has(video))
        #expect(try await new.play(video) == Data("video".utf8))
    }

    @Test func eachMacOnlyTouchesItsOwnFiles() async throws {
        let old = try Mac()
        let files = try (0..<3).map { try old.addSound($0) }
        try await old.turnOn()
        try await old.copy()
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()

        try new.deleteSound(0)
        try await new.backup().sendDeletions()
        try await new.copy()
        #expect(try new.onDrive() == Set(files.dropFirst()))
        #expect(try old.onDrive() == Set(files))

        #expect(try await old.backup().turnOff() == 1)
        #expect(try new.onDrive() == Set(files.dropFirst()))
        #expect(try await new.play(files[2]) == Data("sound 2".utf8))
        #expect(files.allSatisfy(old.has))

        let third = try await new.restored()
        #expect(try third.database.mediaFilePaths() == Set(files.dropFirst()))
        await #expect(throws: FullBackupError.onlyOnDrive(1)) {
            _ = try await new.backup().turnOff()
        }
        #expect(try new.state()?.isTurningOff == false)
        #expect(try new.onDrive() == Set(files.dropFirst()))
        #expect(try await new.backup().turnOff(evenIfOnlyOnDrive: true) == 0)
        #expect(new.drive.names().isEmpty)
    }

    @Test func aRestoredMacThatTurnsBackupOffLeavesTheOldMacsBackup() async throws {
        let old = try Mac()
        try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let names = old.drive.names()
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()
        await #expect(throws: FullBackupError.onlyOnDrive(1)) {
            _ = try await new.backup().turnOff()
        }
        let left = Counter()
        #expect(
            try await new.backup().turnOff(
                evenIfOnlyOnDrive: true,
                foundRecordings: { left.add($0) }
            ) == 1
        )
        #expect(left.value == 1)
        #expect(old.drive.names() == names)
    }

    @Test func theOldMacsBackupGoesOnlyWhenAsked() async throws {
        let old = try Mac()
        let files = try (0..<3).map { try old.addSound($0) }
        try await old.turnOn()
        try await old.copy()
        let line = try old.line()
        let new = try await old.restored()
        try await new.backup().turnOn(code: new.code, now: later)
        await #expect(throws: FullBackupError.notBackedUpYet) {
            try await new.backup().removeOldMacsBackup()
        }
        _ = try await new.backup().run(now: later)
        #expect(new.drive.names().contains { $0.contains(line) })

        try await new.backup().removeOldMacsBackup()
        #expect(!new.drive.names().contains { $0.contains(line) })
        #expect(try new.onDrive() == Set(files))
        #expect(try !new.backup().hasOldMacsBackup())
        for (index, file) in files.enumerated() {
            #expect(try await new.play(file) == Data("sound \(index)".utf8))
        }
    }

    @Test func whatTheNewMacDeletedStaysGoneFromTheOldBackupToo() async throws {
        let old = try Mac()
        let files = try (0..<3).map { try old.addSound($0) }
        try await old.turnOn()
        try await old.copy()
        let oldFiles = old.drive.files().filter { $0.name.hasPrefix("backup/") }.map(\.name)
        let new = try await old.restored()
        try await new.turnOn()
        try new.deleteSound(1)
        _ = try await new.backup().run(now: later.addingTimeInterval(60))
        #expect(try !new.database.hasDeletionsWaitingForBackup())
        try new.deleteSound(2)
        _ = try await new.backup().run(now: later.addingTimeInterval(120))
        let line = try new.line()
        for file in new.drive.files()
        where file.name.contains("/history/") && file.name.contains(line) {
            try await new.drive.client.delete(id: file.id)
        }
        #expect(Set(oldFiles).isSubset(of: new.drive.names()))
        let third = try await new.restored()
        #expect(try third.database.mediaFilePaths() == [files[0]])
    }

    @Test func anotherGoogleAccountIsNeverTouched() async throws {
        let mac = try Mac()
        let file = try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        mac.drive.signIn(as: "second")
        mac.drive.add("recordings/other", Data("theirs".utf8), in: "second")
        try mac.deleteSound(0)
        await #expect(throws: FullBackupError.otherAccount) { try await mac.copy() }
        #expect(mac.drive.names(in: "second") == ["recordings/other"])
        #expect(try mac.onDrive() == [file])
        #expect(
            try mac.state()?.recordingsProblem == FullBackupError.otherAccount.description
        )
        mac.drive.signIn(as: "first")
        try await mac.copy()
        #expect(try mac.onDrive().isEmpty)
    }

    @Test func aFullDriveSaysSoAndLosesNothing() async throws {
        let mac = try Mac()
        let files = try (0..<3).map { try mac.addSound($0) }
        try await mac.turnOn()
        mac.drive.limit(to: Int64(mac.drive.files().reduce(0) { $0 + $1.data.count }))
        let report = try await mac.copy()
        #expect(report.uploaded == 0 && report.count.waiting == 3)
        #expect(report.problem?.contains("Google Drive needs") == true)
        #expect(try mac.state()?.recordingsProblem == report.problem)
        #expect(files.allSatisfy(mac.has))
        #expect(try mac.database.mediaFilePaths() == Set(files))

        mac.drive.limit(to: nil)
        mac.drive.onRequest { _, what in
            what.hasPrefix("PUT") ? .error(DriveError.driveFull) : nil
        }
        #expect(try await mac.copy().problem == "Your Google Drive is full.")
        mac.drive.onRequest { _, _ in .error(DriveError.signedOut) }
        await #expect(throws: DriveError.signedOut) { try await mac.copy() }
        #expect(try mac.state()?.recordingsProblem == DriveError.signedOut.description)
        #expect(files.allSatisfy(mac.has))
        mac.drive.onRequest { _, _ in nil }
        #expect(try await mac.copy().count == RecordingsCount())
        #expect(try mac.state()?.recordingsProblem == nil)
    }

    @Test func aNewHistoryNeverEmptiesTheOldOnesCopies() async throws {
        let mac = try Mac()
        let file = try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        let names = Set(mac.drive.names())
        let line = try mac.line()
        let empty = try mac.startOver()
        #expect(try await empty.copy().removed == 0)
        _ = try await empty.backup().run(now: later.addingTimeInterval(60))
        try await empty.copy()
        #expect(names.isSubset(of: mac.drive.names()))
        #expect(mac.drive.names().contains { $0.contains(line) && $0.hasSuffix(file) })
        #expect(try empty.state()?.olderBackups?.count == 1)
    }

    @Test func turningOffInTheMiddleFinishesLater() async throws {
        let mac = try Mac()
        for index in 0..<6 { try mac.addSound(index) }
        try await mac.turnOn()
        try await mac.copy()
        let deletes = Counter()
        mac.drive.onRequest { _, what in
            what.hasPrefix("DELETE") && deletes.next() > 2 ? .offline : nil
        }
        await #expect(throws: (any Error).self) { _ = try await mac.backup().turnOff() }
        #expect(try mac.state()?.isTurningOff == true)
        await #expect(throws: FullBackupError.turningOff) { try await mac.copy() }
        mac.drive.onRequest { _, _ in nil }
        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.names().isEmpty)
        #expect(try mac.database.mediaFilePaths().allSatisfy(mac.has))
    }
}

@Suite struct RecordingsStaySafeTests {
    @Test func anOlderDatabasePutBackNeverEmptiesDrive() async throws {
        let mac = try Mac()
        let kept = try mac.addSound(0)
        try await mac.turnOn()
        let newer = try mac.addSound(1)
        _ = try await mac.backup().run(now: later.addingTimeInterval(60))
        try await mac.copy()
        let names = Set(mac.drive.names())
        try mac.database.database.execute(
            "DELETE FROM backup_started; DELETE FROM audio_segments WHERE file = '\(newer)'"
        )

        let report = try await mac.copy()
        #expect(report.removed == 0 && report.uploaded == 0 && report.count.waiting == 1)
        #expect(Set(mac.drive.names()) == names)
        #expect(try mac.backup().isDue(now: later.addingTimeInterval(61)))
        _ = try await mac.backup().run(now: later.addingTimeInterval(120))
        #expect(try await mac.copy().count == RecordingsCount())
        #expect(try mac.onDrive() == [kept])
        #expect(names.isSubset(of: mac.drive.names()))
    }

    @Test func whatAnOlderRecallDeletesIsGoneOnceANewBackupIsComplete() async throws {
        let mac = try Mac()
        let gone = try mac.addSound(0)
        let kept = try mac.addSound(1)
        for title in ["Harbor", "Garden"] {
            try mac.database.moments.insert(
                Moment(
                    timestamp: day,
                    appName: "Notes",
                    bundleID: "com.example.notes",
                    windowTitle: title,
                    text: "\(title) words",
                    source: .accessibility
                )
            )
        }
        try await mac.turnOn()
        try await mac.copy()
        try mac.database.database.execute(
            """
            DELETE FROM moments WHERE window_title = 'Harbor';
            DELETE FROM audio_segments WHERE file = '\(gone)';
            """
        )
        try FileManager.default.removeItem(at: mac.folder.appendingPathComponent(gone))

        #expect(try !mac.database.hasDeletionsWaitingForBackup())
        let early = try await mac.restored()
        #expect(try early.database.moments.search("Harbor").count == 1)

        _ = try await mac.backup().run(now: later.addingTimeInterval(60))
        try await mac.copy()

        #expect(try mac.onDrive() == [kept])
        #expect(!mac.drive.names().contains { $0.hasSuffix(gone) })
        let new = try await mac.restored()
        #expect(try new.database.moments.search("Harbor").isEmpty)
        #expect(try new.database.moments.search("Garden").count == 1)
        #expect(try new.database.mediaFilePaths() == [kept])
    }

    @Test func anUploadThatArrivesLateGoesTooWhenTurningOff() async throws {
        let mac = try Mac()
        let file = try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        let name = try #require(mac.drive.names().first { $0.hasSuffix(file) })
        let drive = mac.drive
        drive.onRequest { number, what in
            if what.hasPrefix("DELETE"), !drive.names().contains(name + ".late") {
                drive.add(name + ".late", Data("late".utf8))
            }
            return nil
        }
        #expect(try await mac.backup().turnOff() == 0)
        #expect(drive.names().isEmpty)
        #expect(try mac.state() == nil)
    }

    @Test func copiesThatVanishFromDriveMoveTheSafeTimeBack() async throws {
        let mac = try Mac()
        let files = try (0..<3).map { try mac.addSound($0) }
        try await mac.turnOn()
        try await mac.copy()
        #expect(try mac.state()?.completeThrough(now: later) == later)
        let lost = try #require(mac.drive.files().first { $0.name.hasSuffix(files[1]) })
        try await mac.drive.client.delete(id: lost.id)
        mac.drive.onRequest { _, what in what.hasPrefix("PUT") ? .status(413) : nil }
        try await mac.copy()
        #expect(try mac.state()?.completeThrough(now: later) == day.addingTimeInterval(60))
        mac.drive.onRequest { _, _ in nil }
        try await mac.copy()
        #expect(try mac.state()?.completeThrough(now: later) == later)
    }

    @Test func aNewLineCountsAsNoBackupUntilItHasItsOwn() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        let names = Set(mac.drive.names())
        _ = try mac.database.leaveSharedLine()
        #expect(try mac.backup().hasOldMacsBackup())
        #expect(!FullBackupFacts(mac.database, try mac.state(), in: mac.folder).hasOwnBackup)

        let report = try await mac.copy()
        #expect(report.uploaded == 0 && report.count.waiting == 1)
        #expect(try mac.state()?.completeThrough(now: later) == nil)
        await #expect(throws: FullBackupError.notBackedUpYet) {
            try await mac.backup().removeOldMacsBackup()
        }
        #expect(Set(mac.drive.names()) == names)

        _ = try await mac.backup().run(now: later)
        #expect(try mac.state()?.completeThrough(now: later) == nil)
        try await mac.copy()
        #expect(try mac.state()?.completeThrough(now: later) == later)
        try await mac.backup().removeOldMacsBackup()
        #expect(names.isDisjoint(with: mac.drive.names()))
        _ = try await mac.restored()
    }

    @Test func theOlderBackupStaysWhenThisMacsOwnIsGoneFromDrive() async throws {
        let old = try Mac()
        try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let names = Set(old.drive.names())
        let new = try await old.restored()
        try await new.turnOn()
        let counts = Counter()
        try await new.backup().copyRecordings(finishedBefore: later) { counts.add($0.waiting) }
        #expect(counts.value == 1)
        let line = try new.line()
        for file in new.drive.files()
        where file.name.hasPrefix("backup/") && file.name.contains(line) {
            try await new.drive.client.delete(id: file.id)
        }
        for agreed in [OlderBackupExtras(), OlderBackupExtras(others: .init(finished: [UUID()]))] {
            await #expect(throws: FullBackupError.notBackedUpYet) {
                try await new.backup().removeOldMacsBackup(agreedTo: agreed)
            }
        }
        #expect(names.isSubset(of: new.drive.names()))
    }

    @Test func aRestoredMacIsNotCompleteBeforeItsRecordingsAreCopied() async throws {
        let old = try Mac()
        let files = try (0..<2).map { try old.addSound($0) }
        try await old.turnOn()
        try await old.copy()
        let new = try await old.restored()
        try await new.backup().turnOn(code: new.code, now: later)
        #expect(try await new.copy().uploaded == 0)
        #expect(try new.state()?.recordingsThrough == nil)
        _ = try await new.backup().run(now: later)
        #expect(try new.state()?.completeThrough(now: later) == nil)
        try await new.copy()
        #expect(try new.onDrive() == Set(files))
        #expect(try new.state()?.completeThrough(now: later) == later)
    }

    @Test func turningOffAsksAboutARecordingThatIsDamagedHere() async throws {
        let mac = try Mac()
        let file = try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        try mac.cutShort(file)
        await #expect(throws: FullBackupError.onlyOnDrive(1)) {
            _ = try await mac.backup().turnOff()
        }
        #expect(try mac.onDrive() == [file])
    }

    @Test func onlyOneRunAtATime() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        try await mac.turnOn()
        let held = try #require(try ProcessLock.recordings.take(in: mac.folder))
        await #expect(throws: HistoryBackupError.anotherIsRunning) { try await mac.copy() }
        #expect(try mac.state()?.recordingsProblem == nil)
        #expect(try mac.onDrive().isEmpty)
        held.release()
        #expect(try await mac.copy().uploaded == 1)
    }

    @Test func aMovedMacLeavesTheRecordingsOfTheOldOneAndSaysSo() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        try mac.database.database.execute("UPDATE backup_line SET place = 'elsewhere'")
        let left = Counter()
        #expect(try await mac.backup().turnOff(foundRecordings: { left.add($0) }) == 0)
        #expect(left.value == 1)
        #expect(mac.drive.names().allSatisfy { $0.hasPrefix(RecordingName.root) })
    }

    @Test func anOldMacThatKeptRecordingIsNotRemovedUnasked() async throws {
        let old = try Mac()
        try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let line = try old.line()
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()
        let later = try old.addSound(1)
        try await old.copy()
        let first = try await new.questionBeforeRemoving()
        #expect(first.recordings.keys.sorted() == [later])
        #expect(first.others == OtherBackups() && first.sentAgain.isEmpty && first.removed == 0)
        #expect(try old.onDrive().contains(later))
        try old.deleteSound(1)
        try await old.copy()
        _ = try await old.backup().run(now: day.addingTimeInterval(7_200))
        let second = try await new.questionBeforeRemoving(agreedTo: first)
        #expect(second.recordings.isEmpty && second.others.finished.count == 1)
        #expect(new.drive.names().contains { $0.contains(line) })
        try await new.backup().removeOldMacsBackup(agreedTo: second)
        #expect(!new.drive.names().contains { $0.contains(line) })
    }

    @Test(arguments: ["a recording and a backup", "a recording", "a backup", "a new copy"])
    func aYesCoversOnlyWhatTheQuestionWasAbout(added: String) async throws {
        let old = try Mac()
        try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let line = try old.line()
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()
        let asked = try old.addSound(1)
        try await old.copy()
        _ = try await old.backup().run(now: day.addingTimeInterval(7_200))
        let first = try await new.questionBeforeRemoving()
        #expect(first.recordings.keys.sorted() == [asked] && first.others.finished.count == 1)

        if added.contains("recording") {
            try old.addSound(2)
            try await old.copy()
        }
        if added.contains("backup") {
            _ = try await old.backup().run(now: day.addingTimeInterval(10_800))
        }
        if added == "a new copy" {
            let copy = try #require(new.drive.files().first { $0.name.hasSuffix(asked) })
            try await new.drive.client.delete(id: copy.id)
            new.drive.add(copy.name, copy.data)
        }
        let before = Set(new.drive.files().filter { $0.name.contains(line) }.map(\.id))

        let second = try await new.questionBeforeRemoving(agreedTo: first)
        #expect(second != first && second.removed == 0 && second.sentAgain.isEmpty)
        #expect(second.recordings.count == (added.contains("recording") ? 2 : 1))
        #expect((second.others != first.others) == added.contains("backup"))
        #expect(before.isSubset(of: new.drive.files().map(\.id)))
        #expect(try new.database.restoredBackup() != nil)

        try await new.backup().removeOldMacsBackup(agreedTo: second)
        #expect(!new.drive.names().contains { $0.contains(line) })
        #expect(try new.database.restoredBackup() == nil)
    }

    private func restoredMac() async throws -> (old: Mac, new: Mac, names: BackupNames) {
        let old = try Mac()
        try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let names = BackupNames(
            owner: try RecoveryKeys(from: old.keys).fingerprint,
            line: try #require(UUID(uuidString: old.line()))
        )
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()
        return (old, new, names)
    }

    @Test(arguments: [false, true])
    func aRemovalThatStopsAfterAManifestIsNeverForgotten(ofTheSource: Bool) async throws {
        let (old, new, names) = try await restoredMac()
        var agreed = OlderBackupExtras()
        if !ofTheSource {
            _ = try await old.backup().run(now: day.addingTimeInterval(7_200))
            agreed = try await new.questionBeforeRemoving()
            #expect(agreed.others.finished.count == 1)
        }
        let manifests = Set(
            new.drive.files().filter { names.backupID(ofManifest: $0.name) != nil }.map(\.id)
        )
        #expect(manifests.count == 1)
        let deleted = Counter()
        new.drive.onRequest { _, what in
            if deleted.value > 0 { return .offline }
            if manifests.contains(where: what.hasSuffix), what.hasPrefix("DELETE") {
                deleted.add(1)
            }
            return nil
        }
        await #expect(throws: (any Error).self) {
            try await new.backup().removeOldMacsBackup(agreedTo: agreed)
        }
        new.drive.onRequest { _, _ in nil }
        #expect(deleted.value == 1)
        let left = new.drive.names().filter { $0.hasPrefix(names.base) }
        #expect(
            left.contains { $0.contains("/part-") } && !left.contains { $0.hasSuffix("manifest") }
        )
        #expect(try new.backup().hasOldMacsBackup())

        if !ofTheSource {
            let again = try await new.questionBeforeRemoving()
            #expect(again == .init(others: .init(unfinished: agreed.others.finished)))
            #expect(Set(new.drive.names()).isSuperset(of: left))
            #expect(try new.backup().hasOldMacsBackup())
        }
        try await new.backup().removeOldMacsBackup(agreedTo: agreed)
        #expect(!new.drive.names().contains { $0.hasPrefix(names.base) })
        #expect(try !new.backup().hasOldMacsBackup())
    }

    @Test(arguments: [false, true])
    func anUnfinishedOlderBackupIsPartOfTheQuestion(finishes: Bool) async throws {
        let (_, new, names) = try await restoredMac()
        let id = UUID()
        new.drive.add(names.part(0, of: id), Data("part".utf8))
        let first = try await new.questionBeforeRemoving()
        #expect(first == .init(others: .init(unfinished: [id])))
        #expect(try new.backup().hasOldMacsBackup())
        var agreed = first
        if finishes {
            new.drive.add(names.manifest(id), Data("manifest".utf8))
            let before = new.drive.names()
            agreed = try await new.questionBeforeRemoving(agreedTo: first)
            #expect(agreed == .init(others: .init(finished: [id])))
            #expect(new.drive.names() == before)
        }
        try await new.backup().removeOldMacsBackup(agreedTo: agreed)
        #expect(!new.drive.names().contains { $0.hasPrefix(names.base) })
        #expect(try !new.backup().hasOldMacsBackup())
    }

    @Test func aBackupThatFinishesWhileItsPartsGoIsAskedAbout() async throws {
        let (_, new, names) = try await restoredMac()
        let id = UUID()
        let part = new.drive.add(names.part(0, of: id), Data("part".utf8))
        let first = try await new.questionBeforeRemoving()
        let hasFinished = Counter()
        new.drive.onRequest { [drive = new.drive] _, what in
            guard what.hasPrefix("DELETE"), what.hasSuffix(part), hasFinished.value == 0 else {
                return nil
            }
            hasFinished.add(1)
            drive.add(names.manifest(id), Data("manifest".utf8))
            return nil
        }
        let late = try await new.questionBeforeRemoving(agreedTo: first)
        #expect(hasFinished.value == 1)
        #expect(late.others == OtherBackups(finished: [id]) && late.hasRemovedTheRest)
        #expect(late.question.hasPrefix("Recall already removed the older backup, but then"))
        #expect(new.drive.names().contains(names.manifest(id)))
        #expect(try new.backup().hasOldMacsBackup())
        try await new.backup().removeOldMacsBackup(agreedTo: late)
        #expect(!new.drive.names().contains { $0.hasPrefix(names.base) })
        #expect(try !new.backup().hasOldMacsBackup())
    }

    @Test(arguments: [false, true])
    func aBackupTheOldMacFinishesDuringTheRemovalIsKept(hasAgreed: Bool) async throws {
        let old = try Mac()
        try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let names = BackupNames(
            owner: try RecoveryKeys(from: old.keys).fingerprint,
            line: try #require(UUID(uuidString: old.line()))
        )
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()
        var agreed = OlderBackupExtras()
        if hasAgreed {
            let known = UUID()
            new.drive.add(names.manifest(known), Data("known".utf8))
            agreed = try await new.questionBeforeRemoving()
            #expect(agreed == OlderBackupExtras(others: .init(finished: [known])))
        }
        let before = Set(new.drive.names().filter { $0.hasPrefix(names.base) })
        let newID = UUID()
        let newer = names.manifest(newID)
        let hasAdded = Counter()
        new.drive.onRequest { [drive = new.drive] _, what in
            guard what.hasPrefix("DELETE"), hasAdded.value == 0 else { return nil }
            hasAdded.add(1)
            drive.add(newer, Data("newer".utf8))
            return nil
        }
        let late = try await new.questionBeforeRemoving(agreedTo: agreed)
        let others = OtherBackups(finished: agreed.others.finished.union([newID]))
        #expect(late == OlderBackupExtras(others: others, removed: 1))
        #expect(hasAdded.value == 1)
        #expect(Set(new.drive.names()).isSuperset(of: before.union([newer])))
        #expect(try new.database.restoredBackup() != nil)
        let again = try await new.questionBeforeRemoving(agreedTo: agreed)
        #expect(again == OlderBackupExtras(others: others))
        try await new.backup().removeOldMacsBackup(agreedTo: late)
        #expect(!new.drive.names().contains { $0.hasPrefix(names.base) })
        #expect(try new.database.restoredBackup() == nil)
    }

    @Test func aRecordingTheOldMacAddsDuringTheRemovalIsAskedAbout() async throws {
        let old = try Mac()
        let file = try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let line = try old.line()
        let new = try await old.restored()
        try await new.turnOn()
        try await new.copy()
        let owner = try new.backup().owner
        let source = try #require(UUID(uuidString: line))
        let added = [file, "media/audio/2027-01-15/new.m4a.enc"]
            .map { RecordingName(owner: owner, line: source, file: $0).text }
        let hasAdded = Counter()
        new.drive.onRequest { [drive = new.drive] _, what in
            guard hasAdded.value == 1, what.hasPrefix("GET") else {
                if what.hasPrefix("DELETE") { hasAdded.add(1) }
                return nil
            }
            hasAdded.add(2)
            for name in added { drive.add(name, Data("again".utf8)) }
            return nil
        }
        let late = try await new.questionBeforeRemoving()
        #expect(late.recordings.keys.sorted() == ["media/audio/2027-01-15/new.m4a.enc"])
        #expect(late.sentAgain.keys.sorted() == [file])
        #expect(late.removed == 1 && late.others == OtherBackups())
        #expect(Set(new.drive.names()).isSuperset(of: added))
        #expect(new.drive.names().contains { $0.hasPrefix("backup/") && $0.contains(line) })
        #expect(try new.database.restoredBackup() != nil)
    }

    @Test func aDamagedRecordingNeverReplacesItsCopy() async throws {
        let mac = try Mac()
        let files = try (0..<2).map { try mac.addSound($0) }
        try await mac.turnOn()
        try mac.cutShort(files[1])
        let first = try await mac.copy()
        #expect(first.uploaded == 1 && first.count == RecordingsCount(missing: 1))
        #expect(try mac.state()?.recordingsMissing == 1)
        let copy = mac.drive.files().filter { $0.name.hasSuffix(files[0]) }
        try mac.cutShort(files[0])
        let second = try await mac.copy()
        #expect(second.uploaded == 0 && second.removed == 0 && second.count.missing == 1)
        let still = mac.drive.files().filter { $0.name.hasSuffix(files[0]) }
        #expect(!copy.isEmpty && still.map(\.id) == copy.map(\.id))
    }

    @Test func aCopyThatDriveNamesTwiceIsNeverRemoved() async throws {
        let mac = try Mac()
        for index in 0..<8 { try mac.addSound(index) }
        try await mac.turnOn()
        #expect(try await mac.copy().uploaded == 8)
        let ids = Set(mac.drive.files().map(\.id))
        mac.drive.repeatFilesOnTheNextPage()
        for _ in 0..<2 {
            #expect(try await mac.copy() == RecordingsReport())
        }
        #expect(Set(mac.drive.files().map(\.id)) == ids)

        let name = try #require(mac.drive.names().first { RecordingName($0) != nil })
        let older = mac.drive.add(name, Data("wrong".utf8), isOldest: true)
        #expect(mac.drive.files().contains { $0.id == older })
        #expect(try await mac.copy() == RecordingsReport())
        #expect(Set(mac.drive.files().map(\.id)) == ids)
    }

    @Test func aCleanupKeepsTheGoodCopyOfARecordingThatWasCutShort() async throws {
        let mac = try Mac()
        let files = try (0..<3).map { try mac.addSound($0) }
        try await mac.turnOn()
        try mac.cutShort(files[2])
        #expect(try await mac.copy().uploaded == 2)
        let copy = mac.drive.files().filter { $0.name.hasSuffix(files[0]) }
        try mac.cutShort(files[0])
        let sweep = try mac.sweep()
        #expect(sweep.lost == 2 && sweep.errors.isEmpty)
        #expect(!mac.has(files[0]) && mac.has(files[1]) && !mac.has(files[2]))
        let report = try await mac.copy()
        #expect(report.removed == 0 && report.uploaded == 0)
        #expect(report.count == RecordingsCount(missing: 1))
        let still = mac.drive.files().filter { $0.name.hasSuffix(files[0]) }
        #expect(!copy.isEmpty && still.map(\.id) == copy.map(\.id))
        #expect(try await mac.play(files[0]) == Data("sound 0".utf8))
        try mac.deleteSound(0)
        #expect(try await mac.copy().removed == 1)
        #expect(try mac.onDrive() == [files[1]])
    }

    @Test func aRestoredMacKeepsTheOnlyCopyOfARecordingThatWasCutShort() async throws {
        let old = try Mac()
        let file = try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let new = try await old.restored()
        #expect(try await new.play(file) == Data("sound 0".utf8))
        try new.cutShort(file)
        _ = try new.sweep()
        #expect(!new.has(file))
        try await new.turnOn()
        try await new.copy()
        #expect(try new.onDrive() == [file])
        #expect(try await new.play(file) == Data("sound 0".utf8))
    }

    @Test(arguments: [
        "cut before it is sent", "the other copy is not listed", "already on Drive",
        "already on Drive, removal at once",
    ])
    func aHalfFileNeverCostsTheLastWholeCopy(_ moment: String) async throws {
        let old = try Mac()
        let file = try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let whole = try #require(old.drive.files().first { $0.name.hasSuffix(file) })
        let new = try await old.restored()
        new.drive.onRequest { _, what in what.hasSuffix("/copy") ? .status(403) : nil }
        try await new.turnOn()
        new.drive.onRequest { _, _ in nil }
        #expect(try new.onDrive().isEmpty)
        _ = try await new.play(file)

        if moment.hasPrefix("already on Drive") {
            let name = whole.name.replacingOccurrences(of: try old.line(), with: try new.line())
            new.drive.add(name, whole.data.prefix(10))
            try new.cutShort(file)
        } else {
            if moment == "the other copy is not listed" {
                new.drive.hide(RecordingName.root, inTheNext: 1)
            }
            let steps = OSAllocatedUnfairLock(initialState: (hasListed: false, isCut: false))
            new.drive.onRequest { _, what in
                let cutsNow = steps.withLock { steps in
                    if what.hasSuffix("/drive/v3/files") { steps.hasListed = true }
                    guard steps.hasListed, !steps.isCut, what.hasSuffix("/about") else {
                        return false
                    }
                    steps.isCut = true
                    return true
                }
                if cutsNow { #expect(throws: Never.self) { try new.cutShort(file) } }
                return nil
            }
            _ = try? await new.copy()
            #expect(steps.withLock { $0.isCut })
            new.drive.onRequest { _, _ in nil }
            let sent = new.drive.files().filter { $0.name.hasSuffix(file) }
            #expect(sent.allSatisfy { $0.data == whole.data })
        }
        if !moment.hasSuffix("at once") {
            try await new.copy()
            let line = try new.line()
            let own = new.drive.files().filter { $0.name.hasSuffix(file) && $0.name.contains(line) }
            #expect(own.map(\.data) == [whole.data])
        }

        try await new.backup().removeOldMacsBackup()
        #expect(new.drive.files().contains { $0.name.hasSuffix(file) && $0.data == whole.data })
        try? FileManager.default.removeItem(at: new.folder.appendingPathComponent(file))
        #expect(try await new.play(file) == Data("sound 0".utf8))
    }

    @Test func aRecordingDeletedWhileItsHalfCopyIsReplacedLeavesThisMacsFolder() async throws {
        let old = try Mac()
        let file = try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let whole = try #require(old.drive.files().first { $0.name.hasSuffix(file) })
        let new = try await old.restored()
        try await new.turnOn()
        for copy in new.drive.files() where copy.name.hasSuffix(file) && copy.name != whole.name {
            try await new.drive.client.delete(id: copy.id)
        }
        let line = try new.line()
        new.drive.add(
            whole.name.replacingOccurrences(of: try old.line(), with: line),
            whole.data.prefix(10)
        )
        let deleter = RecentDeleter(
            database: new.database,
            mediaFolder: MediaFolder(dataDirectory: new.folder)
        )
        let deleted = OSAllocatedUnfairLock(initialState: 0)
        new.drive.onRequest { _, what in
            guard what.hasSuffix("/copy") else { return nil }
            deleted.withLock { $0 += 1 }
            #expect(throws: Never.self) { try deleter.delete(from: .distantPast, to: later) }
            return nil
        }
        try await new.copy()
        #expect(deleted.withLock { $0 } == 1)
        #expect(!new.drive.names().contains { $0.hasSuffix(file) && $0.contains(line) })
    }

    @Test func twoHalfCopiesAreLeftAloneAndCountAsMissing() async throws {
        let old = try Mac()
        let file = try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let whole = try #require(old.drive.files().first { $0.name.hasSuffix(file) })
        let new = try await old.restored()
        try await new.turnOn()
        let own = whole.name.replacingOccurrences(of: try old.line(), with: try new.line())
        for copy in new.drive.files() where copy.name.hasSuffix(file) {
            try await new.drive.client.delete(id: copy.id)
        }
        new.drive.add(own, whole.data.prefix(20))
        new.drive.add(whole.name, whole.data.prefix(10))
        let names = new.drive.names()
        #expect(names.count { $0.hasSuffix(file) } == 2)
        for _ in 0..<2 {
            let report = try await new.copy()
            #expect(report.uploaded == 0 && report.count.missing == 1)
            #expect(new.drive.names() == names)
        }
        try await new.backup().removeOldMacsBackup()
        let left = new.drive.files().filter { $0.name.hasSuffix(file) }
        #expect(left.map(\.name) == [own] && left.first?.data == whole.data.prefix(20))
    }

    @Test func aNewerHalfCopyDoesNotHideAnotherMacsWholeOne() throws {
        let recording = SavedRecording(file: "a.enc", bytes: 100, startedAt: day, endedAt: day)
        let lines = (0..<3).map { _ in UUID() }
        func copy(_ line: UUID, _ size: Int64, made: String) -> DriveFile {
            let name = RecordingName(owner: "owner", line: line, file: recording.file).text
            return DriveFile(id: made, name: name, size: size, createdTime: made)
        }
        let whole = copy(lines[0], 100, made: "2026-12-01T00:00:00Z")
        let half = copy(lines[1], 10, made: "2026-12-02T00:00:00Z")
        let own = copy(lines[2], 10, made: "2026-12-03T00:00:00Z")
        let all = StoredRecordings([whole, half, own], owner: "owner")
        #expect(all.wholeCopy(of: recording, in: lines[2]) == nil)
        #expect(all.copyToTake(of: recording, for: lines[2]) == whole)
        #expect(all.copyToTake(of: recording, for: lines[2], from: lines[1]) == nil)
        let without = StoredRecordings([half], owner: "owner")
        #expect(without.copyToTake(of: recording, for: lines[2]) == half)
    }

    @Test func aBackupAfterARestoreGoesOnAndCanBeRestoredAgain() async throws {
        let began = Date() - 1
        let old = try Mac()
        try HistoryStart.mark(old.database.fileURL, at: began - 30 * 86_400)
        let files = try [old.addSound(0), old.addSound(1), old.addVideo()]
        try await old.turnOn()
        try await old.copy()
        let new = try await old.restored()
        #expect(try #require(HistoryStart(of: new.database.fileURL)).date > began)
        let line = try new.line()
        try await new.turnOn()
        #expect(try await new.copy().count == RecordingsCount())
        let uploads = new.drive.requests.count { $0.contains("/session/") }
        #expect(try await new.copy().uploaded == 0)
        #expect(new.drive.requests.count { $0.contains("/session/") } == uploads)

        let again = try #require(
            try RecallDatabase.openExisting(in: new.folder, keyStore: new.keys)
        )
        #expect(try again.backupLine().id.uuidString == line)
        _ = try await new.backup().run(now: later.addingTimeInterval(86_400))
        #expect(try new.line() == line && new.onDrive() == Set(files))

        try await new.backup().removeOldMacsBackup()
        let third = try await new.restored()
        #expect(try third.database.mediaFilePaths() == Set(files))
        #expect(try await third.play(files[0]) == Data("sound 0".utf8))
        #expect(try await third.play(files[2]) == Data("video".utf8))
    }

    @Test func theNewestOfTwoCopiesIsPlayedAndTheOtherGoes() async throws {
        let mac = try Mac()
        let file = try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        let name = try #require(mac.drive.names().first { $0.hasSuffix(file) })
        mac.drive.add(name, Data("wrong".utf8), isOldest: true)
        let new = try await mac.restored()
        #expect(try await new.play(file) == Data("sound 0".utf8))
        #expect(mac.drive.names().count { $0 == name } == 2)
        #expect(try await mac.copy() == RecordingsReport())
        #expect(mac.drive.names().count { $0 == name } == 1)
        #expect(mac.drive.files().first { $0.name == name }?.data != Data("wrong".utf8))
    }

    @Test func aRefusedCopyIsSentAgainInstead() async throws {
        let old = try Mac()
        let files = try (0..<3).map { try old.addSound($0) }
        try await old.turnOn()
        try await old.copy()
        let new = try await old.restored()
        try await new.turnOn()
        new.drive.onRequest { _, what in what.hasSuffix("/copy") ? .status(403) : nil }
        let report = try await new.copy()
        #expect(report.uploaded == 3 && report.problem == nil)
        #expect(try new.onDrive() == Set(files))
        #expect(files.allSatisfy { !new.has($0) })
        #expect(!new.has(BackupSpace.recordingCopies))
    }

    @Test func aDownloadCutShortBeforeItIsSentAgainStaysHere() async throws {
        let old = try Mac()
        let file = try old.addSound(0)
        try await old.turnOn()
        try await old.copy()
        let whole = try #require(old.drive.files().first { $0.name.hasSuffix(file) })
        let new = try await old.restored()
        try await new.turnOn()
        let folder = new.folder.appendingPathComponent(BackupSpace.recordingCopies)
        let uploads = Counter()
        new.drive.onRequest { _, what in
            if what.hasSuffix("/copy") { return .status(403) }
            guard what.hasPrefix("PUT"), uploads.next() == 1 else { return nil }
            #expect(throws: Never.self) {
                let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                #expect(copies.count == 1)
                for copy in copies {
                    let handle = try FileHandle(
                        forWritingTo: folder.appendingPathComponent(copy)
                    )
                    defer { try? handle.close() }
                    try handle.truncate(atOffset: 10)
                }
            }
            return .status(500)
        }
        _ = try? await new.copy()
        let left = new.drive.files().filter { $0.name.hasSuffix(file) }
        #expect(left.map(\.name) == [whole.name] && left.first?.data == whole.data)
        #expect(uploads.next() == 2)

        new.drive.onRequest { _, _ in nil }
        try await new.copy()
        #expect(try new.onDrive() == [file])
    }

    @Test func oneRefusedRecordingDoesNotHoldUpTheOthers() async throws {
        let mac = try Mac()
        for index in 0..<6 { try mac.addSound(index) }
        try await mac.turnOn()
        let uploads = Counter()
        mac.drive.onRequest { _, what in
            what.hasPrefix("PUT") && uploads.next() == 1 ? .status(413) : nil
        }
        let report = try await mac.copy()
        #expect(report.uploaded == 5 && report.count.waiting == 1)
        #expect(report.problem == "Google Drive answered with HTTP 413.")
        #expect(try mac.state()?.completeThrough(now: later) == nil)
    }

    @Test func aFaultAtAnyRequestLosesAndDoublesNothing() async throws {
        let mac = try Mac()
        var files = try (0..<3).map { try mac.addSound($0) }
        try await mac.turnOn()
        try await mac.copy()
        for fault in 0..<12 {
            let index = 3 + fault
            files.append(try mac.addSound(index))
            try mac.deleteSound(fault)
            let gone = files.removeFirst()
            mac.drive.onRequest { number, _ in number == fault ? .lostAnswer : nil }
            _ = try await mac.copy()
            mac.drive.onRequest { _, _ in nil }
            #expect(try await mac.copy().count == RecordingsCount(), "\(fault)")
            #expect(try mac.onDrive() == Set(files), "\(fault)")
            #expect(!mac.drive.names().contains { $0.hasSuffix(gone) }, "\(fault)")
            #expect(Set(mac.drive.names()).count == mac.drive.names().count, "\(fault)")
        }
    }

    @Test func anAccountThatChangesDuringARunIsNeverTouched() async throws {
        let mac = try Mac()
        for index in 0..<3 { try mac.addSound(index) }
        try await mac.turnOn()
        mac.drive.add("theirs", Data("theirs".utf8), in: "second")
        for change in 1..<8 {
            try mac.addSound(2 + change)
            let drive = mac.drive
            drive.onRequest { number, _ in
                if number == change { drive.signIn(as: "second") }
                return nil
            }
            _ = try? await mac.copy()
            drive.onRequest { _, _ in nil }
            #expect(drive.names(in: "second") == ["theirs"], "\(change)")
            drive.signIn(as: "first")
        }
        #expect(try await mac.copy().count == RecordingsCount())
        #expect(try mac.onDrive() == mac.database.mediaFilePaths())
    }

    @Test func aClockThatWasAheadCountsAsNoBackup() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day.addingTimeInterval(86_400 * 900))
        try await mac.copy()
        let state = try #require(try mac.state())
        #expect(state.completeThrough(now: later) == nil)
        #expect(state.isStale(now: later))
        #expect(try mac.backup().isDue(now: later))
    }

    @Test func aRecordingMadeWhileTheClockWasAheadIsSentToo() async throws {
        let mac = try Mac()
        let ahead = try mac.addSound(24 * 60)
        let running = try mac.addSound(61)
        try await mac.turnOn()
        #expect(try await mac.copy().uploaded == 1)
        #expect(try mac.onDrive() == [ahead])
        #expect(try mac.database.mediaFilePaths() == [ahead, running])
    }

    @Test func aRecordingThatWasOpenWhenTheClockJumpedIsSentToo() async throws {
        let mac = try Mac()
        let open = try mac.addSound(0, lasting: 30 * 86_400)
        try await mac.turnOn()
        #expect(try await mac.copy().uploaded == 1)
        #expect(try mac.onDrive() == [open])
    }

    @Test func turningOffFindsItsRecordingsAfterOneFailedRead() async throws {
        let mac = try Mac()
        try mac.addSound(0)
        try await mac.turnOn()
        try await mac.copy()
        try FullBackupState.change(in: mac.folder) { $0?.isTurningOff = true }
        #expect(try mac.state()?.recordingsLine == nil)
        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.names().isEmpty)
    }

    @Test func aFileThatWasRewrittenIsSentWithItsNewSize() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-rewritten-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 1, count: 5_000).write(to: file)
        #expect(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == 5_000)
        try Data(repeating: 2, count: 300).write(to: file)
        let sent = try await FakeGoogleDrive().client.upload(file, name: "rewritten")
        #expect(sent.size == 300)
    }

    @Test func aNameWithQuotesIsFound() async throws {
        let drive = FakeGoogleDrive()
        for name in ["it's", "back\\slash", "other"] { drive.add(name, Data(name.utf8)) }
        #expect(try await drive.client.list(named: "it's").map(\.name) == ["it's"])
        #expect(try await drive.client.list(named: "back\\slash").map(\.name) == ["back\\slash"])
        #expect(try await drive.client.list(named: "none").isEmpty)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func add(_ number: Int) { lock.withLock { count += number } }

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

@Suite struct LeavingTheCopyTests {
    private func macWithARecordingOnlyOnDrive() async throws -> (Mac, String) {
        let mac = try Mac()
        let file = try mac.addSound(0)
        for index in 1..<20 { try mac.addSound(index) }
        try await mac.turnOn()
        try await mac.copy()
        try FileManager.default.removeItem(at: mac.folder.appendingPathComponent(file))
        #expect(!mac.has(file))
        return (mac, file)
    }

    private func leaveWhileABackupRuns(on mac: Mac) async throws {
        var backup = try mac.backup()
        backup.busyTries = 1
        let running = try BackupStaging(in: mac.folder)
        await #expect(throws: HistoryBackupError.anotherIsRunning) {
            try await backup.turnOffWithoutRemoving()
        }
        running.finish()
    }

    private func restart(_ mac: Mac) throws {
        FullBackupState.forgetUnsavedChoice(of: try #require(try mac.state()).id)
    }

    private func delete(on mac: Mac) throws -> DeletionReport {
        var beforeScrub: DeletionReport?
        let report = try RecentDeleter(
            database: mac.database,
            mediaFolder: MediaFolder(dataDirectory: mac.folder)
        ).delete(
            from: .distantPast,
            to: day.addingTimeInterval(90),
            onlyScrubLeft: { beforeScrub = $0 }
        )
        #expect(beforeScrub?.backupStays == report.backupStays)
        #expect(beforeScrub?.isComplete == report.isComplete)
        return report
    }

    private func lines(for state: FullBackupState) -> [String] {
        FullBackupStatus(state, isRunning: false, needsSignIn: false, now: later).lines(now: later)
    }

    @Test(arguments: [false, true], [false, true])
    func theNextTryLeavesItToo(afterARestart: Bool, damaged: Bool) async throws {
        let (mac, file) = try await macWithARecordingOnlyOnDrive()
        let names = mac.drive.names()
        mac.database.database.hasDamagedBackupTables = damaged

        try await leaveWhileABackupRuns(on: mac)
        if afterARestart { try restart(mac) }

        #expect(try mac.state()?.leavesCopy == true)
        let status = FullBackupStatus(
            try mac.state(),
            FullBackupFacts(mac.database, try mac.state(), in: mac.folder),
            isRunning: false,
            needsSignIn: true,
            now: later
        )
        #expect(status.isLeavingCopy && !status.hasDamagedRecords && !status.offersSignIn)
        #expect(status.lines(now: later).joined().contains("removes nothing more"))
        #expect(!status.lines(now: later).joined().contains("still removing"))

        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.names() == names)
        #expect(names.contains { $0.hasSuffix(file) })
        #expect(try mac.state() == nil && BackupLeft.isKnown(in: mac.folder))
    }

    @Test func aRunningRemovalStopsWhenTheCopyShouldStay() async throws {
        let (mac, _) = try await macWithARecordingOnlyOnDrive()
        let folder = mac.folder
        let all = mac.drive.names().count
        mac.drive.onRequest { _, what in
            if what.hasPrefix("DELETE") {
                try? FullBackupState.change(in: folder) { $0?.isLeavingCopy = true }
            }
            return nil
        }
        await #expect(throws: FullBackupError.turningOff) {
            _ = try await mac.backup().turnOff(evenIfOnlyOnDrive: true)
        }
        mac.drive.onRequest { _, _ in nil }
        let names = mac.drive.names()
        #expect(names.count < all && names.count > all / 2)
        #expect(try mac.state()?.problem == nil)

        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.names() == names)
        #expect(try mac.state() == nil && BackupLeft.isKnown(in: folder))
    }

    @Test func aChoiceThatCannotBeSavedHoldsUntilRecallQuits() async throws {
        let (mac, _) = try await macWithARecordingOnlyOnDrive()
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) {
            _ = try await mac.backup().turnOff(evenIfOnlyOnDrive: true)
        }
        mac.drive.onRequest { _, _ in nil }
        let names = mac.drive.names()
        let access = FileManager.default
        try access.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mac.folder.path)
        defer {
            try? access.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mac.folder.path)
        }
        var failure: (any Error)?
        do { try await mac.backup().turnOffWithoutRemoving() } catch { failure = error }
        let error = try #require(failure)
        let state = try #require(try mac.state())
        #expect(state.isLeavingCopy == nil && state.leavesCopy)
        guard case .failed(_, let text) = TurnOffAnswer(error, isTurningOff: true, leaving: state)
        else {
            Issue.record("The person must hear that the choice wasn't saved")
            return
        }
        #expect(text.contains("removes nothing more") && text.contains("couldn’t save your choice"))
        let settings = lines(for: state)
        #expect(settings.contains(FullBackupStatus.choiceIsNotSaved))
        #expect(settings.contains(FullBackupStatus.deletingTheCopyYourself))
        await #expect(throws: (any Error).self) { _ = try await mac.backup().turnOff() }
        #expect(mac.drive.names() == names)

        try access.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mac.folder.path)
        #expect(!BackupLeft.isKnown(in: mac.folder))
        let report = try delete(on: mac)
        #expect(report.backupStays == BackupLeft.deleteNote && !report.isClean)
        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.names() == names)
        #expect(try mac.state() == nil)
    }

    @Test func aDeleteWhileTheCopyIsLeftSaysThatItStays() async throws {
        let (mac, _) = try await macWithARecordingOnlyOnDrive()
        try await leaveWhileABackupRuns(on: mac)
        let settings = lines(for: try #require(try mac.state()))
        #expect(!settings.contains(FullBackupStatus.choiceIsNotSaved))
        #expect(settings.contains(FullBackupStatus.deletingTheCopyYourself))
        let report = try delete(on: mac)
        #expect(report.records.audioSegments.count == 2)
        #expect(report.backupStays == BackupLeft.deleteNote)
        #expect(!report.records.backupRemovalPending)
    }

    @Test func aDeleteOnARestoredMacNamesBothCopies() async throws {
        let (old, _) = try await macWithARecordingOnlyOnDrive()
        let mac = try await old.restored()
        try await mac.turnOn()
        try await leaveWhileABackupRuns(on: mac)
        let leaving = try delete(on: mac)
        #expect(leaving.backupStays == BackupLeft.sourceNote + " " + BackupLeft.deleteNote)

        #expect(try await mac.backup().turnOff() == 0)
        #expect(try delete(on: mac).backupStays == BackupLeft.deleteNote)
    }

    @Test func aChosenRemovalStillFinishesByItselfAlsoAfterAnEarlierCopyWasLeft() async throws {
        let (mac, _) = try await macWithARecordingOnlyOnDrive()
        try await leaveWhileABackupRuns(on: mac)
        #expect(try await mac.backup().turnOff() == 0)
        let left = Set(mac.drive.names())

        try await mac.backup().turnOn(code: mac.code, now: later)
        _ = try await mac.backup().run(now: later.addingTimeInterval(60))
        try await mac.copy()
        #expect(try mac.state()?.leavesCopy == false)
        #expect(mac.drive.names().count > left.count)
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) {
            _ = try await mac.backup().turnOff(evenIfOnlyOnDrive: true)
        }
        mac.drive.onRequest { _, _ in nil }
        let saved = try Data(
            contentsOf: mac.folder.appendingPathComponent(FullBackupState.fileName)
        )
        #expect(!String(decoding: saved, as: UTF8.self).contains("isLeavingCopy"))
        #expect(try mac.state()?.isTurningOff == true)

        _ = try await mac.backup().turnOff()
        #expect(Set(mac.drive.names()) == left)
        #expect(try mac.state() == nil)
    }
}
