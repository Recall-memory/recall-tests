import Foundation
import RecallCore
import Testing

@testable import RecallDrive
@testable import RecallKit
@testable import RecallStorage

private let day = Date(timeIntervalSince1970: 1_800_000_000)
private let tables = ["backup_line", "backup_started", "backup_deletions"]

private final class TestKeys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private let store = InMemoryKeyStore()

    func readKey(named name: KeyName) throws -> Data? {
        try lock.withLock { try store.readKey(named: name) }
    }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        try lock.withLock { try store.addKey(key, named: name) }
    }
}

private struct LockedKeys: KeyStore {
    func readKey(named name: KeyName) throws -> Data? { throw CocoaError(.userCancelled) }
    func addKey(_ key: Data, named name: KeyName) throws -> Bool { false }
}

private final class BackedUpMac: @unchecked Sendable {
    let folder: URL
    let keys = TestKeys()
    let database: RecallDatabase
    let drive = FakeGoogleDrive()
    let code = RecoveryCode()

    init(moments: Int = 30) throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-full-backup-\(UUID().uuidString)", isDirectory: true)
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        _ = try EncryptedFileStore.open(in: folder, keyStore: keys)
        for index in 0..<moments { try add(index) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func add(_ index: Int, to other: RecallDatabase? = nil) throws {
        try (other ?? database).moments.insert(
            Moment(
                timestamp: day.addingTimeInterval(Double(index)),
                appName: "Notes",
                bundleID: "com.example.notes",
                windowTitle: "Window \(index)",
                text: "Harbor note \(index)",
                source: .accessibility
            )
        )
    }

    func backup(of other: RecallDatabase? = nil) throws -> FullBackup {
        let drive = drive
        var backup = FullBackup(
            database: other ?? database,
            dataDirectory: folder,
            keys: try RecoveryKeys(from: keys),
            connect: { drive.client }
        )
        backup.sleep = { _ in }
        return backup
    }

    func startOver() throws -> RecallDatabase {
        for suffix in ["", "-wal", "-shm"] {
            let file = folder.appendingPathComponent(RecallDatabase.fileName + suffix)
            try? FileManager.default.removeItem(at: file)
        }
        return try RecallDatabase.open(in: folder, keyStore: keys)
    }

    func state() throws -> FullBackupState? { try FullBackupState.load(in: folder) }

    func tableCount() throws -> Int {
        try tables.count { try Schema.hasTable($0, in: database.database) }
    }

    func restore(into folder: URL, keys: TestKeys) -> FullRestore {
        let drive = drive
        var restore = FullRestore(
            dataDirectory: folder,
            keyStore: keys,
            connect: { drive.client }
        )
        restore.sleep = { _ in }
        return restore
    }

    func restoredTitles() async throws -> Set<String> {
        let new = folder.appendingPathComponent("new-\(UUID().uuidString)", isDirectory: true)
        let newKeys = TestKeys()
        _ = try await restore(into: new, keys: newKeys).run(code: code)
        #expect(!GoogleDriveSwitch.isOn(in: new))
        let database = try #require(
            try RecallDatabase.openExisting(in: new, keyStore: newKeys)
        )
        return try titles(in: database)
    }

    func titles(in database: RecallDatabase? = nil) throws -> Set<String> {
        Set(
            try (database ?? self.database).moments.search("harbor", limit: 500)
                .map(\.moment.windowTitle)
        )
    }
}

@Suite struct FullBackupTests {
    @Test func aRestoredHistoryForgetsTheDateOfTheOneBefore() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        let dates = new.appendingPathComponent(CleanupDates.fileName)
        let later = day.addingTimeInterval(60 * 24 * 60 * 60)
        try Data(#"{"version":1,"expected":"\#(later.ISO8601Format())"}"#.utf8).write(to: dates)
        let keys = TestKeys()

        _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)

