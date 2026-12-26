import Foundation
import RecallCore

public struct DeletedRecords: Equatable, Sendable {
    public var moments: Int
    public var pins = 0
    public var transcriptSegments: Int
    public var frames: Int
    public var audioSegments: [AudioSegment]
    public var videoSegments: [VideoSegment]
    public var pendingFilesDeleted = 0
    package var pendingFilesUnread: [String] = []
    public var copyFiles: [String] = []
    public var purged: Bool
    public var mayHaveKeptOpenPage = false
    public var backups: [String] = []
    public var backupErrors: [String] = []
    public var backupRemovalPending = false
    package var backupCannotBeReached = false

    public init(
        moments: Int = 0,
        transcriptSegments: Int = 0,
        frames: Int = 0,
        audioSegments: [AudioSegment] = [],
        videoSegments: [VideoSegment] = [],
        purged: Bool = false
    ) {
        self.moments = moments
        self.transcriptSegments = transcriptSegments
        self.frames = frames
        self.audioSegments = audioSegments
        self.videoSegments = videoSegments
        self.purged = purged
    }

    package var mediaFiles: [String] {
        audioSegments.map(\.file) + videoSegments.map(\.file)
    }
}

extension RecallDatabase {
    var directory: URL { purgeMarker.deletingLastPathComponent() }

    public func deleteRecords(
        from start: Date,
        to end: Date,
        discardPendingIn folder: MediaFolder? = nil,
        automatic: Bool = false,
        beforeScrub: (DeletedRecords) -> Void = { _ in },
        readingPendingWith store: (() throws -> EncryptedFileStore)? = nil
    ) throws -> DeletedRecords {
        try deleteRecords(
            from: start,
            to: end,
            discardPendingIn: folder,
            automatic: automatic,
            removePending: PendingMediaRows.unlinkPending,
            beforeScrub: beforeScrub,
            readingPendingWith: store
        )
    }

    package func deleteRecordsNotingMedia(
        from start: Date,
        to end: Date,
        discardPendingIn folder: MediaFolder?,
        automatic: Bool = false,
        beforeCommit note: (DeletedRecords) -> Void,
        beforeScrub: (DeletedRecords) -> Void = { _ in },
        onlyScrubLeft: (DeletedRecords) -> Void = { _ in },
        readingPendingWith store: (() throws -> EncryptedFileStore)? = nil
    ) throws -> DeletedRecords {
        try deleteRecords(
            from: start,
            to: end,
            discardPendingIn: folder,
            automatic: automatic,
            removePending: PendingMediaRows.unlinkPending,
            beforeCommit: note,
            beforeScrub: beforeScrub,
            onlyScrubLeft: onlyScrubLeft,
            readingPendingWith: store
        )
    }

    func deleteRecords(
        from start: Date,
        to end: Date,
        discardPendingIn folder: MediaFolder?,
        automatic: Bool = false,
        removePending: (URL) throws -> Bool,
        beforeCommit note: (DeletedRecords) -> Void = { _ in },
        beforeScrub: (DeletedRecords) -> Void = { _ in },
        onlyScrubLeft: (DeletedRecords) -> Void = { _ in },
        readingPendingWith store: (() throws -> EncryptedFileStore)? = nil
    ) throws -> DeletedRecords {
        guard start < end else { throw StorageError.invalidDeletionRange }
        var deleted = try inTransaction {
            try markPurgePending()
            let deleted = try recordingForBackup(from: start, to: end, unless: automatic) {
                var deleted = DeletedRecords()
                let framesBefore = try video.frameCount()
                var earliest = try moments.earliest(overlapping: start, end)
                let openPages = try findOpenPages(from: start, to: end)
                if let first = openPages.earliest { earliest = min(earliest ?? first, first) }
                let copies =
                    try earliest.map { try deleteCopies(from: $0, to: .distantFuture) }
                    ?? DeletedCopies()
                _ = try video.deleteFrames(from: start, to: end)
                deleted.videoSegments =
                    try video.deleteSegments(from: start, to: end) + copies.videoSegments
                let keepingEntry = folder.map { PendingMediaRows.count(in: $0) > 0 } ?? false
                let openPins = try remove(openPages, before: start, keepingEntry: keepingEntry)
                deleted.moments = try moments.delete(from: start, to: end) + copies.moments
                deleted.transcriptSegments = try transcripts.delete(from: start, to: end)
                deleted.audioSegments = try audioSegments.delete(from: start, to: end)
                deleted.pins = try pins.delete(from: start, to: end)
                deleted.copyFiles = copies.videoSegments.map(\.file)
                deleted.frames = framesBefore - (try video.frameCount())
                try BackupRetirement.enqueue(in: database, directory: directory)
                if let folder {
                    let files =
                        deleted.audioSegments.map(\.file) + deleted.videoSegments.map(\.file)
                    let pending = try PendingMediaRows.discard(
                        in: folder,
                        writtenSince: start,
                        before: end,
                        deleting: Set(files),
                        reading: store,
                        remove: removePending,
                        preserving: mediaFilePaths
                    )
                    deleted.pendingFilesDeleted = pending.removed
                    deleted.pendingFilesUnread = pending.unread
                }
                deleted.moments += openPages.count
                deleted.pins += openPins
                deleted.mayHaveKeptOpenPage = openPages.mayHaveKept
                return deleted
            }
            note(deleted)
            return deleted
        }
        beforeScrub(deleted)
        BackupStaging.clearLeftovers(in: directory)
        do {
            let result = try BackupRetirement.finish(in: database, directory: directory)
            deleted.backups = result.removed
            deleted.backupErrors = result.errors
        } catch {
            let failure = error as? BackupRetirement.Failure ?? .incomplete
            deleted.backupErrors = [failure.description]
        }
        onlyScrubLeft(deleted)
        deleted.purged = (try? purgeDeletedContent()) ?? false
        return deleted
    }
}
