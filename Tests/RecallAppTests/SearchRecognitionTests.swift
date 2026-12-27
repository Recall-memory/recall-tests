import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallServer
import RecallStorage
import RecallTestSupport
import SwiftUI
import Testing

@testable import RecallApp

@Test(arguments: [SearchMode.keyword, .hybrid, .meaning])
func quickSearchKeepsDifferentDecisionsAndVisits(mode: SearchMode) async throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    let db = fixture.context.database
    let address = "https://workshop.example/review"
    let page = "Camera controls follow the player across the bridge"
    func insert(_ second: Double, _ text: String, url: String) throws {
        try db.moments.insert(
            Moment(
                timestamp: fixture.start.addingTimeInterval(second),
                appName: "Browser",
                bundleID: "test.browser",
                windowTitle: "Review",
                url: url,
                text: text,
                source: .accessibility
            )
        )
    }

    for time in [0.0, 3, 8, 1_080] { try insert(time, page, url: address) }
    try insert(1_100, page, url: "https://notes.example/review")
    try insert(1_200, "Camera controls allow zoom and block pan", url: address)
    try insert(1_215, "Camera controls block zoom and allow pan", url: address)

    let engine = HashingEmbeddingEngine()
    let now = fixture.start.addingTimeInterval(86_400)
    try await EmbeddingIndexer(database: db, engine: engine, battery: .never)
        .indexAll(now: { now })
    let panel = PanelSearch(
        context: fixture.context,
        search: ServiceSearch(database: db, engine: engine)
    )
    var query = SearchRequest(query: "camera controls", mode: mode, limit: 40)
    let pageOne = try await panel.page(query)
    #expect(pageOne.mode == mode)
    let items = pageOne.items.sorted { $0.time < $1.time }
    #expect(items.count == 5)
    #expect(items.map(\.similar) == [2, 0, 0, 0, 0])
    #expect(
        items.dropFirst().map { $0.time.timeIntervalSince(fixture.start) } == [
            1_080, 1_100, 1_200, 1_215,
        ]
    )
    query.until = fixture.start.addingTimeInterval(60)
    let earlier = try await panel.page(query)
    #expect(earlier.items.count == 1)
    #expect(earlier.items.first?.similar == 2)
}

@Test func quickSearchCountsRepeatsFoundOnDeeperPagesOnce() async throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    try fixture.screen(0, text: "balance board review after the tournament")
    for index in 1...70 {
        try fixture.screen(Double(index), text: "balance board")
    }
    let query = SearchRequest(query: "balance", mode: .keyword, limit: 2)
    var page = try await fixture.search.page(query)
    var items = page.items
    #expect(items.count == 1)
    #expect(items.first?.similar == 43)
    page = try await fixture.search.page(after: #require(page.next))
    page.extend(&items)
    #expect(items.count == 2)
    #expect(items.map(\.similar) == [69, 0])
    #expect(page.next == nil)
}

@Test func quickSearchKeepsTheShownRowWhenDeeperFusionPicksAnotherCapture() async throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    try fixture.screen(0, text: "keyboard shortcuts")
    try fixture.screen(1, text: "keyboard shortcuts")
    for index in 0..<60 {
        try fixture.screen(100 + Double(index), text: "Input tip \(index)")
    }
    let database = fixture.context.database
    let engine = HashingEmbeddingEngine()
    let vector = try await engine.embed(["keyboard"], as: .query)[0]
    let pending = try database.embeddings.pendingMoments(
        model: engine.modelID,
        settledBefore: fixture.start.addingTimeInterval(500),
        limit: 62
    )
    let newest = fixture.start.addingTimeInterval(1)
    for row in pending where row.moment.timestamp != newest {
        let score = row.moment.timestamp == fixture.start ? vector.map { $0 * 0.7 } : vector
        try database.embeddings.save([score], for: row, model: engine.modelID)
    }
    let service = ServiceSearch(database: database, engine: engine)
    let panel = PanelSearch(context: fixture.context, search: service)
    var request = SearchRequest(query: "keyboard", limit: 2)
    var page = try await panel.page(request)
    var items = page.items
    #expect(items.first?.time == newest)
    request.limit = 21
    request.matchLastWordPrefix = true
    #expect(try await service.localSearch(request).items.first?.time == fixture.start)
    for _ in 0..<40 {
        guard let cursor = page.next else { break }
        page = try await panel.page(after: cursor)
        page.extend(&items)
    }
    #expect(page.next == nil)
    #expect(items.count == 61)
    #expect(items.first?.time == newest)
    #expect(items.map(\.similar) == [1] + Array(repeating: 0, count: 60))
}

