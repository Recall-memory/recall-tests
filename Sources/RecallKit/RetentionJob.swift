import Foundation
import RecallCore
import RecallStorage

public struct RetentionJob: Sendable {
    let database: RecallDatabase
    let mediaFolder: MediaFolder
    var policy: RetentionPolicy
    var keepsDatabaseCopies = false
    private let mediaFiles: LazyMediaFiles?
    private let freeSpace: @Sendable (URL) -> Int64?
    private let lastCleanup: CleanupMark?
    let onRemoval: @Sendable () -> Void
    var beforeDeleting: @Sendable (DeletionStep) throws -> Void = { _ in }

    public init(
        database: RecallDatabase,
        mediaFolder: MediaFolder,
        policy: RetentionPolicy,
        mediaFiles: LazyMediaFiles? = nil,
        lastCleanup: CleanupMark? = nil,
        freeSpace: @escaping @Sendable (URL) -> Int64? = {
            DatabaseUpgrade.availableBytes(in: $0)
        },
        onRemoval: @escaping @Sendable () -> Void = {}
    ) {
        self.database = database
        self.mediaFolder = mediaFolder
        self.policy = policy
        self.mediaFiles = mediaFiles
        self.lastCleanup = lastCleanup
        self.freeSpace = freeSpace
        self.onRemoval = onRemoval
    }

    public func dateJump(
        by dates: CleanupDates,
        now: Date,
        steady: CleanupDates.Steady = .now,
        tidies: Bool = false
    ) throws -> DateJump? {
        var jump = try dates.check(
            now: now,
            steady: steady,
            asksAfter: policy.asksAfterJump,
            newestRecording: newestRecording
        )
        if let days = jump?.days, let restoredAt = restoredAt {
            jump?.isRestored = now.addingTimeInterval(-Double(days) * Self.day) < restoredAt
        }
        if let jump, tidies {
            _ = try? MediaSweep(
                database: database,
                mediaFolder: mediaFolder,
                mediaFiles: mediaFiles
            ).run(now: now, sparing: jump.spared)
        }
        return jump
    }

    private var restoredAt: Date? {
        RestoredBackup.load(in: mediaFolder.dataDirectory)?.restoredAt
    }

    private func newestRecording(notAfter end: Date) throws -> Date? {
        let history = EarlierHistory(database: database, folder: mediaFolder)
        let own = try database.newestRecording(notAfter: end)
        let earlier =
            history.beganWithRestore && own != nil
            ? [] : try history.recordings().map(\.started).filter { $0 <= end }
        let newest: [Date?] = [earlier.max(), own]
        return newest.compactMap { $0 }.max()
    }

    public func oldRecordings(now: Date = Date()) throws -> OldRecordings {
        let report = try run(now: now, dryRun: true)
        let budget = report.budget
        let hasBackup = RestoredBackup.mayHoldRecordings(of: mediaFolder.dataDirectory)
        func isStillSomewhere(_ file: String) -> Bool { hasBackup || isOnThisMac(file) }
        let videos =
            report.videoSegments.filter { isStillSomewhere($0.file) }.count + report.localOnly
        let sounds = report.audioSegments.filter { isStillSomewhere($0.file) }.count
        let moreVideos: Int = budget?.videoSegments.count ?? 0
        let moreLocalOnly: Int = budget?.localOnly ?? 0
        let moreSounds: Int = budget?.audioSegments.count ?? 0
        let copies = Set(report.backups).union(budget?.backups ?? [])
        var old = OldRecordings(
            videos: videos + moreVideos + moreLocalOnly,
            sounds: sounds + moreSounds,
            texts: report.textRecords,
            pins: report.pins,
            databaseCopies: copies.count,
            earlier: report.earlierExpired
        )
        if report.textRecords > 0, let days = policy.textDays {
            old.texts += try database.windowCopyCount(
                from: now.addingTimeInterval(-Double(days) * Self.day),
                to: now.addingTimeInterval(-OwnWindowReview.copyLife(textDays: days))
            )
        }
        old.olderText = budget?.needsText ?? false
        if hasBackup {
            let neverSent = try RestoredBackup.neverSent(in: database)
            let files = report.videoSegments.map(\.file) + report.audioSegments.map(\.file)
            old.onlyInBackup = files.count { !neverSent.contains($0) && !isOnThisMac($0) }
        }
        return old
    }