        #expect(!FileManager.default.fileExists(atPath: dates.path))
        let database = try #require(try RecallDatabase.openExisting(in: new, keyStore: keys))
        let job = RetentionJob(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: new),
            policy: RetentionPolicy(videoDays: 14, audioDays: 30)
        )
        var source = try #require(RestoredBackup.load(in: new))
        source.restoredAt = .distantPast
        try source.save(in: new)
        let jump = try job.dateJump(by: CleanupDates(dataDirectory: new), now: later)
        #expect(jump?.asks == true && jump?.isRestored == false)
        source.restoredAt = later
        try source.save(in: new)
        let after = try job.dateJump(by: CleanupDates(dataDirectory: new), now: later)
        #expect(after?.isRestored == true)
    }

    @Test func nothingIsSentUntilABackupRuns() async throws {
        let mac = try BackedUpMac()
        #expect(try !mac.backup().isDue(now: day))
        await #expect(throws: FullBackupError.off) { _ = try await mac.backup().run(now: day) }
        try await mac.backup().sendDeletions()
        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.requests.isEmpty)
        #expect(try mac.state() == nil)

        try await mac.backup().turnOn(code: mac.code, now: day)

        #expect(mac.drive.files().isEmpty)
        #expect(try mac.tableCount() == 0)
        #expect(DatabaseUpgrade.backups(in: mac.folder).isEmpty)
        #expect(try mac.backup().isDue(now: day))
        await #expect(throws: FullBackupError.alreadyOn) {
            try await mac.backup().turnOn(code: RecoveryCode(), now: day)
        }
    }

    @Test func theHistoryComesBackWithOnlyDriveAndTheCode() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try mac.state()?.lastFinishedAt == day)
        #expect(DatabaseUpgrade.backups(in: mac.folder).count == 1)
        #expect(try await mac.restoredTitles() == mac.titles())

        let away = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        #expect(away.backupRemovalPending)
        #expect(try mac.backup().isDue(now: day))
        try await mac.backup().sendDeletions()
        let left = try mac.titles()
        #expect(left.count == 25)
        #expect(try await mac.restoredTitles() == left)
    }

    @Test func aDeletedPageThatBeganBeforeThePeriodStaysGoneAfterADriveRestore() async throws {
        let mac = try BackedUpMac()
        let page = Moment(
            timestamp: day.addingTimeInterval(1_000),
            appName: "Notes",
            bundleID: "com.example.notes",
            windowTitle: "Long page",
            text: "Harbor page left open",
            source: .accessibility,
            updatedAt: day.addingTimeInterval(1_100)
        )
        try mac.database.moments.insert(page)
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try await mac.restoredTitles().contains("Long page"))
        var longer = page
        longer.updatedAt = day.addingTimeInterval(2_000)
        #expect(try mac.database.moments.update(longer, replacing: page))

        _ = try mac.database.deleteRecords(
            from: day.addingTimeInterval(1_900),
            to: .distantFuture
        )
        try await mac.backup().sendDeletions()

        let left = try mac.titles()
        #expect(left.count == 30 && !left.contains("Long page"))
        #expect(try await mac.restoredTitles() == left)
    }

    @Test func nothingReadableReachesDrive() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        _ = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        try await mac.backup().sendDeletions()
        let keys = try RecoveryKeys(from: mac.keys)
        let secrets =
            [keys.database, keys.media, mac.code.secret]
            + ["Harbor", "Window", "com.example.notes", mac.code.text].map { Data($0.utf8) }
        for file in mac.drive.files() {
            for secret in secrets {
                #expect(file.data.range(of: secret) == nil)
                #expect(Data(file.name.utf8).range(of: secret) == nil)
            }
        }
        let saved = try Data(
            contentsOf: mac.folder.appendingPathComponent(FullBackupState.fileName)
        )
        for secret in secrets { #expect(saved.range(of: secret) == nil) }
    }

    @Test(arguments: ["error", "offline", "lost answer"])
    func anyRequestCanFailOnce(kind: String) async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        var number = 0
        while true {
            try mac.add(100 + number)
            let failing = number
            let hit = Flag()
            mac.drive.onRequest { asked, _ in
                guard asked == failing else { return nil }
                hit.set()
                return switch kind {
                case "error": .status(503)
                case "offline": .offline
                default: .lostAnswer
                }
            }
            let now = day.addingTimeInterval(Double(number + 1))
            _ = try await mac.backup().run(now: now)
            mac.drive.onRequest { _, _ in nil }
            let names = mac.drive.names()
            #expect(Set(names).count == names.count, "\(kind) \(failing)")
            #expect(names.count { $0.hasSuffix("/manifest") } == 1)
            guard hit.isSet || number == 0 else { break }
            number += 1
            try #require(number < 100)
        }
        #expect(number > 8)
        #expect(try await mac.restoredTitles() == mac.titles())
    }

    @Test func theNewestOfTwoFilesWithOneNameCounts() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let good = mac.drive.files()
        for file in good {
            try await mac.drive.client.delete(id: file.id)
            mac.drive.add(file.name, Data(repeating: 7, count: file.data.count))
            mac.drive.add(file.name, file.data)
        }
        #expect(try await mac.restoredTitles() == mac.titles())
        _ = try await mac.backup().run(now: day.addingTimeInterval(60))
        #expect(mac.drive.names().count { $0.hasSuffix("/manifest") } == 1)
        #expect(
            Set(mac.drive.names()).isDisjoint(
                with: good.map(\.name).filter {
                    $0.contains("/history/")
                }
            )
        )
    }

    @Test func anotherGoogleAccountIsNeverTouched() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let names = mac.drive.names()
        for name in names { mac.drive.add(name, Data("theirs".utf8), in: "second") }
        _ = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))

        mac.drive.signIn(as: "second")
        await #expect(throws: FullBackupError.otherAccount) {
            _ = try await mac.backup().run(now: day)
        }
        await #expect(throws: FullBackupError.otherAccount) {
            try await mac.backup().sendDeletions()
        }
        await #expect(throws: FullBackupError.otherAccount) {
            _ = try await mac.backup().turnOff()
        }
        #expect(mac.drive.files(in: "second").allSatisfy { $0.data == Data("theirs".utf8) })
        #expect(mac.drive.names(in: "second") == names)
        #expect(try mac.database.hasDeletionsWaitingForBackup())

        mac.drive.signIn(as: "first")
        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.files().isEmpty)
    }

    @Test func switchingAccountsDuringAnUploadStopsIt() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        var number = 1
        while true {
            let drive = mac.drive
            let switching = number
            drive.signIn(as: "first")
            drive.onRequest { asked, _ in
                if asked == switching { drive.signIn(as: "second") }
                return nil
            }
            do {
                _ = try await mac.backup().run(now: day.addingTimeInterval(Double(number)))
                if drive.signedIn == "first" { break }
            } catch {
                #expect(drive.signedIn == "second")
            }
            #expect(drive.files(in: "second").isEmpty)
            number += 1
            try #require(number < 100)
        }
        #expect(number > 5)
        mac.drive.onRequest { _, _ in nil }
        #expect(try await mac.restoredTitles() == mac.titles())
    }

    @Test func aDriveWithoutRoomIsNotFilled() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        mac.drive.limit(to: 1_000)
        await #expect(throws: FullBackupError.self) { _ = try await mac.backup().run(now: day) }
        #expect(mac.drive.files().isEmpty)
        #expect(try mac.tableCount() == 0)
        #expect(try mac.state()?.driveIsNearlyFull == true)
        #expect(try mac.state()?.problem != nil)

        mac.drive.limit(to: 100_000_000)
        _ = try await mac.backup().run(now: day)
        #expect(try mac.state()?.driveIsNearlyFull == false)
        #expect(try mac.state()?.problem == nil)
        let used = Int64(mac.drive.files().reduce(0) { $0 + $1.data.count })
        mac.drive.limit(to: used + (try mac.backup().databaseBytes()) * 3 / 2)
        _ = try await mac.backup().run(now: day.addingTimeInterval(60))
        #expect(try mac.state()?.driveIsNearlyFull == true)
    }

    @Test func theLastSpaceCheckIsRetriedAndNeverGuessed() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let folder = mac.folder
        func run(_ minute: Double, failing faults: Int) async throws -> Bool? {
            let now = day.addingTimeInterval(minute * 60)
            let count = Counter()
            mac.drive.onRequest { _, what in
                guard what.hasSuffix("/about"),
                    (try? FullBackupState.load(in: folder))?.lastFinishedAt == now
                else { return nil }
                return count.next() <= faults ? .status(503) : nil
            }
            _ = try await mac.backup().run(now: now)
            #expect(count.next() > 1)
            return try mac.state()?.driveIsNearlyFull
        }
        let used = Int64(mac.drive.files().reduce(0) { $0 + $1.data.count })
        mac.drive.limit(to: used + (try mac.backup().databaseBytes()) * 3 / 2)
        #expect(try await run(1, failing: 4) == true)
        mac.drive.limit(to: 100_000_000)
        #expect(try await run(2, failing: 5) == true)
        #expect(try await run(3, failing: 1) == false)
        mac.drive.limit(to: used + (try mac.backup().databaseBytes()) * 3 / 2)
        #expect(try await run(4, failing: 0) == true)
        mac.drive.limit(to: nil)
        #expect(try await run(5, failing: 0) == false)
    }

    @Test func theLastSpaceCheckDoesNotWaitForALostConnectionAgain() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let isLost = Flag()
        let checks = Counter()
        mac.drive.onRequest { _, what in
            if what.hasPrefix("DELETE") { isLost.set() }
            guard isLost.isSet else { return nil }
            if what.hasSuffix("/about") { _ = checks.next() }
            return .offline
        }
        let waits = Counter()
        var backup = try mac.backup()
        backup.sleep = { _ in _ = waits.next() }
        let later = day.addingTimeInterval(60)
        #expect(try await !backup.run(now: later).leftovers.isEmpty)
        #expect(try mac.state()?.lastFinishedAt == later)
        #expect(checks.next() == 2)
        #expect(waits.next() == DriveBackupStore.waits.count + 1)
    }

    @Test(.timeLimit(.minutes(1))) func leavingTheBackupBehindNeverTouchesANewerOne() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let backup = try mac.backup()
        let running = try BackupStaging(in: mac.folder)
        let leaving = Task { try await backup.turnOffWithoutRemoving() }
        while try mac.state()?.isTurningOff != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        let locked = try RecoveryKeys(from: mac.keys).locked(with: mac.code)
        let newer = FullBackupState(account: "account-first", lockedKeys: locked, turnedOnAt: day)
        try FullBackupState.change(in: mac.folder) { $0 = newer }
        running.finish()
        await #expect(throws: FullBackupError.off) { try await leaving.value }
        #expect(try mac.tableCount() == 3)
        #expect(try mac.state() == newer)
    }

    @Test func someoneWhoIsWaitingGetsAnAnswerAtOnce() async throws {
        let mac = try BackedUpMac()
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) {
            try await mac.backup().turnOn(code: mac.code, now: day)
        }
        #expect(mac.drive.requests.count == 1)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        await #expect(throws: URLError.self) {
            _ = try await mac.restore(into: new, keys: TestKeys()).run(code: mac.code)
        }
        #expect(mac.drive.requests.count == 2)
        mac.drive.onRequest { _, _ in nil }
        try await mac.backup().turnOn(code: mac.code, now: day)
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) { _ = try await mac.backup().turnOff() }
        #expect(mac.drive.requests.count == 4)
    }

    @Test func aDriveThatFillsUpKeepsTheLastBackup() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let titles = try mac.titles()
        try mac.add(200)
        let drive = mac.drive
        drive.onRequest { _, what in
            if what.hasPrefix("POST") { drive.limit(to: 1_000) }
            return nil
        }
        await #expect(throws: DriveError.driveFull) { _ = try await mac.backup().run(now: day) }
        drive.onRequest { _, _ in nil }
        #expect(try mac.state()?.driveIsNearlyFull == true)
        #expect(try await mac.restoredTitles() == titles)
    }

    @Test func turningOffRemovesOnlyTheFullBackup() async throws {
        let mac = try BackedUpMac()
        mac.drive.add("video/2027/01/15/a.mp4.enc", Data("recording".utf8))
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)

        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) { _ = try await mac.backup().turnOff() }
        #expect(try mac.state()?.isTurningOff == true)
        #expect(try mac.tableCount() == 3)
        #expect(try !mac.backup().isDue(now: .distantFuture))
        await #expect(throws: FullBackupError.turningOff) {
            _ = try await mac.backup().run(now: day)
        }
        await #expect(throws: FullBackupError.turningOff) {
            mac.drive.onRequest { _, _ in nil }
            try await mac.backup().turnOn(code: mac.code, now: day)
        }

        #expect(try await mac.backup().turnOff() == 0)
        #expect(mac.drive.names() == ["video/2027/01/15/a.mp4.enc"])
        #expect(try mac.state() == nil)
        #expect(try mac.tableCount() == 0)
    }

    @Test(.timeLimit(.minutes(1))) func turningOffStopsAnUploadThatIsRunning() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        mac.drive.hangUploads(true)
        let backup = try mac.backup()
        let running = Task { try await backup.run(now: day) }
        while !mac.drive.requests.contains(where: { $0.hasSuffix(" HANG") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try mac.tableCount() == 3)
        let started = ContinuousClock.now
        #expect(try await mac.backup().turnOff() == 0)
        #expect(ContinuousClock.now - started < .seconds(20))
        await #expect(throws: FullBackupError.turningOff) { _ = try await running.value }
        #expect(!mac.drive.requests.contains { $0.contains(" PUT ") })
        #expect(mac.drive.files().isEmpty)
        #expect(try mac.tableCount() == 0)
        #expect(try mac.state() == nil)
    }

    @Test func aBackupFromBeforeItWasTurnedOffAndOnStops() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: RecoveryCode(), now: day)
        let backup = try mac.backup()
        let folder = mac.folder
        let locked = try RecoveryKeys(from: mac.keys).locked(with: mac.code)
        let newer = FullBackupState(account: "account-first", lockedKeys: locked, turnedOnAt: day)
        mac.drive.onRequest { _, what in
            if what == "GET /drive/v3/files" {
                try? FullBackupState.change(in: folder) { $0 = newer }
            }
            return nil
        }
        await #expect(throws: FullBackupError.off) { _ = try await backup.run(now: day) }
        #expect(mac.drive.files().isEmpty)
        #expect(try mac.state() == newer)

        mac.drive.onRequest { _, _ in nil }
        _ = try await mac.backup().run(now: day)
        #expect(try await mac.restoredTitles() == mac.titles())
    }

    @Test func anUnfinishedUploadDoesNotBlockTheNextBackup() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let puts = Counter()
        mac.drive.onRequest { _, what in
            what.hasPrefix("PUT") && puts.next() > 1 ? .offline : nil
        }
        await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: day) }
        mac.drive.onRequest { _, _ in nil }
        #expect(mac.drive.names().count { $0.contains("/part-") } == 2)

        let used = Int64(mac.drive.files().reduce(0) { $0 + $1.data.count })
        mac.drive.limit(to: used + (try mac.backup().databaseBytes()) / 2)
        _ = try await mac.backup().run(now: day.addingTimeInterval(60))
        #expect(mac.drive.names().count { $0.contains("/part-") } == 1)
        #expect(try mac.state()?.lastFinishedAt == day.addingTimeInterval(60))
    }

    @Test func aDriveThatFillsUpIsEmptiedAgain() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let before = mac.drive.names()
        let puts = Counter()
        let drive = mac.drive
        drive.onRequest { _, what in
            if what.hasPrefix("PUT"), puts.next() == 2 { drive.limit(to: 1_000) }
            return nil
        }
        await #expect(throws: DriveError.driveFull) { _ = try await mac.backup().run(now: day) }
        #expect(drive.names() == before)
    }

    @Test func aSavedProblemHoldsNoAddress() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        let address = "https://www.googleapis.com/upload?upload_id=secret"
        let error = URLError(
            .timedOut,
            userInfo: [NSURLErrorFailingURLStringErrorKey: address]
        )
        mac.drive.onRequest { _, what in what.hasPrefix("PUT") ? .error(error) : nil }
        await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: day) }
        #expect(try mac.state()?.problem == "Recall could not reach Google Drive.")
        let saved = try Data(
            contentsOf: mac.folder.appendingPathComponent(FullBackupState.fileName)
        )
        #expect(saved.range(of: Data("upload_id".utf8)) == nil)
        let path = CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/private/secret"])
        #expect(!FullBackup.plainText(path).contains("secret"))
        for error in [
            DriveError.uploadMismatch(name: "secret"), .downloadMismatch(name: "secret"),
            .badAddress("secret"),
        ] {
            #expect(!FullBackup.plainText(error).contains("secret"))
        }

        #expect(try !mac.backup().isDue(now: day.addingTimeInterval(59 * 60)))
        #expect(try mac.backup().isDue(now: day.addingTimeInterval(61 * 60)))
    }

    @Test func theSettingsFileBackMakesABackupDueThatClearsTheProblem() async throws {
        let mac = try BackedUpMac()
        let file = ConfigFile.url(in: mac.folder)
        let settings = Data(#"{"excludedHosts": ["diary.example"]}"#.utf8)
        try settings.write(to: file)
        try SettingsFileMark.keep(in: mac.folder)
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let missing = day.addingTimeInterval(60)
        let later = missing.addingTimeInterval(2 * 60 * 60)
        #expect(try !mac.backup().isDue(now: later))
        try FileManager.default.removeItem(at: file)
        await #expect(throws: HistoryBackupError.settingsMissing) {
            _ = try await mac.backup().run(now: missing)
        }
        #expect(try mac.state()?.problem?.contains("config.json, is missing") == true)
        try Data("{".utf8).write(to: file)
        #expect(try mac.backup().isDue(now: later))
        await #expect(throws: HistoryBackupError.settingsUnreadable) {
            _ = try await mac.backup().run(now: later)
        }
        try settings.write(to: file)
        let last = later.addingTimeInterval(3 * 60 * 60)
        #expect(try mac.backup().isDue(now: last))
        _ = try await mac.backup().run(now: last)
        #expect(try mac.state()?.problem == nil)
        #expect(try !mac.backup().isDue(now: last.addingTimeInterval(60 * 60)))
    }

    @Test func aBackupThatKeepsFailingWaitsLongerEachTime() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let hour: TimeInterval = 60 * 60
        mac.drive.onRequest { _, what in what.hasPrefix("PUT") ? .offline : nil }
        var now = day.addingTimeInterval(48 * hour)
        for hours in [1.0, 2, 4, 8, 16, 24, 24] {
            await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: now) }
            #expect(try !mac.backup().isDue(now: now.addingTimeInterval(hours * hour - 60)))
            now += hours * hour + 60
            #expect(try mac.backup().isDue(now: now))
        }

        _ = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        mac.drive.onRequest { _, _ in nil }
        try await mac.backup().sendDeletions()
        #expect(mac.drive.names().contains { $0.contains("/deletions/") })

        mac.drive.onRequest { _, what in what.hasPrefix("PUT") ? .offline : nil }
        try mac.add(300)
        await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: now) }
        #expect(try !mac.backup().isDue(now: now.addingTimeInterval(hour)))
        try mac.backup().tryAgainSoon()
        #expect(try mac.backup().isDue(now: now))

        mac.drive.onRequest { _, _ in nil }
        _ = try await mac.backup().run(now: now)
        #expect(try mac.state()?.failures == nil)
        #expect(FullBackupState.wait(after: 5_000) == 24 * hour)
    }

    @Test func tryingCountsFromTheFirstTryUntilABackupFinishes() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try mac.state()?.tryingSince == nil)
        let dayLong: TimeInterval = 24 * 60 * 60
        func warning(_ now: Date) throws -> String? {
            FullBackupStatus(try mac.state(), isRunning: true, needsSignIn: false, now: now)
                .menuWarning
        }
        let first = day.addingTimeInterval(dayLong)
        mac.drive.onRequest { _, what in what.hasPrefix("PUT") ? .offline : nil }
        for days in [0.0, 1, 2, 3.5] {
            let now = first.addingTimeInterval(days * dayLong)
            await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: now) }
            #expect(try mac.state()?.tryingSince == first)
            #expect(try warning(now) == (days > 3 ? "Backup Is Taking Long" : nil))
        }
        mac.drive.onRequest { _, _ in nil }
        let last = first.addingTimeInterval(4 * dayLong)
        var backup = try mac.backup()
        backup.timeSince = { _ in .seconds(4 * dayLong) }
        _ = try await backup.run(now: last)
        let state = try #require(try mac.state())
        #expect(state.tryingSince == nil && state.lastFinishedAt == last)
        let done = last.addingTimeInterval(4 * dayLong)
        #expect(state.doneAt(now: done) == done)
        #expect(!state.isStale(now: last.addingTimeInterval(5 * dayLong)))
        #expect(state.isStale(now: last.addingTimeInterval(7.5 * dayLong)))
        #expect(try mac.backup().isDue(now: last.addingTimeInterval(4 * dayLong)))
    }

    @Test func aWrongEndOrFirstTryIsCorrectedInTheFileOnce() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let ahead = day.addingTimeInterval(1_000_000)
        let now = day.addingTimeInterval(60)
        try FullBackupState.change(in: mac.folder) { state in
            state?.lastDoneAt = ahead
            state?.tryingSince = ahead
        }
        let noticed = try FullBackupState.noticingDatesAhead(in: mac.folder, now: now)
        let saved = try #require(try mac.state())
        #expect(noticed == saved && saved.lastDoneAt == now && saved.tryingSince == now)
        #expect(saved.lastFinishedAt == day && saved.datesClearedAt == nil)
        let later = now.addingTimeInterval(60)
        #expect(try FullBackupState.noticingDatesAhead(in: mac.folder, now: later) == saved)
        #expect(try mac.state() == saved)
    }

    @Test func aDriveWithoutRoomIsNoticedBeforeEveryCopy() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let used = Int64(mac.drive.files().reduce(0) { $0 + $1.data.count })
        mac.drive.limit(to: used + 1_000)
        var backup = HistoryBackup(
            database: mac.database,
            dataDirectory: mac.folder,
            keys: try RecoveryKeys(from: mac.keys),
            lockedKeys: try #require(try mac.state()).lockedKeys,
            store: DriveBackupStore(drive: mac.drive.client, account: "account-first")
        )
        backup.reached = { step in
            if step == .indexesRewritten { Issue.record("The database was copied") }
        }
        await #expect(throws: FullBackupError.self) { _ = try await backup.run(now: day) }

        for index in 1_000..<1_400 { try mac.add(index) }
        let whole = try mac.database.usedBytes()
        _ = try mac.database.deleteRecords(
            from: day.addingTimeInterval(1_000),
            to: .distantFuture
        )
        #expect(try mac.database.usedBytes() < whole)
        #expect(mac.database.storedBytes() >= whole)
    }

    @Test func changedSettingsAreBackedUpSoonAlsoWhenTheyChangeDuringABackup() async throws {
        let mac = try BackedUpMac()
        let config = mac.folder.appendingPathComponent("config.json")
        func hide(_ host: String) throws {
            try Data(#"{"excludedHosts": ["\#(host)"]}"#.utf8).write(to: config)
        }
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try !mac.backup().isDue(now: day.addingTimeInterval(60)))

        try hide("one.example")
        #expect(try mac.backup().isDue(now: day.addingTimeInterval(60)))
        mac.drive.onRequest { _, what in
            if what.hasPrefix("PUT") {
                try? Data(#"{"excludedHosts": ["two.example"]}"#.utf8).write(to: config)
            }
            return nil
        }
        _ = try await mac.backup().run(now: day.addingTimeInterval(60))
        mac.drive.onRequest { _, _ in nil }
        #expect(try mac.backup().isDue(now: day.addingTimeInterval(120)))

        _ = try await mac.backup().run(now: day.addingTimeInterval(120))
        #expect(try !mac.backup().isDue(now: day.addingTimeInterval(180)))
        try hide("two.example")
        #expect(try !mac.backup().isDue(now: day.addingTimeInterval(180)))
        try FileManager.default.removeItem(at: config)
        #expect(try mac.backup().isDue(now: day.addingTimeInterval(180)))
    }

    @Test func theBackupOfALostHistoryIsNoticedAndNeverRemoved() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try mac.state()?.olderBackups == nil)
        let lost = try #require(try mac.database.startedBackups().last)
        let files = Set(mac.drive.names())
        let titles = try mac.titles()
        let database = try mac.startOver()
        let isLast = Flag()
        mac.drive.onRequest { _, what in
            what.hasPrefix("PUT") && !isLast.isSet ? .offline : nil
        }
        await #expect(throws: URLError.self) {
            _ = try await mac.backup(of: database).run(now: day.addingTimeInterval(30))
        }
        #expect(try mac.state()?.olderBackups == [lost])

        isLast.set()
        for minute in 1...2 {
            _ = try await mac.backup(of: database)
                .run(now: day.addingTimeInterval(Double(minute) * 60))
            #expect(try mac.state()?.olderBackups == [lost])
            #expect(files.isSubset(of: mac.drive.names()))
        }

        let found = Counter()
        let left = try await mac.backup(of: database).turnOff { count in
            for _ in 0..<count { _ = found.next() }
        }
        #expect(left == 1)
        #expect(found.next() == 2)
        #expect(Set(mac.drive.names()) == files)
        #expect(try await mac.restoredTitles() == titles)
    }

    @Test func turningOffRightAfterALossSaysThatAnOlderBackupIsLeft() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let files = mac.drive.names()
        let database = try mac.startOver()
        let found = Flag()
        #expect(try await mac.backup(of: database).turnOff { _ in found.set() } == 1)
        #expect(found.isSet)
        #expect(BackupLeft.isKnown(in: mac.folder))
        #expect(mac.drive.names() == files)
        #expect(try mac.state() == nil)
    }

    @Test func anOlderBackupThatIsGoneIsNoLongerMentioned() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let files = mac.drive.files()
        let database = try mac.startOver()
        _ = try await mac.backup(of: database).run(now: day.addingTimeInterval(30))
        #expect(try mac.state()?.olderBackups?.count == 1)
        for file in files { try await mac.drive.client.delete(id: file.id) }
        _ = try await mac.backup(of: database).run(now: day.addingTimeInterval(60))
        #expect(try mac.state()?.olderBackups == nil)
        let found = Flag()
        #expect(try await mac.backup(of: database).turnOff { _ in found.set() } == 0)
        #expect(!found.isSet)
    }

    @Test func aLostConnectionIsNotWaitedForAtEveryFile() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let waits = Counter()
        var backup = try mac.backup()
        backup.sleep = { _ in _ = waits.next() }
        mac.drive.onRequest { _, what in what.hasPrefix("DELETE") ? .offline : nil }
        await #expect(throws: HistoryBackupError.cannotRemoveOldFiles) {
            _ = try await backup.turnOff()
        }
        #expect(waits.next() == DriveBackupStore.waits.count + 1)
    }

    @Test func turningOffSaysWhenTheBackupIsMissing() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        for file in mac.drive.files() { try await mac.drive.client.delete(id: file.id) }
        await #expect(throws: HistoryBackupError.backupNotFound) {
            _ = try await mac.backup().turnOff()
        }
        #expect(try mac.state()?.isTurningOff == true)
        #expect(try mac.tableCount() == 3)
        #expect(try await mac.backup().turnOff(evenIfNotFound: true) == 0)
        #expect(BackupLeft.isKnown(in: mac.folder))
        #expect(try mac.state() == nil)
        #expect(try mac.tableCount() == 0)
    }

    @Test func aClosedGoogleAccountDoesNotKeepTheBackupOnForever() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let names = mac.drive.names()
        mac.drive.onRequest { _, _ in .status(401) }
        await #expect(throws: DriveError.signedOut) {
            _ = try await mac.backup().turnOff(evenIfNotFound: true)
        }
        #expect(try mac.tableCount() == 3)
        try await mac.backup().turnOffWithoutRemoving()
        #expect(try mac.state() == nil)
        #expect(BackupLeft.isKnown(in: mac.folder))
        #expect(try mac.tableCount() == 0)
        #expect(mac.drive.names() == names)
        #expect(try mac.titles().count == 30)
    }

    @Test func aRestoreFinishedLaterCountsFromItsEnd() async throws {
        let mac = try BackedUpMac(moments: 3)
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        let keys = TestKeys()
        var stopping = mac.restore(into: new, keys: keys)
        stopping.reached = { if $0 == .databasePlaced { throw CocoaError(.userCancelled) } }
        await #expect(throws: CocoaError.self) { _ = try await stopping.run(code: mac.code) }
        let long = Date(timeIntervalSince1970: 1_000_000_000)
        func age() throws {
            var source = try #require(RestoredBackup.load(in: new))
            source.restoredAt = long
            try source.save(in: new)
        }
        try age()
        let before = Date()
        _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)
        #expect(try #require(RestoredBackup.load(in: new)?.restoredAt) >= before)

        try age()
        let onlyKeys = try await mac.restore(into: new, keys: TestKeys()).run(code: mac.code)
        #expect(onlyKeys.madeAt == nil)
        #expect(RestoredBackup.load(in: new)?.restoredAt == long)
    }

    @Test func aFailedRestoreLeavesDriveAsItWas() async throws {
        let mac = try BackedUpMac()
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        await #expect(throws: (any Error).self) {
            _ = try await mac.restore(into: new, keys: TestKeys()).run(code: mac.code)
        }
        #expect(!GoogleDriveSwitch.isOn(in: new))
    }

    @Test func aRestoreFromTheWrongAccountLeavesTheMacAsItWas() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        let keys = TestKeys()
        func isUntouched() throws -> Bool {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: new.path)) ?? []
            let saved = try [KeyName.database, .media].compactMap { try keys.readKey(named: $0) }
            return saved.isEmpty && names.allSatisfy { $0.hasSuffix(".lock") }
        }
        let drive = mac.drive
        drive.signIn(as: "second")
        await #expect(throws: HistoryBackupError.noBackup) {
            _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)
        }
        #expect(try isUntouched())

        var number = 1
        while true {
            let switching = number
            drive.signIn(as: "first")
            drive.onRequest { asked, _ in
                if asked == switching { drive.signIn(as: "second") }
                return nil
            }
            do {
                _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)
                break
            } catch {
                #expect(drive.signedIn == "second")
                #expect(try isUntouched(), "request \(switching)")
            }
            number += 1
            try #require(number < 100)
        }
        #expect(number > 5)
        let restored = try #require(try RecallDatabase.openExisting(in: new, keyStore: keys))
        #expect(try mac.titles(in: restored) == mac.titles())
    }

    @Test func aRefusedRestoreNeverTurnsOnTheOldSwitch() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let other = try BackedUpMac(moments: 2)
        let seen = Flag()
        mac.drive.onRequest { _, _ in
            if GoogleDriveSwitch.isOn(in: other.folder) { seen.set() }
            return nil
        }
        for code in [RecoveryCode(), mac.code] {
            await #expect(throws: (any Error).self) {
                _ = try await mac.restore(into: other.folder, keys: other.keys).run(code: code)
            }
            #expect(!GoogleDriveSwitch.isOn(in: other.folder))
        }
        #expect(!seen.isSet)
        #expect(try other.titles().count == 2)
    }

    @Test func aRestoredHistoryIsNotBackedUpToAnotherAccountUnasked() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        for leaves in [false, true] {
            let new = mac.folder.appendingPathComponent("new-\(leaves)", isDirectory: true)
            let keys = TestKeys()
            mac.drive.signIn(as: "first")
            _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)
            let database = try #require(try RecallDatabase.openExisting(in: new, keyStore: keys))
            let drive = mac.drive
            var backup = FullBackup(
                database: database,
                dataDirectory: new,
                keys: try RecoveryKeys(from: keys),
                connect: { drive.client }
            )
            backup.sleep = { _ in }
            drive.signIn(as: "second")
            await #expect(throws: FullBackupError.restoredFromElsewhere) {
                try await backup.turnOn(code: mac.code, now: day)
            }
            #expect(try database.restoredBackup() != nil)
            #expect(try FullBackupState.load(in: new) == nil)
            #expect(drive.files(in: "second").isEmpty)
            if leaves {
                try await backup.turnOn(code: mac.code, now: day, leavingOldBackup: true)
                #expect(try database.restoredBackup() == nil)
                #expect(BackupLeft.isKnown(in: new))
            } else {
                drive.signIn(as: "first")
                try await backup.turnOn(code: mac.code, now: day)
                #expect(try database.restoredBackup() != nil)
            }
        }
    }

    @Test(arguments: ["on", "turning off", "damaged"])
    func backupSettingsFromAnEarlierHistoryDoNotSurviveARestore(_ leftover: String) async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        let file = new.appendingPathComponent(FullBackupState.fileName)
        if leftover == "damaged" {
            try Data("{".utf8).write(to: file)
        } else {
            let keys = try RecoveryKeys(from: mac.keys)
            let locked = try keys.locked(with: RecoveryCode())
            try FullBackupState.change(in: new) {
                $0 = FullBackupState(
                    account: "account-second",
                    lockedKeys: locked,
                    turnedOnAt: day,
                    isTurningOff: leftover == "turning off"
                )
            }
        }
        let keys = TestKeys()
        await #expect(throws: (any Error).self) {
            _ = try await mac.restore(into: new, keys: keys).run(code: RecoveryCode())
        }
        #expect(FileManager.default.fileExists(atPath: file.path))

        _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(BackupLeft.isKnown(in: new))
        let database = try #require(try RecallDatabase.openExisting(in: new, keyStore: keys))
        let drive = mac.drive
        var backup = FullBackup(
            database: database,
            dataDirectory: new,
            keys: try RecoveryKeys(from: keys),
            connect: { drive.client }
        )
        backup.sleep = { _ in }
        _ = try database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        #expect(try database.hasDeletionsWaitingForBackup())
        let later = day.addingTimeInterval(600)
        try await backup.turnOn(code: mac.code, now: later)
        _ = try await backup.run(now: later)
        #expect(try !database.hasDeletionsWaitingForBackup())
        #expect(drive.names(in: "second").isEmpty)
        try await backup.removeOldMacsBackup()
        let titles = try await mac.restoredTitles()
        #expect(titles == Set((5..<30).map { "Window \($0)" }))
    }

    @Test func aMacThatOnlyLostItsKeysKeepsItsBackupOn() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        _ = try mac.database.copyForBackup(
            to: new.appendingPathComponent(RecallDatabase.fileName),
            key: RecoveryKeys(from: mac.keys).database
        )
        let state = try #require(try mac.state())
        try FullBackupState.change(in: new) { $0 = state }

        let restored = try await mac.restore(into: new, keys: TestKeys()).run(code: mac.code)

        #expect(restored.madeAt == nil)
        #expect(try FullBackupState.load(in: new) == state)
    }

    @Test func aBackupThatStoppedIsNoticed() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        let hour: TimeInterval = 60 * 60
        #expect(try mac.state()?.isStale(now: day.addingTimeInterval(71 * hour)) == false)
        #expect(try mac.state()?.isStale(now: day.addingTimeInterval(73 * hour)) == true)
        _ = try await mac.backup().run(now: day.addingTimeInterval(73 * hour))
        #expect(try mac.state()?.isStale(now: day.addingTimeInterval(74 * hour)) == false)
        #expect(try !mac.backup().isDue(now: day.addingTimeInterval(96 * hour)))
        #expect(try mac.backup().isDue(now: day.addingTimeInterval(97 * hour)))
    }

    @Test func askingForABackupDoesNotWaitForTheDayOrTheHour() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let soon = day.addingTimeInterval(60)
        #expect(try !mac.backup().isDue(now: soon))
        try FullBackup.askForBackup(in: mac.folder)
        #expect(try mac.backup().isDue(now: soon))
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: soon) }
        mac.drive.onRequest { _, _ in nil }
        #expect(try !mac.backup().isDue(now: soon))
        try FullBackup.askForBackup(in: mac.folder)
        #expect(try mac.backup().isDue(now: soon))
        _ = try await mac.backup().run(now: soon)
        #expect(try !mac.backup().isDue(now: soon))
    }

    @Test func aBackupWithDamagedTablesCanBeTurnedOff() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let names = mac.drive.names()
        mac.database.database.hasDamagedBackupTables = true

        await #expect(throws: HistoryBackupError.tablesDamaged) {
            _ = try await mac.backup().run(now: day)
        }
        await #expect(throws: HistoryBackupError.tablesDamaged) {
            _ = try await mac.backup().turnOff()
        }
        #expect(try mac.state()?.isTurningOff == true)
        #expect(try mac.state()?.problem == HistoryBackupError.tablesDamaged.description)
        #expect(FullBackup.deletes(in: mac.database, try mac.state()) == .damaged)
        #expect(!FullBackupFacts(mac.database, try mac.state(), in: mac.folder).mayHaveLeftACopy)
        try await mac.backup().turnOffWithoutRemoving()
        #expect(try mac.state() == nil)
        #expect(FullBackupFacts(mac.database, nil, in: mac.folder).mayHaveLeftACopy)
        mac.database.database.hasDamagedBackupTables = false
        #expect(!FullBackupFacts(mac.database, nil, in: mac.folder).mayHaveLeftACopy)
        mac.database.database.hasDamagedBackupTables = true
        #expect(FullBackup.deletes(in: mac.database, nil) == .none)
        #expect(mac.drive.names() == names)
        try mac.add(200)
        _ = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        #expect(try mac.titles().contains("Window 200"))
        await #expect(throws: HistoryBackupError.tablesDamaged) {
            try await mac.backup().turnOn(code: mac.code, now: day)
        }
    }

    @Test func unreadableBackupSettingsCanBeTurnedOff() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let names = mac.drive.names()
        let requests = mac.drive.requests.count
        await #expect(throws: FullBackupError.alreadyOn) {
            try await mac.backup().turnOffUnreadable()
        }
        #expect(try mac.tableCount() == 3)
        #expect(try mac.state() != nil)

        try Data("{".utf8).write(
            to: mac.folder.appendingPathComponent(FullBackupState.fileName)
        )
        await #expect(throws: DecodingError.self) { _ = try await mac.backup().run(now: day) }
        await #expect(throws: DecodingError.self) { _ = try await mac.backup().turnOff() }
        await #expect(throws: FullBackupError.unreadableSettings) {
            try await mac.backup().turnOn(code: mac.code, now: day)
        }
        #expect(!BackupLeft.isKnown(in: mac.folder))
        try await mac.backup().turnOffUnreadable()
        #expect(BackupLeft.isKnown(in: mac.folder))
        #expect(try mac.state() == nil)
        #expect(try mac.tableCount() == 0)
        #expect(mac.drive.names() == names)
        #expect(mac.drive.requests.count == requests)
        #expect(try mac.titles().count == 30)
        #expect(try await mac.restoredTitles() == mac.titles())
    }

    @Test func onlyAMacWithNoHistoryAndNoKeysIsFresh() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-fresh-\(UUID().uuidString)", isDirectory: true)
        #expect(FullRestore.isFreshMac(dataDirectory: folder, keyStore: TestKeys()))
        let mac = try BackedUpMac(moments: 1)
        #expect(!FullRestore.isFreshMac(dataDirectory: mac.folder, keyStore: TestKeys()))
        #expect(!FullRestore.isFreshMac(dataDirectory: folder, keyStore: mac.keys))
        #expect(!FullRestore.isFreshMac(dataDirectory: folder, keyStore: LockedKeys()))

        let copies = folder.appendingPathComponent("copies", isDirectory: true)
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(FullRestore.isFreshMac(dataDirectory: copies, keyStore: TestKeys()))
        let copy = copies.appendingPathComponent("recall.db-backup-20270115-080000")
        try Data("copy".utf8).write(to: copy)
        #expect(!FullRestore.isFreshMac(dataDirectory: copies, keyStore: TestKeys()))

        let recordings = folder.appendingPathComponent("recordings", isDirectory: true)
        _ = try EncryptedFileStore.open(in: recordings, keyStore: TestKeys()).write(
            Data("sound".utf8),
            kind: .audio,
            startedAt: day,
            fileExtension: "m4a"
        )
        #expect(!FullRestore.isFreshMac(dataDirectory: recordings, keyStore: TestKeys()))
    }

    @Test func aHistoryIsNeverOfferedARestoreOverIt() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-offer-\(UUID().uuidString)", isDirectory: true)
        #expect(FullRestore.offer(dataDirectory: folder, keyStore: TestKeys()) == .restore)
        let mac = try BackedUpMac(moments: 1)
        #expect(FullRestore.offer(dataDirectory: mac.folder, keyStore: mac.keys) == .none)
        #expect(FullRestore.offer(dataDirectory: mac.folder, keyStore: LockedKeys()) == .none)
        #expect(FullRestore.offer(dataDirectory: mac.folder, keyStore: TestKeys()) == .unlock)
    }

    @Test func deletingRecordingsFromDriveLeavesTheFullBackup() async throws {
        let mac = try BackedUpMac()
        mac.drive.add("media/video/2027-01-15/a.mp4.enc", Data("recording".utf8))
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let backup = mac.drive.names().filter { $0.hasPrefix("backup/") }
        #expect(!backup.isEmpty)
        let recording = "recordings/0011/\(UUID().uuidString)/media/audio/2027-01-15/b.m4a.enc"
        mac.drive.add(recording, Data("theirs".utf8))
        mac.drive.add("something-new", Data("unknown".utf8))
        let archiver = MediaArchiver(
            drive: mac.drive.client,
            mediaFolder: MediaFolder(dataDirectory: mac.folder)
        )
        #expect(try await archiver.deleteEveryCopy(ifAnyBelongsTo: mac.database) == 0)
        try DriveForgetList.add(["media/video/2027-01-15/a.mp4.enc"], in: mac.folder)
        #expect(try await archiver.deleteEveryCopy(ifAnyBelongsTo: mac.database) == 1)
        #expect(mac.drive.names() == backup + [recording, "something-new"])
        #expect(try await mac.restoredTitles() == mac.titles())
    }

    @Test func deletingEveryCopyStopsWhenTheAccountChanges() async throws {
        let mac = try BackedUpMac()
        let drive = mac.drive
        for account in ["first", "second"] {
            for name in ["media/own.enc", "media/other.enc"] {
                drive.add(name, Data(account.utf8), in: account)
            }
        }
        try DriveForgetList.add(["media/own.enc"], in: mac.folder)
        let archiver = MediaArchiver(
            drive: drive.client,
            mediaFolder: MediaFolder(dataDirectory: mac.folder)
        )
        drive.onRequest { _, what in
            if what.hasPrefix("DELETE") { drive.signIn(as: "second") }
            return nil
        }
        await #expect(throws: DriveError.accountChanged) {
            _ = try await archiver.deleteEveryCopy(ifAnyBelongsTo: mac.database)
        }
        #expect(drive.names(in: "first") == ["media/own.enc"])
        #expect(drive.names(in: "second").count == 2)
    }

    @Test func aDeleteOnARestoredMacPromisesOnlyWhatRecallRemoves() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        let keys = TestKeys()
        _ = try await mac.restore(into: new, keys: keys).run(code: mac.code)
        let database = try #require(try RecallDatabase.openExisting(in: new, keyStore: keys))
        let drive = mac.drive
        var backup = FullBackup(
            database: database,
            dataDirectory: new,
            keys: try RecoveryKeys(from: keys),
            connect: { drive.client }
        )
        backup.sleep = { _ in }
        let deleter = RecentDeleter(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: new)
        )
        func delete(upTo seconds: Double) throws -> DeletionReport {
            try deleter.delete(from: .distantPast, to: day.addingTimeInterval(seconds))
        }
        let pending = "Removal from your full backup is pending."

        #expect(FullBackup.hasEarlierCode(for: database, in: new))
        let off = try delete(upTo: 2)
        #expect(off.records.moments == 2 && !off.isClean && !off.records.backupRemovalPending)
        #expect(off.summary.contains(BackupLeft.sourceNoteWhileOff))
        #expect(!off.summary.contains(pending))
        let since = try deleter.delete(from: Date(timeIntervalSinceNow: 60), to: .distantFuture)
        #expect(since.backupStays == nil)
        var source = try #require(RestoredBackup.load(in: new))
        let own = source
        source.backup = UUID()
        try source.save(in: new)
        let unknown = try deleter.delete(from: Date(timeIntervalSinceNow: 60), to: .distantFuture)
        #expect(unknown.backupStays == BackupLeft.sourceNoteWhileOff)
        try own.save(in: new)

        try mac.add(300, to: database)
        try await backup.turnOn(code: mac.code, now: day)
        let on = try delete(upTo: 400)
        #expect(on.summary.contains(pending) && on.summary.contains(BackupLeft.sourceNote))

        try mac.add(500, to: database)
        _ = try await backup.run(now: day)
        _ = try await backup.turnOff()
        #expect(FullBackup.hasEarlierCode(for: database, in: new))
        #expect(FullBackupFacts(database, nil, in: new).hasLeftBackup)
        let after = try delete(upTo: 600)
        #expect(after.summary.contains(BackupLeft.deleteNote) && !after.isClean)
        #expect(!after.summary.contains(pending))
    }

    @Test func aClockThatIsBehindNeverShortensTheWarning() throws {
        let mac = try BackedUpMac()
        try BackupLeft.mark(in: mac.folder, at: day)
        try BackupLeft.mark(in: mac.folder, at: day.addingTimeInterval(-600))
        #expect(DriveCopiesLeft.until(in: mac.folder, name: BackupLeft.fileName) == day)
        try BackupLeft.mark(in: mac.folder, at: day.addingTimeInterval(600))
        #expect(
            DriveCopiesLeft.until(in: mac.folder, name: BackupLeft.fileName)
                == day.addingTimeInterval(600)
        )
    }

    @Test func aBackupThatIsRemovedLeavesNothingToSay() async throws {
        let mac = try BackedUpMac()
        #expect(!FullBackup.hasEarlierCode(for: mac.database, in: mac.folder))
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try await mac.backup().turnOff() == 0)
        #expect(!FullBackup.hasEarlierCode(for: mac.database, in: mac.folder))
        let report = try RecentDeleter(
            database: mac.database,
            mediaFolder: MediaFolder(dataDirectory: mac.folder)
        ).delete(from: .distantPast, to: .distantFuture)
        #expect(report.records.moments == 30 && report.backupStays == nil)
    }

    @Test(arguments: [false, true])
    func aRestoreSaysWhenTheOlderArchiveIsOnDrive(hasArchive: Bool) async throws {
        let mac = try BackedUpMac()
        if hasArchive { mac.drive.add("media/audio/2027-01-15/a.m4a.enc", Data("sound".utf8)) }
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        _ = try await mac.restore(into: new, keys: TestKeys()).run(code: mac.code)
        #expect((RestoreText.olderArchive(in: new) != nil) == hasArchive)
        #expect(DriveCopiesLeft.mayHold([.distantPast], in: new) == hasArchive)
        #expect(!BackupLeft.isKnown(in: new))
    }

    @Test func aDeleteIsKnownToBeSentOnlyOnceItReachedDrive() async throws {
        let mac = try BackedUpMac()
        func deletes() throws -> BackupDeletes {
            FullBackup.deletes(in: mac.database, try mac.state())
        }
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try deletes() == .none)
        try mac.database.countUnrecordedDeletion()
        #expect(try deletes() == .notRecorded)
        await #expect(throws: HistoryBackupError.deletionNotRecorded) {
            try await mac.backup().sendDeletions()
        }
        #expect(try mac.state()?.deletionProblem == nil)
        #expect(try mac.backup().isDue(now: day.addingTimeInterval(1)))
        _ = try await mac.backup().run(now: day)
        #expect(try deletes() == .none)
        _ = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        #expect(try deletes() == .notSent)

        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) { try await mac.backup().sendDeletions() }
        #expect(try deletes() == .notSent)
        #expect(try mac.state()?.deletionProblem == "Recall could not reach Google Drive.")
        #expect(try mac.state()?.deletionProblemIsRetried == true)

        mac.drive.onRequest { _, _ in nil }
        mac.drive.signIn(as: "second")
        await #expect(throws: FullBackupError.otherAccount) {
            try await mac.backup().sendDeletions()
        }
        #expect(try mac.state()?.deletionProblemIsRetried == false)

        mac.drive.signIn(as: "first")
        try await mac.backup().sendDeletions()
        #expect(try deletes() == .sent)
        #expect(try mac.state()?.deletionProblem == nil)

        _ = try mac.database.deleteRecords(
            from: day.addingTimeInterval(10),
            to: day.addingTimeInterval(12)
        )
        #expect(try deletes() == .notSent)
        _ = try await mac.backup().run(now: day.addingTimeInterval(60))
        #expect(try deletes() == .none)
    }

    @Test(arguments: ["manifest", "part-", "/keys/", "everything", "a part cut short"])
    func aBackupThatIsNoLongerWholeOnDriveIsMadeAgain(_ lost: String) async throws {
        let mac = try BackedUpMac()
        #expect(try await !mac.backup().startOverIfIncomplete(now: day))
        try await mac.backup().turnOn(code: mac.code, now: day)
        #expect(try await !mac.backup().startOverIfIncomplete(now: day))
        _ = try await mac.backup().run(now: day)
        #expect(try await !mac.backup().startOverIfIncomplete(now: day))
        #expect(try mac.state()?.lastFinishedAt == day)

        for file in mac.drive.files() {
            let isCut = lost == "a part cut short" && file.name.contains("part-")
            guard lost == "everything" || file.name.contains(lost) || isCut else { continue }
            try await mac.drive.client.delete(id: file.id)
            if isCut { mac.drive.add(file.name, Data("cut".utf8)) }
        }
        let later = day.addingTimeInterval(60)
        #expect(try !mac.backup().isDue(now: later))
        #expect(try await mac.backup().startOverIfIncomplete(now: later))
        #expect(try mac.state()?.lastFinishedAt == nil)
        #expect(try mac.backup().isDue(now: later))
        #expect(try mac.state()?.isStale(now: later) == false)
        #expect(try await !mac.backup().startOverIfIncomplete(now: later))

        _ = try await mac.backup().run(now: later)
        #expect(try mac.state()?.missingSince == nil)
        #expect(try mac.state()?.lastFinishedAt == later)
        #expect(try await !mac.backup().startOverIfIncomplete(now: later))
        #expect(try await mac.restoredTitles() == mac.titles())
    }

    @Test func aBackupIsNeverCalledMissingFromAnotherAccountOrWithoutAnAnswer() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        mac.drive.signIn(as: "second")
        await #expect(throws: FullBackupError.otherAccount) {
            _ = try await mac.backup().startOverIfIncomplete(now: day)
        }
        mac.drive.signIn(as: "first")
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) {
            _ = try await mac.backup().startOverIfIncomplete(now: day)
        }
        #expect(try mac.state()?.lastFinishedAt == day)
    }

    @Test func aFinishDateInTheFutureIsNotTrusted() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        let ahead = day.addingTimeInterval(10 * 60 * 60)
        _ = try await mac.backup().run(now: ahead)
        #expect(try !mac.backup().isDue(now: ahead))
        #expect(try mac.state()?.isStale(now: ahead) == false)
        #expect(try mac.backup().isDue(now: day))
        #expect(try mac.state()?.isStale(now: day) == true)
    }

    @Test func aFinishDateThatWasOnceInTheFutureNeverCountsLater() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        let ahead = day.addingTimeInterval(10 * 60 * 60)
        _ = try await mac.backup().run(now: ahead)
        try await mac.backup().copyRecordings(finishedBefore: ahead)
        #expect(try mac.state()?.completeThrough(now: ahead) == ahead)
        #expect(
            try FullBackupState.noticingDatesAhead(in: mac.folder, now: ahead)?.lastFinishedAt
                == ahead
        )
        let noticed = try FullBackupState.noticingDatesAhead(in: mac.folder, now: day)
        #expect(noticed?.lastFinishedAt == nil && noticed?.recordingsThrough == nil)
        let later = ahead.addingTimeInterval(60 * 60)
        let status = FullBackupStatus(
            try mac.state(),
            isRunning: false,
            needsSignIn: false,
            now: later
        )
        #expect(status.completeThrough == nil && status.isFinishDateUnknown)
        #expect(try mac.backup().isDue(now: later))
        #expect(try mac.state()?.isStale(now: later) == true)
        _ = try await mac.backup().run(now: later)
        try await mac.backup().copyRecordings(finishedBefore: later)
        #expect(try mac.state()?.completeThrough(now: later) == later)
        #expect(try mac.state()?.datesClearedAt == nil)
    }

    @Test func onlyTheSignInOfAnUnfinishedSetupHereIsMarked() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-mark-\(UUID().uuidString)", isDirectory: true)
        let other = folder.appendingPathComponent("other", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!GoogleSetupMark.isFor("one", in: folder))
        try GoogleSetupMark.set("one", in: folder)
        #expect(GoogleSetupMark.isFor("one", in: folder))
        #expect(!GoogleSetupMark.isFor("two", in: folder))
        #expect(!GoogleSetupMark.isFor(nil, in: folder))
        #expect(!GoogleSetupMark.isFor("one", in: other))
        GoogleSetupMark.clear(in: folder)
        #expect(!GoogleSetupMark.isFor("one", in: folder))
    }

    @Test func aClearedDateIsCountedFromTheClearing() throws {
        let hour: TimeInterval = 60 * 60
        let ahead = day.addingTimeInterval(400 * hour)
        var state = FullBackupState(account: "a", lockedKeys: Data(), turnedOnAt: day)
        state.lastFinishedAt = ahead
        state.recordingsThrough = ahead
        state.forgetDatesAhead(now: day.addingTimeInterval(hour))
        #expect(state.lastFinishedAt == nil && state.recordingsThrough == nil)
        #expect(state.datesClearedAt == day.addingTimeInterval(hour))
        state.lastFinishedAt = ahead
        state.forgetDatesAhead(now: day.addingTimeInterval(2 * hour))
        #expect(state.datesClearedAt == day.addingTimeInterval(hour))
        state.datesClearedAt = ahead
        state.forgetDatesAhead(now: day.addingTimeInterval(3 * hour))
        #expect(state.datesClearedAt == day.addingTimeInterval(3 * hour))
        state.lastFinishedAt = day
        state.trustDatesAgain()
        #expect(state.datesClearedAt != nil)
        state.recordingsThrough = day
        state.trustDatesAgain()
        #expect(state.datesClearedAt == nil)
    }

    @Test func aRestoreCountsRecordingsWithNoCopyOnDrive() async throws {
        let mac = try BackedUpMac()
        let media = try EncryptedFileStore.open(in: mac.folder, keyStore: mac.keys)
        for index in 0..<3 {
            let start = day.addingTimeInterval(Double(index) * 60)
            let sound = Data("sound \(index)".utf8)
            let file = try media.write(
                sound,
                kind: .audio,
                startedAt: start,
                fileExtension: "m4a"
            )
            _ = try mac.database.audioSegments.insert(
                AudioSegment(
                    stream: .mic,
                    file: file,
                    startedAt: start,
                    endedAt: start.addingTimeInterval(30),
                    bytes: sound.count
                )
            )
            guard index == 0 else { continue }
            let url = mac.folder.appendingPathComponent(file)
            mac.drive.add(file, try Data(contentsOf: url))
        }
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        let sent = try await mac.backup().copyRecordings(
            finishedBefore: day.addingTimeInterval(600),
            limit: 1
        )
        #expect(sent.uploaded == 1 && sent.count.waiting == 2)
        let state = try mac.state()
        #expect(
            FullBackupFacts(mac.database, state, in: mac.folder).clipsWithoutWords == 3
        )

        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        let restore = mac.restore(into: new, keys: TestKeys())
        #expect(await restore.countNotPlaying() == nil)
        #expect(restore.countWithoutWords() == nil)
        #expect(state?.clipsWithoutWords == 3)
        let restored = try await restore.run(code: mac.code)
        #expect(restored.clipsWithoutWords == 3)
        #expect(restore.countWithoutWords() == 0)
        #expect(await restore.countNotPlaying() == 2)
        try GoogleDriveSwitch.set(true, in: new)
        #expect(await restore.countNotPlaying() == 1)
        try GoogleDriveSwitch.set(false, in: new)
        let database = try #require(
            try RecallDatabase.openExisting(in: new, keyStore: restore.keyStore)
        )
        #expect(FullBackupFacts(database, state, in: new).clipsWithoutWords == 0)
        mac.drive.onRequest { _, _ in .offline }
        #expect(await restore.countNotPlaying() == nil)
    }

    @Test(arguments: [
        BackupStop.driveFull, .signedOut, .noConnection, .otherAccount,
    ])
    func whatStopsABackupOnDriveComesFirst(_ stop: BackupStop) async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        func first(now: Date) throws -> String? {
            FullBackupStatus(try mac.state(), isRunning: false, needsSignIn: false, now: now)
                .lines(now: now).first
        }
        func block() {
            switch stop {
            case .driveFull: mac.drive.limit(to: 1_000)
            case .signedOut: mac.drive.onRequest { _, _ in .status(401) }
            case .noConnection: mac.drive.onRequest { _, _ in .offline }
            case .otherAccount: mac.drive.signIn(as: "second")
            }
        }
        block()
        await #expect(throws: (any Error).self) { _ = try await mac.backup().run(now: day) }
        #expect(try mac.state()?.stop == stop)
        let never = try #require(try first(now: day))
        #expect(never.hasPrefix("Backup has stopped: \(stop.reason)."))
        #expect(never.hasSuffix("There’s no complete backup yet."))

        mac.drive.limit(to: nil)
        mac.drive.onRequest { _, _ in nil }
        mac.drive.signIn(as: "first")
        #expect(try !mac.backup().isDue(now: day))
        #expect(try FullBackup.trySoon(after: [stop], in: mac.folder))
        #expect(try mac.backup().isDue(now: day))
        _ = try await mac.backup().run(now: day)
        #expect(try mac.state()?.stop == nil)
        #expect(try first(now: day)?.hasPrefix("Backup has stopped") == false)
        try await mac.backup().copyRecordings(finishedBefore: day)
        #expect(try mac.state()?.completeThrough(now: day) == day)

        block()
        let later = day.addingTimeInterval(60)
        await #expect(throws: (any Error).self) { _ = try await mac.backup().run(now: later) }
        let when = day.formatted(date: .abbreviated, time: .shortened)
        let after = try #require(try first(now: later))
        #expect(after.hasPrefix("Backup has stopped: \(stop.reason)."))
        #expect(after.hasSuffix("Last complete backup: what Recall had saved by \(when)."))
        #expect(try !FullBackup.trySoon(after: [], in: mac.folder))
        #expect(try mac.state()?.stop == stop)
    }

    @Test(arguments: [
        BackupStop.driveFull, .signedOut, .noConnection, .otherAccount,
    ])
    func whatStopsOnlyTheRecordingsComesFirstToo(_ stop: BackupStop) async throws {
        let mac = try BackedUpMac()
        let media = try EncryptedFileStore.open(in: mac.folder, keyStore: mac.keys)
        let file = try media.write(
            Data("sound".utf8),
            kind: .audio,
            startedAt: day,
            fileExtension: "m4a"
        )
        _ = try mac.database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: file,
                startedAt: day,
                endedAt: day.addingTimeInterval(30),
                bytes: 5
            )
        )
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        switch stop {
        case .driveFull: mac.drive.limit(to: 1_000)
        case .signedOut: mac.drive.onRequest { _, _ in .status(401) }
        case .noConnection: mac.drive.onRequest { _, _ in .offline }
        case .otherAccount: mac.drive.signIn(as: "second")
        }
        let later = day.addingTimeInterval(600)
        _ = try? await mac.backup().copyRecordings(finishedBefore: later)
        #expect(try mac.state()?.recordingsStop == stop)
        let status = FullBackupStatus(
            try mac.state(),
            isRunning: false,
            needsSignIn: false,
            now: later
        )
        let first = try #require(status.lines(now: later).first)
        #expect(first.contains(stop.reason))
        #expect(first.contains("There’s no complete backup yet."))
        if stop == .noConnection {
            #expect(status.menuWarning == nil)
        } else {
            #expect(status.menuWarning?.hasSuffix(stop.menuReason) == true)
        }
        #expect(try !FullBackup.trySoon(after: [stop], in: mac.folder))
        #expect(try mac.state()?.recordingsStop == nil)
        #expect(try mac.state()?.recordingsProblem == nil)
    }

    @Test func turningOffForgetsTheOldReasonAndKeepsEachNewOne() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        mac.drive.limit(to: 1_000)
        await #expect(throws: (any Error).self) { _ = try await mac.backup().run(now: day) }
        #expect(try mac.state()?.stop == .driveFull)

        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) { _ = try await mac.backup().turnOff() }
        #expect(try mac.state()?.isTurningOff == true)
        #expect(try mac.state()?.problem == "Recall could not reach Google Drive.")
        #expect(try mac.state()?.stop == .noConnection)

        mac.drive.onRequest { _, _ in nil }
        mac.drive.signIn(as: "second")
        await #expect(throws: FullBackupError.otherAccount) {
            _ = try await mac.backup().turnOff()
        }
        let status = FullBackupStatus(
            try mac.state(),
            isRunning: false,
            needsSignIn: false,
            now: day
        )
        #expect(status.offersSignIn)
        #expect(
            status.lines(now: day).last == "Last try: \(FullBackupError.otherAccount.description)"
        )
        mac.drive.signIn(as: "first")
        #expect(try await mac.backup().turnOff() == 0)
        #expect(try mac.state() == nil)
    }

    @Test func onlyAFailureThatIsTriedAgainSaysSo() {
        for error in [
            URLError(.timedOut), DriveError.driveFull, DriveError.http(status: 503),
            FullBackupError.driveNearlyFull(needed: 2, free: 1),
            HistoryBackupError.deletedMeanwhile, HistoryBackupError.copyNotClean,
            HistoryBackupError.noRoomToClean(needed: 2, available: 1),
        ] as [any Error] {
            #expect(FullBackup.isRetried(error), "\(error)")
        }
        for error in [
            FullBackupError.otherAccount, FullBackupError.turningOff, FullBackupError.off,
            FullBackupError.unreadableSettings, DriveError.signedOut, DriveError.accountChanged,
            HistoryBackupError.settingsUnreadable, HistoryBackupError.keysDoNotMatch,
        ] as [any Error] {
            #expect(!FullBackup.isRetried(error), "\(error)")
        }
    }

    @Test func aDeleteIsSentRightAfterAFailedBackup() async throws {
        let mac = try BackedUpMac()
        try await mac.backup().turnOn(code: mac.code, now: day)
        _ = try await mac.backup().run(now: day)
        #expect(try mac.database.newestDeletionWaiting() == nil)
        _ = try mac.database.deleteRecords(from: day, to: day.addingTimeInterval(5))
        let first = try #require(try mac.database.newestDeletionWaiting())
        mac.drive.onRequest { _, _ in .offline }
        await #expect(throws: URLError.self) { _ = try await mac.backup().run(now: day) }
        mac.drive.onRequest { _, _ in nil }
        let soon = day.addingTimeInterval(5 * 60)
        #expect(try !mac.backup().isDue(now: soon))
        #expect(try mac.database.newestDeletionWaiting() == first)

        try await mac.backup().sendDeletions()
        let left = try mac.titles()
        #expect(left.count == 25)
        #expect(try await mac.restoredTitles() == left)
        _ = try mac.database.deleteRecords(
            from: day.addingTimeInterval(10),
            to: day.addingTimeInterval(12)
        )
        #expect(try mac.database.newestDeletionWaiting() != first)
    }

    @Test func videoThatNeverLeavesThisMacIsNotCountedAsMissing() async throws {
        let mac = try BackedUpMac()
        let media = try EncryptedFileStore.open(in: mac.folder, keyStore: mac.keys)
        let end = day.addingTimeInterval(300)
        let file = try media.write(
            Data("movie".utf8),
            kind: .video,
            startedAt: day,
            fileExtension: "mp4"
        )
        _ = try mac.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: file,
                startedAt: day,
                endedAt: end,
                bytes: 5,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: day, offsetMilliseconds: 0)]
        )
        let writer = CoverageWriter(database: mac.database, files: LazyMediaFiles { media })
        _ = try writer.saveLocalOnly(
            movie: Data("local".utf8),
            displayID: 1,
            startedAt: day,
            endedAt: end,
            width: 64,
            height: 36,
            evidence: SegmentEvidence(
                session: CaptureSessionID(),
                slots: [
                    CoverageSlot(
                        start: day,
                        end: day.addingTimeInterval(0.5),
                        state: .fresh(offsetMilliseconds: 0, source: .stream),
                        restriction: .localOnly(.addressUnknown),
                        affectedWindows: [7],
                        apps: nil
                    )
                ]
            )
        )
        #expect(try mac.database.video.segments(from: day, to: end).count == 2)
        let later = day.addingTimeInterval(600)
        try await mac.backup().turnOn(code: mac.code, now: later)
        _ = try await mac.backup().run(now: later)
        let report = try await mac.backup().copyRecordings(finishedBefore: later)
        #expect(report.uploaded == 1 && report.count == RecordingsCount())
        #expect(mac.drive.names().compactMap(RecordingName.init).map(\.file) == [file])

        let new = mac.folder.appendingPathComponent("new", isDirectory: true)
        let restore = mac.restore(into: new, keys: TestKeys())
        _ = try await restore.run(code: mac.code)
        let database = try #require(
            try RecallDatabase.openExisting(in: new, keyStore: restore.keyStore)
        )
        #expect(try database.video.segments(from: day, to: end).count == 2)
        #expect(await restore.countNotPlaying() == 0)
        mac.drive.signIn(as: "second")
        #expect(await restore.countNotPlaying() == nil)
    }

    @Test func onlyPassingFaultsAreRetried() {
        for error in [
            DriveError.driveFull, .signedOut, .accountChanged, .http(status: 404),
        ] {
            #expect(!DriveBackupStore.isPassing(error))
        }
        for status in [403, 408, 429, 500, 503] {
            #expect(DriveBackupStore.isPassing(DriveError.http(status: status)))
        }
        #expect(DriveBackupStore.isPassing(URLError(.timedOut)))
        #expect(!DriveBackupStore.isPassing(URLError(.cancelled)))
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() { lock.withLock { value = true } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}
