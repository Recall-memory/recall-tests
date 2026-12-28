import Foundation
import RecallCore
import SQLCipher

extension VideoStore {
    package func showingOnlyProvenApps() -> VideoStore {
        VideoStore(
            database: database,
            hidden: hidden,
            coverage: coverage,
            provesApp: true,
            leavesOutEmptied: leavesOutEmptied,
            exclusions: exclusions,
            needsPage: needsPage,
            shownCopies: shownCopies
        )
    }

    func shownSQL() throws -> String {
        var shown = try allowedSQL()
        if let exclusions { shown = try "(\(shown)) AND \(excludedSQL(exclusions))" }
        return leavesOutEmptied ? "(\(shown)) AND \(EmptiedPage.pictureIsClearSQL())" : shown
    }

    private func allowedSQL() throws -> String {
        guard !hidden.isEmpty else { return "1" }
        let shown = try HiddenFunction.shownSQL(hidden, table: "m.", alsoAt: "frames.captured_at")
        let linked =
            "EXISTS (SELECT 1 FROM moments AS m "
            + "WHERE m.rowid = frames.moment_rowid AND \(shown))"
        guard provesApp else { return linked }
        return try "\(linked) AND (\(anyAppIsShownSQL()) OR (\(provenAppSQL())))"
    }

    private func anyAppIsShownSQL() throws -> String {
        guard hidden.hosts.isEmpty else { return "0" }
        let allowance = PendingMediaRows.momentLinkAllowance
        return try HiddenFunction.shownSQL(
            hidden,
            bundleID: "NULL",
            url: "NULL",
            from: "frames.captured_at - \(allowance)",
            through: "frames.captured_at + \(allowance)"
        )
    }

    private func provenAppSQL() throws -> String {
        let allowance = PendingMediaRows.momentLinkAllowance
        let limit = MomentStore.onScreenLimit
        let at = "frames.captured_at"
        let shown = try "(" + HiddenFunction.shownSQL(hidden, table: "s.", alsoAt: at) + ")"
        func counts(_ table: String) -> String {
            "(\(MomentStore.originalSQL(table)) OR \(table)rowid = frames.moment_rowid)"
        }
        let justRead = """
            coalesce((SELECT \(shown) AND (\(at) <= s.timestamp + \(allowance)
                OR \(at) BETWEEN s.updated_at AND s.updated_at + \(allowance))
            FROM moments AS s WHERE s.timestamp <= \(at) AND \(counts("s."))
            ORDER BY s.timestamp DESC LIMIT 1), 0)
            """
        let hiddenNearby = """
            coalesce(s.updated_at, s.timestamp) >= \(at) - \(allowance) AND NOT \(shown)
            """
        let nothingHiddenNearby = """
            NOT EXISTS (SELECT 1 FROM moments AS s
            WHERE s.timestamp BETWEEN \(at) - \(limit) AND \(at) + \(allowance)
                AND \(counts("s.")) AND \(hiddenNearby))
            AND NOT EXISTS (SELECT 1 FROM (SELECT rowid AS rowid, * FROM moments
                WHERE timestamp <= \(at) AND \(counts("moments."))
                ORDER BY timestamp DESC LIMIT 2) AS s
            WHERE \(hiddenNearby))
            """
        let nextIsShown = """
            NOT EXISTS (SELECT 1 FROM moments AS s
            WHERE s.timestamp = (SELECT min(timestamp) FROM moments
                    WHERE timestamp > \(at) AND timestamp <= \(at) + \(limit)
                        AND \(counts("moments.")))
                AND \(counts("s.")) AND NOT \(shown))
            """
        return [justRead, nothingHiddenNearby, nextIsShown].joined(separator: " AND ")
    }
}

extension RecallDatabase {
    public func hiding(_ filter: ShareFilter) -> RecallDatabase {
        RecallDatabase(
            sharing: self,
            moments: MomentStore(database: database, hidden: filter, leavesOutEmptied: true),
            pins: PinStore(database: database, hidden: filter),
            video: VideoStore(
                database: database,
                hidden: filter,
                coverage: video.coverage,
                leavesOutEmptied: true
            )
        )
    }

    package func latestScreenTime(before end: Date) throws -> Date? {
        try database.locked {
            let statement = try database.prepare(
                "SELECT max(last) FROM ("
                    + "SELECT max(timestamp) AS last FROM moments WHERE timestamp < ?1 UNION ALL "
                    + "SELECT max(captured_at) FROM frames WHERE captured_at < ?1 UNION ALL "
                    + "SELECT max(time) FROM pins WHERE time < ?1)"
            )
            try statement.bind(end, at: 1)
            guard try statement.step(), !statement.isNull(at: 0) else { return nil }
            return statement.date(at: 0)
        }
    }
}

