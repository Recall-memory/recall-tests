import Foundation

private let longestGrowth: TimeInterval = 12 * 3_600

extension MomentStore {
    package func lastSeen(
        from start: Date,
        through end: Date,
        app: String? = nil
    ) throws -> [(row: Int64, time: Double)] {
        try database.locked {
            let statement = try database.prepare(
                """
                SELECT m.rowid, max(m.timestamp, coalesce(m.updated_at, m.timestamp))
                FROM moments AS m
                WHERE m.timestamp >= ?1 AND m.timestamp <= ?3
                  AND max(m.timestamp, coalesce(m.updated_at, m.timestamp)) BETWEEN ?2 AND ?3
                  AND (?4 IS NULL OR m.app_name = ?4 COLLATE NOCASE OR m.bundle_id = ?4)
                  AND NOT \(EmptiedPage.sql("m"))
                  AND \(Self.originalSQL("m.")) AND \(try shownSQL("m."))
                ORDER BY m.rowid
                """
            )
            try statement.bind(start.addingTimeInterval(-longestGrowth), at: 1)
            try statement.bind(start, at: 2)
            try statement.bind(end, at: 3)
            try statement.bind(app, at: 4)
            var rows: [(row: Int64, time: Double)] = []
            while try statement.step() {
                rows.append((statement.int64(at: 0), statement.double(at: 1)))
            }
            return rows
        }
    }
}
