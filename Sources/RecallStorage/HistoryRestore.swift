import CryptoKit
import Darwin
import Foundation
import RecallCore
import SQLCipher

public struct RestoredHistory: Codable, Equatable, Sendable {
    public var madeAt: Date?
    public var bytes: Int64
    public var damagedBackups = 0
    public var deletionsReplayed = 0
    public var clipsWithoutWords = 0
}

public struct HistoryRestore: Sendable {
    package enum Step: String, CaseIterable, Sendable {
        case downloaded, checked, replayed, settingsSaved, databasePlaced, mediaKeySaved,
            databaseKeySaved
    }

    private struct Found {
        var manifests: [BackupNames: [BackupManifest]] = [:]
        var damaged: [BackupNames: Int] = [:]
    }

    static let largestKeyFile: Int64 = 64 * 1024
    static let spareBytes: Int64 = 256 * 1024 * 1024

    let store: any BackupStore
    let directory: URL
    let keyStore: any KeyStore & Sendable
    var freeBytes: @Sendable (URL) -> Int64? = { DatabaseUpgrade.availableBytes(in: $0) }
    package var reached: @Sendable (Step) throws -> Void = { _ in }
    package var placing: @Sendable (URL, UUID, () throws -> Void) throws -> Void = { _, _, place in
        try place()
    }

    public init(
        store: any BackupStore,
        dataDirectory: URL,
        keyStore: any KeyStore & Sendable
    ) {
        self.store = store
        directory = dataDirectory
        self.keyStore = keyStore
    }

    public func choices(code: RecoveryCode) async throws -> [BackupChoice] {
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        let files = try await store.list()
        let keys = try await unlock(code, in: files, staging: staging)
        return Self.choices(in: try await manifests(in: files, keys: keys, staging: staging))
    }

    public func run(code: RecoveryCode, choosing choice: UUID? = nil) async throws
        -> RestoredHistory
    {
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        let files = try await store.list()
        let keys = try await unlock(code, in: files, staging: staging)
        if let finished = try finishEarlierRestore(with: keys) { return finished }
        try requireRoom(for: keys)
        let found = try await manifests(in: files, keys: keys, staging: staging)
        let choices = Self.choices(in: found)
        guard let line = choice ?? choices.first?.id else {
            throw found.damaged.isEmpty ? HistoryBackupError.noBackup : .damaged
        }
        let unreadable = found.damaged.keys.count { found.manifests[$0] == nil }
        guard choice != nil || choices.count + unreadable < 2 else {
            throw HistoryBackupError.severalHistories(choices, unreadable: unreadable)
        }
        let names = BackupNames(owner: keys.fingerprint, line: line)
        var damaged = found.damaged[names] ?? 0
        var failure = HistoryBackupError.noBackup
        for manifest in (found.manifests[names] ?? []).sorted(by: { $0.number > $1.number }) {
            do {
                try await assemble(manifest, names: names, files: files, staging: staging)
                try reached(.downloaded)
                try await OwnThread.run { _ in
                    try check(manifest, keys: keys, staging: staging)
                }
                try Task.checkCancellation()
            } catch let error as HistoryBackupError
                where error == .damaged || error == .incomplete
            {
                failure = failure == .noBackup ? error : failure
                damaged += 1
                continue
            }
            try reached(.checked)
            let deletions = try await deletions(
                after: manifest,
                in: store.list(),
                keys: keys,
                staging: staging
            )
            guard
                try await store.list().contains(where: {
                    $0.name == names.manifest(manifest.id)
                })
            else { throw HistoryBackupError.backupReplaced }
            let clips = try await OwnThread.run { _ in
                try finish(manifest, deleting: deletions, keys: keys, staging: staging)
            }
            try Task.checkCancellation()
            try reached(.replayed)
            let restored = RestoredHistory(
                madeAt: manifest.madeAt,
                bytes: manifest.databaseBytes,
                damagedBackups: damaged,
                deletionsReplayed: deletions.count,
                clipsWithoutWords: clips
            )
            try install(manifest, restored, keys: keys, staging: staging)
            return restored
        }
        throw failure
    }

    private static func choices(in found: Found) -> [BackupChoice] {
        found.manifests.compactMap { names, manifests in
            manifests.max { $0.number < $1.number }.map {
                BackupChoice(id: names.line, madeAt: $0.madeAt, bytes: $0.databaseBytes)
            }
        }
        .sorted { $0.madeAt > $1.madeAt }
    }

