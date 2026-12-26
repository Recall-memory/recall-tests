import Foundation
import RecallCore
import RecallStorage

public enum BudgetShortfall: Equatable, Sendable {
    case textIsKept(mediaBytes: Int64)
    case newestDayIsKept(olderBytes: Int64)
    case backupIsKept(olderBytes: Int64)

    var sentence: String {
        switch self {
        case .textIsKept(let media):
            "Video and audio that can go add up to only \(Bytes.text(media)), and the rest "
                + "is text, which is kept because storage.deleteOldTextWhenFull is off"
        case .newestDayIsKept(let older):
            "Everything older than 24 hours adds up to only \(Bytes.text(older)), and the last 24 "
                + "hours and anything not yet transcribed are always kept"
        case .backupIsKept(let older):
            "Only \(Bytes.text(older)) can go, because Recall keeps text from the first recording on "
                + "that may be only in your Google Drive backup"
        }
    }

    var advice: String {
        switch self {
        case .textIsKept: "Raise storage.budgetGB or turn storage.deleteOldTextWhenFull on."
        case .newestDayIsKept, .backupIsKept: "Raise storage.budgetGB."
        }
    }
}

public struct BudgetPlan: Equatable, Sendable {
    public var budget: Int64
    public var sizes: StoreSizes
    public var deletesOldText: Bool
    public var videoSegments: [VideoSegment] = []
    package var localOnly: [LocalOnlyMaterial] = []
    public var localOnlyCutoff: Date?
    public var audioSegments: [AudioSegment] = []
    public var needsText = false
    public var textCutoff: Date
    public var shortfall: BudgetShortfall?
    var keepsHistory = false
    var textExcess: Int64 = 0

    public var isOver: Bool { sizes.total > budget }

    public var statusLine: String? {
        guard isOver else { return nil }
        let start = "Over budget:   \(Bytes.text(sizes.total)) of \(Bytes.text(budget)). "
        if let shortfall {
            return start + "The next retention run deletes nothing: " + shortfall.sentence + ". "
                + shortfall.advice
        }
        var steps: [String] = []
        if !videoSegments.isEmpty || !localOnly.isEmpty { steps.append("the oldest video") }
        if !audioSegments.isEmpty { steps.append("the oldest audio") }
        if needsText { steps.append("the oldest text and its pins") }
        return start + "The next retention run deletes " + steps.joined(separator: ", then ")
            + ", keeping the last 24 hours."
    }
}

public struct BudgetReport: Equatable, Sendable {
    public var budget: Int64
    public var before: Int64
    public var after: Int64
    public var dryRun = false
    public var videoSegments: [VideoSegment] = []
    public var localOnly = 0
    public var audioSegments: [AudioSegment] = []
    public var textRecords = 0
    public var pins = 0
    public var needsText = false
    public var deletesOldText: Bool
    public var shortfall: BudgetShortfall?
    public var errors: [String] = []
    public var backups: [String] = []
    public var newestDeleted: Date?
    public var keepsHistory = false
    public var leftOver: Int64 = 0

    public init(budget: Int64, before: Int64, after: Int64, deletesOldText: Bool) {
        self.budget = budget
        self.before = before
        self.after = after
        self.deletesOldText = deletesOldText
    }

    public var isOver: Bool { after > budget }

    var removedRecordings: Bool {
        !dryRun
            && (!videoSegments.isEmpty || !audioSegments.isEmpty || localOnly > 0
                || textRecords > 0)
    }