    private func isOnThisMac(_ file: String) -> Bool {
        (try? mediaFolder.url(for: file)).map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false
    }

    public func runUnlessHeld(now: Date = Date()) throws -> RetentionReport {
        try run(now: now, stopsWhenHeld: true)
    }

    public func run(
        now: Date = Date(),
        dryRun: Bool = false,
        keepsMedia: Bool = false,
        stopsWhenHeld: Bool = false
    ) throws -> RetentionReport {
        do {
            return try clean(
                now: now,
                dryRun: dryRun,
                keepsMedia: keepsMedia,
                stopsWhenHeld: stopsWhenHeld
            )
        } catch  where Self.isDiskFull(error) && !dryRun && !keepsMedia {
            return try cleanFullDisk(now: now, stopsWhenHeld: stopsWhenHeld, after: error)
        }
    }

    func clean(
        now: Date,
        dryRun: Bool = false,
        keepsMedia: Bool = false,
        stopsWhenHeld: Bool = false
    ) throws -> RetentionReport {
        let directory = mediaFolder.dataDirectory
        var isHeld = false
        func holds() -> Bool {
            if stopsWhenHeld, !isHeld { isHeld = GoogleDriveSwitch.isOn(in: directory) }
            return isHeld
        }
        let audioCutoff = now.addingTimeInterval(-Double(policy.audioDays) * Self.day)
        let videoCutoff = now.addingTimeInterval(-Double(policy.videoDays) * Self.day)
        let copyVideoCutoff = OwnWindowReview.oldestVideo(videoDays: policy.videoDays, now: now)
        let textCutoff = policy.textDays.map { now.addingTimeInterval(-Double($0) * Self.day) }
        let local = localOnly(endedBefore: holds() ? .distantPast : videoCutoff, dryRun: dryRun)
        if (local.expired?.removed ?? 0) > 0 { onRemoval() }
        let expiring = local.expiring
        let witnesses = Set(expiring.flatMap(\.files))
        var copyFiles: [String] = []
        var note: DriveForgetList.Note?
        defer { note.map { DriveForgetList.discard($0, unlessGoneFrom: database) } }
        let copyTextCutoff = now.addingTimeInterval(
            -OwnWindowReview.copyLife(textDays: policy.textDays)
        )
        var oldText = RetentionReport(policy: policy, dryRun: false)
        let keepsAged = holds()
        if !dryRun, let textCutoff, !keepsAged {
            try beforeDeleting(.oldText)
            try deleteOldText(before: textCutoff, copiesBefore: copyTextCutoff, into: &oldText)
        }
        var report = try database.inTransaction {
            let audio = try database.audioSegments.segments(from: .distantPast, to: audioCutoff)
            let audioEnd = Self.deletionEnd(cutoff: audioCutoff, spans: audio.map(Self.span))
            let video = try database.video.segments(from: .distantPast, to: videoCutoff)
                .filter { $0.endedAt < videoCutoff }
            if dryRun {
                let copies = try database.copyVideo(endedBefore: copyVideoCutoff)
                    .filter { $0.endedAt >= videoCutoff }
                var report = RetentionReport(
                    policy: policy,
                    dryRun: true,
                    audioSegments: audio.filter { $0.startedAt < audioEnd },
                    videoSegments: video.filter { !witnesses.holdsWitness(of: $0) } + copies
                )
                report.localOnly = expiring.count
                if let textCutoff {
                    let rows = try database.recentRows(since: textCutoff)
                    report.textRecords = rows.allTextRows - rows.textRows
                    report.pins = try database.pins.count(before: textCutoff)
                }
                return report
            }
            try beforeDeleting(.everythingOld)
            var report = RetentionReport(policy: policy, dryRun: false)
            report.textRecords = oldText.textRecords
            if !keepsMedia, !keepsAged {
                let framesBefore = try database.video.frameCount()
                report.videoSegments = try database.video.deleteSegments(endedBefore: videoCutoff)
                let copies = try database.deleteCopyVideo(endedBefore: copyVideoCutoff)
                report.videoSegments += copies
                copyFiles = copies.map(\.file)
                report.audioSegments = try database.audioSegments.delete(
                    from: .distantPast,
                    to: audioEnd
                )
                report.frames = framesBefore - (try database.video.frameCount())
            }
            if let textCutoff, !keepsAged {
                report.pins = try database.pins.count(before: textCutoff)
                let expired = try database.deleteTextWithCopies(
                    before: textCutoff,
                    copiesBefore: copyTextCutoff
                )
                report.textRecords = oldText.textRecords + expired.records
                report.videoSegments += expired.videoSegments
                copyFiles += expired.videoSegments.map(\.file)
            }
            if report.textRecords > 0 { try database.markPurgePending() }
            note = try? DriveForgetList.prepare(copyFiles, in: directory)
            return report
        }
        if !dryRun,
            !report.audioSegments.isEmpty || !report.videoSegments.isEmpty
                || report.textRecords > oldText.textRecords
        {
            onRemoval()
        }
        let earlier = EarlierHistory(database: database, folder: mediaFolder)
        func isPastItsAge(_ recording: EarlierRecording) -> Bool {
            !keepsMedia && !holds()
                && recording.ended < (recording.kind == .audio ? audioCutoff : videoCutoff)
        }
        func readEarlier() -> [EarlierRecording]? {
            do {
                return try earlier.recordings()
            } catch {
                report.fileErrors.append("recordings from an earlier history: \(error)")
                return nil
            }
        }
        func noteEarlier(_ recordings: [EarlierRecording]?) {
            let playable = recordings?.filter(\.isPlayable) ?? []
            report.earlierExpired = playable.count(where: isPastItsAge)
            report.earlierRecordings = playable.count - report.earlierExpired
            guard !holds() else { return }
            report.backups = DatabaseUpgrade.expiredBackups(in: directory, now: now) {
                earlier.keepsBackup(from: $0, now: now)
            }
        }
        report.localOnly = local.expired?.removed ?? report.localOnly
        report.fileErrors += local.errors
        if dryRun {
            noteEarlier(readEarlier())
            report.budget = storageBudget()?.dryRun(
                now: now,
                leaving: StorageBudget.Leaving(
                    video: report.videoSegments,
                    audio: report.audioSegments,
                    localOnly: expiring
                )
            )
            report.noteDriveCopies(in: directory)
            return report
        }
        report.fileErrors += DriveForgetList.queue(copyFiles, noted: note, in: directory).errors
        note = nil
        deleteFiles(of: &report)
        report.videoSegments += oldText.videoSegments
        report.frames += oldText.frames
        report.filesDeleted += oldText.filesDeleted
        report.fileErrors += oldText.fileErrors
        let found = readEarlier()
        noteEarlier(found)
        var expired = 0
        for recording in found ?? [] where isPastItsAge(recording) {
            if recording.isPlayable { expired += 1 }
            do {
                if try earlier.remove(recording) { onRemoval() }
            } catch {
                report.fileErrors.append("\(recording.url.lastPathComponent): \(error)")
            }
        }
        report.earlierRecordings += report.earlierExpired - expired
        report.earlierExpired = expired
        _ = try? database.purgeDeletedContent(textDeleted: report.textRecords > 0)
        sweepLeftovers(now: now, into: &report)
        let copies = report.backups
        report.backups = []
        for name in copies where !holds() && !keepsDatabaseCopies {
            report.backups.append(name)
            do {
                try DatabaseUpgrade.removeBackup(named: name, in: directory)
            } catch {
                report.fileErrors.append("\(name): \(error)")
            }
        }
        if holds() {
            report.isHeld = true
            report.noteDriveCopies(in: directory)
            return report
        }
        report.budget = storageBudget()?.enforce(now: now, keepsMedia: keepsMedia)
        if report.budget?.removedRecordings == true { onRemoval() }
        report.noteDriveCopies(in: directory)
        return report
    }

