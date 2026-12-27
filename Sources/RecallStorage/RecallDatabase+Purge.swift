import Darwin
import Foundation

extension RecallDatabase {
    @discardableResult
    public func purgeDeletedContent(textDeleted: Bool = true) throws -> Bool {
        try purgeDeletedContent(textDeleted: textDeleted, beforeClearingNote: {})
    }

    func purgeDeletedContent(textDeleted: Bool, beforeClearingNote: () throws -> Void) throws
        -> Bool
    {
        guard textDeleted || hasPendingPurge else { return try emptyJournal() }
        return try purgeRunning.withLock {
            try purgeText(textDeleted: textDeleted, beforeClearingNote: beforeClearingNote)
        }
    }

    func purgeText(
        textDeleted: Bool = true,
        now: TimeInterval? = nil,
        pages: Int = SearchIndexRewrite.pagesPerStep,
        afterStep: (Duration) throws -> Void = SearchIndexRewrite.letOthersIn,
        beforeClearingNote: () throws -> Void = {}
    ) throws -> Bool {
        do {
            return try ProcessLock.purge.held(in: directory, timeout: textDeleted ? 120 : 0) {
                try purgeAlone(
                    textDeleted: textDeleted,
                    now: now ?? ProcessInfo.processInfo.systemUptime,
                    pages: pages,
                    afterStep: afterStep,
                    beforeClearingNote: beforeClearingNote
                )
            }
        } catch {
            _ = try? emptyJournal()
            if case StorageError.lockWaitTimedOut = error { return false }
            throw error
        }
    }

    private func purgeAlone(
        textDeleted: Bool,
        now: TimeInterval,
        pages: Int,
        afterStep: (Duration) throws -> Void,
        beforeClearingNote: () throws -> Void
    ) throws -> Bool {
        nameEmptyNote()
        let note = purgeNote
        let name = note.flatMap { $0.name.isEmpty ? nil : $0.name }
        let owesRewrite = hasPendingPurge && (name == nil || name != rewrittenMark)
        let isWaiting = name == nil && now < unnamedNoteRetry.due
        let rewrites = textDeleted || (owesRewrite && !isWaiting)
        if rewrites {
            rewrittenMark = nil
            if owesRewrite, name == nil { unnamedNoteRetry.postpone(from: now) }
            for index in Schema.searchIndexes {
                try SearchIndexRewrite(database: database, index: index, pages: pages)
                    .run(afterStep: afterStep)
            }
            rewrittenMark = name
        }
        guard try emptyJournal(), rewrites || !owesRewrite else { return false }
        try beforeClearingNote()
        if let note {
            try? database.inTransaction {
                if purgeNote == note { try FileManager.default.removeItem(at: purgeMarker) }
            }
        }
        if !hasPendingPurge { unnamedNoteRetry = UnnamedNoteRetry() }
        return true
    }

    private func nameEmptyNote() {
        guard purgeNote?.name.isEmpty == true else { return }
        try? database.inTransaction {
            guard purgeNote?.name.isEmpty == true else { return }
            let note = Darwin.open(purgeMarker.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard note >= 0 else { return }
            defer { Darwin.close(note) }
            let name = Array(UUID().uuidString.utf8)
            _ = Darwin.write(note, name, name.count)
        }
    }

    private func emptyJournal() throws -> Bool {
        try database.locked {
            let statement = try database.prepare("PRAGMA wal_checkpoint(TRUNCATE)")
            return try statement.step() && statement.int(at: 0) == 0
        }
    }

    private var purgeNote: PurgeNote? {
        guard let note = try? FileHandle(forReadingFrom: purgeMarker) else { return nil }
        defer { try? note.close() }
        var file = stat()
        guard fstat(note.fileDescriptor, &file) == 0, let name = try? note.readToEnd() ?? Data()
        else { return nil }
        return PurgeNote(name: name, file: file.st_ino)
    }

    public var hasPendingPurge: Bool {
        FileManager.default.fileExists(atPath: purgeMarker.path)
    }

    public func markPurgePending() throws {
        try markPurgePending(replacing: nil)
    }

    @discardableResult
    func markPurgePending(replacing flushed: Data?) throws -> Data? {
        let isOnDisk = flushed?.isEmpty == false && purgeNote?.name == flushed
        let written = [Data(UUID().uuidString.utf8), Data()].contains { contents in
            FileManager.default.createFile(
                atPath: purgeMarker.path,
                contents: contents,
                attributes: [.posixPermissions: 0o600]
            )
        }
        guard written else {
            do {
                try Data(UUID().uuidString.utf8).write(to: purgeMarker, options: .atomic)
            } catch CocoaError.fileWriteOutOfSpace {
                throw CocoaError(.fileWriteOutOfSpace)
            } catch {}
            throw CocoaError(.fileWriteUnknown)
        }
        if !isOnDisk {
            try Self.flush(purgeMarker, O_RDONLY)
            try Self.flush(directory, O_EXEC | O_DIRECTORY)
            noteFlushes += 1
        }
        return purgeNote?.name
    }

    private static func flush(_ url: URL, _ mode: Int32) throws {
        let file = Darwin.open(url.path, mode)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(file) }
        guard fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    @discardableResult
    public func finishPendingPurge() throws -> Bool {
        try finishPendingPurge(now: ProcessInfo.processInfo.systemUptime)
    }

    func finishPendingPurge(now: TimeInterval) throws -> Bool {
        guard hasPendingPurge, !isDeletingInBatches.withLock({ $0 }), purgeRunning.try()
        else { return false }
        defer { purgeRunning.unlock() }
        return try purgeText(textDeleted: false, now: now)
    }
}

private struct PurgeNote: Equatable {
    let name: Data
    let file: ino_t
}

struct UnnamedNoteRetry {
    static let firstWait: TimeInterval = 60
    static let longestWait: TimeInterval = 3_600

    private(set) var due: TimeInterval = 0
    private var wait = Self.firstWait

    mutating func postpone(from now: TimeInterval) {
        due = now + wait
        wait = min(wait * 2, Self.longestWait)
    }
}
