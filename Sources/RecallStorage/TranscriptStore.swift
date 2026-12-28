import Foundation
import RecallCore

public final class TranscriptStore: @unchecked Sendable {
    let database: Database

    init(database: Database) {
        self.database = database
    }

    @discardableResult
    public func insert(_ record: TranscriptRecord) throws -> TranscriptRecord {
        try database.locked {
            let statement = try database.prepare(
                """
                INSERT INTO transcript_segments
                    (audio_segment_id, stream, started_at, ended_at, speaker, text)
                VALUES (?, ?, ?, ?, ?, ?)
                """
            )
            try statement.bind(record.audioSegmentID, at: 1)
            try statement.bind(record.stream.rawValue, at: 2)
            try statement.bind(record.startedAt, at: 3)
            try statement.bind(record.endedAt, at: 4)
            try statement.bind(record.speaker, at: 5)
            try statement.bind(record.text, at: 6)
            _ = try statement.step()
            var saved = record
            saved.id = database.lastInsertRowID
            return saved
        }
    }

    public func segments(
        from start: Date,
        to end: Date,
        speaker: String? = nil,
        limit: Int? = nil,
        newestFirst: Bool = false,
        withTextOnly: Bool = false
    ) throws -> [TranscriptRecord] {
        try segments(
            in: TimeRange.overlapsSQL,
            start: start,
            end: end,
            speaker: speaker,
            limit: limit,
            newestFirst: newestFirst,
            withTextOnly: withTextOnly
        )
    }

    public func segments(
        startedFrom start: Date,
        to end: Date,
        speaker: String? = nil,
        limit: Int? = nil,
        withTextOnly: Bool = false
    ) throws -> [TranscriptRecord] {
        try segments(
            startedFrom: start,
            to: end,
            speaker: speaker,
            limit: limit,
            withTextOnly: withTextOnly,
            micOnly: false
        )
    }

    package func segments(
        startedFrom start: Date,
        to end: Date,
        speaker: String?,
        limit: Int?,
        withTextOnly: Bool,
        micOnly: Bool
    ) throws -> [TranscriptRecord] {
        try segments(
            in: TimeRange.startsWithinSQL,
            start: start,
            end: end,
            speaker: speaker,
            limit: limit,
            newestFirst: false,
            withTextOnly: withTextOnly,
            micOnly: micOnly
        )
    }

    package func latestSegments(
        from start: Date,
        to end: Date,
        micOnly: Bool,
        limit: Int,
        rowsAtATime: Int = 5_000,
        betweenReads: () throws -> Void = { usleep(500) }
    ) throws -> [TranscriptRecord] {
        let earliest = start.addingTimeInterval(-MomentStore.latestReach)
        var found: [TranscriptRecord] = []
        var upper = end
        while found.count < limit, upper > earliest {
            if upper < end {
                try Task.checkCancellation()
                try betweenReads()
            }
            let lower = try boundary(
                ofRows: rowsAtATime,
                in: "started_at >= ?1 AND started_at < ?2",
                order: "started_at DESC",
                from: earliest,
                to: upper,
                otherwise: earliest
            )
            found += try segments(
                in: TimeRange.overlapsSQL,
                start: start,
                end: upper,
                beganFrom: lower,
                speaker: nil,
                limit: limit - found.count,
                newestFirst: true,
                withTextOnly: true,
                micOnly: micOnly
            )
            upper = lower
        }
        return found
    }

    package func firstSegments(
        from start: Date,
        to end: Date,
        micOnly: Bool,
        limit: Int,
        rowsAtATime: Int = 5_000,
        betweenReads: () throws -> Void = { usleep(500) }
    ) throws -> [TranscriptRecord] {
        var found: [TranscriptRecord] = []
        var lower = start
        while found.count < limit, lower < end {
            if lower > start {
                try Task.checkCancellation()
                try betweenReads()
            }
            let upper = try boundary(
                ofRows: rowsAtATime,
                in: "started_at > ?1 AND started_at < ?2",
                order: "started_at",
                from: lower,
                to: end,
                otherwise: end
            )
            found += try segments(
                startedFrom: lower,
                to: upper,
                speaker: nil,
                limit: limit - found.count,
                withTextOnly: true,
                micOnly: micOnly
            )
            lower = upper
        }
        return found
    }

    private func boundary(
        ofRows count: Int,
        in range: String,
        order: String,
        from start: Date,
        to end: Date,
        otherwise edge: Date
    ) throws -> Date {
        try database.locked {
            let statement = try database.prepare(
                "SELECT started_at FROM transcript_segments WHERE \(range) "
                    + "ORDER BY \(order) LIMIT 1 OFFSET ?3"
            )
            try TimeRange.bind(start, end, to: statement)
            try statement.bind(max(count, 1) - 1, at: 3)
            return try statement.step() ? statement.date(at: 0) : edge
        }
    }