    public var summary: String {
        let failures =
            errors.isEmpty ? "" : " It stopped on an error: \(errors.joined(separator: "; "))."
        let copies =
            "\(backups.count) database \(backups.count == 1 ? "copy" : "copies") from before "
            + "an upgrade"
        guard before > budget else {
            return "Disk use \(Bytes.text(before)) is within the \(Bytes.text(budget)) budget."
                + failures
        }
        let over = "Disk use \(Bytes.text(before)) is over the \(Bytes.text(budget)) budget."
        if keepsHistory, shortfall == nil, !needsText, newestDeleted == nil, backups.isEmpty,
            videoSegments.isEmpty, audioSegments.isEmpty, localOnly == 0
        {
            return over + " \(dryRun ? "Would delete nothing" : "Nothing was deleted"). What was "
                + "added counts toward the next cleanup." + failures
        }
        if let shortfall {
            let start =
                backups.isEmpty
                ? " Nothing was deleted: "
                : " \(dryRun ? "Would delete" : "Deleted") \(copies) and nothing else: "
            return over + start + shortfall.sentence + ". " + shortfall.advice + failures
        }
        if dryRun {
            var parts = [
                "\(videoSegments.count) video files", "\(audioSegments.count) audio files",
            ]
            if localOnly > 0 { parts.insert(Self.localOnlyText(localOnly), at: 1) }
            if !backups.isEmpty { parts.insert(copies, at: 0) }
            if needsText { parts.append("the oldest text and its pins") }
            return over + " Would delete " + parts.joined(separator: ", ")
                + ", oldest first, keeping the last 24 hours."
        }
        var deleted = [
            "\(videoSegments.count) video files", "\(audioSegments.count) audio files",
        ]
        if localOnly > 0 { deleted.insert(Self.localOnlyText(localOnly), at: 1) }
        if !backups.isEmpty { deleted.insert(copies, at: 0) }
        if textRecords > 0 {
            deleted.append("\(textRecords) text records")
        }
        if pins > 0 { deleted.append("\(pins) \(pins == 1 ? "pin" : "pins")") }
        let line =
            over + " Deleted " + deleted.joined(separator: ", ")
            + ", oldest first, now \(Bytes.text(after))."
        guard isOver, !keepsHistory else { return line + failures }
        return line + " Still over budget." + failures
    }

    func deletionNote(calendar: Calendar, locale: Locale) -> String? {
        var kinds: [String] = []
        if !videoSegments.isEmpty || localOnly > 0 { kinds.append("video") }
        if !audioSegments.isEmpty { kinds.append("sound") }
        if textRecords > 0 { kinds.append("text") }
        guard !dryRun, !kinds.isEmpty, let newestDeleted else { return nil }
        var style = Date.FormatStyle.dateTime.month(.wide).day().locale(locale)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        let list = kinds.count == 3 ? "video, sound and text" : kinds.joined(separator: " and ")
        return "Recall reached its storage limit and deleted \(list) from "
            + "\(newestDeleted.formatted(style)) and earlier."
    }

    mutating func follow(_ plan: BudgetPlan) {
        budget = plan.budget
        after = plan.sizes.total
        shortfall = plan.shortfall
        keepsHistory = plan.keepsHistory
        leftOver = plan.keepsHistory ? max(0, plan.sizes.total - plan.budget) : 0
    }

    mutating func noteDeleted(_ date: Date, bytes: Int64) {
        newestDeleted = max(newestDeleted ?? date, date)
        leftOver = max(0, leftOver - bytes)
    }

    static func localOnlyText(_ count: Int) -> String {
        "\(count) local-only video \(count == 1 ? "record" : "records")"
    }
}

struct LowSpaceLimit: Sendable {
    let policy: RetentionPolicy
    let free: Int64?
    let lastUsed: Int64?
    let recorded: Int64

    func limit(used: Int64) -> Int64? {
        policy.limit(used: used, free: free, added: min(used - (lastUsed ?? used), recorded))
    }

    func fitted(used: Int64) -> Int64? { policy.budget(used: used, free: free) }
}

public struct StorageBudget: Sendable {
    public static let newestKept: TimeInterval = 24 * 60 * 60

    let database: RecallDatabase
    let mediaFolder: MediaFolder
    let budget: Int64
    let deletesOldText: Bool
    var lowSpace: LowSpaceLimit?
    private let keptBefore: Date

    public init(
        database: RecallDatabase,
        mediaFolder: MediaFolder,
        budget: Int64,
        deletesOldText: Bool
    ) {
        self.database = database
        self.mediaFolder = mediaFolder
        self.budget = budget
        self.deletesOldText = deletesOldText
        keptBefore = RestoredBackup.keptForSpace(in: mediaFolder.dataDirectory)
    }

    public func plan(now: Date, sizes measured: StoreSizes? = nil) throws -> BudgetPlan {
        let sizes = try measured.map {
            try Self.leavingOutEarlier($0, in: database, mediaFolder: mediaFolder, now: now)
        }
        return try plan(now: now, sizes: sizes, leaving: Leaving())
    }

