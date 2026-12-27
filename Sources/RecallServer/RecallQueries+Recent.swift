import Foundation
import RecallStorage

extension RecallQueries {
    static let onScreenSpanLimit: TimeInterval = 86_400

    public func recentActivityNote(_ parameters: QueryParameters) throws -> String {
        try underCurrentRules { try $0.builtRecentActivityNote(parameters) }
    }

    private func builtRecentActivityNote(_ parameters: QueryParameters) throws -> String {
        let windows = try builtRecentActivity(parameters).windows
        let range = try parameters.timeRange(defaultSpan: Self.recentActivitySpan)
        var onScreen: [DayRecap.WindowKey: TimeInterval]?
        if range.until.timeIntervalSince(range.since) <= Self.onScreenSpanLimit {
            var moments = try database.moments.moments(
                from: range.since,
                to: range.until,
                withText: false
            )
            for index in moments.indices {
                moments[index].timestamp = max(moments[index].timestamp, range.since)
                if let end = moments[index].updatedAt, end > range.until {
                    moments[index].updatedAt = range.until
                }
            }
            onScreen = DayRecap.dwellByWindow(
                moments,
                away: try database.moments.awayStretches(from: range.since, to: range.until)
            )
        }
        return Self.activityNote(windows, onScreen: onScreen, timeZone: .current)
    }

    static func activityNote(
        _ windows: [WindowVisit],
        onScreen: [DayRecap.WindowKey: TimeInterval]? = nil,
        timeZone: TimeZone
    ) -> String {
        guard !windows.isEmpty else { return "No windows were recorded in that time." }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = timeZone
        day.dateFormat = "MM-dd HH:mm"
        let clock = DayRecap.clockFormatter(timeZone)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var lastShown: [TemporaryWindow: Date] = [:]
        let lines = windows.compactMap { visit -> String? in
            let title = DayRecap.title(visit.windowTitle, app: visit.app)
            let host = visit.url.flatMap { URLComponents(string: $0)?.host }
            if let key = TemporaryWindow(visit: visit, title: title, host: host) {
                if let seen = lastShown[key], visit.lastSeen <= seen,
                    seen.timeIntervalSince(visit.firstSeen) <= 180
                {
                    return nil
                }
                lastShown[key] = visit.lastSeen
            }
            let sameDay = calendar.isDate(visit.lastSeen, inSameDayAs: visit.firstSeen)
            let last = (sameDay ? clock : day).string(from: visit.lastSeen)
            var line =
                "\(day.string(from: visit.firstSeen)) to \(last) "
                + "\(DayRecap.oneLine(visit.app)): \(DayRecap.oneLine(title))"
            if let host, !host.isEmpty {
                line += " (\(DayRecap.oneLine(host)))"
            }
            if let onScreen {
                let key = DayRecap.WindowKey(
                    app: visit.app,
                    title: visit.windowTitle,
                    url: visit.url
                )
                line += " (\(DayRecap.shortOnScreen(onScreen[key] ?? 0)) on screen)"
            }
            return line
        }
        let columns =
            onScreen == nil ? "first and last seen" : "first and last seen, time on screen"
        let header =
            "Windows, most recent first, \(columns), times in \(timeZone.identifier), "
            + "no screen text:"
        return ([header] + lines).joined(separator: "\n")
    }
}

private struct TemporaryWindow: Hashable {
    let app: String
    let site: String?
    let title: String

    private static let ignored = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: ".…")
    )

    init?(visit: WindowVisit, title: String, host: String?) {
        let name = title.trimmingCharacters(in: Self.ignored).lowercased()
        guard name == "loading" || name == "sign in" else { return nil }
        guard title == visit.windowTitle || visit.windowTitle.hasSuffix(" - \(visit.app)") else {
            return nil
        }
        app = visit.app
        site = host?.lowercased() ?? visit.url
        self.title = name
    }
}
