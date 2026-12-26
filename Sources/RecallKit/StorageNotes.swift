import Foundation
import RecallStorage

public enum StorageNotes {
    public static func lines(
        in dataDirectory: URL,
        purgePending: Bool,
        database: RecallDatabase? = nil
    ) -> [String] {
        var lines: [String] = []
        let isHeld = GoogleDriveSwitch.isOn(in: dataDirectory)
        if isHeld {
            lines.append(
                "Google Drive:  the old archive has ended, but it's still on here. Recall deletes "
                    + "nothing by age or space until you turn it off in Settings → Storage."
            )
        }
        if let note = DriveCopiesLeft.note(in: dataDirectory) {
            lines.append("Google Drive:  \(note)")
        }
        if purgePending {
            lines.append(
                "Scrub pending: deleted text is out of search, and Recall is still scrubbing it "
                    + "from the database file. If that was cut short, Recall finishes it at its "
                    + "next start, delete or retention run."
            )
        }
        let waiting = PendingMediaRows.count(in: MediaFolder(dataDirectory: dataDirectory))
        if waiting > 0 {
            lines.append(
                "Media waiting: \(recordings(waiting)) saved to disk but not yet in the database. "
                    + "Recall tries again at its next start or retention run, and keeps any "
                    + "it cannot read yet."
            )
        }
        let discarded = discardedVideos(in: dataDirectory)
        if discarded == nil {
            lines.append(
                "Video leaving: Recall cannot read its list of discarded video, so it hides all "
                    + "saved video until it can."
            )
        }
        if let discarded, discarded > 0 {
            lines.append(
                "Video leaving: \(recordings(discarded)) you discarded cannot be seen or shared, "
                    + "but removing the last trace did not finish. Recall keeps trying."
            )
        }
        let lost = MediaLossLog(dataDirectory: dataDirectory).entries()
        if let last = lost.max() {
            lines.append(
                "Media lost:    \(recordings(lost.count)) cut short or never saved, "
                    + "the last on \(last.formatted(date: .abbreviated, time: .shortened))."
            )
        }
        let earlier = database.flatMap {
            EarlierRecordingsNote.find(in: $0, dataDirectory: dataDirectory)
        }
        if let earlier { lines.append("Not listed:    \(earlier.text) \(earlier.advice)") }
        if let newest = DatabaseUpgrade.backups(in: dataDirectory).last {
            let bytes = Bytes.text(DatabaseUpgrade.backupBytes(in: dataDirectory))
            let history = database.map {
                EarlierHistory(database: $0, folder: MediaFolder(dataDirectory: dataDirectory))
            }
            let limit =
                isHeld
                ? "Recall keeps them until you turn that off. "
                : history?.keepsBackup(from: newest.date, now: Date()) == true
                    ? "Recall keeps them for \(EarlierHistory.backupDays) days after this history "
                        + "began, because they may hold the only text from before it. "
                    : "The retention run removes each after \(DatabaseUpgrade.backupDays) days. "
            lines.append(
                "Backup:        \(bytes) of database copies from before an upgrade, the newest "
                    + "from \(newest.date.formatted(date: .abbreviated, time: .shortened)) local time. "
                    + limit
                    + "recall delete removes all upgrade backups."
            )
        }
        return lines
    }

    public static func isRemovingVideo(in dataDirectory: URL) -> Bool {
        discardedVideos(in: dataDirectory) != 0
    }

    private static func discardedVideos(in dataDirectory: URL) -> Int? {
        try? DiscardedVideo(dataDirectory: dataDirectory).files().count
    }

    private static func recordings(_ count: Int) -> String {
        count == 1 ? "1 recording" : "\(count) recordings"
    }
}
