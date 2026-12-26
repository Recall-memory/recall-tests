import Foundation
import RecallStorage

public struct RecentDeleter: Sendable {
    package static let olderCopiesNote =
        "Recall also deletes any copies of your history it made on this Mac before an upgrade, "
        + "no matter how old they are."

    private let database: RecallDatabase
    private let mediaFolder: MediaFolder
    private let playbackFolder: URL
    private let mediaFiles: LazyMediaFiles?

    public init(
        database: RecallDatabase,
        mediaFolder: MediaFolder,
        playbackFolder: URL? = nil,
        mediaFiles: LazyMediaFiles? = nil
    ) {
        self.database = database
        self.mediaFolder = mediaFolder
        self.mediaFiles = mediaFiles
        self.playbackFolder =
            playbackFolder ?? EncryptedFileStore.playbackFolder(for: mediaFolder.dataDirectory)
    }

    @discardableResult
    public func deleteLast(minutes: Int, now: Date = Date()) throws -> DeletionReport {
        try delete(DeletionPeriod(minutes: minutes, now: now))
    }

    @discardableResult
    public func delete(
        _ period: DeletionPeriod,
        onlyScrubLeft: (DeletionReport) -> Void = { _ in }
    ) throws -> DeletionReport {
        try delete(from: period.start, to: .distantFuture, onlyScrubLeft: onlyScrubLeft)
    }

    @discardableResult
    public func retry(
        _ period: DeletionPeriod,
        now: Date = Date(),
        instant: ContinuousClock.Instant = .now,
        onlyScrubLeft: (DeletionReport) -> Void = { _ in }
    ) throws -> DeletionReport {
        guard !period.clockWasSetBack(now: now, instant: instant) else { throw ClockSetBack() }
        var report = try delete(from: period.start, to: period.end, onlyScrubLeft: onlyScrubLeft)
        report.keptAfter = period.end
        return report
    }

    package func onOwnThread(
        _ period: DeletionPeriod,
        isRetry: Bool,
        ifStillThere isStillThere: @escaping @Sendable () -> Bool,
        onlyScrubLeft: @escaping @Sendable (DeletionReport) -> Void = { _ in }
    ) async -> Result<DeletionReport?, any Error> {
        do {
            let report = try await OwnThread.run { _ -> DeletionReport? in
                guard isStillThere() else { return nil }
                return try isRetry
                    ? retry(period, onlyScrubLeft: onlyScrubLeft)
                    : delete(period, onlyScrubLeft: onlyScrubLeft)
            }
            return .success(report)
        } catch {
            return .failure(error)
        }
    }

    @discardableResult
    public func delete(
        from start: Date,
        to end: Date,
        onlyScrubLeft: (DeletionReport) -> Void = { _ in }
    ) throws -> DeletionReport {
        let directory = mediaFolder.dataDirectory
        var note: DriveForgetList.Note?
        var report = DeletionReport(records: DeletedRecords())
        do {
            report.records = try database.deleteRecordsNotingMedia(
                from: start,
                to: end,
                discardPendingIn: mediaFolder,
                beforeCommit: { note = try? DriveForgetList.prepare($0.mediaFiles, in: directory) },
                beforeScrub: {
                    removeFiles(of: $0, noted: note, into: &report)
                    deleteEarlier(from: start, to: end, into: &report)
                },
                onlyScrubLeft: {
                    var soFar = report
                    soFar.records = $0
                    checkBackups(from: start, into: &soFar)
                    onlyScrubLeft(soFar)
                },
                readingPendingWith: mediaFiles.map { files in { try files.store() } }
            )
        } catch {
            if let note { DriveForgetList.discard(note, unlessGoneFrom: database) }
            if RecallDatabase.isCorrupt(error) || database.isBroken {
                PendingMediaRows.discardEach(
                    in: mediaFolder,
                    from: start,
                    to: end,
                    readingWith: mediaFiles.map { files in { try files.store() } }
                )
            }
            throw error
        }
        checkBackups(from: start, into: &report)
        return report
    }

    private func checkBackups(from start: Date, into report: inout DeletionReport) {
        let directory = mediaFolder.dataDirectory
        report.backupStays = BackupLeft.note(deletingFrom: start, in: directory, database: database)
        guard report.records.backupRemovalPending else { return }
        report.records.backupRemovalPending =
            FullBackupState.exists(in: directory)
            && (try? FullBackupState.load(in: directory))?.leavesCopy != true
        if FullBackupState.isUnreadable(in: directory) {
            report.records.backupCannotBeReached = true
        }
    }

    private func removeFiles(
        of records: DeletedRecords,
        noted note: DriveForgetList.Note?,
        into report: inout DeletionReport
    ) {
        report.filesDeleted = records.pendingFilesDeleted
        report.fileErrors += records.pendingFilesUnread.map {
            "\($0): kept, because Recall could not read when it was recorded"
        }
        let files = records.mediaFiles
        let started =
            records.audioSegments.map(\.startedAt) + records.videoSegments.map(\.startedAt)
        forgetOnDrive(files, started: started, noted: note, into: &report)
        for file in files {
            do {
                try mediaFolder.delete(file)
                report.filesDeleted += 1
            } catch {
                report.fileErrors.append("\(file): \(error)")
            }
        }
        report.fileErrors += EncryptedFileStore.removeAbandonedPlayback(in: playbackFolder).errors
    }

