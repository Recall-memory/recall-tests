import Foundation
import RecallCore

public final class MomentStore: @unchecked Sendable {
    public static let highlightStart = "**"
    public static let highlightEnd = "**"

    let database: Database
    let hidden: ShareFilter
    let leavesOutEmptied: Bool
    package let frontPages = FrontPages()

    init(
        database: Database,
        hidden: ShareFilter = ShareFilter(),
        leavesOutEmptied: Bool = false
    ) {
        self.leavesOutEmptied = leavesOutEmptied
        self.database = database
        self.hidden = hidden
    }

    public convenience init(databaseURL: URL, keyStore: KeyStore) throws {
        self.init(
            database: try RecallDatabase.connect(databaseURL: databaseURL, keyStore: keyStore).0
        )
    }

    package func saving<Result>(
        if isAllowed: () -> Bool,
        _ write: () throws -> Result
    ) throws -> Result {
        do {
            return try database.inWriteScope {
                guard isAllowed() else { throw CancellationError() }
                let result = try write()
                guard isAllowed() else { throw CancellationError() }
                return result
            }
        } catch {
            database.failedSaves.note(error)
            throw error
        }
    }

    public func insert(_ moment: Moment) throws {
        try database.inWriteScope {
            let statement = try database.prepare(
                """
                INSERT INTO moments
                    (id, timestamp, app_name, bundle_id, window_title, url, text, source, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, '', ?, ?)
                """
            )
            try statement.bind(moment.id.uuidString, at: 1)
            try statement.bind(moment.timestamp.timeIntervalSince1970, at: 2)
            try statement.bind(moment.appName, at: 3)
            try statement.bind(moment.bundleID, at: 4)
            try statement.bind(moment.windowTitle, at: 5)
            try statement.bind(moment.url, at: 6)
            try statement.bind(moment.source.rawValue, at: 7)
            try statement.bind(moment.updatedAt?.timeIntervalSince1970, at: 8)
            _ = try statement.step()
            database.momentSpan.note(moment)
            let rowID = database.lastInsertRowID
            try writeBlocks(of: moment.text, rowID: rowID)
            try index(rowID: rowID, moment: moment, command: nil)
        }
    }

    public func update(_ moment: Moment) throws {
        _ = try update(moment, replacing: nil)
    }

    package func update(_ moment: Moment, replacing expected: Moment?) throws -> Bool {
        try database.inWriteScope {
            guard let old = try storedRow(id: moment.id) else { return false }
            if var expected {
                expected.timestamp = Date(
                    timeIntervalSince1970: expected.timestamp.timeIntervalSince1970
                )
                expected.updatedAt = expected.updatedAt.map {
                    Date(timeIntervalSince1970: $0.timeIntervalSince1970)
                }
                guard old.moment == expected else { return false }
            }
            let textChanged = old.moment.text != moment.text
            let reindex =
                textChanged || old.moment.windowTitle != moment.windowTitle
                || old.moment.url != moment.url
            if reindex {
                try index(rowID: old.rowID, moment: old.moment, command: "delete")
            }
            if textChanged {
                try rewriteBlocks(of: moment.text, rowID: old.rowID)
            }
            let statement = try database.prepare(
                """
                UPDATE moments SET window_title = ?, url = ?, updated_at = ?,
                    text = iif(?5, '', text)
                WHERE rowid = ?4
                """
            )
            try statement.bind(moment.windowTitle, at: 1)
            try statement.bind(moment.url, at: 2)
            try statement.bind(moment.updatedAt?.timeIntervalSince1970, at: 3)
            try statement.bind(old.rowID, at: 4)
            try statement.bind(textChanged ? 1 : 0, at: 5)
            _ = try statement.step()
            var stored = moment
            stored.timestamp = old.moment.timestamp
            database.momentSpan.note(stored)
            if reindex {
                var indexed = moment
                indexed.appName = old.moment.appName
                try index(rowID: old.rowID, moment: indexed, command: nil)
            }
            if textChanged {
                try forgetVectors(rowID: old.rowID)
            }
            return true
        }
    }

    public func search(
        _ query: String,
        limit: Int = 20,
        app: String? = nil,
        since: Date? = nil,
        until: Date? = nil,
        mentioning words: [String] = []
    ) throws -> [SearchHit] {
        try search(
            query,
            limit: limit,
            app: app,
            since: since,
            until: until,
            mentioning: words,
            phrase: false
        )
    }

    package func search(
        _ query: String,
        limit: Int = 20,
        app: String? = nil,
        since: Date? = nil,
        until: Date? = nil,
        mentioning words: [String] = [],
        phrase: Bool,
        leavingOut leftOut: Set<Int64> = [],
        snippets: Bool = true
    ) throws -> [SearchHit] {
        guard let ftsQuery = SearchQuery.ftsQuery(from: query, phrase: phrase) else { return [] }
        return try database.whileWanted {
            try search(
                ftsQuery: ftsQuery,
                phrase: phrase,
                limit: limit,
                app: app,
                since: since,
                until: until,
                words: words,
                leftOut: leftOut,
                snippets: snippets
            )
        }
    }