    private func deleteOldText(
        before cutoff: Date,
        copiesBefore copyCutoff: Date,
        into report: inout RetentionReport
    ) throws {
        let directory = mediaFolder.dataDirectory
        var note: DriveForgetList.Note?
        defer { note.map { DriveForgetList.discard($0, unlessGoneFrom: database) } }
        let copies = try database.deleteCopiesOfOldText(
            before: cutoff,
            copiesBefore: copyCutoff,
            beforeCommit: { note = try? DriveForgetList.prepare($0.map(\.file), in: directory) }
        )
        if copies.records > 0 || !copies.videoSegments.isEmpty { onRemoval() }
        report.videoSegments = copies.videoSegments
        report.frames = copies.frames
        report.fileErrors +=
            DriveForgetList.queue(copies.videoSegments.map(\.file), noted: note, in: directory)
            .errors
        note = nil
        deleteFiles(of: &report)
        report.textRecords =
            try copies.records
            + database.deleteText(startedBefore: cutoff, onRemoval: onRemoval)
    }

    private var coverage: CoverageRetention {
        CoverageRetention(database: database, folder: mediaFolder)
    }

    private func localOnly(endedBefore cutoff: Date, dryRun: Bool)
        -> (expiring: [LocalOnlyMaterial], expired: CoverageExpiry?, errors: [String])
    {
        do {
            if dryRun {
                return (try coverage.localOnly(endedBefore: cutoff), nil, [])
            }
            let expired = try coverage.expire(endedBefore: cutoff)
            return ([], expired, expired.errors)
        } catch {
            return ([], nil, ["local-only video: \(error)"])
        }
    }