    func plan(now: Date, sizes measured: StoreSizes?, leaving gone: Leaving) throws -> BudgetPlan {
        var sizes = try measured ?? measure(now: now)
        let goneHere = (
            video: gone.video.filter { mayGo($0.file, from: $0.startedAt) },
            audio: gone.audio.filter { mayGo($0.file, from: $0.startedAt) }
        )
        let goneLocalBytes = gone.localOnly.reduce(0) { $0 + $1.bytes }
        sizes.video = max(
            0,
            sizes.video - goneHere.video.reduce(0) { $0 + Int64($1.bytes) } - goneLocalBytes
        )
        sizes.audio = max(0, sizes.audio - goneHere.audio.reduce(0) { $0 + Int64($1.bytes) })
        let keepAfter = now.addingTimeInterval(-Self.newestKept)
        let limit = lowSpace?.limit(used: sizes.total) ?? budget
        var plan = BudgetPlan(
            budget: limit,
            sizes: sizes,
            deletesOldText: deletesOldText,
            textCutoff: try textCutoff(keepAfter: keepAfter, leaving: gone)
        )
        plan.keepsHistory = limit < budget
        guard plan.isOver else { return plan }
        let goneVideo = Set(gone.video.compactMap(\.id))
        let goneAudio = Set(gone.audio.compactMap(\.id))
        let goneLocal = Set(gone.localOnly.flatMap(\.files))
        let video = try database.video.segments(from: .distantPast, to: keepAfter)
            .filter { $0.endedAt <= keepAfter && !goneVideo.contains($0.id ?? -1) }
            .filter { mayGo($0.file, from: $0.startedAt) }
        let local = try coverage.localOnly(endedBefore: keepAfter)
            .filter { !$0.files.contains(where: goneLocal.contains) }
        let visual = (video.map(Visual.segment) + local.map(Visual.localOnly))
            .sorted { $0.endedAt < $1.endedAt }
        let audio = try database.audioSegments.transcribedSegments(endedBy: keepAfter)
            .filter { !goneAudio.contains($0.id ?? -1) && mayGo($0.file, from: $0.startedAt) }
        let excess = sizes.total - limit
        let visualBytes = visual.reduce(0) { $0 + $1.bytes }
        let mediaBytes = visualBytes + Self.bytes(audio)
        if mediaBytes >= excess {
            let whole = plan.keepsHistory
            let groups = whole ? Self.endingTogether(visual) : visual.map { [$0] }
            let chosen = Self.prefix(of: groups, covering: excess, whole: whole) { group in
                group.reduce(0) { $0 + $1.bytes }
            }.flatMap { $0 }
            plan.choose(chosen, among: local, keepAfter: keepAfter)
            let rest = excess - chosen.reduce(0) { $0 + $1.bytes }
            if rest > 0, chosen.count == visual.count {
                plan.audioSegments = Self.prefix(of: audio, covering: rest, whole: whole) {
                    Int64($0.bytes)
                }
            }
            return plan
        }
        guard deletesOldText else {
            plan.shortfall = .textIsKept(mediaBytes: mediaBytes)
            return plan
        }
        let olderText = try textBytes(before: plan.textCutoff, sizes: sizes)
        guard mediaBytes + olderText >= excess else {
            let older = mediaBytes + olderText
            plan.shortfall =
                try firstOnlyInBackup(before: keepAfter, leaving: gone) == nil
                ? .newestDayIsKept(olderBytes: older) : .backupIsKept(olderBytes: older)
            return plan
        }
        plan.choose(visual, among: local, keepAfter: keepAfter)
        plan.audioSegments = audio
        plan.needsText = true
        plan.textExcess = excess - mediaBytes
        return plan
    }

    func enforce(now: Date, keepsMedia: Bool = false) -> BudgetReport {
        var report = BudgetReport(
            budget: budget,
            before: 0,
            after: 0,
            deletesOldText: deletesOldText
        )
        do {
            var plan = try plan(now: now, sizes: settled(now: now), leaving: Leaving())
            report.before = plan.sizes.total
            if deletesBackups(plan) {
                let backups = DatabaseUpgrade.removeAllBackups(in: mediaFolder.dataDirectory)
                report.backups = backups.removed
                report.errors += backups.errors
                plan = try self.plan(now: now, sizes: settled(now: now), leaving: Leaving())
            }
            report.follow(plan)
            if keepsMedia { report.leftOver = 0 }
            guard plan.isOver, plan.shortfall == nil else { return report }
            if keepsMedia {
                let held = !plan.videoSegments.isEmpty || !plan.audioSegments.isEmpty
                if held { plan.needsText = false }
                plan.videoSegments = []
                plan.audioSegments = []
            }
            expireLocalOnly(
                before: plan.localOnlyCutoff,
                newest: plan.localOnly.map(\.endedAt).max(),
                into: &report
            )
            try deleteVideo(plan.videoSegments, into: &report)
            try deleteAudio(plan.audioSegments, into: &report)
            var sizes = try settled(now: now)
            if plan.needsText, sizes.total > plan.budget {
                let over = sizes.total - plan.budget
                try deleteOldestText(
                    over: plan.keepsHistory ? min(over, plan.textExcess) : over,
                    before: plan.textCutoff,
                    sizes: sizes,
                    into: &report
                )
                sizes = try settled(now: now)
            }
            report.after = sizes.total
        } catch {
            report.errors.append("\(error)")
        }
        return report
    }

