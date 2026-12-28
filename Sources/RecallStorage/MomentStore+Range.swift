import Foundation
import RecallCore

extension MomentStore {
    public func moments(
        from start: Date,
        to end: Date,
        limit: Int? = nil,
        newestFirst: Bool = false,
        withText: Bool = true
    ) throws -> [Moment] {
        try moments(
            from: start,
            to: end,
            limit: limit,
            newestFirst: newestFirst,
            withText: withText,
            beforeReading: {}
        )
    }

    func moments(
        from start: Date,
        to end: Date,
        limit: Int? = nil,
        newestFirst: Bool = false,
        withText: Bool = true,
        beforeReading: () throws -> Void
    ) throws -> [Moment] {
        try database.locked {
            let version = try database.otherConnectionsVersion()
            let earliest = database.earliestStart(ofMomentsReaching: start, version: version)
            try beforeReading()
            func read(startingAt earliest: Double) throws -> [Moment] {
                try moments(
                    from: start,
                    to: end,
                    startingAt: earliest,
                    limit: limit,
                    newestFirst: newestFirst,
                    withText: withText
                )
            }
            let found = try read(startingAt: earliest)
            guard try database.otherConnectionsVersion() != version else { return found }
            return try read(startingAt: -.greatestFiniteMagnitude)
        }
    }

    private func moments(
        from start: Date,
        to end: Date,
        startingAt earliest: Double,
        limit: Int?,
        newestFirst: Bool,
        withText: Bool
    ) throws -> [Moment] {
        try database.locked {
            let shown = try shownSQL("m.")
            let order = newestFirst ? "timestamp DESC" : "timestamp"
            let statement = try database.prepare(
                """
                SELECT \(withText ? Self.columns : Self.columnsWithoutText)
                FROM moments AS m
                WHERE \(Self.overlapsSQL) AND timestamp >= ?4 AND \(shown)
                ORDER BY m.\(order) LIMIT ?3
                """
            )
            try TimeRange.bind(start, end, to: statement)
            try statement.bind(limit ?? -1, at: 3)
            try statement.bind(earliest, at: 4)
            var moments: [Moment] = []
            while try statement.step() {
                moments.append(try Self.moment(from: statement))
            }
            return moments
        }
    }

    package func windowObservations(during intervals: [DateInterval], limit: Int) throws -> [Moment]
    {
        guard let first = intervals.first, let last = intervals.last, intervals.count <= 128 else {
            return []
        }
        return try database.locked {
            let shown = try shownSQL("m.")
            let matches = intervals.indices.map { index in
                "(m.timestamp < ?\(5 + index * 2) AND coalesce(m.updated_at, m.timestamp) >= ?\(4 + index * 2))"
            }.joined(separator: " OR ")
            let statement = try database.prepare(
                """
                SELECT \(Self.columnsWithoutText)
                FROM moments AS m WHERE \(Self.overlapsSQL) AND (\(matches)) AND \(shown)
                ORDER BY m.timestamp LIMIT ?3
                """
            )
            try TimeRange.bind(first.start, last.end, to: statement)
            try statement.bind(limit, at: 3)
            for (index, interval) in intervals.enumerated() {
                try statement.bind(interval.start, at: Int32(4 + index * 2))
                try statement.bind(interval.end, at: Int32(5 + index * 2))
            }
            var moments: [Moment] = []
            while try statement.step() {
                moments.append(try Self.moment(from: statement))
            }
            return moments
        }
    }

    public func recentMoments(
        from start: Date,
        to end: Date,
        app: String? = nil,
        limit: Int
    ) throws -> [Moment] {
        try database.locked {
            let shown = try shownSQL("m.")
            let statement = try database.prepare(
                """
                SELECT \(Self.columns) FROM moments AS m
                WHERE m.timestamp >= ?1 AND m.timestamp < ?2
                  AND (?3 IS NULL OR m.app_name = ?3 COLLATE NOCASE OR m.bundle_id = ?3)
                  AND \(shown)
                ORDER BY m.timestamp DESC LIMIT ?4
                """
            )
            try statement.bind(start, at: 1)
            try statement.bind(end, at: 2)
            try statement.bind(app, at: 3)
            try statement.bind(limit, at: 4)
            var moments: [Moment] = []
            while try statement.step() {
                moments.append(try Self.moment(from: statement))
            }
            return moments
        }
    }

    package func latestMoments(
        from start: Date,
        to end: Date,
        app: String? = nil,
        limit: Int
    ) throws -> [Moment] {
        try database.locked {
            let version = try database.otherConnectionsVersion()
            func read(startingAt earliest: Double) throws -> [Moment] {
                try latestMoments(
                    from: start,
                    to: end,
                    startingAt: earliest,
                    app: app,
                    limit: limit
                )
            }
            let found = try read(
                startingAt: database.earliestStart(ofMomentsReaching: start, version: version)
            )
            guard try database.otherConnectionsVersion() != version else { return found }
            return try read(startingAt: -.greatestFiniteMagnitude)
        }
    }