    private func storageBudget() -> StorageBudget? {
        guard let budgetBytes = policy.budgetBytes else { return nil }
        var budget = StorageBudget(
            database: database,
            mediaFolder: mediaFolder,
            budget: budgetBytes,
            deletesOldText: policy.deletesOldTextWhenFull
        )
        if policy.fitsFreeSpace {
            budget.lowSpace = LowSpaceLimit(
                policy: policy,
                free: freeSpace(mediaFolder.dataDirectory).map {
                    $0 + BackupSpace(in: mediaFolder.dataDirectory).total
                },
                lastUsed: lastCleanup.flatMap { $0.used > 0 ? $0.used : nil },
                recorded: recordedSinceLastCleanup()
            )
        }
        return budget
    }

    private func recordedSinceLastCleanup() -> Int64 {
        guard let lastCleanup,
            let recent = try? database.recentRows(
                since: lastCleanup.at.addingTimeInterval(-Self.longestRecording)
            )
        else { return 0 }
        return recent.videoBytes + recent.audioBytes + lastCleanup.leftOver
    }

    static func deletionEnd(cutoff: Date, spans: [(start: Date, end: Date)]) -> Date {
        let stillKept = spans.filter { $0.end > cutoff }.map(\.start)
        return min(cutoff, stillKept.min() ?? cutoff)
    }

    private static let day: TimeInterval = 24 * 60 * 60
    private static let longestRecording: TimeInterval = 10 * 60

    private static func span(_ segment: AudioSegment) -> (start: Date, end: Date) {
        (segment.startedAt, segment.endedAt)
    }

    private func deleteFiles(of report: inout RetentionReport) {
        let files = report.audioSegments.map(\.file) + report.videoSegments.map(\.file)
        for file in files {
            do {
                let present = try FileManager.default.fileExists(
                    atPath: mediaFolder.url(for: file).path
                )
                try mediaFolder.delete(file)
                if present { report.filesDeleted += 1 }
                try removeFolderIfEmpty(containing: file)
            } catch {
                report.fileErrors.append("\(file): \(error)")
            }
        }
    }

    private func sweepLeftovers(now: Date, into report: inout RetentionReport) {
        do {
            let sweep = try MediaSweep(
                database: database,
                mediaFolder: mediaFolder,
                mediaFiles: mediaFiles
            ).run(now: now)
            report.sweptFiles = sweep.removed
            report.unreadRecordings = sweep.unread
            report.fileErrors += sweep.errors
        } catch {
            report.fileErrors.append("sweep: \(error)")
        }
    }

    func removeFolderIfEmpty(containing file: String) throws {
        let folder = try mediaFolder.url(for: file).deletingLastPathComponent()
        let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        if contents?.isEmpty == true {
            try FileManager.default.removeItem(at: folder)
        }
    }
}