    private func unlock(_ code: RecoveryCode, in files: [BackupFile], staging: BackupStaging)
        async throws -> RecoveryKeys
    {
        var wrong = false
        var damaged = false
        var newer: RecoveryKeysError?
        for file in files {
            guard let names = BackupNames(containing: file.name),
                names.holds(file.name, as: .keys)
            else { continue }
            do {
                let locked = try await staging.fetch(
                    file,
                    from: store,
                    limit: Self.largestKeyFile
                )
                let keys = try RecoveryKeys(unlocking: locked, with: code)
                guard names.owner == BackupNames.owner(keys.fingerprint) else {
                    throw RecoveryKeysError.damaged
                }
                return keys
            } catch RecoveryKeysError.wrongCode {
                wrong = true
            } catch let error as RecoveryKeysError {
                if case .unsupportedVersion = error {
                    newer = error
                } else {
                    damaged = true
                }
            } catch HistoryBackupError.damaged {
                damaged = true
            }
        }
        if let newer { throw newer }
        switch (wrong, damaged) {
        case (true, false): throw RecoveryKeysError.wrongCode
        case (_, true): throw HistoryBackupError.noReadableKeyFile
        case (false, false): throw HistoryBackupError.noBackup
        }
    }

    private func manifests(in files: [BackupFile], keys: RecoveryKeys, staging: BackupStaging)
        async throws -> Found
    {
        var found = Found()
        for file in files {
            guard let names = BackupNames(containing: file.name),
                names.owner == BackupNames.owner(keys.fingerprint),
                let id = names.backupID(ofManifest: file.name)
            else { continue }
            do {
                let data = try await staging.fetch(
                    file,
                    from: store,
                    limit: BackupManifest.largestFile
                )
                let manifest = try BackupManifest.open(data, with: keys)
                guard manifest.id == id, manifest.line == names.line else {
                    throw HistoryBackupError.damaged
                }
                found.manifests[names, default: []].append(manifest)
            } catch HistoryBackupError.damaged {
                found.damaged[names, default: 0] += 1
            }
        }
        return found
    }

    private func assemble(
        _ manifest: BackupManifest,
        names: BackupNames,
        files: [BackupFile],
        staging: BackupStaging
    ) async throws {
        guard manifest.schema <= Schema.latestVersion else {
            throw HistoryBackupError.madeByNewerRecall
        }
        for (index, part) in manifest.parts.enumerated() {
            let name = names.part(index, of: manifest.id)
            guard files.contains(BackupFile(name: name, bytes: Int64(part.bytes))) else {
                throw HistoryBackupError.incomplete
            }
        }
        let needed = manifest.databaseBytes + Self.spareBytes
        if let free = freeBytes(directory), free < needed {
            throw HistoryBackupError.notEnoughSpace(needed: needed, available: free)
        }
        let target = staging.url(RecallDatabase.fileName)
        try? FileManager.default.removeItem(at: target)
        let output = try EncryptedFileStore.createPrivateFile(at: target)
        defer { try? output.close() }
        for (index, part) in manifest.parts.enumerated() {
            try Task.checkCancellation()
            let file = BackupFile(
                name: names.part(index, of: manifest.id),
                bytes: Int64(part.bytes)
            )
            let data = try await staging.fetch(file, from: store, limit: file.bytes)
            guard Data(SHA256.hash(data: data)) == part.sha256 else {
                throw HistoryBackupError.damaged
            }
            try output.write(contentsOf: data)
        }
        try output.synchronize()
    }

    private func check(_ manifest: BackupManifest, keys: RecoveryKeys, staging: BackupStaging)
        throws
    {
        if let settings = manifest.settings {
            do {
                _ = try UserSettings.decode(from: settings)
                    .applied(to: RecallConfig(dataDirectory: directory))
            } catch {
                throw HistoryBackupError.madeByNewerRecall
            }
        }
        do {
            let database = try Database(
                url: staging.url(RecallDatabase.fileName),
                key: keys.database,
                exclusive: true,
                creates: false
            )
            try RecallDatabase.checkWhole(database)
            guard try Schema.version(of: database) == manifest.schema,
                let line = try BackupLine.read(from: database),
                line.id == manifest.line, line.deletions == manifest.deletions
            else { throw HistoryBackupError.damaged }
        } catch StorageError.wrongKey {
            throw HistoryBackupError.damaged
        }
    }

