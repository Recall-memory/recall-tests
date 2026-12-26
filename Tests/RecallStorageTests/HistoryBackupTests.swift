import Darwin
import Foundation
import RecallCore
import RecallProcessTestSupport
import Testing

@testable import RecallStorage

private let day = backupDay

@Suite struct HistoryBackupTests {
    @Test func anEmptyMacGetsTheWholeHistoryBackWithOnlyTheCode() async throws {
        let old = try OldMac()
        let receipt = try await old.backup().run(now: day)
        let new = old.newMac()

        let result = try await new.restore(from: old.store)
            .run(code: RecoveryCode(typed: old.code.text.lowercased()))

        #expect(result == RestoredHistory(madeAt: day, bytes: receipt.bytes))
        #expect(try await old.files().filter { $0.contains("part-") }.count > 2)
        let database = try new.open()
        try expectSame(database, as: old.database)
        #expect(
            try Data(contentsOf: new.folder.appendingPathComponent("config.json")) == backupSettings
        )
        let media = try EncryptedFileStore.open(in: new.folder, keyStore: new.keys)
        for segment in try database.audioSegments.segments(from: .distantPast, to: .distantFuture) {
            let target = try media.folder.url(for: segment.file)
            try media.folder.createFolders(for: target)
            try FileManager.default.copyItem(
                at: old.media.folder.url(for: segment.file),
                to: target
            )
            #expect(try media.read(segment.file) == old.media.read(segment.file))
        }
        for name in ["recall.db", "config.json"] {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: new.folder.appendingPathComponent(name).path
            )
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        try database.moments.insert(
            Moment(
                timestamp: day,
                appName: "Notes",
                bundleID: "com.example.notes",
                windowTitle: "After",
                text: "recorded after the restore",
                source: .accessibility
            )
        )
        #expect(try database.moments.search("recorded after").count == 1)
    }

    @Test func nothingReadableLeavesTheMac() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let keys = try RecoveryKeys(from: old.keys)
        let secrets =
            ["Harbor note", "lighthouse", "private.example", "Keep this", old.code.text]
            .map { Data($0.utf8) } + [keys.database, keys.media, old.code.secret]
        for file in try await old.files() {
            let data = try Data(contentsOf: old.store.folder.appendingPathComponent(file))
            for secret in secrets { #expect(data.range(of: secret) == nil, "\(file)") }
        }
    }

    @Test func backingUpLeavesTheLiveHistoryAloneAndCleansUp() async throws {
        let old = try OldMac()
        let before = try FileManager.default.contentsOfDirectory(atPath: old.folder.path)
        _ = try await old.backup().run(now: day)
        let after = try FileManager.default.contentsOfDirectory(atPath: old.folder.path)
        let copy = "recall.db-backup-" + DatabaseUpgrade.stamp(day)
        #expect(Set(after).subtracting(before) == ["recall-backup.lock", copy])
        #expect(Set(before).subtracting(after).isEmpty)
        try old.addMoment(41)
        #expect(try old.database.moments.search("harbor").isEmpty == false)
    }

    @Test func aSafetyCopyIsKeptBeforeTheFirstTablesAreAdded() async throws {
        let old = try OldMac()
        let tables = ["backup_line", "backup_started"]
        for table in tables { #expect(try !Schema.hasTable(table, in: old.database.database)) }
        let version = try old.database.schemaVersion()
        _ = try await old.backup().run(now: day)
        #expect(try Schema.hasTable("backup_line", in: old.database.database))
        #expect(try old.database.schemaVersion() == version)
        let copies = DatabaseUpgrade.backups(in: old.folder)
        #expect(copies.map(\.date) == [day])

        let back = old.root.appendingPathComponent("went-back", isDirectory: true)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: old.folder.appendingPathComponent(try #require(copies.first).name),
            to: back.appendingPathComponent("recall.db")
        )
        let earlier = try RecallDatabase.open(in: back, keyStore: old.keys)
        try expectSame(earlier, as: old.database)
        for table in tables { #expect(try !Schema.hasTable(table, in: earlier.database)) }

        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        #expect(DatabaseUpgrade.backups(in: old.folder).count == 1)
        let deleted = try old.database.deleteRecords(from: day, to: .distantFuture)
        #expect(deleted.backups.count == 1)
        #expect(DatabaseUpgrade.backups(in: old.folder).isEmpty)
    }

    @Test func noTableIsAddedWhenTheSafetyCopyFails() async throws {
        let old = try OldMac()
        let taken = old.folder.appendingPathComponent(
            "recall.db-backup-" + DatabaseUpgrade.stamp(day)
        )
        try Data("someone else's".utf8).write(to: taken)
        await #expect(throws: CocoaError.self) { _ = try await old.backup().run(now: day) }
        #expect(try Data(contentsOf: taken) == Data("someone else's".utf8))
        #expect(try !Schema.hasTable("backup_line", in: old.database.database))
        #expect(try await old.files().isEmpty)
        #expect(try old.database.moments.count() == 40)
    }

    @Test func aNewBackupReplacesTheOldOneAndNothingItDidNotMake() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let first = Set(try await old.files())
        let names = try old.names()
        let stray = old.root.appendingPathComponent("stray")
        try Data("half".utf8).write(to: stray)
        let unknown = names.part(0, of: UUID())
        try await old.store.put(stray, as: unknown)
        try await old.store.put(stray, as: "backup/someone-else/x/history/part-000000")
        try old.addMoment(99)

        let receipt = try await old.backup().run(now: day.addingTimeInterval(60))

        #expect(receipt.leftovers.isEmpty)
        let second = Set(try await old.files())
        #expect(second.contains("backup/someone-else/x/history/part-000000"))
        #expect(second.contains(unknown))
        #expect(first.intersection(second).allSatisfy { names.holds($0, as: .keys) })
        #expect(second.filter { names.backupID(ofManifest: $0) != nil }.count == 1)
        let new = old.newMac()
        let result = try await new.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == day.addingTimeInterval(60))
        try expectSame(try new.open(), as: old.database)
    }

    @Test func unfinishedBackupsNeverPileUp() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let good = Set(try await old.files())
        for round in 1...6 {
            await #expect(throws: BackupStop.self) {
                _ = try await old.backup(to: UnfinishedStore(inner: old.store)).run(now: day)
            }
            let files = Set(try await old.files())
            #expect(good.isSubset(of: files), "round \(round)")
            #expect(files.count == 2 * good.count - 2, "round \(round)")
        }
        #expect(try await old.backup().run(now: day).leftovers.isEmpty)
        #expect(try await old.files().count == good.count)
    }

    @Test func aStoreThatRefusesDeletesNeverHoldsMoreThanTwoBackups() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let one = try await old.files().count
        let keeping = KeepingStore(inner: old.store)
        #expect(try await !old.backup(to: keeping).run(now: day).leftovers.isEmpty)
        for _ in 0..<3 {
            await #expect(throws: HistoryBackupError.cannotRemoveOldFiles) {
                _ = try await old.backup(to: keeping).run(now: day)
            }
        }
        #expect(try await old.files().count == 2 * one - 1)
        #expect(try await old.backup().run(now: day).leftovers.isEmpty)
        #expect(try await old.files().count == one)
        _ = try await old.newMac().restore(from: old.store).run(code: old.code)
    }

    @Test func aBackupThatStopsAnywhereNeverSpoilsTheLastGoodOne() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        try old.addMoment(77)
        var finished = false
        var stops = 0
        while !finished {
            let failing = FailingStore(inner: old.store, calls: Calls(stops))
            do {
                let receipt = try await old.backup(to: failing).run(now: day)
                finished = receipt.leftovers.isEmpty
            } catch BackupStop.now {}
            let new = old.newMac("after-\(stops)")
            _ = try await new.restore(from: old.store).run(code: old.code)
            let count = try new.open().moments.count()
            #expect(count == 40 || count == 41)
            stops += 1
            try #require(stops < 200)
        }
        #expect(stops > 6)
        #expect(
            !FileManager.default.fileExists(
                atPath: old.folder.appendingPathComponent("backup-staging").path
            )
        )
    }

    @Test(arguments: [nil, HistoryRestore.Step.databasePlaced, .mediaKeySaved])
    func aRestoredClipWithoutWordsIsLeftAsDone(stoppedAt step: HistoryRestore.Step?) async throws {
        let old = try OldMac()
        let start = day.addingTimeInterval(600)
        let file = try old.media.write(
            Data("late".utf8),
            kind: .audio,
            startedAt: start,
            fileExtension: "m4a"
        )
        let clip = try old.database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: file,
                startedAt: start,
                endedAt: start.addingTimeInterval(30),
                bytes: 4
            )
        )
        func rows(_ database: RecallDatabase) throws -> [String] {
            let statement = try database.database.prepare(
                "SELECT audio_segment_id, text FROM transcript_segments ORDER BY id"
            )
            var rows: [String] = []
            while try statement.step() {
                rows.append("\(statement.int64(at: 0)): \(statement.string(at: 1) ?? "nothing")")
            }
            return rows
        }
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        if let step {
            var stopping = new.restore(from: old.store)
            stopping.reached = { if $0 == step { throw BackupStop.now } }
            await #expect(throws: BackupStop.self) { _ = try await stopping.run(code: old.code) }
        }
        let restored = try await new.restore(from: old.store).run(code: old.code)
        let note = new.folder.appendingPathComponent(UnfinishedRestore.fileName)
        #expect(!FileManager.default.fileExists(atPath: note.path))
        let database = try new.open()
        #expect(restored.clipsWithoutWords == 1 && restored.madeAt == day)
        #expect(try database.transcripts.pendingAudioSegments().isEmpty)
        #expect(try rows(database) == rows(old.database) + ["\(try #require(clip.id)): "])
        #expect(try old.database.transcripts.pendingAudioSegments().map(\.id) == [clip.id])
    }

    @Test func aRestoreThatLosesTheConnectionChangesNothingAndCanRunAgain() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        var stops = 0
        while true {
            let failing = FailingStore(inner: old.store, calls: Calls(stops))
            do {
                _ = try await new.restore(from: failing).run(code: old.code)
                break
            } catch BackupStop.now {
                #expect(new.isUntouched)
            }
            stops += 1
            try #require(stops < 200)
        }
        #expect(stops > 3)
        try expectSame(try new.open(), as: old.database)
    }

    @Test(arguments: HistoryRestore.Step.allCases)
    func aRestoreStoppedAtAnyStepFinishesOnTheNextTry(step: HistoryRestore.Step) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        var stopping = new.restore(from: old.store)
        stopping.reached = { if $0 == step { throw BackupStop.now } }
        await #expect(throws: BackupStop.self) { _ = try await stopping.run(code: old.code) }
        let staging = new.folder.appendingPathComponent("backup-staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("left behind".utf8).write(to: staging.appendingPathComponent("recall.db"))

        switch step {
        case .downloaded, .checked, .replayed, .settingsSaved:
            #expect(try new.keys.readKey(named: .database) == nil)
            #expect(try new.keys.readKey(named: .media) == nil)
        case .databasePlaced, .mediaKeySaved:
            let path = new.folder.appendingPathComponent("recall.db").path
            #expect(throws: StorageError.keyMissingForExistingDatabase(path: path)) {
                try RecallDatabase.open(in: new.folder, keyStore: new.keys)
            }
            #expect(try new.keys.readKey(named: .database) == nil)
        case .databaseKeySaved:
            _ = try EncryptedFileStore.open(in: new.folder, keyStore: new.keys)
            try expectSame(try new.open(), as: old.database)
        }

        if step == .databaseKeySaved {
            await #expect(throws: HistoryBackupError.historyAlreadyHere) {
                _ = try await new.restore(from: old.store).run(code: old.code)
            }
        } else {
            _ = try await new.restore(from: old.store).run(code: old.code)
        }

        try expectSame(try new.open(), as: old.database)
        let kept = try Data(contentsOf: new.folder.appendingPathComponent("config.json"))
        #expect(kept == backupSettings)
        #expect(try RecoveryKeys(from: new.keys) == RecoveryKeys(from: old.keys))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test func aKeychainErrorPartwayNeverLetsRecallStartOver() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        for refused in [KeyName.media, .database] {
            let new = old.newMac("refuses-\(refused.rawValue)")
            let keys = RefusingKeys(inner: new.keys, refused: refused)
            await #expect(throws: BackupStop.self) {
                _ = try await HistoryRestore(
                    store: old.store,
                    dataDirectory: new.folder,
                    keyStore: keys
                ).run(code: old.code)
            }
            #expect(throws: StorageError.self) {
                try RecallDatabase.open(in: new.folder, keyStore: new.keys)
            }
            let result = try await new.restore(from: old.store).run(code: old.code)
            #expect(result.madeAt == day)
            try expectSame(try new.open(), as: old.database)
        }
    }

    @Test func aMacThatOnlyLostItsKeysGetsThemBackAndKeepsNewerHistory() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let copy = old.newMac("lost-keys")
        try FileManager.default.createDirectory(
            at: copy.folder,
            withIntermediateDirectories: true
        )
        try old.addMoment(500)
        let staging = copy.folder.appendingPathComponent("recall.db")
        _ = try old.database.copyForBackup(
            to: staging,
            key: RecoveryKeys(from: old.keys).database,
            freeBytes: plentyOfSpace
        )
        let result = try await copy.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == nil)
        #expect(try copy.open().moments.count() == 41)
    }

    @Test(arguments: [false, true])
    func aLeftoverJournalIsKeptAndStopsTheRestore(emptyDatabase: Bool) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        let decoy = try OldMac(moments: 3)
        try FileManager.default.createDirectory(at: new.folder, withIntermediateDirectories: true)
        let journal = try Data(contentsOf: decoy.folder.appendingPathComponent("recall.db-wal"))
        #expect(!journal.isEmpty)
        if emptyDatabase {
            try Data().write(to: new.folder.appendingPathComponent("recall.db"))
        }
        for suffix in ["-wal", "-journal"] {
            let file = new.folder.appendingPathComponent("recall.db" + suffix)
            try journal.write(to: file)
            await #expect(throws: HistoryBackupError.historyAlreadyHere) {
                _ = try await new.restore(from: old.store).run(code: old.code)
            }
            #expect(try Data(contentsOf: file) == journal)
            #expect(try new.keys.readKey(named: .database) == nil)
            #expect(
                !FileManager.default.fileExists(
                    atPath: new.folder.appendingPathComponent("config.json").path
                )
            )
            try Data().write(to: file)
        }
        _ = try await new.restore(from: old.store).run(code: old.code)
        try expectSame(try new.open(), as: old.database)
    }

    @Test func aMacWithHistoryOrOtherKeysIsNeverOverwritten() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)

        let busy = try OldMac(moments: 3)
        let onBusy = HistoryRestore(
            store: old.store,
            dataDirectory: busy.folder,
            keyStore: busy.keys
        )
        await #expect(throws: HistoryBackupError.otherKeysHere) {
            _ = try await onBusy.run(code: old.code)
        }
        #expect(try busy.database.moments.count() == 3)

        let before = old.root.appendingPathComponent("before", isDirectory: true)
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: true)
        _ = try old.database.copyForBackup(
            to: before.appendingPathComponent(RecallDatabase.fileName),
            key: try RecoveryKeys(from: old.keys).database,
            freeBytes: { _ in .max }
        )
        await #expect(throws: HistoryBackupError.historyAlreadyHere) {
            _ = try await HistoryRestore(
                store: old.store,
                dataDirectory: old.folder,
                keyStore: old.keys
            ).run(code: old.code)
        }
        try expectSame(old.database, as: RecallDatabase.open(in: before, keyStore: old.keys))

        let fresh = old.newMac()
        let original = try fresh.keys.loadOrCreateKey(named: .media)
        await #expect(throws: HistoryBackupError.otherKeysHere) {
            _ = try await fresh.restore(from: old.store).run(code: old.code)
        }
        #expect(try fresh.keys.readKey(named: .media) == original)
        #expect(try fresh.keys.readKey(named: .database) == nil)
    }

    @Test func aDatabaseSomeoneIsUsingIsNotReplaced() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        let keys = try RecoveryKeys(from: old.keys)
        _ = try new.keys.addKey(keys.database, named: .database)
        let running = try RecallDatabase.open(in: new.folder, keyStore: new.keys)
        await #expect(throws: HistoryBackupError.databaseInUse) {
            _ = try await new.restore(from: old.store).run(code: old.code)
        }
        _ = try running.pins.insert(Pin(time: day, app: "Notes", title: "Still works"))
        #expect(try running.pins.newest().count == 1)
    }

    @Test func aWrongCodeOrNoBackupChangesNothing() async throws {
        let old = try OldMac()
        let new = old.newMac()
        await #expect(throws: HistoryBackupError.noBackup) {
            _ = try await new.restore(from: old.store).run(code: old.code)
        }
        _ = try await old.backup().run(now: day)
        await #expect(throws: RecoveryKeysError.wrongCode) {
            _ = try await new.restore(from: old.store).run(code: RecoveryCode())
        }
        #expect(new.isUntouched)
    }

    @Test func everyDamagedOrMissingFileIsNoticedBeforeAnythingIsSaved() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let names = try await old.files()
        #expect(names.count > 4)
        for name in names {
            let url = old.store.folder.appendingPathComponent(name)
            let good = try Data(contentsOf: url)
            let changes: [(inout Data) -> Void] = [
                { $0[$0.count / 2] ^= 1 }, { $0 = $0.dropLast() }, { $0 = Data() },
                { $0 = Data(repeating: 0, count: $0.count) },
            ]
            for change in changes {
                try old.damage(name, change)
                let new = old.newMac()
                await #expect(throws: (any Error).self, "\(name)") {
                    _ = try await new.restore(from: old.store).run(code: old.code)
                }
                #expect(new.isUntouched)
            }
            try FileManager.default.removeItem(at: url)
            let new = old.newMac()
            await #expect(throws: (any Error).self, "\(name)") {
                _ = try await new.restore(from: old.store).run(code: old.code)
            }
            #expect(new.isUntouched)
            try good.write(to: url)
        }
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        try expectSame(try new.open(), as: old.database)
    }

    @Test func aBackupFromANewerRecallAsksForAnUpdate() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let keys = try RecoveryKeys(from: old.keys)
        let name = try #require(try await old.files().first { $0.hasSuffix("/manifest") })
        let url = old.store.folder.appendingPathComponent(name)
        let manifest = try BackupManifest.open(Data(contentsOf: url), with: keys)
        var newerSchema = manifest
        newerSchema.schema = Schema.latestVersion + 1
        var newerFormat = manifest
        newerFormat.format = BackupManifest.currentFormat + 1
        var newerSettings = manifest
        newerSettings.settings = Data(#"{"addedInALaterVersion": true}"#.utf8)
        for changed in [newerSchema, newerFormat, newerSettings] {
            try changed.sealed(with: keys).write(to: url)
            let new = old.newMac()
            await #expect(throws: HistoryBackupError.madeByNewerRecall) {
                _ = try await new.restore(from: old.store).run(code: old.code)
            }
            #expect(new.isUntouched)
        }
        try manifest.sealed(with: keys, version: 2).write(to: url)
        await #expect(throws: HistoryBackupError.madeByNewerRecall) {
            _ = try await old.newMac().restore(from: old.store).run(code: old.code)
        }
        try newerFormat.sealed(with: keys).write(to: url)
        await #expect(throws: HistoryBackupError.madeByNewerRecall) {
            _ = try await old.backup().run(now: day)
        }
        #expect(try await old.files().contains(name))
    }

    @Test(arguments: [0, 4, 40])
    func aDamagedManifestDoesNotBlockTheNextBackup(byte: Int) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let name = try #require(try await old.files().first { $0.hasSuffix("/manifest") })
        try old.damage(name) { $0[byte] ^= 1 }
        await #expect(throws: HistoryBackupError.damaged) {
            _ = try await old.newMac().restore(from: old.store).run(code: old.code)
        }
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        #expect(try await !old.files().contains(name))
        let new = old.newMac()
        let result = try await new.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == day.addingTimeInterval(60))
    }

    @Test func aFinishedBackupStaysWhenOnlyItsManifestIsNotListed() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let files = Set(try await old.files())
        let manifest = try #require(files.first { $0.hasSuffix("/manifest") })
        let failing = ForgetfulStore(inner: old.store, hidden: manifest, takesParts: false)
        _ = try old.database.deleteRecords(
            from: day.addingTimeInterval(3),
            to: day.addingTimeInterval(6)
        )
        for round in 1...2 {
            await #expect(throws: BackupStop.self) {
                _ = try await old.backup(to: failing).run(
                    now: day.addingTimeInterval(Double(round) * 60)
                )
            }
            #expect(try await files.isSubset(of: old.files()))
        }
        let first = old.newMac()
        let result = try await first.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == day && result.deletionsReplayed == 1)
        try expectSame(try first.open(), as: old.database)

        let line = try old.database.backupLine()
        let working = ForgetfulStore(inner: old.store, hidden: manifest, takesParts: true)
        #expect(
            try await old.backup(to: working).run(now: day.addingTimeInterval(180))
                .leftovers.isEmpty
        )
        let earlier = files.filter { $0.contains("/history/") }
        #expect(try await earlier.isDisjoint(with: old.files()))
        _ = try await old.backup().run(now: day.addingTimeInterval(240))
        #expect(try old.database.backupLine() == line)
        #expect(try await old.files().count { $0.hasSuffix("/manifest") } == 1)
        let new = old.newMac("later")
        _ = try await new.restore(from: old.store).run(code: old.code)
        try expectSame(try new.open(), as: old.database)
    }

    @Test func aBackupThatWasOutOfSightIsStillRemovedLater() async throws {
        let old = try OldMac()
        for round in 0..<3 {
            _ = try await old.backup().run(now: day.addingTimeInterval(Double(round)))
        }
        let away = old.root.appendingPathComponent("away", isDirectory: true)
        try FileManager.default.moveItem(at: old.store.folder, to: away)
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        let elsewhere = FolderBackupStore(folder: away)
        let hidden = try await elsewhere.list()
        for file in hidden {
            let target = old.store.folder.appendingPathComponent(file.name)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(
                at: away.appendingPathComponent(file.name),
                to: target
            )
        }
        let line = try old.database.backupLine()
        let new = old.newMac()
        let result = try await new.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == day.addingTimeInterval(60))

        _ = try await old.backup().run(now: day.addingTimeInterval(120))

        #expect(try old.database.backupLine() == line)
        #expect(try await old.files().count { $0.hasSuffix("/manifest") } == 1)
        #expect(try old.database.startedBackups().count == 1)
    }

    @Test(arguments: [0, 1, 2, 3])
    func anOlderBackupThatReturnsNeverCountsAsTheNewest(spoiled: Int) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        for round in 0..<spoiled {
            await #expect(throws: HistoryBackupError.incomplete) {
                _ = try await old.backup(to: ShorteningStore(inner: old.store))
                    .run(now: day.addingTimeInterval(Double(round + 1)))
            }
        }
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        let away = old.root.appendingPathComponent("away", isDirectory: true)
        try FileManager.default.moveItem(at: old.store.folder, to: away)
        try old.addMoment(500)
        _ = try await old.backup().run(now: day.addingTimeInterval(120))
        let hidden = FolderBackupStore(folder: away)
        for file in try await hidden.list() where file.name.contains("/history/") {
            try await old.store.put(away.appendingPathComponent(file.name), as: file.name)
        }
        let new = old.newMac()
        let result = try await new.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == day.addingTimeInterval(120))
        try expectSame(try new.open(), as: old.database)
    }

    @Test func aNumberIsNotUsedAgainAfterItsBackupWasDamagedAndRemoved() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let first = try #require(try old.database.startedBackups().first)
        let kept = old.root.appendingPathComponent("kept", isDirectory: true)
        try FileManager.default.copyItem(at: old.store.folder, to: kept)
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        let second = try #require(try old.database.startedBackups().last)
        let aside = old.root.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.copyItem(at: old.store.folder, to: aside)
        for file in try await FolderBackupStore(folder: kept).list() {
            try await old.store.put(kept.appendingPathComponent(file.name), as: file.name)
        }
        try old.database.database.execute(
            "INSERT INTO backup_started (position, id, deletions) VALUES (1, '\(first.uuidString)', 0)"
        )
        try old.damage(try old.names().manifest(second)) { $0[40] ^= 1 }
        try old.addMoment(500)
        _ = try await old.backup().run(now: day.addingTimeInterval(120))
        for file in try await FolderBackupStore(folder: aside).list()
        where file.name.contains("/history/") {
            try await old.store.put(aside.appendingPathComponent(file.name), as: file.name)
        }
        let new = old.newMac()
        let result = try await new.restore(from: old.store).run(code: old.code)
        #expect(result.madeAt == day.addingTimeInterval(120))
        try expectSame(try new.open(), as: old.database)
    }

    @Test func aHelperThatStartsMeanwhileDoesNotKeepTheLock() throws {
        let folder = try makeTemporaryFolder("lock")
        defer { try? FileManager.default.removeItem(at: folder) }
        let staging = try BackupStaging(in: folder)
        #expect(throws: HistoryBackupError.anotherIsRunning) { _ = try BackupStaging(in: folder) }
        let inherited = dup(staging.descriptor)
        try #require(inherited >= 0)
        defer { close(inherited) }
        staging.finish()
        try BackupStaging(in: folder).finish()
    }

    @Test func anEmptyHistoryAlsoGetsASafetyCopyBeforeTheTables() async throws {
        let old = try OldMac(moments: 0)
        let folder = old.root.appendingPathComponent("empty", isDirectory: true)
        let empty = try RecallDatabase.open(in: folder, keyStore: old.keys)
        _ = try await old.backup(from: empty, in: folder).run(now: day)
        #expect(DatabaseUpgrade.backups(in: folder).map(\.date) == [day])
    }

    @Test func everyRestoreKeepsTheSettingsItReplaces() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        try FileManager.default.createDirectory(
            at: new.folder,
            withIntermediateDirectories: true
        )
        let mine = Data(#"{"excludedHosts": ["mine.example"]}"#.utf8)
        let settings = new.folder.appendingPathComponent("config.json")
        try mine.write(to: settings)
        var stopping = new.restore(from: old.store)
        stopping.reached = { if $0 == .settingsSaved { throw BackupStop.now } }
        await #expect(throws: BackupStop.self) { _ = try await stopping.run(code: old.code) }
        let changed = Data(#"{"excludedHosts": ["changed.example"]}"#.utf8)
        try changed.write(to: old.folder.appendingPathComponent("config.json"))
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        _ = try await new.restore(from: old.store).run(code: old.code)
        #expect(try Data(contentsOf: settings) == changed)
        let kept = ["config-before-restore.json", "config-before-restore-2.json"]
        #expect(
            try kept.map { try Data(contentsOf: new.folder.appendingPathComponent($0)) }
                == [mine, backupSettings]
        )
    }

    @Test func theOldAndNewMacNeverRemoveEachOthersHistory() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let database = try new.open()
        for index in 100..<103 { try old.addMoment(index) }
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        _ = try database.pins.insert(Pin(time: day, app: "Notes", title: "From the new Mac"))
        for _ in 0..<2 {
            _ = try await old.backup(from: database, in: new.folder).run(
                now: day.addingTimeInterval(120)
            )
            _ = try await old.backup().run(now: day.addingTimeInterval(180))
        }

        let choices = try await old.newMac("look").restore(from: old.store)
            .choices(code: old.code)
        #expect(choices.map(\.madeAt) == [180, 120].map(day.addingTimeInterval))
        await #expect(throws: HistoryBackupError.severalHistories(choices, unreadable: 0)) {
            _ = try await old.newMac("unsure").restore(from: old.store).run(code: old.code)
        }
        for (choice, expected) in zip(choices, [old.database, database]) {
            let again = old.newMac("choice-\(choice.id)")
            let result = try await again.restore(from: old.store)
                .run(code: old.code, choosing: choice.id)
            #expect(result.madeAt == choice.madeAt)
            try expectSame(try again.open(), as: expected)
        }
    }

    @Test func aNewMacKeepsTheBackupItCameFromUntilAsked() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let first = try await old.files()
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let database = try new.open()
        let backup = try old.backup(from: database, in: new.folder)
        await #expect(throws: HistoryBackupError.noOwnBackup) {
            try await backup.removeRestoredBackup()
        }
        #expect(try await backup.run(now: day.addingTimeInterval(60)).leftovers.isEmpty)
        #expect(try await Set(old.files()).isSuperset(of: first))
        let newer = UUID()
        let manifest = old.root.appendingPathComponent("newer")
        try Data("newer".utf8).write(to: manifest)
        try await old.store.put(manifest, as: old.names().manifest(newer))
        await #expect(throws: grew(OtherBackups(finished: [newer]))) {
            try await backup.removeRestoredBackup(knowing: OtherBackups(finished: [UUID()]))
        }
        #expect(try await Set(old.files()).isSuperset(of: first))
        #expect(try database.restoredBackup() != nil)
        try await backup.removeRestoredBackup()
        #expect(try await Set(old.files()).isDisjoint(with: first))
        #expect(try database.restoredBackup() == nil)
        try await backup.removeRestoredBackup()
        let last = old.newMac("last")
        _ = try await last.restore(from: old.store).run(code: old.code)
        try expectSame(try last.open(), as: database)
    }

    @Test(arguments: [false, true])
    func aCopiedDataFolderGetsItsOwnBackup(copyGoesFirst: Bool) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let folder = old.root.appendingPathComponent("copied", isDirectory: true)
        try FileManager.default.copyItem(at: old.folder, to: folder)
        let copied = try RecallDatabase.open(in: folder, keyStore: old.keys)
        try old.addMoment(200)
        _ = try copied.pins.insert(Pin(time: day, app: "Notes", title: "Only in the copy"))
        let first = try old.backup()
        let second = try old.backup(from: copied, in: folder)
        for round in 1...3 {
            for backup in copyGoesFirst ? [second, first] : [first, second] {
                _ = try await backup.run(now: day.addingTimeInterval(Double(round)))
            }
        }
        #expect(try copied.backupLine().id != old.database.backupLine().id)
        let choices = try await old.newMac("look").restore(from: old.store)
            .choices(code: old.code)
        #expect(choices.count == 2)
        for (database, name) in [(old.database, "a"), (copied, "b")] {
            let line = try database.backupLine().id
            let new = old.newMac(name)
            _ = try await new.restore(from: old.store).run(code: old.code, choosing: line)
            try expectSame(try new.open(), as: database)
        }
        #expect(try await old.files().count { $0.hasSuffix("/manifest") } == 2)
    }

    @Test func aCopyThatBacksUpAtTheSameTimeKeepsBothHistories() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let folder = old.root.appendingPathComponent("copied", isDirectory: true)
        try FileManager.default.copyItem(at: old.folder, to: folder)
        let copied = try RecallDatabase.open(in: folder, keyStore: old.keys)
        try old.addMoment(200)
        let line = try old.database.backupLine().id
        let other = try old.backup(from: copied, in: folder)
        let busy = InterruptingStore(inner: old.store, after: 1) {
            _ = try await other.run(now: day.addingTimeInterval(30))
        }
        _ = try await old.backup(to: busy).run(now: day.addingTimeInterval(60))
        #expect(try old.database.backupLine().id == line)
        let choices = try await old.newMac().restore(from: old.store).choices(code: old.code)
        #expect(choices.map(\.madeAt) == [60, 30].map(day.addingTimeInterval))
    }

    @Test func aClearedHistoryStaysEmptyFromTheBackupItCameFromToo() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let first = Set(try await old.files())
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let database = try new.open()
        _ = try database.deleteRecords(from: .distantPast, to: .distantFuture)
        _ = try await old.backup(from: database, in: new.folder).run(
            now: day.addingTimeInterval(30)
        )
        #expect(first.isSubset(of: try await old.files()))
        let choices = try await old.newMac("look").restore(from: old.store)
            .choices(code: old.code)
        #expect(choices.count == 2)
        for choice in choices {
            let last = old.newMac("last-\(choice.id)")
            _ = try await last.restore(from: old.store).run(code: old.code, choosing: choice.id)
            #expect(try last.open().moments.count() == 0)
        }
    }

    @Test(arguments: [false, true])
    func aDamagedLiveDatabaseNeverReplacesAGoodBackup(hasBackup: Bool) async throws {
        let old = try OldMac()
        if hasBackup { _ = try await old.backup().run(now: day) }
        let before = try await old.files()
        let folder = old.root.appendingPathComponent("damaged", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("recall.db")
        _ = try old.database.copyForBackup(
            to: file,
            key: RecoveryKeys(from: old.keys).database,
            freeBytes: plentyOfSpace
        )
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: file)
        let damaged = try RecallDatabase.open(in: folder, keyStore: old.keys)
        await #expect(throws: HistoryBackupError.localHistoryDamaged) {
            _ = try await old.backup(from: damaged, in: folder).run(now: day)
        }
        #expect(try await old.files() == before)
        #expect(DatabaseUpgrade.backups(in: folder).isEmpty)
        if !hasBackup {
            #expect(try !Schema.hasTable("backup_line", in: damaged.database))
        }
    }

    @Test func aStoreThatFillsUpKeepsTheLastGoodBackup() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let full = FullStore(inner: old.store)
        await #expect(throws: POSIXError.self) {
            _ = try await old.backup(to: full).run(now: day.addingTimeInterval(60))
        }
        let staging = old.folder.appendingPathComponent("backup-staging").path
        #expect(!FileManager.default.fileExists(atPath: staging))
        let new = old.newMac()
        #expect(try await new.restore(from: old.store).run(code: old.code).madeAt == day)
    }

    @Test func aDeletionRightAfterTheSafetyCopyRemovesItAndAddsNoTables() throws {
        let old = try OldMac()
        let key = try RecoveryKeys(from: old.keys).database
        let other = try RecallDatabase.open(in: old.folder, keyStore: old.keys)
        var deleted: DeletedRecords?
        #expect(throws: (any Error).self) {
            try old.keepSafetyCopy(key: key) {
                deleted = try other.deleteRecords(from: day, to: .distantFuture)
            }
        }
        let name = "recall.db-backup-" + DatabaseUpgrade.stamp(day)
        #expect(deleted?.backups == [name])
        #expect(deleted?.backupErrors == [])
        #expect(try !other.hasPendingBackupRemoval())
        #expect(try !Schema.hasTable("backup_line", in: other.database))
        let left = try FileManager.default.contentsOfDirectory(atPath: old.folder.path)
        #expect(!left.contains { $0.hasPrefix(name) })
    }

    @Test func theSafetyCopyNeverChangesOnceADeletionCanSeeIt() throws {
        let old = try OldMac()
        let key = try RecoveryKeys(from: old.keys).database
        let name = "recall.db-backup-" + DatabaseUpgrade.stamp(day)
        let path = old.folder.appendingPathComponent(name).path
        func identity() throws -> [Int64] {
            var info = stat()
            try #require(lstat(path, &info) == 0)
            return [
                Int64(info.st_ino), info.st_size, Int64(info.st_mtimespec.tv_sec),
                Int64(info.st_mtimespec.tv_nsec),
            ]
        }
        var seen: [Int64] = []
        try old.keepSafetyCopy(key: key) { seen = try identity() }
        #expect(try identity() == seen)
        let left = try FileManager.default.contentsOfDirectory(atPath: old.folder.path)
        #expect(left.filter { $0.hasPrefix(name) } == [name])
        let deleted = try old.database.deleteRecords(from: day, to: .distantFuture)
        #expect(deleted.backups == [name] && deleted.backupErrors.isEmpty)
    }

    @Test func aFailureAfterTheSafetyCopyLeavesNoneBehind() throws {
        let old = try OldMac()
        let key = try RecoveryKeys(from: old.keys).database
        #expect(throws: BackupStop.self) {
            try old.keepSafetyCopy(key: key) { throw BackupStop.now }
        }
        #expect(DatabaseUpgrade.backups(in: old.folder).isEmpty)
    }

    @Test func aDatabaseThatWentBackInTimeKeepsTheNewerBackup() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let known = try old.database.startedBackups()
        try old.addMoment(300)
        _ = try await old.backup().run(now: day.addingTimeInterval(60))
        try old.forgetEveryBackup()
        for id in known { try old.database.noteBackupStarted(id) }
        _ = try await old.backup().run(now: day.addingTimeInterval(120))
        let choices = try await old.newMac().restore(from: old.store).choices(code: old.code)
        #expect(choices.map(\.madeAt) == [120, 60].map(day.addingTimeInterval))
    }

    @Test(arguments: [0, 1, 2, 3])
    func aNewMacFinishingWhileTheOldMacUploadsBreaksNeither(after parts: Int) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let database = try new.open()
        try old.addMoment(400)
        let other = try old.backup(from: database, in: new.folder)
        let busy = InterruptingStore(inner: old.store, after: parts) {
            _ = try await other.run(now: day.addingTimeInterval(30))
        }
        do {
            _ = try await old.backup(to: busy).run(now: day.addingTimeInterval(60))
        } catch HistoryBackupError.incomplete {
            _ = try await old.backup().run(now: day.addingTimeInterval(60))
        }
        for source in [old.database, database] {
            let line = try source.backupLine().id
            let again = old.newMac("check-\(line)")
            _ = try await again.restore(from: old.store).run(code: old.code, choosing: line)
            try expectSame(try again.open(), as: source)
        }
    }

    private func grew(_ others: OtherBackups, afterRemoval: Bool = false) -> HistoryBackupError {
        .olderBackupGrew(others, afterRemoval: afterRemoval)
    }

    @Test(arguments: [0, 1, 2, 3], [false, true])
    func aBackupTheOldMacIsSendingIsAskedAbout(after parts: Int, hasAgreed: Bool) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let first = try await old.files().filter { $0.contains("/history/") }
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let database = try new.open()
        let other = try old.backup(from: database, in: new.folder)
        _ = try await other.run(now: day.addingTimeInterval(30))
        try old.addMoment(400)
        let busy = InterruptingStore(inner: old.store, after: parts) {
            do {
                try await other.removeRestoredBackup(knowing: OtherBackups())
                #expect(parts == 0)
            } catch HistoryBackupError.olderBackupGrew(let others, afterRemoval: false) {
                #expect(parts > 0 && others.finished.isEmpty && others.unfinished.count == 1)
                #expect(try await Set(old.files()).isSuperset(of: first))
                #expect(try database.restoredBackup() != nil)
                if hasAgreed { try await other.removeRestoredBackup(knowing: others) }
            }
        }
        let isRemoved = hasAgreed || parts == 0
        do {
            _ = try await old.backup(to: busy).run(now: day.addingTimeInterval(60))
            #expect(!isRemoved)
        } catch HistoryBackupError.incomplete {
            #expect(isRemoved)
            _ = try await old.backup().run(now: day.addingTimeInterval(60))
        }
        #expect(try (database.restoredBackup() == nil) == isRemoved)
        for source in [old.database, database] {
            let line = try source.backupLine().id
            let again = old.newMac("check-\(line)")
            _ = try await again.restore(from: old.store).run(code: old.code, choosing: line)
            try expectSame(try again.open(), as: source)
        }
    }

    @Test(arguments: ["a part", "the key file"])
    func theOlderBackupIsNotForgottenWhileAnythingIsLeft(kept: String) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let names = try old.names()
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let database = try new.open()
        _ = try await old.backup(from: database, in: new.folder)
            .run(now: day.addingTimeInterval(30))
        let all = try await old.files()
        let stays = try #require(
            all.first {
                kept == "a part"
                    ? $0.contains("/part-") && $0.hasPrefix(names.base)
                    : names.holds($0, as: .keys)
            }
        )
        let slow = LingeringStore(inner: old.store, name: stays)
        await #expect(throws: HistoryBackupError.cannotRemoveOldFiles) {
            try await old.backup(from: database, in: new.folder, to: slow)
                .removeRestoredBackup(knowing: OtherBackups())
        }
        #expect(try database.restoredBackup() != nil)
        #expect(try await old.files().filter { $0.hasPrefix(names.base) } == [stays])
        try await old.backup(from: database, in: new.folder)
            .removeRestoredBackup(knowing: OtherBackups())
        #expect(try database.restoredBackup() == nil)
        #expect(try await !old.files().contains { $0.hasPrefix(names.base) })
    }

    @Test func anUnreadableBackupFolderIsNotCalledEmpty() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let locked = old.store.folder.appendingPathComponent("backup")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: locked.path
            )
        }
        await #expect(throws: CocoaError.self) {
            _ = try await old.newMac().restore(from: old.store).run(code: old.code)
        }
    }

    @Test func aDamagedLocalDatabaseIsNotBlamedOnTheBackup() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let new = old.newMac()
        try FileManager.default.createDirectory(at: new.folder, withIntermediateDirectories: true)
        let file = new.folder.appendingPathComponent("recall.db")
        _ = try old.database.copyForBackup(
            to: file,
            key: RecoveryKeys(from: old.keys).database,
            freeBytes: plentyOfSpace
        )
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count - 2_000] ^= 1
        try bytes.write(to: file)
        await #expect(throws: HistoryBackupError.localHistoryDamaged) {
            _ = try await new.restore(from: old.store).run(code: old.code)
        }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func anEmptyHistoryNeverReplacesAFullBackup() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let folder = old.root.appendingPathComponent("started-over", isDirectory: true)
        let empty = try RecallDatabase.open(in: folder, keyStore: old.keys)
        for _ in 0..<2 {
            _ = try await old.backup(from: empty, in: folder).run(now: day.addingTimeInterval(9))
        }
        let new = old.newMac()
        let restore = new.restore(from: old.store)
        let choices = try await restore.choices(code: old.code)
        let full = try #require(choices.first { $0.madeAt == day })
        _ = try await restore.run(code: old.code, choosing: full.id)
        try expectSame(try new.open(), as: old.database)
    }

    @Test func anUnreadableHistoryIsNeverSkippedSilently() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let name = try #require(try await old.files().first { $0.hasSuffix("/manifest") })
        let folder = old.root.appendingPathComponent("started-over", isDirectory: true)
        let empty = try RecallDatabase.open(in: folder, keyStore: old.keys)
        _ = try await old.backup(from: empty, in: folder).run(now: day)
        try old.damage(name) { $0[$0.count - 1] ^= 1 }
        let restore = old.newMac().restore(from: old.store)
        let choices = try await restore.choices(code: old.code)
        #expect(choices.count == 1)
        await #expect(throws: HistoryBackupError.severalHistories(choices, unreadable: 1)) {
            _ = try await restore.run(code: old.code)
        }
    }

    @Test(arguments: [#"{"excludedHots": []}"#, "{", #"{"storage": {"budgetGB": -4}}"#])
    func aMistakeInTheSettingsKeepsTheLastGoodBackup(broken: String) async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let before = try await old.files()
        try Data(broken.utf8).write(to: old.folder.appendingPathComponent("config.json"))
        await #expect(throws: HistoryBackupError.settingsUnreadable) {
            _ = try await old.backup().run(now: day)
        }
        #expect(try await old.files() == before)
        _ = try await old.newMac().restore(from: old.store).run(code: old.code)
    }

    @Test func missingSettingsKeepTheLastBackupThatHasThem() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let before = try await old.files()
        try SettingsFileMark.keep(in: old.folder)
        try FileManager.default.removeItem(at: old.folder.appendingPathComponent("config.json"))
        await #expect(throws: HistoryBackupError.settingsMissing) {
            _ = try await old.backup().run(now: day)
        }
        #expect(try await old.files() == before)
        let new = old.newMac()
        _ = try await new.restore(from: old.store).run(code: old.code)
        let kept = try Data(contentsOf: new.folder.appendingPathComponent("config.json"))
        #expect(kept == backupSettings)
    }

    @Test func aDamagedKeyFileIsRepairedByTheNextBackup() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let name = try #require(try await old.files().first { $0.contains("/keys/") })
        try old.damage(name) { $0[60] ^= 1 }
        await #expect(throws: HistoryBackupError.noReadableKeyFile) {
            _ = try await old.newMac().restore(from: old.store).run(code: old.code)
        }
        _ = try await old.backup().run(now: day)
        _ = try await old.newMac().restore(from: old.store).run(code: old.code)
    }

    @Test func aStoreThatSpoilsTheNewFilesKeepsTheOldBackup() async throws {
        for suffix in ["/manifest", "part-000000"] {
            let old = try OldMac()
            _ = try await old.backup().run(now: day)
            let spoiling = SpoilingStore(inner: old.store, suffix: suffix)
            await #expect(throws: HistoryBackupError.incomplete) {
                _ = try await old.backup(to: spoiling).run(now: day.addingTimeInterval(60))
            }
            #expect(try await old.files().count { $0.hasSuffix("/manifest") } == 2)
            let new = old.newMac()
            let result = try await new.restore(from: old.store).run(code: old.code)
            #expect(result.madeAt == day)
            #expect(result.damagedBackups == 1)
        }
    }

    @Test func aHugeFileFromTheStoreIsRefusedBeforeItIsRead() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        for part in ["/keys/", "/manifest"] {
            let name = try #require(try await old.files().first { $0.contains(part) })
            let url = old.store.folder.appendingPathComponent(name)
            let good = try Data(contentsOf: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 1 << 40)
            try handle.close()
            await #expect(throws: HistoryBackupError.self) {
                _ = try await old.newMac().restore(from: old.store).run(code: old.code)
            }
            try good.write(to: url)
        }
    }

    @Test func twoMacsKeepSeparateBackupsInOnePlace() async throws {
        let first = try OldMac(moments: 5)
        let second = try OldMac(moments: 9)
        for _ in 0..<2 {
            _ = try await first.backup().run(now: day)
            _ = try await second.backup(to: first.store).run(now: day)
        }
        for (mac, count) in [(first, 5), (second, 9)] {
            let new = mac.newMac()
            _ = try await new.restore(from: first.store).run(code: mac.code)
            #expect(try new.open().moments.count() == count)
        }
    }

    @Test func aReplacedCodeRemovesTheOldKeyFile() async throws {
        let old = try OldMac()
        _ = try await old.backup().run(now: day)
        let code = RecoveryCode()
        var replaced = HistoryBackup(
            database: old.database,
            dataDirectory: old.folder,
            keys: try RecoveryKeys(from: old.keys),
            lockedKeys: try RecoveryKeys(from: old.keys).locked(with: code),
            store: old.store
        )
        replaced.freeBytes = plentyOfSpace
        _ = try await replaced.run(now: day)
        #expect(try await old.files().filter { $0.contains("/keys/") }.count == 1)
        await #expect(throws: RecoveryKeysError.wrongCode) {
            _ = try await old.newMac().restore(from: old.store).run(code: old.code)
        }
        _ = try await old.newMac().restore(from: old.store).run(code: code)
    }

    @Test func aKeyFileForOtherKeysIsRefusedBeforeAnythingIsSent() async throws {
        let old = try OldMac()
        let other = try RecoveryKeys(database: DatabaseKey.random(), media: DatabaseKey.random())
        let wrongFile = HistoryBackup(
            database: old.database,
            dataDirectory: old.folder,
            keys: try RecoveryKeys(from: old.keys),
            lockedKeys: try other.locked(with: old.code),
            store: old.store
        )
        await #expect(throws: HistoryBackupError.keysDoNotMatch) { _ = try await wrongFile.run() }
        let wrongKeys = HistoryBackup(
            database: old.database,
            dataDirectory: old.folder,
            keys: other,
            lockedKeys: try other.locked(with: old.code),
            store: old.store
        )
        await #expect(throws: HistoryBackupError.keysDoNotMatch) { _ = try await wrongKeys.run() }
        #expect(try await old.files().isEmpty)
    }

    @Test func aBackupWaitsForAnUnfinishedScrub() async throws {
        let old = try OldMac()
        try old.database.markPurgePending()
        await #expect(throws: HistoryBackupError.deletionUnfinished) {
            _ = try await old.backup().run()
        }
        #expect(try await old.files().isEmpty)
        _ = try old.database.finishPendingPurge()
        _ = try await old.backup().run()
    }

    @Test func onlyOneBackupRunsAtATime() async throws {
        let old = try OldMac()
        let held = try BackupStaging(in: old.folder)
        try Data("busy".utf8).write(to: held.url("recall.db"))
        await #expect(throws: HistoryBackupError.anotherIsRunning) {
            _ = try await old.backup().run()
        }
        #expect(try Data(contentsOf: held.url("recall.db")) == Data("busy".utf8))
    }

    @Test func aFullDiskStopsARestoreBeforeItDownloads() async throws {
        let old = try OldMac()
        let bytes = try await old.backup().run().bytes
        let new = old.newMac()
        var restore = new.restore(from: old.store)
        restore.freeBytes = { _ in 1_000 }
        await #expect(
            throws: HistoryBackupError.notEnoughSpace(
                needed: bytes + HistoryRestore.spareBytes,
                available: 1_000
            )
        ) { _ = try await restore.run(code: old.code) }
        #expect(new.isUntouched)
    }

    @Test func recordingGoesOnDuringABackup() async throws {
        let old = try OldMac(moments: 5)
        let recorder = Recorder(
            database: try RecallDatabase.open(in: old.folder, keyStore: old.keys),
            next: 5
        )
        async let writing = onOwnThread { try recorder.run() }
        defer { recorder.stop() }
        for round in 0..<6 {
            let started = recorder.count
            while recorder.count == started {
                try #require(!recorder.isStopped)
                try await Task.sleep(for: .milliseconds(1))
            }
            let before = try old.database.moments.count()
            _ = try await old.backup().run(now: day.addingTimeInterval(Double(round)))
            let after = try old.database.moments.count()
            let new = old.newMac("round-\(round)")
            _ = try await new.restore(from: old.store).run(code: old.code)
            let database = try new.open()
            let count = try database.moments.count()
            #expect(count >= before && count <= after)
            let titles = try database.moments.search("harbor", limit: count + 1)
                .map(\.moment.windowTitle)
            #expect(Set(titles) == Set((0..<count).map { "Window \($0)" }))
        }
        recorder.stop()
        let written = try await writing
        #expect(try old.database.moments.count() == written)
        #expect(written >= 11)
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private let database: RecallDatabase
    private var next: Int
    private var stopped = false

    init(database: RecallDatabase, next: Int) {
        self.database = database
        self.next = next
    }

    var count: Int { lock.withLock { next } }

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() { lock.withLock { stopped = true } }

    func run() throws -> Int {
        defer { stop() }
        while !isStopped {
            let index = count
            try database.moments.insert(
                Moment(
                    timestamp: day.addingTimeInterval(Double(index)),
                    appName: "Notes",
                    bundleID: "com.example.notes",
                    windowTitle: "Window \(index)",
                    text: "Harbor note \(index)",
                    source: .accessibility
                )
            )
            lock.withLock { next += 1 }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return count
    }
}

private struct UnfinishedStore: BackupStore {
    let inner: FolderBackupStore

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws {
        guard !name.hasSuffix("/manifest") else { throw BackupStop.now }
        try await inner.put(file, as: name)
    }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { try await inner.delete(name) }
}

private struct ForgetfulStore: BackupStore {
    let inner: FolderBackupStore
    let hidden: String
    let takesParts: Bool

    func list() async throws -> [BackupFile] {
        try await inner.list().filter { $0.name != hidden }
    }

    func put(_ file: URL, as name: String) async throws {
        guard takesParts || !name.contains("/history/") else { throw BackupStop.now }
        try await inner.put(file, as: name)
    }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { try await inner.delete(name) }
}

private actor InterruptingStore: BackupStore {
    let inner: FolderBackupStore
    let work: @Sendable () async throws -> Void
    private var left: Int?

    init(
        inner: FolderBackupStore,
        after parts: Int,
        work: @escaping @Sendable () async throws -> Void
    ) {
        self.inner = inner
        self.work = work
        left = parts
    }

    private func interrupt() async throws {
        guard let count = left else { return }
        left = count > 0 ? count - 1 : nil
        if count == 0 { try await work() }
    }

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws {
        if name.contains("/history/") { try await interrupt() }
        try await inner.put(file, as: name)
    }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { try await inner.delete(name) }
}

private struct LingeringStore: BackupStore {
    let inner: FolderBackupStore
    let name: String

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws { try await inner.put(file, as: name) }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws {
        if name != self.name { try await inner.delete(name) }
    }
}

private struct FullStore: BackupStore {
    let inner: FolderBackupStore

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws {
        guard !name.hasSuffix("part-000002") else { throw POSIXError(.ENOSPC) }
        try await inner.put(file, as: name)
    }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { try await inner.delete(name) }
}

private struct KeepingStore: BackupStore {
    let inner: FolderBackupStore

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws { try await inner.put(file, as: name) }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { throw BackupStop.now }
}

private struct SpoilingStore: BackupStore {
    let inner: FolderBackupStore
    let suffix: String

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws {
        guard name.hasSuffix(suffix) else { return try await inner.put(file, as: name) }
        let spoiled = file.appendingPathExtension("spoiled")
        try Data(contentsOf: file).dropLast(9).write(to: spoiled)
        defer { try? FileManager.default.removeItem(at: spoiled) }
        try await inner.put(spoiled, as: name)
    }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { try await inner.delete(name) }
}

private struct RefusingKeys: KeyStore, Sendable {
    let inner: SharedKeys
    let refused: KeyName

    func readKey(named name: KeyName) throws -> Data? { try inner.readKey(named: name) }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        guard name != refused else { throw BackupStop.now }
        return try inner.addKey(key, named: name)
    }
}

private struct ShorteningStore: BackupStore {
    let inner: FolderBackupStore

    func list() async throws -> [BackupFile] { try await inner.list() }

    func put(_ file: URL, as name: String) async throws {
        try await inner.put(file, as: name)
        guard name.hasSuffix("/part-000000") else { return }
        let target = inner.folder.appendingPathComponent(name)
        try Data(contentsOf: target).dropLast().write(to: target)
    }

    func get(_ name: String, to destination: URL) async throws {
        try await inner.get(name, to: destination)
    }

    func delete(_ name: String) async throws { try await inner.delete(name) }
}