    func dryRun(now: Date, leaving gone: Leaving) -> BudgetReport {
        var report = BudgetReport(
            budget: budget,
            before: 0,
            after: 0,
            deletesOldText: deletesOldText
        )
        report.dryRun = true
        do {
            let measured = try measure(now: now)
            var plan = try plan(now: now, sizes: measured, leaving: gone)
            report.before = plan.sizes.total
            if deletesBackups(plan) {
                report.backups = DatabaseUpgrade.backups(in: mediaFolder.dataDirectory).map(\.name)
                var sizes = measured
                sizes.backups = 0
                plan = try self.plan(now: now, sizes: sizes, leaving: gone)
            }
            report.follow(plan)
            report.videoSegments = plan.videoSegments
            report.localOnly = plan.localOnly.count
            report.audioSegments = plan.audioSegments
            report.needsText = plan.needsText
        } catch {
            report.errors.append("\(error)")
        }
        return report
    }

    private func deletesBackups(_ plan: BudgetPlan) -> Bool {
        let used = plan.sizes.total
        return used > lowSpace?.fitted(used: used) ?? budget && plan.sizes.backups > 0
    }

    private func settled(now: Date) throws -> StoreSizes {
        _ = try? database.purgeDeletedContent(textDeleted: false)
        return try measure(now: now)
    }

    private var coverage: CoverageRetention {
        CoverageRetention(database: database, folder: mediaFolder)
    }

    private func mayGo(_ file: String, from start: Date) -> Bool {
        start >= keptBefore && Self.isOnThisMac(file, in: mediaFolder)
    }

