import Foundation
import RecallCore
import RecallEmbeddings
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallStorage

private struct NearestByReadingEverything {
    private var vectors: [(key: String, row: Int64, vector: [Float])] = []

    init(_ history: RandomHistory) throws {
        let database = history.database
        var pages: [Int64: String] = [:]
        for row in try PlainSearch.rows(in: database) {
            guard case .screen(let page) = row, let id = try database.moments.rowID(for: page.id)
            else { continue }
            pages[id] = PlainSearch.key(row)
        }
        let sources = [
            """
            SELECT e.moment_rowid, coalesce(v.vector, e.vector) FROM moment_embeddings AS e
            LEFT JOIN embedding_vectors AS v ON v.id = e.vector_id
            WHERE e.model = ?1
            """,
            "SELECT transcript_id, vector FROM transcript_embeddings WHERE model = ?1",
        ]
        for (index, sql) in sources.enumerated() {
            let statement = try database.database.prepare(sql)
            try statement.bind(history.engine.modelID, at: 1)
            while try statement.step() {
                let row = statement.int64(at: 0)
                vectors.append(
                    (
                        index == 0 ? pages[row] ?? "missing" : "speech \(row)",
                        row,
                        VectorBlob.decode(statement.data(at: 1))
                    )
                )
            }
        }
    }

    func scores(for query: [Float], among keys: Set<String>) -> [Int64: Float] {
        var best: [Int64: Float] = [:]
        for (key, row, vector) in vectors where keys.contains(key) {
            let score = zip(vector, query).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            best[row] = max(best[row] ?? score, score)
        }
        return best
    }
}

private func expectSame(
    _ found: [MeaningSearch.Match],
    _ scores: [Int64: Float],
    limit: Int,
    _ label: String
) {
    let best = scores.values.sorted(by: >).prefix(limit)
    #expect(found.count == best.count, "\(label)")
    #expect(Set(found.map(\.ownerID)).count == found.count, "\(label)")
    for (match, score) in zip(found, best) {
        #expect(abs(match.similarity - score) < 0.001, "\(label)")
        #expect(
            scores[match.ownerID].map { abs($0 - match.similarity) < 0.001 } == true,
            "\(label)"
        )
    }
    for (first, second) in zip(found, found.dropFirst()) {
        #expect(
            first.similarity > second.similarity
                || (first.similarity == second.similarity && first.ownerID > second.ownerID),
            "\(label)"
        )
    }
}

@Test(arguments: [(1, 120), (2, 120), (3, 120), (4, 120), (5, 1_500)])
func everyMeaningSearchFindsTheNearestOfAllVectors(seed: Int, count: Int) async throws {
    var history = try RandomHistory(seed: UInt64(seed))
    defer { history.remove() }
    try history.add(count)
    try await history.index()
    try history.deleteSome()
    let everything = try NearestByReadingEverything(history)
    let queries = try await history.engine.embed(
        ["ledger plan", "zoë budget", "garden"],
        as: .query
    )
    let times = history.pages.map(\.timestamp).sorted()
    func time(_ part: Double) -> Date { times[Int(part * Double(times.count - 1))] }
    let filters = [
        VectorFilter(), VectorFilter(since: .distantPast), VectorFilter(app: "browser"),
        VectorFilter(since: time(0.6), until: time(0.7)),
        VectorFilter(since: time(0.1), until: time(0.9)),
    ]
    var found = 0
    for rule in history.hideRules() {
        let database = rule.isEmpty ? history.database : history.database.hiding(rule.filter)
        let search = MeaningSearch(store: database.embeddings, model: history.engine.modelID)
        let rows = try PlainSearch.rows(in: history.database, hiding: rule)
        for (query, filter) in queries.flatMap({ query in filters.map { (query, $0) } }) {
            func keys(_ kind: SearchKind) -> Set<String> {
                let request = SearchRequest(
                    query: "",
                    kind: kind,
                    app: kind == .screen ? filter.app : nil,
                    since: filter.since,
                    until: filter.until
                )
                return Set(
                    rows.filter { PlainSearch.fits($0, request) }.map(PlainSearch.key)
                )
            }
            let screens = everything.scores(for: query, among: keys(.screen))
            let speech = everything.scores(for: query, among: keys(.audio))
            for limit in [1, 7, 300, 301, 5_000] {
                let label = failureText("seed \(seed)", "\(rule), \(filter), limit \(limit)")
                let nearest = try search.nearestMoments(to: query, filter: filter, limit: limit)
                expectSame(nearest, screens, limit: limit, label)
                expectSame(
                    try search.nearestTranscripts(to: query, filter: filter, limit: limit),
                    speech,
                    limit: limit,
                    label
                )
                found += nearest.count
            }
        }
    }
    #expect(found > 1_000)
}