enum HiddenFunction {
    static let name = "recall_hides"

    private static let cache = RulesCache()

    static func shownSQL(_ filter: ShareFilter, table: String, alsoAt: String? = nil) throws
        -> String
    {
        func shown(from start: String, through end: String) throws -> String {
            try shownSQL(
                filter,
                bundleID: "\(table)bundle_id",
                url: "\(table)url",
                from: start,
                through: end
            )
        }
        let linked = try shown(
            from: "\(table)timestamp",
            through: "coalesce(\(table)updated_at, \(table)timestamp)"
        )
        guard !filter.isEmpty else { return linked }
        let copies = copiesSQL(filter, table: table)
        guard let alsoAt, !filter.intervals.isEmpty else { return "(\(linked)\(copies))" }
        return try "(\(linked) AND " + shown(from: alsoAt, through: alsoAt) + "\(copies))"
    }

    static func shownSQL(
        _ filter: ShareFilter,
        bundleID: String,
        url: String,
        from start: String,
        through end: String
    ) throws -> String {
        guard !filter.isEmpty else { return "1" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var plain = filter
        plain.windowCopies = nil
        let rules = String(decoding: try encoder.encode(plain), as: UTF8.self)
        let quoted = rules.replacingOccurrences(of: "'", with: "''")
        return "NOT \(name)('\(quoted)', \(bundleID), \(url), \(start), \(end))"
    }

    private static func copiesSQL(_ filter: ShareFilter, table: String) -> String {
        copyIsShownSQL(filter, table: table).map { " OR \($0)" } ?? ""
    }

    static func copyIsShownSQL(_ filter: ShareFilter, table: String) -> String? {
        guard let copies = filter.windowCopies, !filter.hidesRecallItself else { return nil }
        return "(\(table)bundle_id = '\(OwnApp.bundleID)'"
            + " AND \(table)rowid > \(copies.after) AND \(table)rowid <= \(copies.through)"
            + " AND EXISTS (SELECT 1 FROM moments AS newest_copy"
            + " WHERE newest_copy.rowid = \(copies.through)"
            + " AND newest_copy.id = '\(copies.newest.uuidString)'))"
    }

    static func register(on handle: OpaquePointer) -> Int32 {
        sqlite3_create_function_v2(
            handle,
            name,
            5,
            SQLITE_UTF8 | SQLITE_DETERMINISTIC,
            nil,
            { context, count, values in
                guard let values, count == 5,
                    let rules = HiddenFunction.text(values[0]),
                    let filter = HiddenFunction.cache.filter(for: rules),
                    let start = HiddenFunction.date(values[3]),
                    let end = HiddenFunction.date(values[4]), start <= end
                else {
                    sqlite3_result_int(context, 1)
                    return
                }
                let hides = filter.hidesScreen(
                    bundleID: HiddenFunction.text(values[1]),
                    url: HiddenFunction.text(values[2]),
                    at: start,
                    through: end
                )
                sqlite3_result_int(context, hides ? 1 : 0)
            },
            nil,
            nil,
            nil
        )
    }

    private static func date(_ value: OpaquePointer?) -> Date? {
        let type = sqlite3_value_type(value)
        guard type == SQLITE_FLOAT || type == SQLITE_INTEGER else { return nil }
        let seconds = sqlite3_value_double(value)
        return seconds.isFinite ? Date(timeIntervalSince1970: seconds) : nil
    }

    private static func text(_ value: OpaquePointer?) -> String? {
        guard let bytes = sqlite3_value_text(value) else { return nil }
        return String(cString: bytes)
    }
}

extension ShareFilter {
    func hidesScreen(bundleID: String?, url: String?, at time: Date, through end: Date? = nil)
        -> Bool
    {
        guard let bundleID, !bundleID.isEmpty else {
            return !bundleIDs.isEmpty
                || intervals.contains { $0.start <= (end ?? time) && time < $0.end }
                || hides(bundleID: "", url: url, at: time, through: end)
        }
        return hides(bundleID: bundleID, url: url, at: time, through: end)
    }
}

private final class RulesCache: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (rules: String, filter: ShareFilter)?

    func filter(for rules: String) -> ShareFilter? {
        lock.withLock {
            if let last, last.rules == rules {
                return last.filter
            }
            let data = Data(rules.utf8)
            guard let filter = try? JSONDecoder().decode(ShareFilter.self, from: data) else {
                return nil
            }
            last = (rules, filter)
            return filter
        }
    }
}
