import Foundation

extension VideoStore {
    @discardableResult
    public func insertFrame(_ frame: FrameRecord) throws -> FrameRecord {
        try database.locked {
            let statement = try database.prepare(
                """
                INSERT INTO frames
                    (captured_at, display_id, video_segment_id, offset_ms, moment_rowid)
                VALUES (?, ?, ?, ?, ?)
                """
            )
            try statement.bind(frame.capturedAt, at: 1)
            try statement.bind(Int(frame.displayID), at: 2)
            try statement.bind(frame.videoSegmentID, at: 3)
            try statement.bind(frame.offsetMilliseconds, at: 4)
            try statement.bind(frame.momentRowID, at: 5)
            _ = try statement.step()
            var saved = frame
            saved.id = database.lastInsertRowID
            return saved
        }
    }

    public func frames(from start: Date, to end: Date) throws -> [FrameRecord] {
        try frames(
            where: "captured_at >= ?1 AND captured_at < ?2 ORDER BY captured_at",
            binding: { try TimeRange.bind(start, end, to: $0) }
        )
    }

    public func frames(
        from start: Date,
        to end: Date,
        displayID: UInt32?,
        limit: Int
    ) throws -> [FrameRecord] {
        try frames(
            where: "captured_at >= ?1 AND captured_at < ?2 AND (?3 IS NULL OR display_id = ?3) "
                + "ORDER BY captured_at LIMIT ?4",
            binding: {
                try TimeRange.bind(start, end, to: $0)
                try $0.bind(displayID.map { Int($0) }, at: 3)
                try $0.bind(limit, at: 4)
            }
        )
    }

    public func frame(id: Int64) throws -> FrameRecord? {
        try frames(where: "id = ?1", binding: { try $0.bind(id, at: 1) }).first
    }

    package func isUniqueFrame(_ frame: FrameRecord) throws -> Bool {
        guard frame.offsetMilliseconds >= 0, frame.offsetMilliseconds <= Int.max - 3 else {
            return false
        }
        let rows = try frames(
            where: """
                video_segment_id = ?1 AND
                (offset_ms BETWEEN ?2 AND ?3 OR captured_at BETWEEN ?4 AND ?5) LIMIT 2
                """,
            binding: { statement in
                try statement.bind(frame.videoSegmentID, at: 1)
                try statement.bind(frame.offsetMilliseconds - 3, at: 2)
                try statement.bind(frame.offsetMilliseconds + 3, at: 3)
                try statement.bind(frame.capturedAt.addingTimeInterval(-0.003), at: 4)
                try statement.bind(frame.capturedAt.addingTimeInterval(0.003), at: 5)
            },
            everyFrame: true
        )
        return rows == [frame]
    }

    public func frames(forMomentRowID rowID: Int64, from start: Date, to end: Date) throws
        -> [FrameRecord]
    {
        try frames(
            where:
                "captured_at >= ?1 AND captured_at < ?2 AND moment_rowid = ?3 ORDER BY captured_at",
            binding: {
                try TimeRange.bind(start, end, to: $0)
                try $0.bind(rowID, at: 3)
            }
        )
    }

    public func frames(forMomentRowID rowID: Int64) throws -> [FrameRecord] {
        try frames(
            where: "moment_rowid = ?1 ORDER BY captured_at",
            binding: { try $0.bind(rowID, at: 1) }
        )
    }

    public func frame(
        nearest date: Date,
        displayID: UInt32? = nil,
        within reach: TimeInterval? = nil
    ) throws -> FrameRecord? {
        let display = displayID.map { Int($0) }
        let earliest = reach.map { date - $0 - 0.001 } ?? .distantPast
        let latest = reach.map { date + $0 + 0.001 } ?? .distantFuture
        let before = try frames(
            where: "captured_at BETWEEN ?3 AND ?1 AND (?2 IS NULL OR display_id = ?2) "
                + "ORDER BY captured_at DESC LIMIT 1",
            binding: {
                try $0.bind(date, at: 1); try $0.bind(display, at: 2)
                try $0.bind(earliest, at: 3)
            }
        ).first
        let after = try frames(
            where: "captured_at > ?1 AND captured_at <= ?3 "
                + "AND (?2 IS NULL OR display_id = ?2) ORDER BY captured_at LIMIT 1",
            binding: {
                try $0.bind(date, at: 1); try $0.bind(display, at: 2)
                try $0.bind(latest, at: 3)
            }
        ).first
        guard let before, let after else { return before ?? after }
        let beforeGap = date.timeIntervalSince(before.capturedAt)
        let afterGap = after.capturedAt.timeIntervalSince(date)
        return beforeGap <= afterGap ? before : after
    }

    @discardableResult
    public func deleteFrames(from start: Date, to end: Date) throws -> Int {
        try database.locked {
            let statement = try database.prepare(
                "DELETE FROM frames WHERE captured_at >= ?1 AND captured_at < ?2"
            )
            try TimeRange.bind(start, end, to: statement)
            _ = try statement.step()
            return database.changes
        }
    }

    public func frameCount() throws -> Int {
        try database.locked {
            let clause = hidden.isEmpty && !leavesOutEmptied ? "" : " WHERE \(try shownSQL())"
            let statement = try database.prepare("SELECT count(*) FROM frames\(clause)")
            return try statement.step() ? statement.int(at: 0) : 0
        }
    }

    private func frames(
        where condition: String,
        binding bind: (Statement) throws -> Void,
        everyFrame: Bool = false
    ) throws -> [FrameRecord] {
        let shown = try everyFrame ? "1" : shownSQL()
        let kept = try keptSQL("video_segment_id")
        return try database.locked {
            let statement = try database.prepare(
                """
                SELECT id, captured_at, display_id, video_segment_id, offset_ms, moment_rowid
                FROM frames WHERE (\(shown)) AND (\(kept)) AND \(condition)
                """
            )
            try bind(statement)
            var frames: [FrameRecord] = []
            while try statement.step() {
                frames.append(
                    FrameRecord(
                        id: statement.int64(at: 0),
                        capturedAt: statement.date(at: 1),
                        displayID: UInt32(truncatingIfNeeded: statement.int(at: 2)),
                        videoSegmentID: statement.int64(at: 3),
                        offsetMilliseconds: statement.int(at: 4),
                        momentRowID: statement.optionalInt64(at: 5)
                    )
                )
            }
            return frames
        }
    }
}