    private static func isOnThisMac(_ file: String, in folder: MediaFolder) -> Bool {
        guard let url = try? folder.url(for: file) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func measure(now: Date) throws -> StoreSizes {
        var sizes = try StorageUsage.measure(
            dataDirectory: mediaFolder.dataDirectory,
            database: database,
            now: now,
            growth: false
        ).sizes
        let earlier = EarlierHistory(database: database, folder: mediaFolder)
        let files = try earlier.files()
        sizes.audio = files.audioBytes
        sizes.video = files.videoBytes
        try Self.leaveOutRestored(in: database, mediaFolder, from: &sizes)
        Self.leaveOutCopies(of: earlier, from: &sizes, now: now)
        return sizes
    }

    private static func leaveOutCopies(
        of earlier: EarlierHistory,
        from sizes: inout StoreSizes,
        now: Date
    ) {
        let own = BackupSpace(in: earlier.dataDirectory).safetyCopies
        sizes.backups = keepsCopies(earlier, now: now) ? 0 : max(0, sizes.backups - own)
    }

    private static func keepsCopies(_ earlier: EarlierHistory, now: Date) -> Bool {
        DatabaseUpgrade.backups(in: earlier.dataDirectory).contains {
            earlier.keepsBackup(from: $0.date, now: now)
        }
    }

    package static func leavingOutEarlier(
        _ measured: StoreSizes,
        in database: RecallDatabase,
        mediaFolder: MediaFolder,
        now: Date
    ) throws -> StoreSizes {
        var sizes = measured
        let earlier = EarlierHistory(database: database, folder: mediaFolder)
        let recordings = try earlier.recordings()
        for recording in recordings {
            switch recording.kind {
            case .audio: sizes.audio = max(0, sizes.audio - recording.bytes)
            case .video: sizes.video = max(0, sizes.video - recording.bytes)
            }
        }
        try leaveOutRestored(in: database, mediaFolder, from: &sizes)
        leaveOutCopies(of: earlier, from: &sizes, now: now)
        return sizes
    }

    private static func leaveOutRestored(
        in database: RecallDatabase,
        _ folder: MediaFolder,
        from sizes: inout StoreSizes
    ) throws {
        let end = RestoredBackup.keptForSpace(in: folder.dataDirectory)
        guard end > .distantPast else { return }
        let video = try database.video.segments(from: .distantPast, to: end)
            .filter { $0.startedAt < end && isOnThisMac($0.file, in: folder) }
        let audio = try database.audioSegments.segments(from: .distantPast, to: end)
            .filter { $0.startedAt < end && isOnThisMac($0.file, in: folder) }
        sizes.video = max(0, sizes.video - bytes(video))
        sizes.audio = max(0, sizes.audio - bytes(audio))
    }

    private func textCutoff(keepAfter: Date, leaving gone: Leaving) throws -> Date {
        let waiting = try database.transcripts.pendingAudioSegments(
            excluding: Set(gone.audio.compactMap(\.identity)),
            limit: 1
        ).first?.startedAt
        let onlyInBackup = try firstOnlyInBackup(before: keepAfter, leaving: gone)
        return min(keepAfter, waiting ?? keepAfter, onlyInBackup ?? keepAfter)
    }

    private func firstOnlyInBackup(before end: Date, leaving gone: Leaving) throws -> Date? {
        guard RestoredBackup.mayHoldRecordings(of: mediaFolder.dataDirectory) else { return nil }
        let skipped = try RestoredBackup.neverSent(in: database)
            .union(gone.video.map(\.file) + gone.audio.map(\.file))
        let video = try database.video.segments(from: .distantPast, to: end)
            .filter { !skipped.contains($0.file) && !mayGo($0.file, from: $0.startedAt) }
        let audio = try database.audioSegments.segments(from: .distantPast, to: end)
            .filter { !skipped.contains($0.file) && !mayGo($0.file, from: $0.startedAt) }
        return (video.map(\.startedAt) + audio.map(\.startedAt)).min()
    }

    private func textBytes(before cutoff: Date, sizes: StoreSizes) throws -> Int64 {
        let rows = try database.recentRows(since: cutoff)
        let older = rows.allTextRows - rows.textRows
        guard rows.allTextRows > 0, older > 0 else { return 0 }
        return (sizes.text + sizes.vectors) * Int64(older) / Int64(rows.allTextRows)
    }

    private func deleteVideo(_ chosen: [VideoSegment], into report: inout BudgetReport) throws {
        for segment in chosen {
            guard let id = segment.id,
                let deleted = try database.inTransaction({
                    try database.video.deleteSegment(id: id, matchingFile: segment.file)
                })
            else { continue }
            report.videoSegments.append(deleted)
            report.noteDeleted(deleted.startedAt, bytes: Int64(deleted.bytes))
            deleteFile(deleted.file, into: &report)
        }
    }

    private func expireLocalOnly(
        before cutoff: Date?,
        newest: Date?,
        into report: inout BudgetReport
    ) {
        guard let cutoff else { return }
        do {
            let expiry = try coverage.expire(endedBefore: cutoff)
            report.localOnly += expiry.removed
            if expiry.removed > 0 {
                report.noteDeleted(newest ?? cutoff, bytes: expiry.bytes)
            }
            report.errors += expiry.errors
        } catch {
            report.errors.append("local-only: \(error)")
        }
    }

    private func deleteAudio(_ chosen: [AudioSegment], into report: inout BudgetReport) throws {
        for segment in chosen {
            guard let id = segment.id,
                let deleted = try database.inTransaction({
                    try database.audioSegments.delete(id: id, matchingFile: segment.file)
                })
            else { continue }
            report.audioSegments.append(deleted)
            report.noteDeleted(deleted.startedAt, bytes: Int64(deleted.bytes))
            deleteFile(deleted.file, into: &report)
        }
    }

    private func deleteOldestText(
        over excess: Int64,
        before cutoff: Date,
        sizes: StoreSizes,
        into report: inout BudgetReport
    ) throws {
        let rows = try database.recentRows(since: .distantFuture).allTextRows
        guard rows > 0 else { return }
        let perRecord = max(1, (sizes.text + sizes.vectors) / Int64(rows))
        let wanted = Int((excess + perRecord - 1) / perRecord)
        let end = min(cutoff, try database.textRecordTime(oldestPlus: wanted) ?? cutoff)
        let witnesses = Set(try coverage.localOnly(endedBefore: .distantFuture).flatMap(\.files))
        let directory = mediaFolder.dataDirectory
        var note: DriveForgetList.Note?
        defer { note.map { DriveForgetList.discard($0, unlessGoneFrom: database) } }
        _ = try database.deleteRecordsNotingMedia(
            from: .distantPast,
            to: end,
            discardPendingIn: nil,
            automatic: true,
            beforeCommit: { note = try? DriveForgetList.prepare($0.copyFiles, in: directory) },
            beforeScrub: {
                removeText($0, noted: note, witnesses: witnesses, into: &report)
                note = nil
                if report.textRecords > 0 { report.noteDeleted(end, bytes: excess) }
            }
        )
    }

    private func removeText(
        _ deleted: DeletedRecords,
        noted note: DriveForgetList.Note?,
        witnesses: Set<String>,
        into report: inout BudgetReport
    ) {
        let video = deleted.videoSegments.filter { !witnesses.holdsWitness(of: $0) }
        report.textRecords += deleted.moments + deleted.transcriptSegments
        report.pins += deleted.pins
        report.videoSegments += video
        report.localOnly += deleted.videoSegments.count - video.count
        report.audioSegments += deleted.audioSegments
        let directory = mediaFolder.dataDirectory
        report.errors +=
            DriveForgetList.queue(deleted.copyFiles, noted: note, in: directory).errors
        for file in video.map(\.file) + deleted.audioSegments.map(\.file) {
            deleteFile(file, into: &report)
        }
    }

    private func deleteFile(_ file: String, into report: inout BudgetReport) {
        do {
            try mediaFolder.delete(file)
        } catch {
            report.errors.append("\(file): \(error)")
        }
    }

    private static func bytes<Item>(_ items: [Item]) -> Int64 where Item: SizedMedia {
        items.reduce(0) { $0 + Int64($1.bytes) }
    }

    struct Leaving: Sendable {
        var video: [VideoSegment]
        var audio: [AudioSegment]
        var localOnly: [LocalOnlyMaterial]

        init(
            video: [VideoSegment] = [],
            audio: [AudioSegment] = [],
            localOnly: [LocalOnlyMaterial] = []
        ) {
            self.video = video
            self.audio = audio
            self.localOnly = localOnly
        }
    }

    private static func endingTogether(_ visual: [Visual]) -> [[Visual]] {
        visual.reduce(into: []) { groups, item in
            if groups.last?.last?.endedAt == item.endedAt {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
            }
        }
    }

    static func prefix<Item>(
        of items: [Item],
        covering excess: Int64,
        whole: Bool = false,
        bytes: (Item) -> Int64
    ) -> [Item] {
        var chosen: [Item] = []
        var freed: Int64 = 0
        for item in items where freed < excess {
            if whole, freed + bytes(item) > excess { break }
            chosen.append(item)
            freed += bytes(item)
        }
        return chosen
    }
}

enum Visual {
    case segment(VideoSegment)
    case localOnly(LocalOnlyMaterial)

