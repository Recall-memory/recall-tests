import Foundation

package struct QuestionRows: Equatable, Sendable {
    package var moments: Set<Int64>
    package var transcripts: Set<Int64>

    package init(moments: Set<Int64> = [], transcripts: Set<Int64> = []) {
        self.moments = moments
        self.transcripts = transcripts
    }

    package var isEmpty: Bool { moments.isEmpty && transcripts.isEmpty }
}

package struct QuestionPage: Equatable, Sendable {
    package let row: Int64
    package let time: Double
    package let app: String?
    package let title: String
    package var isSpeech: Bool { app == nil }
    package var window: [String?] { [app, title] }
}

enum LeftOutRows {
    static func sql(_ rows: Set<Int64>, _ column: String, at place: Int32) -> String {
        rows.isEmpty ? "1" : "\(column) NOT IN (SELECT value FROM json_each(?\(place)))"
    }

    static func bind(_ rows: Set<Int64>, to statement: Statement, at place: Int32) throws {
        if !rows.isEmpty { try statement.bind(json(rows), at: place) }
    }

    static func json(_ rows: some Sequence<Int64>) -> String {
        "[\(rows.map(String.init).joined(separator: ","))]"
    }
}

extension MomentStore {
    static let leftOutPlace = 9 + MentionFilter.maximum

    package func rowIDs(withQuestion text: String) throws -> Set<Int64> {
        try database.rows(
            withQuestion: text,
            """
            SELECT m.rowid FROM moments_fts
            JOIN moments AS m ON m.rowid = moments_fts.rowid
            WHERE moments_fts MATCH ?1 AND \(try shownSQL("m."))
            """
        )
    }

    package func pages(
        among rows: Set<Int64>,
        app: String?,
        since: Date?,
        until: Date?,
        mentioning words: [String]
    ) throws -> [QuestionPage] {
        guard !rows.isEmpty else { return [] }
        return try database.whileWanted {
            let statement = try database.prepare(
                """
                SELECT m.rowid, m.timestamp, m.bundle_id, m.window_title FROM moments AS m
                WHERE m.rowid IN (SELECT value FROM json_each(?1))
                  AND (?2 IS NULL OR m.app_name = ?2 COLLATE NOCASE OR m.bundle_id = ?2)
                  AND (?3 IS NULL OR m.timestamp >= ?3)
                  AND (?4 IS NULL OR m.timestamp < ?4)
                  AND \(MentionFilter.sql(firstParameter: 5, table: "m."))
                  AND (?2 IS NOT NULL OR \(Self.originalSQL("m.")))
                  AND \(try shownSQL("m."))
                """
            )
            try statement.bind(LeftOutRows.json(rows), at: 1)
            try statement.bind(app, at: 2)
            try statement.bind(since?.timeIntervalSince1970, at: 3)
            try statement.bind(until?.timeIntervalSince1970, at: 4)
            try MentionFilter.bind(words, to: statement, from: 5)
            var pages: [QuestionPage] = []
            while try statement.step() {
                pages.append(
                    QuestionPage(
                        row: statement.int64(at: 0),
                        time: statement.double(at: 1),
                        app: statement.string(at: 2) ?? "",
                        title: statement.string(at: 3) ?? ""
                    )
                )
            }
            return pages
        }
    }

    package func hits(withQuestion text: String, among rows: [Int64]) throws -> [Int64: SearchHit] {
        guard !rows.isEmpty, let query = SearchQuery.quoted(text[...]) else { return [:] }
        return try database.whileWanted {
            let statement = try database.prepare(
                """
                SELECT \(Self.columns), snippet(moments_fts, -1, ?1, ?2, '…', 12), m.rowid
                FROM moments_fts JOIN moments AS m ON m.rowid = moments_fts.rowid
                WHERE moments_fts MATCH ?3
                  AND moments_fts.rowid IN (SELECT value FROM json_each(?4))
                  AND \(try shownSQL("m."))
                """
            )
            try statement.bind(Self.highlightStart, at: 1)
            try statement.bind(Self.highlightEnd, at: 2)
            try statement.bind(query, at: 3)
            try statement.bind(LeftOutRows.json(rows), at: 4)
            var hits: [Int64: SearchHit] = [:]
            while try statement.step() {
                hits[statement.int64(at: 10)] = SearchHit(
                    moment: try Self.moment(from: statement),
                    snippet: statement.string(at: 9) ?? ""
                )
            }
            return hits
        }
    }
}

extension TranscriptStore {
    static let leftOutPlace: Int32 = 9

    package func rowIDs(withQuestion text: String) throws -> Set<Int64> {
        try database.rows(
            withQuestion: text,
            "SELECT rowid FROM transcripts_fts WHERE transcripts_fts MATCH ?1"
        )
    }

    package func pages(
        among rows: Set<Int64>,
        since: Date?,
        until: Date?,
        speaker: String?
    ) throws -> [QuestionPage] {
        guard !rows.isEmpty else { return [] }
        return try database.whileWanted {
            let statement = try database.prepare(
                """
                SELECT t.id, t.started_at FROM transcript_segments AS t
                WHERE t.id IN (SELECT value FROM json_each(?1))
                  AND (?2 IS NULL OR t.started_at >= ?2)
                  AND (?3 IS NULL OR t.started_at < ?3)
                  AND (?4 IS NULL OR t.speaker = ?4 COLLATE NOCASE)
                """
            )
            try statement.bind(LeftOutRows.json(rows), at: 1)
            try statement.bind(since, at: 2)
            try statement.bind(until, at: 3)
            try statement.bind(speaker, at: 4)
            var pages: [QuestionPage] = []
            while try statement.step() {
                pages.append(
                    QuestionPage(
                        row: statement.int64(at: 0),
                        time: statement.double(at: 1),
                        app: nil,
                        title: ""
                    )
                )
            }
            return pages
        }
    }

    package func hits(
        withQuestion text: String,
        among rows: [Int64]
    ) throws -> [Int64: TranscriptHit] {
        guard !rows.isEmpty, let query = SearchQuery.quoted(text[...]) else { return [:] }
        return try database.whileWanted {
            let statement = try database.prepare(
                """
                SELECT t.id, t.audio_segment_id, t.stream, t.started_at, t.ended_at,
                       t.speaker, t.text, snippet(transcripts_fts, 0, ?1, ?2, '…', 12)
                FROM transcripts_fts
                JOIN transcript_segments AS t ON t.id = transcripts_fts.rowid
                WHERE transcripts_fts MATCH ?3
                  AND transcripts_fts.rowid IN (SELECT value FROM json_each(?4))
                """
            )
            try statement.bind(MomentStore.highlightStart, at: 1)
            try statement.bind(MomentStore.highlightEnd, at: 2)
            try statement.bind(query, at: 3)
            try statement.bind(LeftOutRows.json(rows), at: 4)
            var hits: [Int64: TranscriptHit] = [:]
            while try statement.step() {
                hits[statement.int64(at: 0)] = TranscriptHit(
                    record: try Self.record(from: statement),
                    snippet: statement.string(at: 7) ?? ""
                )
            }
            return hits
        }
    }
}

extension Database {
    fileprivate func rows(
        withQuestion text: String,
        _ sql: @autoclosure () throws -> String
    ) throws -> Set<Int64> {
        guard let query = SearchQuery.quoted(text[...]) else { return [] }
        return try whileWanted {
            questionLookups += 1
            let statement = try prepare(sql())
            try statement.bind(query, at: 1)
            var rows: Set<Int64> = []
            while try statement.step() { rows.insert(statement.int64(at: 0)) }
            return rows
        }
    }
}
