import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private func seededDatabase() throws -> RecallDatabase {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-service-search-\(UUID().uuidString)")
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    try database.moments.insert(
        Moment(
            timestamp: start,
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Flights",
            text: "boarding pass for the flight to Lisbon",
            source: .accessibility
        )
    )
    try database.transcripts.insert(
        TranscriptRecord(
            stream: .system,
            startedAt: start,
            endedAt: start.addingTimeInterval(5),
            speaker: "Speaker 1",
            text: "the flight to Lisbon leaves at nine"
        )
    )
    return database
}

@Test func withoutAModelHybridRunsAsKeywordAndSaysSo() async throws {
    let database = try seededDatabase()
    let search = ServiceSearch(database: database, engine: nil, unavailableReason: { "No model." })

    #expect(search.supportedModes == [.hybrid, .keyword])
    let answer = try await search.search(SearchRequest(query: "Lisbon", mode: .hybrid))

    #expect(answer.mode == .keyword)
    #expect(answer.note?.contains("No model.") == true)
    #expect(Set(answer.results.map(\.kind)) == [.screen, .audio])
}

@Test func withAModelTheServerSearchesByMeaningToo() async throws {
    let database = try seededDatabase()
    let engine = HashingEmbeddingEngine()
    _ = try await EmbeddingIndexer(database: database, engine: engine, battery: .never)
        .indexAll(now: { Date(timeIntervalSince1970: 1_900_000_000) })
    let search = ServiceSearch(database: database, engine: engine)

    #expect(search.supportedModes == [.hybrid, .keyword, .meaning])
    let answer = try await search.search(SearchRequest(query: "flight Lisbon", mode: .meaning))

    #expect(answer.mode == .meaning)
    #expect(answer.results.contains { $0.kind == .audio && $0.speaker == "Speaker 1" })
    #expect(answer.results.contains { $0.kind == .screen && $0.app == "Safari" })
}

@Test func aModelStillDownloadingIsNotUsed() async throws {
    let database = try seededDatabase()
    let search = ServiceSearch(
        database: database,
        engine: HashingEmbeddingEngine(),
        isReady: { false }
    )
    #expect(search.supportedModes == [.hybrid, .keyword])
    let answer = try await search.search(SearchRequest(query: "Lisbon", mode: .hybrid))
    #expect(answer.mode == .keyword)
}

@Test func aSearchReplyKeepsItsJSONShape() throws {
    let reply = SearchReply(mode: .hybrid, results: [], note: "No model.")
    let json = try ServerJSON.encoder.encode(reply)
    let expected = #"{"mode":"hybrid","note":"No model.","results":[]}"#
    #expect(String(decoding: json, as: UTF8.self) == expected)
}

@Test func answerLinesReplaceScreenSnippetsOnlyWhenAsked() async throws {
    let database = try seededDatabase()
    try database.moments.insert(
        Moment(
            timestamp: Date(timeIntervalSince1970: 1_800_000_100),
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Hotels",
            text: "Menu\nHotel Arts in Porto\nEUR 212 a night\nFooter",
            source: .accessibility
        )
    )
    let search = ServiceSearch(database: database, engine: nil)
    var request = SearchRequest(query: "Porto hotel", mode: .keyword, kind: .screen)
    let plain = try await search.search(request)
    request.answerLines = true
    let lines = try await search.search(request)

    #expect(plain.results.first?.snippet.contains("**") == true)
    #expect(lines.results.map(\.snippet) == ["Menu / Hotel Arts in Porto / EUR 212 a night"])
}