@Test func quickSearchKeepsSeparateVisitsAndChangedWordsWithoutAnAddress() async throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    let text = "Camera controls for the winter review"
    for second in [0.0, 5, 1_080, 14_400] {
        try fixture.screen(second, app: "Editor", text: text)
    }
    try fixture.screen(8, app: "Notes", text: "Camera controls for the winter review.")
    let detail = String(repeating: "first floor second floor third floor ", count: 10)
    for (index, change) in ["Avery can edit", "Avery cannot edit", "Morgan can edit"].enumerated() {
        try fixture.screen(20 + Double(index), app: "Notes", text: "Rota \(change) \(detail)")
    }
    let visits = try await fixture.search.results(.init(query: "camera", mode: .keyword))
    #expect(visits.items.map(\.similar) == [0, 2, 0])
    #expect(visits.items.map { $0.time.timeIntervalSince(fixture.start) } == [14_400, 8, 1_080])
    let votes = try await fixture.search.results(.init(query: "rota", mode: .keyword))
    #expect(votes.items.count == 3)
    #expect(votes.items.allSatisfy { $0.similar == 0 })
}

@MainActor @Test func quickSearchRowsDescribeOnlyTheRecordedSiteAndMatch() throws {
    var item = selectionItem(0)
    guard case .screen(var moment) = item.source else {
        Issue.record("Expected a screen")
        return
    }
    moment.url = "https://handbook.example/private/path?draft=7#outline"
    item.source = .screen(moment)
    item.foundBy = [.keyword, .meaning]
    item.snippet = "**Draft** [REDACTED:password] matching **controls**"
    let row = SearchPanelRow(item: item, query: "draft cont", selected: true)
    #expect(row.summary.hasPrefix("Notes  ·  handbook.example  ·  Draft 0, Keywords + meaning, "))
    #expect(row.summary.hasSuffix("Draft [REDACTED:password] matching controls"))
    #expect(!row.summary.contains("private"))
    #expect(!row.summary.contains("draft=7"))
    #expect(!row.summary.contains("outline"))
    for address in [
        "private.example/path", "//private.example/path", "file:///private.example",
        "https://name:password@private.example", "https://private%2eexample/path",
        "https://[REDACTED:password].private.example", "https://private..example",
        "https://-private.example",
    ] {
        moment.url = address
        item.source = .screen(moment)
        let summary = SearchPanelRow(item: item, query: "draft", selected: false).summary
        #expect(summary.hasPrefix("Notes  ·  Draft 0, Keywords + meaning, "))
    }
    var voice = selectionItem(4)
    voice.foundBy = [.meaning]
    let audio = SearchPanelRow(item: voice, query: "note", selected: false)
    #expect(audio.summary.hasPrefix("Speaker 1  ·  System audio, Meaning, "))
    #expect(audio.highlighted.runs.allSatisfy { $0.backgroundColor == nil })
}

@MainActor @Test func quickSearchHighlightsOnlyMatchedTextAndCompletePhrases() async throws {
    let fixture = try PanelSearchFixture()
    defer { fixture.clean() }
    try fixture.screen(0, text: "**draft** Macaron café — control room [REDACTED:password]")
    func marked(_ row: SearchPanelRow) -> [String] {
        let text = row.highlighted
        return text.runs.compactMap {
            $0.backgroundColor == nil ? nil : String(text[$0.range].characters)
        }
    }
    for query in ["\"cafe\" \"control\"", "cafe con", "cafe con*"] {
        let matches = try await fixture.search.results(.init(query: query, mode: .keyword))
        let item = try #require(matches.items.first)
        let row = SearchPanelRow(item: item, query: query, selected: false)
        #expect(marked(row) == ["café", "control"])
        #expect(row.summary.contains("**draft**"))
        #expect(row.summary.contains("[REDACTED:password]"))
        #expect(row.summary.contains(", Keywords, "))
    }
    var literal = selectionItem(0)
    literal.foundBy = [.keyword]
    literal.snippet = "cost ** 2 then **control**"
    let unmatched = SearchPanelRow(item: literal, query: "control", selected: false)
    #expect(marked(unmatched) == ["control"])
    #expect(unmatched.summary.hasSuffix("cost ** 2 then control"))
    let long = "one two three four five six seven eight nine ten eleven twelve cafe-control"
    literal.snippet = "cost ** 2 for a **café** then **control**"
    let later = SearchPanelRow(item: literal, query: long, selected: false)
    #expect(marked(later) == ["café", "control"])
    #expect(later.summary.hasSuffix("cost ** 2 for a café then control"))
    var request = SearchRequest(query: "cafe control")
    request.phrase = true
    let matches = try await fixture.search.results(request)
    let row = SearchPanelRow(
        item: try #require(matches.items.first),
        query: request.query,
        selected: false,
        phrase: true
    )
    #expect(marked(row) == ["café — control"])
    #expect(row.summary.contains(", Phrase, "))
    literal.snippet = "café…control"
    let clipped = SearchPanelRow(
        item: literal,
        query: request.query,
        selected: false,
        phrase: true
    )
    #expect(marked(clipped).isEmpty)
}
