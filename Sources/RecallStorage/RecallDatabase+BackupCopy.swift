import Darwin
import Foundation
import SQLCipher

struct SafetyCopy: Equatable, Sendable {
    private static let attribute = "recall.safety-copy"

    let url: URL
    private let inode: UInt64

    init(at file: URL, named url: URL) throws {
        self.url = url
        inode = try Self.inode(of: file)
    }

    func remove() throws {
        guard isStillThere else { return }
        try DatabaseUpgrade.removeBackup(
            named: url.lastPathComponent,
            in: url.deletingLastPathComponent()
        )
    }

    static func reserve(_ url: URL) throws -> Self {
        let file = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            let code = errno
            guard code != EEXIST else { throw CocoaError(.fileWriteFileExists) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        close(file)
        return try Self(at: url, named: url)
    }

    static func removeUnusedNames(in directory: URL) {
        for backup in (try? DatabaseUpgrade.listBackups(in: directory)) ?? [] {
            var info = stat()
            let path = directory.appendingPathComponent(backup.name).path
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 0
            else { continue }
            unlink(path)
        }
    }

    static func mark(_ file: URL) throws {
        let own = Array(String(try inode(of: file)).utf8)
        guard setxattr(file.path, attribute, own, own.count, 0, XATTR_NOFOLLOW) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func names(in directory: URL) -> [String] {
        DatabaseUpgrade.backups(in: directory).map(\.name).filter {
            isMarked(directory.appendingPathComponent($0))
        }
    }

    static func isMarked(_ file: URL) -> Bool {
        var found = [UInt8](repeating: 0, count: 32)
        let count = getxattr(file.path, attribute, &found, found.count, 0, XATTR_NOFOLLOW)
        guard count > 0, let own = try? inode(of: file) else { return false }
        return found.prefix(count).elementsEqual(String(own).utf8)
    }

    func removeEarlier() {
        let directory = url.deletingLastPathComponent()
        for name in Self.names(in: directory) where name != url.lastPathComponent {
            try? DatabaseUpgrade.removeBackup(named: name, in: directory)
        }
    }

    var isStillThere: Bool { (try? Self.inode(of: url)) == inode }

    private static func inode(of url: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.st_ino
    }
}

extension RecallDatabase {
    func copyForBackup(
        to target: URL,
        key: Data,
        freeBytes: FreeBytes = freeSpace,
        isCancelled: @escaping () -> Bool = { false },
        reached: (HistoryBackup.Step) throws -> Void = { _ in }
    ) throws -> (schema: Int, line: BackupLine?) {
        let wanted: () throws -> Void = { [self] in
            guard !isCancelled() else { throw CancellationError() }
            guard !hasPendingPurge else { throw HistoryBackupError.deletionUnfinished }
        }
        guard !hasPendingPurge else { throw HistoryBackupError.deletionUnfinished }
        let journal = URL(fileURLWithPath: fileURL.path + "-wal")
        let discarded = try database.inTransaction {
            guard !hasPendingPurge else { throw HistoryBackupError.deletionUnfinished }
            try Self.clone(fileURL, to: target)
            if FileManager.default.fileExists(atPath: journal.path) {
                try Self.clone(journal, to: URL(fileURLWithPath: target.path + "-wal"))
            }
            return try discardedVideo()
        }
        return try Self.blamingThisMac {
            try Self.settle(target, key: key)
            let line: BackupLine?
            do {
                let copy = try Database(url: target, key: key, exclusive: true, creates: false)
                try copy.execute("DROP TABLE IF EXISTS backup_retirement")
                line = try BackupLine.read(from: copy)
            }
            try Self.clean(
                target,
                key: key,
                leavingOut: discarded.union(try discardedVideo()),
                freeBytes: freeBytes,
                wanted: wanted,
                reached: { step in
                    try reached(step)
                    try wanted()
                    if let line, try !holdsNothingDeleted(since: line) {
                        throw HistoryBackupError.deletedMeanwhile
                    }
                }
            )
            let copy = try Database(url: target, key: key, exclusive: true, creates: false)
            return (try Schema.version(of: copy), try BackupLine.read(from: copy))
        }
    }

    @discardableResult
    func keepSafetyCopy(
        key: Data,
        now: Date,
        preparedAt draft: URL,
        freeBytes: FreeBytes = freeSpace,
        isCancelled: @escaping () -> Bool = { false },
        reached: (HistoryBackup.Step) throws -> Void = { _ in }
    ) throws -> SafetyCopy? {
        guard !hasPendingPurge else { throw HistoryBackupError.deletionUnfinished }
        let (line, schema) = try Self.blamingThisMac {
            try database.locked {
                (try BackupLine.read(from: database), try Schema.version(of: database))
            }
        }
        guard line == nil else { return nil }
        SafetyCopy.removeUnusedNames(in: directory)
        let name =
            RecallDatabase.fileName + DatabaseUpgrade.backupInfix + DatabaseUpgrade.stamp(now)
        let target = directory.appendingPathComponent(name)
        let journal = URL(fileURLWithPath: fileURL.path + "-wal")
        var placed: SafetyCopy?
        do {
            return try Self.blamingThisMac {
                let (reserved, discarded) = try database.inTransaction {
                    try requireNoUnfinishedDeletion()
                    try Self.clone(fileURL, to: draft)
                    try reached(.databaseCloned)
                    if FileManager.default.fileExists(atPath: journal.path) {
                        try Self.clone(journal, to: URL(fileURLWithPath: draft.path + "-wal"))
                    }
                    try reached(.journalCloned)
                    let reserved = try SafetyCopy.reserve(target)
                    placed = reserved
                    return (reserved, try discardedVideo())
                }
                let wanted: () throws -> Void = { [self] in
                    guard !isCancelled() else { throw CancellationError() }
                    guard !hasPendingPurge else { throw HistoryBackupError.deletionUnfinished }
                    guard reserved.isStillThere else { throw HistoryBackupError.deletedMeanwhile }
                }
                try reached(.nameReserved)
                try Self.settle(draft, key: key)
                try Self.clean(
                    draft,
                    key: key,
                    leavingOut: discarded.union(try discardedVideo()),
                    roomFor: 3,
                    freeBytes: freeBytes,
                    wanted: wanted,
                    reached: { step in
                        try reached(step)
                        try wanted()
                    }
                )
                let cleaned = try Schema.version(
                    of: Database(url: draft, key: key, exclusive: true, creates: false)
                )
                guard cleaned == schema else { throw HistoryBackupError.incomplete }
                try SafetyCopy.mark(draft)
                try DurableFile.sync(draft)
                try reached(.copySettled)
                let copy = try database.inTransaction {
                    try requireNoUnfinishedDeletion()
                    guard reserved.isStillThere else { throw HistoryBackupError.deletedMeanwhile }
                    let copy = try SafetyCopy(at: draft, named: target)
                    guard rename(draft.path, target.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    placed = copy
                    return copy
                }
                try DurableFile.sync(directory)
                try reached(.copyPlaced)
                guard copy.isStillThere else { throw HistoryBackupError.deletedMeanwhile }
                try reached(.copyChecked)
                return copy
            }
        } catch {
            if let placed { try? removeUnfinished(placed) }
            throw error
        }
    }

    private func removeUnfinished(_ copy: SafetyCopy) throws {
        do {
            try database.inTransaction { try copy.remove() }
        } catch StorageError.sqlite(let code, _) where code & 0xff == SQLITE_CORRUPT {
            try copy.remove()
        }
    }

    func removeIfUnused(_ copy: SafetyCopy) throws {
        try database.inTransaction {
            guard try BackupLine.read(from: database) == nil else { return }
            try copy.remove()
        }
    }

    private func discardedVideo() throws -> Set<String> {
        Set(try DiscardedVideo(dataDirectory: directory).files())
    }

    private func requireNoUnfinishedDeletion() throws {
        guard !hasPendingPurge, try BackupRetirement.pending(in: database) == nil else {
            throw HistoryBackupError.deletionUnfinished
        }
    }

    func requireKey(_ key: Data) throws {
        do {
            _ = try Schema.version(of: Database(url: fileURL, key: key, creates: false))
        } catch StorageError.wrongKey {
            throw HistoryBackupError.keysDoNotMatch
        }
    }

    private static func settle(_ url: URL, key: Data) throws {
        do {
            let copy = try Database(url: url, key: key, exclusive: true, creates: false)
            try copy.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            try copy.execute("PRAGMA journal_mode = DELETE")
        } catch StorageError.wrongKey {
            throw HistoryBackupError.keysDoNotMatch
        }
    }

    private static func blamingThisMac<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch HistoryBackupError.damaged {
            throw HistoryBackupError.localHistoryDamaged
        } catch StorageError.sqlite(let code, _) where code & 0xff == SQLITE_CORRUPT {
            throw HistoryBackupError.localHistoryDamaged
        }
    }

    private static func clone(_ source: URL, to target: URL) throws {
        guard clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) != 0 else { return }
        let code = errno
        guard code != ENOTSUP else { throw HistoryBackupError.diskCannotClone }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    static func checkWhole(_ database: Database) throws {
        do {
            let pages = try database.prepare("PRAGMA cipher_integrity_check")
            guard try !pages.step() else { throw HistoryBackupError.damaged }
            let rows = try database.prepare("PRAGMA quick_check(1)")
            guard try rows.step(), rows.string(at: 0) == "ok" else {
                throw HistoryBackupError.damaged
            }
        } catch StorageError.sqlite(let code, _) where code & 0xff == SQLITE_CORRUPT {
            throw HistoryBackupError.damaged
        }
    }

    package func holdsNothing() throws -> Bool {
        try database.locked { try Self.holdsNothing(database) }
    }

    static func holdsNothing(_ database: Database) throws -> Bool {
        for table in ["moments", "transcript_segments", "audio_segments", "video_segments", "pins"]
        where try Schema.hasTable(table, in: database) {
            if try database.prepare("SELECT 1 FROM \(table) LIMIT 1").step() { return false }
        }
        return true
    }
}
