import Foundation
import RecallStorage

public struct EarlierRecordingsNote: Equatable, Sendable {
    public static let menuDays = 7

    public let count: Int
    public let since: Date
    public let isDriveOn: Bool
    public let bytes: Int64
    public let isRestored: Bool

    public init(
        count: Int,
        since: Date,
        isDriveOn: Bool = false,
        bytes: Int64 = 0,
        isRestored: Bool = false
    ) {
        self.count = count
        self.since = since
        self.isDriveOn = isDriveOn
        self.bytes = bytes
        self.isRestored = isRestored
    }

    public static func find(in database: RecallDatabase, dataDirectory: URL) -> Self? {
        let earlier = EarlierHistory(
            database: database,
            folder: MediaFolder(dataDirectory: dataDirectory)
        )
        guard let since = earlier.startedAt, let recordings = try? earlier.recordings() else {
            return nil
        }
        let count = recordings.count(where: \.isPlayable)
        guard count > 0 else { return nil }
        return Self(
            count: count,
            since: since,
            isDriveOn: GoogleDriveSwitch.isOn(in: dataDirectory),
            bytes: recordings.reduce(0) { $0 + $1.bytes },
            isRestored: earlier.beganWithRestore
        )
    }

    public var text: String {
        let recordings = count == 1 ? "1 recording" : "\(count) recordings"
        let start =
            isRestored
            ? "" : " from before \(since.formatted(date: .abbreviated, time: .shortened))"
        let space =
            bytes == 0
            ? ""
            : "\(count == 1 ? "It uses" : "They use") \(Bytes.text(bytes)), which doesn’t count "
                + "toward the storage limit. "
        return "\(recordings)\(start) \(count == 1 ? "isn’t" : "aren’t") in this "
            + "history, so Recall can’t show \(count == 1 ? "it" : "them"). \(space)"
            + (isRestored
                ? "" : "This happens when Recall’s database goes missing and a new one begins.")
    }

    public var advice: String { advice(settingsAreMissing: false) }

    public func advice(settingsAreMissing: Bool) -> String {
        let sooner =
            settingsAreMissing || isRestored
            ? ""
            : "To free the space sooner, copy the whole data folder somewhere safe, set "
                + "audio.retentionDays and visualRecord.retentionDays to fewer days in "
                + "config.json and reopen Recall. That also deletes newer recordings past those "
                + "limits, so set them back after. "
        let limit =
            isDriveOn
            ? "While Google Drive is on, they stay on this Mac. Delete Recent removes the ones "
                + "from the time you choose. "
            : "Recall keeps them until your time limit for sound and video. " + sooner
        return limit + "If you put back an older recall.db from a backup, Recall deletes the sound "
            + "and video recorded after that backup, so copy the whole data folder first."
    }

    public func showsInMenu(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(since) < Double(Self.menuDays) * 24 * 60 * 60
    }
}