    private func segments(
        in range: String,
        start: Date,
        end: Date,
        beganFrom earliest: Date? = nil,
        speaker: String?,
        limit: Int?,
        newestFirst: Bool,
        withTextOnly: Bool,
        micOnly: Bool = false
    ) throws -> [TranscriptRecord] {
        try database.locked {
            let order = newestFirst ? "started_at DESC" : "started_at"
            let statement = try database.prepare(
                "SELECT \(Self.columns) FROM transcript_segments "
                    + "WHERE \(range) "
                    + (earliest == nil ? "" : "AND started_at >= ?6 ")
                    + "AND (?3 IS NULL OR speaker = ?3 COLLATE NOCASE) "
                    + "AND (?5 = 0 OR text != '') "
                    + (micOnly ? "AND stream = 'mic' " : "")
                    + "ORDER BY \(order) LIMIT ?4"
            )
            try TimeRange.bind(start, end, to: statement)
            try statement.bind(speaker, at: 3)
            try statement.bind(limit ?? -1, at: 4)
            try statement.bind(withTextOnly ? 1 : 0, at: 5)
            if let earliest { try statement.bind(earliest, at: 6) }
            var records: [TranscriptRecord] = []
            while try statement.step() {
                records.append(try Self.record(from: statement))
            }
            return records
        }
    }

    @discardableResult
    public func delete(from start: Date, to end: Date) throws -> Int {
        try database.locked {
            let statement = try database.prepare(
                "DELETE FROM transcript_segments WHERE \(TimeRange.overlapsSQL)"
            )
            try TimeRange.bind(start, end, to: statement)
            _ = try statement.step()
            return database.changes
        }
    }

    public func search(
        _ query: String,
        limit: Int = 20,
        since: Date? = nil,
        until: Date? = nil,
        speaker: String? = nil
    ) throws -> [TranscriptHit] {
        try search(query, limit: limit, since: since, until: until, speaker: speaker, phrase: false)
    }

    package func search(
        _ query: String,
        limit: Int = 20,
        since: Date? = nil,
        until: Date? = nil,
        speaker: String? = nil,
        phrase: Bool,
        snippets: Bool = true
    ) throws -> [TranscriptHit] {
        guard let ftsQuery = SearchQuery.ftsQuery(from: query, phrase: phrase) else { return [] }
        let excerpt = snippets ? "snippet(transcripts_fts, 0, ?1, ?2, '…', 12)" : "''"
        return try database.whileWanted {
            let statement = try database.prepare(
                """
                SELECT t.id, t.audio_segment_id, t.stream, t.started_at, t.ended_at,
                       t.speaker, t.text,
                       \(excerpt)
                FROM transcripts_fts
                JOIN transcript_segments AS t ON t.id = transcripts_fts.rowid
                WHERE transcripts_fts MATCH ?3
                  AND (?4 IS NULL OR t.started_at >= ?4)
                  AND (?5 IS NULL OR t.started_at < ?5)
                  AND (?6 IS NULL OR t.speaker = ?6 COLLATE NOCASE)
                ORDER BY bm25(transcripts_fts), t.started_at DESC
                LIMIT ?7
                """
            )
            try statement.bind(phrase ? "" : MomentStore.highlightStart, at: 1)
            try statement.bind(phrase ? "" : MomentStore.highlightEnd, at: 2)
            try statement.bind(ftsQuery, at: 3)
            try statement.bind(since, at: 4)
            try statement.bind(until, at: 5)
            try statement.bind(speaker, at: 6)
            try statement.bind(limit, at: 7)

            var hits: [TranscriptHit] = []
            while try statement.step() {
                let record = try Self.record(from: statement)
                hits.append(TranscriptHit(record: record, snippet: statement.string(at: 7) ?? ""))
            }
            return hits
        }
    }

    public func count() throws -> Int {
        try database.locked {
            let statement = try database.prepare("SELECT count(*) FROM transcript_segments")
            return try statement.step() ? statement.int(at: 0) : 0
        }
    }

    public struct Mark: Equatable, Sendable {
        public let id: Int64
        public let audioSegmentID: Int64?
        public let stream: String?
        public let startedAt: Double
        public let endedAt: Double
    }

    public func newestMark() throws -> Mark? {
        try database.locked {
            let statement = try database.prepare(
                """
                SELECT id, audio_segment_id, stream, started_at, ended_at FROM transcript_segments
                WHERE text != '' ORDER BY id DESC LIMIT 1
                """
            )
            guard try statement.step() else { return nil }
            return Mark(
                id: statement.int64(at: 0),
                audioSegmentID: statement.optionalInt64(at: 1),
                stream: statement.string(at: 2),
                startedAt: statement.double(at: 3),
                endedAt: statement.double(at: 4)
            )
        }
    }

    static let columns = "id, audio_segment_id, stream, started_at, ended_at, speaker, text"

    static func record(from row: Statement) throws -> TranscriptRecord {
        guard let stream = AudioStream(rawValue: row.string(at: 2) ?? "") else {
            throw StorageError.corruptRow("transcript segment \(row.int64(at: 0))")
        }
        return TranscriptRecord(
            id: row.int64(at: 0),
            audioSegmentID: row.optionalInt64(at: 1),
            stream: stream,
            startedAt: row.date(at: 3),
            endedAt: row.date(at: 4),
            speaker: row.optionalString(at: 5),
            text: row.string(at: 6) ?? ""
        )
    }
}
