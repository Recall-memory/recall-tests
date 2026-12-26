import Foundation

public struct ClockSetBack: Error, Equatable, CustomStringConvertible {
    public var description: String {
        "the clock was set back, so new recordings may carry times from the chosen period"
    }

    package init() {}
}

public struct DeletionPeriod: Equatable, Sendable {
    static let clockTolerance: TimeInterval = 0.5

    public let start: Date
    public let end: Date
    private let chosen: ContinuousClock.Instant

    public init(minutes: Int, now: Date = Date(), instant: ContinuousClock.Instant = .now) {
        start = now.addingTimeInterval(-Double(minutes) * 60)
        end = now
        chosen = instant
    }

    func clockWasSetBack(now: Date, instant: ContinuousClock.Instant) -> Bool {
        let passed = (instant - chosen) / .seconds(1)
        return now.timeIntervalSince(end) < passed - Self.clockTolerance
    }

    package static func text(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .standard)
    }

    package var retryNote: String { retryNote(now: Date()) }

    func retryNote(now: Date, instant: ContinuousClock.Instant = .now) -> String {
        "Try Again deletes the time you chose first, from \(Self.text(start)) to "
            + "\(Self.text(end)). What Recall recorded later stays, and so does anything with a "
            + "wrong, later date. Only recordings of Recall’s own windows go up to now, with "
            + "everything else in those videos, because they may show what you’re deleting."
            + "\n\nRecall can’t quit while this is open. If you close it, Recall forgets that time. "
            + wayBack(now, instant)
    }

    package var clockNote: String {
        "This Mac’s clock was set back, so Recall can’t tell new recordings from the ones you "
            + "chose, and this try deleted nothing. You chose \(Self.text(start)) to "
            + "\(Self.text(end)). \(Self.clockFirst)"
    }

    private static let clockFirst =
        "Set this Mac’s clock right first. Then delete again, back to the start of that time. If the "
        + "menu doesn’t reach that far, use recall delete in Terminal, as Recall’s README says. "
        + "Both also delete everything newer."

    package var missedNote: String {
        "Recall couldn’t reach your history, so this try deleted nothing. \(laterNote(now: Date()))"
    }

    package var unfinishedNote: String {
        "Recall couldn’t confirm that the delete finished, so some of what you chose may still be "
            + "there. \(laterNote(now: Date()))"
    }

    package var nothingDeletedNote: String {
        "Recall couldn’t get to your history, for example because this Mac locked or slept, so it "
            + "deleted nothing from it. \(laterNote(now: Date()))"
    }

    func laterNote(now: Date, instant: ContinuousClock.Instant = .now) -> String {
        "You chose \(Self.text(start)) to \(Self.text(end)). \(wayBack(now, instant))"
    }

    private func wayBack(_ now: Date, _ instant: ContinuousClock.Instant) -> String {
        guard !clockWasSetBack(now: now, instant: instant) else { return Self.clockFirst }
        let passed = max(now, end).timeIntervalSince(start)
        let longest = Double(RecentDuration.menuChoices.max() ?? 0) * 60
        if passed + Self.timeToRead <= longest {
            return "To delete that time, choose a period in Delete Recent that reaches back far "
                + "enough. It also deletes everything newer."
        }
        let hours = min(
            Int((passed / 3_600).rounded(.up)) + 1,
            RecentDuration.maximumMinutes / 60
        )
        let until = start + Double(hours) * 3_600
        guard until > now else {
            return "Recall can’t delete that far back any more. That time stays until Recall’s "
                + "normal cleanup removes it. See Settings → Storage."
        }
        return
            "The menu may not reach back that far any more. This command in Terminal does, and it "
            + "deletes everything newer too, without asking:\n\(Self.command(hours: hours))\n"
            + "It reaches back far enough until \(Self.text(until)). After that, add one to "
            + "\(hours) for each hour, and one more for an hour that has only begun."
    }

    private static let timeToRead: TimeInterval = 60 * 60

    static func command(
        hours: Int,
        app: URL = Bundle.main.bundleURL,
        folder: URL = DataDirectory.resolve(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let recall = app.appendingPathComponent("Contents/MacOS/recall")
        return [
            app.pathExtension == "app" ? word(recall, home) : "recall",
            "delete --last \(hours)h --yes --data-dir",
            word(folder.standardizedFileURL, home),
        ].joined(separator: " ")
    }

    private static func word(_ file: URL, _ home: URL) -> String {
        let isInHome = file.path.hasPrefix(home.path + "/")
        let path = isInHome ? String(file.path.dropFirst(home.path.count + 1)) : file.path
        let plain = CharacterSet(charactersIn: "/._-").union(.alphanumerics)
        let isPlain = path.unicodeScalars.allSatisfy(plain.contains)
        return (isInHome ? "~/" : "") + (isPlain ? path : ClaudeSetup.quoted(path))
    }
}