    private func latestMoments(
        from start: Date,
        to end: Date,
        startingAt earliest: Double,
        app: String?,
        limit: Int
    ) throws -> [Moment] {
        let statement = try database.prepare(
            """
            WITH latest AS MATERIALIZED (
                SELECT m.rowid AS hit, m.timestamp AS began,
                       min(coalesce(m.updated_at, m.timestamp), ?2) AS seen
                FROM moments AS m
                WHERE m.timestamp < ?2 AND coalesce(m.updated_at, m.timestamp) >= ?1
                  AND m.timestamp >= ?4
                  AND (?5 IS NULL OR m.app_name = ?5 COLLATE NOCASE OR m.bundle_id = ?5)
                  AND (?5 IS NOT NULL OR \(Self.originalSQL("m.")))
                  AND NOT \(EmptiedPage.sql("m"))
                  AND \(try shownSQL("m."))
                ORDER BY seen DESC, began DESC, hit DESC LIMIT ?3
            )
            SELECT \(Self.columns)
            FROM latest JOIN moments AS m ON m.rowid = latest.hit
            ORDER BY latest.seen DESC, latest.began DESC, latest.hit DESC
            """
        )
        try TimeRange.bind(start, end, to: statement)
        try statement.bind(limit, at: 3)
        try statement.bind(earliest, at: 4)
        try statement.bind(app, at: 5)
        var moments: [Moment] = []
        while try statement.step() {
            moments.append(try Self.moment(from: statement))
        }
        return moments
    }

    public func newestMoments(since start: Date, limit: Int) throws -> [Moment] {
        try database.locked {
            let shown = try shownSQL("")
            let statement = try database.prepare(
                """
                SELECT id, timestamp, app_name, bundle_id, window_title,
                       url, text, source, updated_at
                FROM moments WHERE timestamp >= ?1 AND \(shown)
                ORDER BY timestamp DESC LIMIT ?2
                """
            )
            try statement.bind(start, at: 1)
            try statement.bind(limit, at: 2)
            var moments: [Moment] = []
            while try statement.step() {
                moments.append(try Self.moment(from: statement))
            }
            return moments
        }
    }

    @discardableResult
    public func delete(from start: Date, to end: Date) throws -> Int {
        try database.locked {
            let statement = try database.prepare(
                """
                DELETE FROM moments
                WHERE \(Self.overlapsSQL) AND \(EmptiedPage.mayGoSQL(lead: "?3"))
                """
            )
            try TimeRange.bind(start, end, to: statement)
            try statement.bind(
                start == .distantPast ? Self.onScreenLimit : PinStore.longestPinLead,
                at: 3
            )
            _ = try statement.step()
            let deleted = database.changes
            try cutAway(from: start, to: end)
            return deleted
        }
    }

    func cutAway(from start: Date, to end: Date) throws {
        let steps: [(sql: String, dates: [Date])] = [
            (
                """
                INSERT INTO away (started_at, ended_at)
                SELECT ?2, ended_at FROM away WHERE started_at < ?1 AND ended_at > ?2
                """,
                [start, end]
            ),
            ("UPDATE away SET ended_at = ?1 WHERE started_at < ?1 AND ended_at > ?1", [start]),
            ("UPDATE away SET started_at = ?1 WHERE started_at < ?1 AND ended_at > ?1", [end]),
            ("DELETE FROM away WHERE started_at >= ?1 AND ended_at <= ?2", [start, end]),
        ]
        for step in steps {
            let statement = try database.prepare(step.sql)
            for (position, date) in step.dates.enumerated() {
                try statement.bind(date, at: Int32(position + 1))
            }
            _ = try statement.step()
        }
    }

    @discardableResult
    public func deleteMoments(since: Date) throws -> Int {
        try delete(from: since, to: .distantFuture)
    }

    public static let onScreenLimit: TimeInterval = 10 * 60

    public func rowID(atOrBefore date: Date) throws -> Int64? {
        try rowID(atOrBefore: date, where: "1")
    }

    func originalRowID(atOrBefore date: Date) throws -> Int64? {
        try rowID(atOrBefore: date, where: Self.originalSQL(""))
    }

    private func rowID(atOrBefore date: Date, where kept: String) throws -> Int64? {
        try database.locked {
            var shown = try HiddenFunction.shownSQL(hidden, table: "", alsoAt: "?1")
            if leavesOutEmptied { shown += " AND NOT \(EmptiedPage.sql("moments"))" }
            let statement = try database.prepare(
                """
                SELECT moment_rowid FROM (
                    SELECT rowid AS moment_rowid, timestamp, updated_at, (\(shown)) AS visible FROM moments
                    WHERE timestamp <= ?1 AND \(kept) ORDER BY timestamp DESC LIMIT 1
                ) WHERE visible AND coalesce(updated_at, timestamp) >= ?2
                """
            )
            try statement.bind(date, at: 1)
            try statement.bind(date.addingTimeInterval(-Self.onScreenLimit), at: 2)
            return try statement.step() ? statement.int64(at: 0) : nil
        }
    }

    static let overlapsSQL = "timestamp < ?2 AND coalesce(updated_at, timestamp) >= ?1"
}

extension MomentStore {
    public func nextTimestamp(after date: Date) throws -> Date? {
        try database.locked {
            let statement = try database.prepare(
                "SELECT min(timestamp) FROM moments WHERE timestamp > ?1"
            )
            try statement.bind(date, at: 1)
            guard try statement.step(), !statement.isNull(at: 0) else { return nil }
            return statement.date(at: 0)
        }
    }
}