    private func deletions(
        after manifest: BackupManifest,
        in files: [BackupFile],
        keys: RecoveryKeys,
        staging: BackupStaging
    ) async throws -> [BackupDeletion] {
        var lines: [BackupNames: [(number: Int, file: BackupFile)]] = [:]
        for file in files {
            guard let names = BackupNames(containing: file.name),
                names.owner == BackupNames.owner(keys.fingerprint),
                let sent = names.parseDeletion(file.name)
            else { continue }
            let isOwn = names.line == manifest.line
            guard isOwn ? sent.number > manifest.deletions : sent.restoredFrom == manifest.id else {
                continue
            }
            lines[names, default: []].append((sent.number, file))
        }
        var deletions: [BackupDeletion] = []
        for (names, sent) in lines {
            let first = names.line == manifest.line ? manifest.deletions + 1 : 1
            let ordered = sent.sorted { $0.number < $1.number }
            guard ordered.map(\.number) == Array(first..<first + ordered.count) else {
                throw HistoryBackupError.deletionsUnreadable
            }
            for (number, file) in ordered {
                let deletion = try await open(file, keys: keys, staging: staging)
                guard deletion.line == names.line, deletion.number == number,
                    names.deletion(deletion) == file.name, deletion.start < deletion.end
                else { throw HistoryBackupError.deletionsUnreadable }
                deletions.append(deletion)
            }
        }
        return deletions
    }

    private func open(_ file: BackupFile, keys: RecoveryKeys, staging: BackupStaging)
        async throws -> BackupDeletion
    {
        do {
            let data = try await staging.fetch(
                file,
                from: store,
                limit: BackupDeletion.largestFile
            )
            return try BackupDeletion.open(data, with: keys)
        } catch HistoryBackupError.damaged {
            throw HistoryBackupError.deletionsUnreadable
        }
    }

    private func finish(
        _ manifest: BackupManifest,
        deleting deletions: [BackupDeletion],
        keys: RecoveryKeys,
        staging: BackupStaging
    ) throws -> Int {
        let url = staging.url(RecallDatabase.fileName)
        if !deletions.isEmpty {
            let database = try RecallDatabase(
                databaseURL: url,
                keyStore: InMemoryKeyStore(key: keys.database),
                creates: false,
                upgrade: DatabaseUpgrade(
                    copy: { _, target in try Data().write(to: target) },
                    freeBytes: { _ in nil }
                )
            )
            for deletion in deletions { try database.replay(deletion) }
        }
        let database = try Database(
            url: url,
            key: keys.database,
            exclusive: true,
            creates: false
        )
        let clips = try Self.leaveClipsWithoutWords(in: database)
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try database.execute("PRAGMA journal_mode = DELETE")
        let now = Date()
        let began = manifest.began.flatMap { $0 <= manifest.madeAt ? $0 : nil }
        try? HistoryStart.mark(url, at: max(began ?? now, now))
        try BackupLine.start(
            in: database,
            at: url,
            restoredFrom: .init(line: manifest.line, backup: manifest.id)
        )
        if !deletions.isEmpty || clips > 0 { try RecallDatabase.checkWhole(database) }
        return clips
    }

    private static func leaveClipsWithoutWords(in database: Database) throws -> Int {
        guard try Schema.hasTable("audio_segments", in: database),
            try Schema.hasTable("transcript_segments", in: database)
        else { return 0 }
        let statement = try database.prepare(
            """
            INSERT INTO transcript_segments (audio_segment_id, stream, started_at, ended_at, text)
            SELECT a.id, a.stream, a.started_at, a.ended_at, '' FROM audio_segments AS a
            WHERE NOT EXISTS (
                SELECT 1 FROM transcript_segments AS t WHERE t.audio_segment_id = a.id)
            """
        )
        guard try !statement.step() else { return 0 }
        return database.changes
    }

    private func finishEarlierRestore(with keys: RecoveryKeys) throws -> RestoredHistory? {
        let current = directory.appendingPathComponent(RecallDatabase.fileName)
        guard try keyStore.readKey(named: .database) == nil, Self.size(of: current) > 0 else {
            return nil
        }
        return try whileNothingOpensRecall {
            let unfinished = UnfinishedRestore.load(for: current, in: directory)
            do {
                let database = try open(current, keys: keys)
                if try RecallDatabase.holdsNothing(database) { return nil }
                try RecallDatabase.checkWhole(database)
            } catch StorageError.wrongKey {
                throw HistoryBackupError.historyAlreadyHere
            } catch HistoryBackupError.damaged {
                throw HistoryBackupError.localHistoryDamaged
            } catch StorageError.sqlite(let code, _) where code & 0xff == SQLITE_CORRUPT {
                throw HistoryBackupError.localHistoryDamaged
            }
            try saveKeys(keys)
            UnfinishedRestore.clear(in: directory)
            return unfinished ?? RestoredHistory(madeAt: nil, bytes: Self.size(of: current))
        }
    }

