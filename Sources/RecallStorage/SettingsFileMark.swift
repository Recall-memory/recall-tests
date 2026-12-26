import Darwin
import Foundation
import RecallCore
import os

package enum SettingsFileMark {
    package static let fileName = "settings-mark.json"
    static let attribute = "recall.had-settings"
    private static let seen = OSAllocatedUnfairLock(initialState: [HistoryFileID]())

    package static func keep(in directory: URL, wasRead: Bool = false) throws {
        guard wasRead || seesSettings(in: directory) else { return }
        noteSeen(in: directory)
        let database = directory.appendingPathComponent(RecallDatabase.fileName)
        if !isOnDatabase(in: directory) {
            _ = setxattr(database.path, attribute, "1", 1, 0, XATTR_NOFOLLOW)
        }
        guard !isThere(fileName, in: directory) else { return }
        do {
            try write(to: directory.appendingPathComponent(fileName))
        } catch {
            guard isOnDatabase(in: directory) else { throw error }
        }
    }

    package static func settingsAreLost(in directory: URL) -> Bool {
        !hasSettings(in: directory) && isMarked(in: directory) && !hasSettings(in: directory)
    }

    package static func isMarked(in directory: URL) -> Bool {
        isThere(fileName, in: directory) || isOnDatabase(in: directory) || wasSeen(in: directory)
    }

    package static func startEmpty(in directory: URL) throws {
        let staging = directory.appendingPathComponent(".config-\(UUID().uuidString)")
        defer { unlink(staging.path) }
        try Data("{}\n".utf8).write(to: staging, options: .withoutOverwriting)
        try DurableFile.sync(staging)
        do {
            try NewFile.place(
                staging,
                at: directory.appendingPathComponent(UserSettings.fileName),
                in: directory
            )
        } catch let error as POSIXError where error.code == .EEXIST {
            return
        }
        try? DurableFile.sync(directory)
    }

    private static func seesSettings(in directory: URL) -> Bool {
        var info = stat()
        return lstat(directory.appendingPathComponent(UserSettings.fileName).path, &info) == 0
    }

    package static func hasSettings(in directory: URL) -> Bool {
        isThere(UserSettings.fileName, in: directory)
    }

    private static func noteSeen(in directory: URL) {
        guard let id = HistoryFileID(path: directory.path) else { return }
        seen.withLock { if !$0.contains(id) { $0.append(id) } }
    }

    private static func wasSeen(in directory: URL) -> Bool {
        guard let id = HistoryFileID(path: directory.path) else { return false }
        return seen.withLock { $0.contains(id) }
    }

    private static func write(to file: URL) throws {
        let descriptor = open(
            file.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard descriptor >= 0 else {
            if errno == EEXIST { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try? handle.write(contentsOf: Data("{\"version\": 1}\n".utf8))
        try? handle.close()
        try? DurableFile.sync(file)
        try? DurableFile.sync(file.deletingLastPathComponent())
    }

    private static func isOnDatabase(in directory: URL) -> Bool {
        let file = directory.appendingPathComponent(RecallDatabase.fileName)
        return getxattr(file.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    private static func isThere(_ name: String, in directory: URL) -> Bool {
        var info = stat()
        return lstat(directory.appendingPathComponent(name).path, &info) == 0 || errno != ENOENT
    }
}