    var endedAt: Date {
        switch self {
        case .segment(let segment): segment.endedAt
        case .localOnly(let material): material.endedAt
        }
    }

    var bytes: Int64 {
        switch self {
        case .segment(let segment): Int64(segment.bytes)
        case .localOnly(let material): material.bytes
        }
    }

    var segment: VideoSegment? {
        guard case .segment(let segment) = self else { return nil }
        return segment
    }

    var localOnly: LocalOnlyMaterial? {
        guard case .localOnly(let material) = self else { return nil }
        return material
    }
}

extension BudgetPlan {
    mutating func choose(_ chosen: [Visual], among local: [LocalOnlyMaterial], keepAfter: Date) {
        videoSegments = chosen.compactMap(\.segment)
        guard let lastLocal = chosen.compactMap(\.localOnly).map(\.endedAt).max() else { return }
        localOnly = local.filter { $0.endedAt <= lastLocal }
        localOnlyCutoff = min(
            keepAfter,
            local.lazy.map(\.endedAt).filter { $0 > lastLocal }.min() ?? keepAfter
        )
    }
}

extension Set<String> {
    func holdsWitness(of segment: VideoSegment) -> Bool {
        [
            CoverageFiles.localPath(forWitness: segment.file),
            CoverageFiles.pagePath(forWitness: segment.file),
        ].contains { $0.map(contains) == true }
    }
}

protocol SizedMedia {
    var bytes: Int { get }
}

extension VideoSegment: SizedMedia {}
extension AudioSegment: SizedMedia {}