    private func forgetOnDrive(
        _ files: [String],
        started: [Date],
        noted note: DriveForgetList.Note?,
        into report: inout DeletionReport
    ) {
        let directory = mediaFolder.dataDirectory
        let drive = DriveForgetList.queue(files, noted: note, in: directory)
        report.driveRemovalQueued = report.driveRemovalQueued || drive.isQueued
        report.driveCopiesMayRemain = report.driveCopiesMayRemain || !drive.errors.isEmpty
        let known = report.fileErrors
        report.fileErrors += drive.errors.filter { !known.contains($0) }
        if !drive.isQueued, drive.errors.isEmpty, DriveCopiesLeft.mayHold(started, in: directory) {
            report.driveCopiesStay = true
        }
    }

    private func deleteEarlier(from start: Date, to end: Date, into report: inout DeletionReport) {
        let earlier = EarlierHistory(database: database, folder: mediaFolder)
        do {
            let chosen = try earlier.recordings().filter { $0.overlaps(from: start, to: end) }
            forgetOnDrive(
                chosen.compactMap(\.mediaFile),
                started: chosen.filter { $0.mediaFile != nil }.map(\.started),
                noted: nil,
                into: &report
            )
            for recording in chosen {
                do {
                    guard try earlier.remove(recording) else { continue }
                    report.filesDeleted += 1
                    if recording.isPlayable { report.earlierDeleted += 1 }
                } catch {
                    report.fileErrors.append("\(recording.url.lastPathComponent): \(error)")
                }
            }
        } catch {
            report.fileErrors.append("recordings from an earlier history: \(error)")
        }
    }
}

public struct DeletionReport: Equatable, Sendable {
    public var records: DeletedRecords
    public var filesDeleted = 0
    public var earlierDeleted = 0
    public var fileErrors: [String] = []
    fileprivate var driveRemovalQueued = false
    package var driveCopiesMayRemain = false
    package var driveCopiesStay = false
    package var backupStays: String?
    package var keptAfter: Date?

    public init(records: DeletedRecords) {
        self.records = records
    }

    public var hasFailures: Bool {
        !fileErrors.isEmpty || !records.backupErrors.isEmpty
    }

    package var isClean: Bool {
        isComplete && records.purged
    }

    package var isComplete: Bool {
        !hasFailures && !records.mayHaveKeptOpenPage && !records.backupCannotBeReached
            && !driveCopiesStay && backupStays == nil
    }

    public var summary: String { summary(listingErrors: true) }

    public var plainSummary: String { summary(listingErrors: false) }

    public var errorDetails: [String] { records.backupErrors + fileErrors }

    package var stays: [String] {
        [
            driveCopiesStay ? DriveCopiesLeft.deleteNote : nil,
            driveCopiesMayRemain ? Self.driveNotAskedNote : nil,
            records.backupCannotBeReached ? Self.backupMayHoldNote : nil,
            backupStays,
            records.mayHaveKeptOpenPage ? Self.openPageNote : nil,
            records.backupErrors.isEmpty ? nil : Self.oldCopyNote,
        ]
        .compactMap { $0 }
    }

    package static let driveNotAskedNote =
        "Recall could not ask Google Drive to remove its copies, so they may still be there."

    private static let oldCopyNote =
        "A backup may still hold what you deleted. Check the backup files in Recall’s data folder."

    private static let backupMayHoldNote =
        "What you deleted may still be in your backup on Google Drive. See Settings → Storage."

    private static let openPageNote =
        "Recall could not tell whether the last page from before that time was still open, so it "
        + "was kept. To be sure it goes, delete back to when Recall first saved it."

    private func summary(listingErrors: Bool) -> String {
        func count(_ value: Int, _ unit: String) -> String {
            "\(value) \(unit)" + (value == 1 ? "" : "s")
        }
        let counts =
            count(records.moments, "screen moment") + ", "
            + (records.pins == 0 ? "" : count(records.pins, "pin") + ", ")
            + count(records.transcriptSegments, "transcript segment") + ", "
            + count(records.audioSegments.count, "audio record") + ", "
            + count(records.videoSegments.count, "video record") + " and "
            + count(records.frames, "frame")
        var notes =
            earlierDeleted == 0
            ? "" : " Also deleted \(count(earlierDeleted, "recording")) from an earlier history."
        notes += backupNote(listingErrors: listingErrors)
        if driveRemovalQueued {
            notes +=
                " Removal of matching copies on Google Drive is pending. It needs Recall to be "
                + "signed in to Google."
        }
        if driveCopiesStay { notes += " " + DriveCopiesLeft.deleteNote }
        if records.backupCannotBeReached {
            notes += " " + Self.backupMayHoldNote
        } else if records.backupRemovalPending {
            notes += " Removal from your full backup is pending."
        }
        if let backupStays { notes += " " + backupStays }
        if let keptAfter {
            notes +=
                " Everything dated after \(DeletionPeriod.text(keptAfter)) was kept, except any "
                + "recordings of Recall’s own windows that had to go, with everything else in "
                + "those videos."
        }
        notes += " Copies shared outside Recall are unaffected."
        if records.mayHaveKeptOpenPage { notes += " " + Self.openPageNote }
        guard records.purged else {
            return "Removed \(counts). The text is gone from search, but scrubbing it from "
                + "the database file did not finish. Recall will finish it later." + notes
        }
        return "Deleted \(counts)." + notes
    }

    private func backupNote(listingErrors: Bool) -> String {
        var note = ""
        if !records.backups.isEmpty {
            let count = records.backups.count
            note +=
                " Also deleted \(count) database \(count == 1 ? "copy" : "copies") from before "
                + "an upgrade."
        }
        if !records.backupErrors.isEmpty {
            if listingErrors {
                note += " " + records.backupErrors.joined(separator: "; ") + "."
            }
            note += " " + Self.oldCopyNote
        }
        return note
    }
}