    private func search(
        ftsQuery: String,
        phrase: Bool,
        limit: Int,
        app: String?,
        since: Date?,
        until: Date?,
        words: [String],
        leftOut: Set<Int64>,
        snippets: Bool
    ) throws -> [SearchHit] {
        let shown = try shownSQL("m.")
        let excerpt = snippets ? "snippet(moments_fts, -1, ?1, ?2, '…', 12)" : "''"
        let matches = """
            FROM moments_fts
            JOIN moments AS m ON m.rowid = moments_fts.rowid
            WHERE moments_fts MATCH ?3
              AND NOT \(EmptiedPage.sql("m"))
              AND (?4 IS NULL OR m.app_name = ?4 COLLATE NOCASE OR m.bundle_id = ?4)
              AND (?5 IS NULL OR m.timestamp >= ?5)
              AND (?6 IS NULL OR m.timestamp < ?6)
              AND \(MentionFilter.sql(firstParameter: 8, table: "m."))
              AND (?4 IS NOT NULL OR \(Self.originalSQL("m.")))
              AND \(shown)
              AND \(LeftOutRows.sql(leftOut, "m.rowid", at: Self.leftOutPlace))
            """
        let sql: String
        if ftsQuery.hasSuffix("*"), app == nil, since == nil, until == nil, words.isEmpty {
            sql = """
                WITH ranked AS MATERIALIZED (
                    SELECT m.rowid AS hit, bm25(moments_fts) AS score
                    \(matches)
                    ORDER BY score, m.timestamp DESC, m.rowid
                    LIMIT ?7
                )
                SELECT m.id, m.timestamp, m.app_name, m.bundle_id, m.window_title,
                       m.url, moments_fts.text, m.source, m.updated_at,
                       \(excerpt)
                FROM moments_fts
                JOIN ranked ON ranked.hit = moments_fts.rowid
                JOIN moments AS m ON m.rowid = ranked.hit
                WHERE moments_fts MATCH ?3
                ORDER BY ranked.score, m.timestamp DESC, m.rowid
                """
        } else {
            sql = """
                SELECT m.id, m.timestamp, m.app_name, m.bundle_id, m.window_title,
                       m.url, \(Self.text), m.source, m.updated_at,
                       \(excerpt)
                \(matches)
                ORDER BY bm25(moments_fts), m.timestamp DESC
                LIMIT ?7
                """
        }
        let statement = try database.prepare(sql)
        try statement.bind(phrase ? "" : Self.highlightStart, at: 1)
        try statement.bind(phrase ? "" : Self.highlightEnd, at: 2)
        try statement.bind(ftsQuery, at: 3)
        try statement.bind(app, at: 4)
        try statement.bind(since?.timeIntervalSince1970, at: 5)
        try statement.bind(until?.timeIntervalSince1970, at: 6)
        try statement.bind(limit, at: 7)
        try MentionFilter.bind(words, to: statement, from: 8)
        try LeftOutRows.bind(leftOut, to: statement, at: Self.leftOutPlace)

        var hits: [SearchHit] = []
        while try statement.step() {
            let moment = try Self.moment(from: statement)
            hits.append(SearchHit(moment: moment, snippet: statement.string(at: 9) ?? ""))
        }
        return hits
    }

    public func count() throws -> Int {
        try database.locked {
            let clause =
                hidden.isEmpty && !leavesOutEmptied ? "" : " WHERE \(try shownSQL(""))"
            let statement = try database.prepare("SELECT count(*) FROM moments\(clause)")
            return try statement.step() ? statement.int(at: 0) : 0
        }
    }

    static let text = Schema.momentText("m")

    static let columns = """
        m.id, m.timestamp, m.app_name, m.bundle_id, m.window_title,
        m.url, \(text), m.source, m.updated_at
        """

    static let columnsWithoutText = """
        m.id, m.timestamp, m.app_name, m.bundle_id, m.window_title,
        m.url, '', m.source, m.updated_at
        """

    static func moment(from row: Statement) throws -> Moment {
        guard
            let idText = row.string(at: 0),
            let id = UUID(uuidString: idText),
            let sourceText = row.string(at: 7),
            let source = Moment.Source(rawValue: sourceText)
        else {
            throw StorageError.corruptRow(row.string(at: 0) ?? "missing id")
        }
        return Moment(
            id: id,
            timestamp: Date(timeIntervalSince1970: row.double(at: 1)),
            appName: row.string(at: 2) ?? "",
            bundleID: row.string(at: 3) ?? "",
            windowTitle: row.string(at: 4) ?? "",
            url: row.string(at: 5),
            text: row.string(at: 6) ?? "",
            source: source,
            updatedAt: row.isNull(at: 8) ? nil : Date(timeIntervalSince1970: row.double(at: 8))
        )
    }
}
