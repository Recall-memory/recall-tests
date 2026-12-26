import Foundation
import RecallCore
import RecallKit
import RecallStorage

extension RecallQueries {
    static let errorLimit = 5
    static let searchWindow: TimeInterval = 600
    static let searchesPerError = 2
    static let minimumReading: TimeInterval = 60
    static let errorPageSize = 200
    static let noErrors = "No error lines were on screen in that time."

    public func recentErrors(_ parameters: QueryParameters) throws -> String {
        try underCurrentRules { try $0.builtRecentErrors(parameters) }
    }

    private func builtRecentErrors(_ parameters: QueryParameters) throws -> String {
        try parameters.requireOnly(["since", "until", "limit"])
        let range = try parameters.timeRange(defaultSpan: 7_200)
        let limit = try parameters.limit(default: Self.errorLimit, max: 20)
        let scan = try errorScan(from: range.since, to: range.until)
        guard scan.foundAny else { return Self.noErrors }
        let found = try searches(
            from: range.since,
            to: range.until.addingTimeInterval(Self.searchWindow),
            limit: 1_000,
            repeats: true
        )
        return Self.errorNote(scan, searches: found, limit: limit, timeZone: .current)
    }

    func errorScan(
        from start: Date,
        to end: Date,
        pageSize: Int = errorPageSize,
        betweenPages: () throws -> Void = {}
    ) throws -> ErrorScan {
        var scan = ErrorScan()
        var position: RecentPosition?
        while true {
            try Task.checkCancellation()
            let page = try database.moments.recentMoments(
                from: start,
                to: end,
                before: position,
                limit: pageSize
            )
            for row in page where Self.lasts(row.moment, until: start) { scan.add(row.moment) }
            guard page.count == pageSize, let last = page.last else { break }
            position = last.position
            try betweenPages()
        }
        let begunEarlier = try database.moments.moments(
            from: start,
            to: min(start, end),
            newestFirst: true
        )
        for moment in begunEarlier where moment.bundleID != OwnApp.bundleID {
            scan.add(moment)
        }
        return scan
    }

    private static func lasts(_ moment: Moment, until start: Date) -> Bool {
        (moment.updatedAt ?? moment.timestamp).timeIntervalSince1970 >= start.timeIntervalSince1970
    }

    static func errorNote(
        _ moments: [Moment],
        searches: [WebSearchList.Search] = [],
        limit: Int,
        timeZone: TimeZone,
        detect: (String, String) -> [String] = { ErrorLineDetector.errors(in: $0, title: $1) }
    ) -> String {
        var scan = ErrorScan()
        for moment in moments { scan.add(moment, detect: detect) }
        return errorNote(scan, searches: searches, limit: limit, timeZone: timeZone)
    }

    static func errorNote(
        _ scan: ErrorScan,
        searches: [WebSearchList.Search],
        limit: Int,
        timeZone: TimeZone
    ) -> String {
        guard scan.foundAny else { return noErrors }
        let clock = DayRecap.clockFormatter(timeZone)
        let moments = scan.moments
        let found = scan.errors
        var firstSeen: [String: Date] = [:]
        for (moment, errors) in zip(moments, found) {
            for error in errors {
                firstSeen[error] = min(firstSeen[error] ?? moment.timestamp, moment.timestamp)
            }
        }
        let oldestFirst = searches.sorted { $0.searchedAt < $1.searchedAt }
        let dwell = DwellEstimator.seconds(for: moments)
        var seen: Set<String> = []
        var lines: [String] = []
        var shownErrors = 0
        for (moment, errors) in zip(moments, found) where shownErrors < limit {
            for error in errors {
                guard shownErrors < limit, seen.insert(error).inserted else { continue }
                shownErrors += 1
                let shown = DayRecap.oneLine(error)
                lines.append(
                    "\(clock.string(from: moment.timestamp)) \(DayRecap.oneLine(moment.appName)): "
                        + shown
                )
                let start = firstSeen[error] ?? moment.timestamp
                lines += searchLines(after: start, in: oldestFirst)
                if let read = readingLine(after: start, moments: moments, dwell: dwell) {
                    lines.append(read)
                }
            }
        }
        guard !lines.isEmpty else { return noErrors }
        let header =
            "Error lines seen on screen, newest first, times in \(timeZone.identifier):"
        return ([header] + lines).joined(separator: "\n")
    }

    static func searchLines(after start: Date, in searches: [WebSearchList.Search]) -> [String] {
        let end = start.addingTimeInterval(searchWindow)
        var queries: Set<String> = []
        var lines: [String] = []
        for search in searches where search.searchedAt >= start && search.searchedAt <= end {
            guard lines.count < searchesPerError,
                queries.insert(search.query.lowercased()).inserted
            else { continue }
            let site = search.site.isEmpty ? "" : " on \(DayRecap.oneLine(search.site))"
            lines.append("  then searched \"\(DayRecap.oneLine(search.query))\"\(site)")
        }
        return lines
    }

    static func readingLine(
        after start: Date,
        moments: [Moment],
        dwell: [TimeInterval]
    ) -> String? {
        let end = start.addingTimeInterval(searchWindow)
        var totals: [String: (title: String, host: String, seconds: TimeInterval)] = [:]
        for (moment, seconds) in zip(moments, dwell)
        where moment.timestamp >= start && moment.timestamp <= end {
            guard let url = moment.url, WebSearch.query(in: url) == nil,
                ErrorLineDetector.errors(in: "", title: moment.windowTitle).isEmpty,
                let host = URLComponents(string: url)?.host
            else { continue }
            let key = host + "\n" + moment.windowTitle
            let total = (totals[key]?.seconds ?? 0) + seconds
            totals[key] = (moment.windowTitle, host, total)
        }
        guard let page = totals.values.max(by: { $0.seconds < $1.seconds }),
            page.seconds >= minimumReading
        else { return nil }
        let minutes = max(Int((page.seconds / 60).rounded()), 1)
        let title = DayRecap.oneLine(page.title)
        let host = DayRecap.oneLine(page.host)
        return "  then read \"\(title)\" (\(host)) for about \(minutes) min"
    }
}

struct ErrorScan {
    private(set) var moments: [Moment] = []
    private(set) var errors: [[String]] = []
    private(set) var foundAny = false
    private var last: [String: (text: Int, errors: [String])] = [:]

    mutating func add(
        _ moment: Moment,
        detect: (String, String) -> [String] = { ErrorLineDetector.errors(in: $0, title: $1) }
    ) {
        var kept = moment
        kept.text = ""
        moments.append(kept)
        let text = Self.fingerprint(moment.text)
        if let previous = last[moment.windowTitle], previous.text == text {
            errors.append(previous.errors)
            return
        }
        let found = detect(moment.text, moment.windowTitle)
        errors.append(found)
        foundAny = foundAny || !found.isEmpty
        last[moment.windowTitle] = (text, found)
    }

    private static func fingerprint(_ text: String) -> Int {
        var text = text
        var hasher = Hasher()
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        return hasher.finalize()
    }
}