    private func requireRoom(for keys: RecoveryKeys) throws {
        for (name, key) in [(KeyName.database, keys.database), (.media, keys.media)] {
            if let saved = try keyStore.readKey(named: name), saved != key {
                throw HistoryBackupError.otherKeysHere
            }
        }
        guard !MediaFolder(dataDirectory: directory).hasFiles() else {
            throw HistoryBackupError.historyAlreadyHere
        }
        let current = directory.appendingPathComponent(RecallDatabase.fileName)
        guard Self.size(of: current) > 0 else {
            let journals = ["-wal", "-journal"].map { URL(fileURLWithPath: current.path + $0) }
            guard journals.allSatisfy({ Self.size(of: $0) == 0 }) else {
                throw HistoryBackupError.historyAlreadyHere
            }
            return
        }
        do {
            guard try RecallDatabase.holdsNothing(open(current, keys: keys)) else {
                throw HistoryBackupError.historyAlreadyHere
            }
        } catch StorageError.wrongKey {
            throw HistoryBackupError.historyAlreadyHere
        }
    }

    private func open(_ current: URL, keys: RecoveryKeys) throws -> Database {
        do {
            let database = try Database(
                url: current,
                key: keys.database,
                exclusive: true,
                creates: false,
                busyMilliseconds: 0
            )
            try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            return database
        } catch StorageError.sqlite(let code, _) where code & 0xff == SQLITE_BUSY {
            throw HistoryBackupError.databaseInUse
        }
    }

    private func whileNothingOpensRecall<Result>(_ body: () throws -> Result) throws -> Result {
        try ProcessLock.schema.held(in: directory) {
            try ProcessLock.keyCreation.held(in: directory, body)
        }
    }

    private func install(
        _ manifest: BackupManifest,
        _ restored: RestoredHistory,
        keys: RecoveryKeys,
        staging: BackupStaging
    ) throws {
        try whileNothingOpensRecall {
            try requireRoom(for: keys)
            if let settings = manifest.settings {
                try save(settings)
            }
            try reached(.settingsSaved)
            let database = staging.url(RecallDatabase.fileName)
            try UnfinishedRestore.save(restored, of: database, in: directory)
            try place(database, from: manifest.id)
            try reached(.databasePlaced)
            try saveKeys(keys)
            UnfinishedRestore.clear(in: directory)
        }
    }

    private func saveKeys(_ keys: RecoveryKeys) throws {
        try save(keys.media, as: .media)
        try reached(.mediaKeySaved)
        try save(keys.database, as: .database)
        try reached(.databaseKeySaved)
    }

    private func save(_ settings: Data) throws {
        try ProcessLock.withConfigurationLock(in: directory, timeout: 5) {
            let target = directory.appendingPathComponent(UserSettings.fileName)
            let files = FileManager.default
            if files.fileExists(atPath: target.path), try Data(contentsOf: target) != settings {
                let aside = freeName(for: "config-before-restore")
                try files.copyItem(at: target, to: aside)
                try DurableFile.sync(aside)
            }
            try settings.write(to: target, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            try DurableFile.sync(target)
            try DurableFile.sync(directory)
        }
    }

    private func freeName(for base: String) -> URL {
        var file = directory.appendingPathComponent(base + ".json")
        var number = 2
        while FileManager.default.fileExists(atPath: file.path) {
            file = directory.appendingPathComponent("\(base)-\(number).json")
            number += 1
        }
        return file
    }

    private func save(_ key: Data, as name: KeyName) throws {
        _ = try keyStore.addKey(key, named: name)
        guard let saved = try keyStore.readKey(named: name) else {
            throw StorageError.keyNotSaved(name: name.rawValue)
        }
        guard saved == key else { throw HistoryBackupError.otherKeysHere }
    }

    private func place(_ restored: URL, from backup: UUID) throws {
        let current = directory.appendingPathComponent(RecallDatabase.fileName)
        for suffix in ["-wal", "-shm", "-journal"] {
            let path = current.path + suffix
            guard unlink(path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try placing(restored, backup) {
            guard rename(restored.path, current.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try DurableFile.sync(directory)
    }

    private static func size(of url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
