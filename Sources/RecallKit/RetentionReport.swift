import Foundation
import RecallCore
import RecallStorage

public struct RetentionReport: Equatable, Sendable {
    public var policy: RetentionPolicy
    public var dryRun: Bool
    public var audioSegments: [AudioSegment]
    public var videoSegments: [VideoSegment]
    public var localOnly = 0
    public var frames: Int
    public var filesDeleted = 0
    public var fileErrors: [String] = []
    public var sweptFiles = 0
    public var unreadRecordings = 0
    public var earlierRecordings = 0
    public var earlierExpired = 0
    public var budget: BudgetReport?
    public var backups: [String] = []
    public var textRecords = 0
    public var pins = 0
    public var isHeld = false
    public var madeRoom = false
    var driveCopiesStay = false

    public init(
        policy: RetentionPolicy,
        dryRun: Bool,
        audioSegments: [AudioSegment] = [],
        videoSegments: [VideoSegment] = [],
        frames: Int = 0
    ) {
        self.policy = policy
        self.dryRun = dryRun
        self.audioSegments = audioSegments
        self.videoSegments = videoSegments
        self.frames = frames
    }

    public func limitNote(calendar: Calendar = .current, locale: Locale = .current) -> String? {
        budget?.deletionNote(calendar: calendar, locale: locale).flatMap(withAdvice)
    }

    private static let adviceStart = " To keep more, "

    public static func withoutAdvice(_ note: String) -> String {
        note.components(separatedBy: adviceStart)[0]
    }

    func withAdvice(_ deletion: String) -> String? {
        guard let budget else { return nil }
        let gigabytes = (max(budget.after, budget.budget) + 999_999_999) / 1_000_000_000
        return deletion + Self.adviceStart + "\(budget.keepsHistory ? "free up space, or " : "")"
            + "set storage.budgetGB above \(gigabytes) in config.json and reopen Recall."
    }

    mutating func noteDriveCopies(in directory: URL) {
        let sounds = audioSegments + (budget?.audioSegments ?? [])
        let videos = videoSegments + (budget?.videoSegments ?? [])
        let started = sounds.map(\.startedAt) + videos.map(\.startedAt)
        let earlier = earlierExpired > 0 ? [Date.distantPast] : []
        driveCopiesStay = DriveCopiesLeft.mayHold(started + earlier, in: directory)
    }

    public static let heldSummary =
        "Deleted nothing by age or space, because the old Google Drive archive is still on. Turn it "
        + "off in Settings → Storage."

    public var summary: String {
        let deletesNothing =
            audioSegments.isEmpty && videoSegments.isEmpty && localOnly == 0 && textRecords == 0
            && pins == 0 && earlierExpired == 0 && backups.isEmpty
        if isHeld, deletesNothing { return Self.heldSummary }
        let verb = dryRun ? "Would delete" : "Deleted"
        let audio = "\(audioSegments.count) audio files older than \(policy.audioDays) days"
        let video = "\(videoSegments.count) video files older than \(policy.videoDays) days"
        let frameText = dryRun ? "" : " (\(frames) frames)"
        let local =
            localOnly == 0
            ? ""
            : ", and \(BudgetReport.localOnlyText(localOnly)) older than \(policy.videoDays) days"
        let ages = "\(verb) \(audio) and \(video)\(frameText)\(local)."
        let pinned = pins == 0 ? "" : " and \(pins) \(pins == 1 ? "pin" : "pins")"
        let kept =
            policy.textDays.map {
                " \(verb) \(textRecords) text records\(pinned) older than \($0) days."
            }
            ?? ((budget?.textRecords ?? 0) == 0 ? " Text is kept." : "")
        let backupDays = DatabaseUpgrade.backupDays
        let removed =
            backups.isEmpty
            ? "" : " \(verb) \(backups.count) database backups older than \(backupDays) days."
        let unread =
            unreadRecordings == 0
            ? ""
            : " Kept \(unreadRecordings) \(unreadRecordings == 1 ? "recording" : "recordings") "
                + "that could not be read yet, to try again later."
        let earlierNote = Self.earlierNote(
            expired: earlierExpired,
            kept: earlierRecordings,
            verb: verb
        )
        return ages + kept + removed + unread + earlierNote
            + (madeRoom ? Self.roomNote(policy) : "")
            + (budget.map { " " + $0.summary } ?? "")
            + (driveCopiesStay ? " " + DriveCopiesLeft.cleanupNote : "")
            + (isHeld ? " Then stopped, because the old Google Drive archive is on." : "")
    }

    private static func roomNote(_ policy: RetentionPolicy) -> String {
        " The disk was full, so some expired recordings went first, to make room. What went "
            + "before the disk filled up isn't counted."
            + (policy.budgetBytes == nil
                ? "" : " The storage limit waits until the next cleanup.")
    }

    private static func earlierNote(expired: Int, kept: Int, verb: String) -> String {
        func recordings(_ count: Int) -> String {
            count == 1 ? "1 recording" : "\(count) recordings"
        }
        var note = ""
        if expired > 0 {
            note += " \(verb) \(recordings(expired)) from an earlier history past that age."
        }
        if kept > 0 {
            note += " Kept \(recordings(kept)) from an earlier history that this one doesn't list."
        }
        return note
    }
}
