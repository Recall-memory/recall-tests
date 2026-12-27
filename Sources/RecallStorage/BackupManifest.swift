import CryptoKit
import Foundation

struct BackupManifest: Codable, Equatable, Sendable {
    struct Part: Codable, Equatable, Sendable {
        var bytes: Int
        var sha256: Data
    }

    static let currentFormat = 1
    static let largestFile: Int64 = 32 * 1024 * 1024
    private static let magic = Data("RCLB".utf8)
    private static let version: UInt8 = 1
    private static let purpose = Data("recall backup manifest 1".utf8)

    var format = currentFormat
    var id: UUID
    var line: UUID
    var number: Int
    var madeAt: Date
    var schema: Int
    var deletions: Int
    var parts: [Part]
    var settings: Data?
    var began: Date?

    var databaseBytes: Int64 { parts.reduce(0) { $0 + Int64($1.bytes) } }

    func sealed(with keys: RecoveryKeys, version: UInt8 = version) throws -> Data {
        let header = Self.magic + Data([version])
        let box = try AES.GCM.seal(
            JSONEncoder().encode(self),
            using: Self.key(from: keys),
            nonce: AES.GCM.Nonce(),
            authenticating: header
        )
        guard let sealed = box.combined else { throw HistoryBackupError.damaged }
        return header + sealed
    }

    static func open(_ data: Data, with keys: RecoveryKeys) throws -> BackupManifest {
        let header = Data(data.prefix(magic.count + 1))
        guard data.count > header.count, header.prefix(magic.count) == magic else {
            throw HistoryBackupError.damaged
        }
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst(header.count)))
            plain = try AES.GCM.open(box, using: key(from: keys), authenticating: header)
        } catch {
            throw HistoryBackupError.damaged
        }
        guard header.last == version else { throw HistoryBackupError.madeByNewerRecall }
        struct Format: Decodable { var format: Int }
        guard let found = try? JSONDecoder().decode(Format.self, from: plain) else {
            throw HistoryBackupError.damaged
        }
        guard found.format <= currentFormat else { throw HistoryBackupError.madeByNewerRecall }
        guard let manifest = try? JSONDecoder().decode(Self.self, from: plain),
            !manifest.parts.isEmpty, manifest.parts.allSatisfy({ $0.bytes > 0 })
        else { throw HistoryBackupError.damaged }
        return manifest
    }

    private static func key(from keys: RecoveryKeys) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keys.database),
            info: purpose,
            outputByteCount: 32
        )
    }
}

public struct BackupChoice: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var madeAt: Date
    public var bytes: Int64
}

public enum HistoryBackupError: Error, Equatable, Sendable, CustomStringConvertible {
    case anotherIsRunning
    case deletionUnfinished
    case deletedMeanwhile
    case deletionsUnreadable
    case deletionNotRecorded
    case backupReplaced
    case keysDoNotMatch
    case settingsUnreadable
    case settingsMissing
    case diskCannotClone
    case noBackup
    case noOwnBackup
    case olderBackupGrew(OtherBackups, afterRemoval: Bool)
    case severalHistories([BackupChoice], unreadable: Int)
    case noReadableKeyFile
    case incomplete
    case cannotRemoveOldFiles
    case backupNotFound
    case damaged
    case tablesDamaged
    case madeByNewerRecall
    case historyAlreadyHere
    case localHistoryDamaged
    case otherKeysHere
    case databaseInUse
    case notEnoughSpace(needed: Int64, available: Int64)
    case noRoomToClean(needed: Int64, available: Int64)
    case copyNotClean

    public var description: String {
        switch self {
        case .anotherIsRunning: "Recall is already making or restoring a backup."
        case .deletionUnfinished:
            "Recall is still scrubbing something you deleted. The backup will wait for that."
        case .deletedMeanwhile:
            "Something was deleted while the backup ran. Recall stopped it and will start again."
        case .backupReplaced:
            "Another Mac finished a newer backup while this one was being restored. Try again."
        case .deletionsUnreadable:
            "Recall cannot read the list of what you deleted after this backup was made. "
                + "It stopped so that deleted history does not come back."
        case .olderBackupGrew:
            "Another Mac added a newer backup to the older one, so Recall kept it."
        case .deletionNotRecorded:
            "Recall couldn't note something you deleted, so the last backup still holds it. The "
                + "next full backup leaves it out."
        case .keysDoNotMatch: "The recovery key file does not match this history."
        case .settingsUnreadable:
            "config.json has a mistake, so a backup could not be restored. Fix it first."
        case .settingsMissing:
            "Recall's settings file, config.json, is missing, so Recall makes no new backup. "
                + "Look in the Recall menu before you put it back."
        case .diskCannotClone: "Backup needs Recall's data folder to be on an APFS disk."
        case .severalHistories(_, 0): "There is more than one Recall history here. Choose one."
        case .severalHistories:
            "There is more than one Recall history here, and at least one cannot be read. "
                + "Check the dates before you choose."
        case .noReadableKeyFile:
            "This recovery code opens none of the backups here, and at least one recovery key "
                + "file is damaged."
        case .noBackup: "There is no finished Recall backup here."
        case .noOwnBackup: "Wait until this Mac has finished a backup of its own."
        case .cannotRemoveOldFiles:
            "Recall could not remove its older backup files, so it did not add another one."
        case .backupNotFound:
            "Recall could not find a backup it made. If it is on a disk, connect that disk and "
                + "try again."
        case .incomplete: "Part of this backup is missing."
        case .damaged: "This backup is damaged."
        case .tablesDamaged:
            "The part of Recall's database that keeps track of the backup is damaged, so Recall "
                + "can't back up or remove the copy on Google Drive. Your history on this Mac still "
                + "works."
        case .madeByNewerRecall: "A newer Recall made this backup. Update Recall to restore it."
        case .historyAlreadyHere:
            "This Mac already has Recall history. Recall restores only to an empty history."
        case .localHistoryDamaged:
            "The Recall database on this Mac is damaged. The backup was left alone."
        case .otherKeysHere:
            "This Mac already has different Recall keys. Recall never replaces saved keys."
        case .databaseInUse: "Another Recall process is using the database. Quit it and try again."
        case .notEnoughSpace(let needed, let available):
            "This needs about \(needed / 1_000_000) MB free and the disk has "
                + "\(available / 1_000_000) MB."
        case .noRoomToClean(let needed, let available):
            "There isn't enough free space on this Mac to back up. Recall needs about "
                + "\(needed.formatted(.byteCount(style: .file))) free for a short time, so that "
                + "nothing you deleted ends up in the backup. "
                + "\(available.formatted(.byteCount(style: .file))) is free."
        case .copyNotClean:
            "Recall couldn't make a copy that leaves out what you deleted, so it didn't back up. "
                + "Your history on this Mac hasn't changed."
        }
    }
}
