import Foundation
import RecallCore
import RecallEmbeddings
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallStorage

@Test func fusionRewardsItemsNearTheTopOfBothLists() {
    let fused = RankFusion.fuse([["a", "b", "c"], ["d", "b", "e"]])

    #expect(fused.map(\.key) == ["b", "a", "d", "c", "e"])
    #expect(fused[0].score == 2 / (RankFusion.k + 2))
}

@Test func fusionBreaksTiesByFirstAppearance() {
    let fused = RankFusion.fuse([["keyword-top"], ["meaning-top"]])
    #expect(fused.map(\.key) == ["keyword-top", "meaning-top"])
}

@Test func hybridPutsAnItemFoundByBothSearchesFirst() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("dentist appointment on tuesday")
    try fixture.addMoment("tuesday standup notes")
    try fixture.addMoment("dentist bill paid")
    try await fixture.indexEverything()

    let response = try await fixture.service().search(SearchRequest(query: "dentist tuesday"))

    #expect(response.mode == .hybrid)
    #expect(response.note == nil)
    #expect(response.items.first?.text == "dentist appointment on tuesday")
    #expect(response.items.first?.foundBy == [.keyword, .meaning])
    #expect(response.items.first?.snippet.contains("**dentist**") == true)
    #expect(Set(response.items.map(\.text)).count == response.items.count, "no duplicates")
}

@Test func meaningFindsWhatKeywordMisses() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("the dentist moved my appointment")
    try fixture.addMoment("banana bread recipe")
    try await fixture.indexEverything()

    let keyword = try await fixture.service().search(
        SearchRequest(query: "dentist friday", mode: .keyword)
    )
    let hybrid = try await fixture.service().search(SearchRequest(query: "dentist friday"))

    #expect(keyword.items.isEmpty)
    #expect(hybrid.items.first?.text == "the dentist moved my appointment")
    #expect(hybrid.items.first?.foundBy == [.meaning])
}

@Test func kindAppAndSpeakerFiltersPickTheRightRows() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("launch plan draft", app: "Pages")
    try fixture.addMoment("launch plan email", app: "Mail")
    try fixture.addTranscript("the launch plan is ready", speaker: "me")
    try fixture.addTranscript("launch plan looks good", speaker: "speaker 2")
    try await fixture.indexEverything()
    let service = fixture.service()

    let screen = try await service.search(SearchRequest(query: "launch plan", kind: .screen))
    let audio = try await service.search(SearchRequest(query: "launch plan", kind: .audio))
    let mail = try await service.search(SearchRequest(query: "launch plan", app: "mail"))
    let me = try await service.search(SearchRequest(query: "launch plan", speaker: "ME"))

    #expect(Set(screen.items.map(\.text)) == ["launch plan draft", "launch plan email"])
    #expect(Set(audio.items.map(\.text)) == ["the launch plan is ready", "launch plan looks good"])
    #expect(mail.items.map(\.text) == ["launch plan email"])
    #expect(me.items.map(\.text) == ["the launch plan is ready"])
}

@Test func appAndSpeakerTogetherSearchEachOnItsOwnSide() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("launch plan draft", app: "Pages")
    try fixture.addMoment("launch plan email", app: "Mail")
    try fixture.addTranscript("the launch plan is ready", speaker: "me")
    try fixture.addTranscript("launch plan looks good", speaker: "speaker 2")
    try await fixture.indexEverything()
    let service = fixture.service()

    let both = try await service.search(
        SearchRequest(query: "launch plan", app: "mail", speaker: "ME")
    )
    let screenOnly = try await service.search(
        SearchRequest(query: "launch plan", kind: .screen, speaker: "ME")
    )

    #expect(Set(both.items.map(\.text)) == ["launch plan email", "the launch plan is ready"])
    #expect(Set(screenOnly.items.map(\.text)) == ["launch plan draft", "launch plan email"])
}

@Test func sinceAndUntilApplyToBothSearches() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("invoice from march", minutes: 0)
    try fixture.addMoment("invoice from april", minutes: 60)
    try fixture.addTranscript("invoice talk", minutes: 120)
    try await fixture.indexEverything()
    let halfHour = MeaningFixture.start.addingTimeInterval(30 * 60)

    for mode in SearchMode.allCases {
        let early = try await fixture.service().search(
            SearchRequest(query: "invoice", mode: mode, until: halfHour)
        )
        let late = try await fixture.service().search(
            SearchRequest(query: "invoice", mode: mode, since: halfHour)
        )
        #expect(early.items.map(\.text) == ["invoice from march"], "\(mode)")
        #expect(Set(late.items.map(\.text)) == ["invoice from april", "invoice talk"], "\(mode)")
    }
}

@Test func withoutAModelHybridFallsBackToKeywordWithANote() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("budget review")
    let service = fixture.service(useFake: false)

    let response = try await service.search(SearchRequest(query: "budget"))

    #expect(response.mode == .keyword)
    #expect(response.note == "Keyword search only. No model in tests.")
    #expect(response.items.map(\.text) == ["budget review"])
    await #expect(throws: SearchError.meaningUnavailable("No model in tests.")) {
        try await service.search(SearchRequest(query: "budget", mode: .meaning))
    }
}

@Test func anEmptyIndexSaysSo() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("budget review")

    let response = try await fixture.service().search(SearchRequest(query: "budget"))

    #expect(response.items.map(\.text) == ["budget review"])
    #expect(response.note == SearchService.nothingIndexedNote)
}

@Test func limitCapsTheFusedList() async throws {
    let fixture = try MeaningFixture()
    for number in 1...10 {
        try fixture.addMoment(
            "report number \(number)",
            title: "Report \(number)",
            minutes: Double(number)
        )
    }
    try await fixture.indexEverything()

    let response = try await fixture.service().search(SearchRequest(query: "report", limit: 3))

    #expect(response.items.count == 3)
}

@Test func nearDuplicateScreenTextIsShownOnce() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("quarterly report for the board", title: "Reports", minutes: 1)
    try fixture.addMoment("quarterly report for the board", app: "Mail", title: "Inbox")
    try fixture.addMoment("report on the dentist visit", title: "Notes", minutes: 2)

    let response = try await fixture.service(useFake: false).search(
        SearchRequest(query: "report", mode: .keyword)
    )

    #expect(response.items.count == 2)
    #expect(response.items.map(\.similar).reduce(0, +) == 1)
    #expect(SearchItemFormatter.text(response).contains("+ 1 similar screen match"))
    let json = try SearchItemFormatter.json(response)
    let rows = try #require(
        try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
    )
    #expect(rows.compactMap { $0["similar"] as? Int }.sorted() == [0, 1])
}

@Test func formatterShowsKindTimeAndSource() async throws {
    let fixture = try MeaningFixture()
    try fixture.addMoment("budget review", app: "Numbers", title: "Q3")
    try fixture.addTranscript("the budget is fine", speaker: "me")
    try await fixture.indexEverything()
    let response = try await fixture.service().search(SearchRequest(query: "budget"))
    let utc = try #require(TimeZone(identifier: "UTC"))

    let text = SearchItemFormatter.text(response, timeZone: utc)
    let json = try SearchItemFormatter.json(response)

    #expect(text.contains("2027-01-15 08:00:00  screen  Numbers  |  Q3"))
    #expect(text.contains("2027-01-15 08:00:00  audio   me (mic)"))
    #expect(json.contains("\"kind\" : \"audio\""))
    #expect(json.contains("\"foundBy\" : ["))
    #expect(SearchItemFormatter.text(SearchResponse(items: [], mode: .keyword)) == "No matches.")
}

@Test func phraseMatchesBeforeLimitsOnBothSources() async throws {
    let f = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: f.folder) }
    for index in 1...60 {
        try f.addMoment("harbor cafe", minutes: Double(index))
        try f.addTranscript("cafe near harbor", minutes: Double(index))
    }
    let text = "Walking to Café, Harbor for the meeting this afternoon"
    try f.addMoment(text)
    try f.addTranscript(text)
    let service = f.service(useFake: false)
    for kind in [SearchKind.screen, .audio] {
        var request = SearchRequest(query: "cafe harbor", kind: kind, limit: 1)
        let ordinary = try await service.search(request)
        #expect(ordinary.items.count == 1)
        #expect(ordinary.items.first?.text != text)
        request.phrase = true
        let result = try await service.search(request)
        #expect(result.mode == .keyword)
        #expect(result.note == nil)
        #expect(result.items.map(\.text) == [text])
        request.since = MeaningFixture.start.addingTimeInterval(60)
        #expect(try await service.search(request).items.isEmpty)
    }
}

@Test func phraseNeverFallsBackToMeaningOrPartialWords() async throws {
    let f = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: f.folder) }
    try f.addMoment("orchard mapping")
    try f.addTranscript("map orchard")
    try await f.indexEverything()
    var request = SearchRequest(query: "orchard map")
    request.phrase = true
    request.matchLastWordPrefix = true
    for query in ["orchard map", "orchard map*", "orchard OR map", "!!!", ""] {
        request.query = query
        let result = try await f.service().search(request)
        #expect(result.items.isEmpty)
        #expect(result.mode == .keyword)
    }
    request.query = "map orchard"
    request.speaker = "other"
    #expect(try await f.service().search(request).items.isEmpty)
    request.speaker = "me"
    #expect(try await f.service().search(request).items.map(\.text) == ["map orchard"])
    request.query = "orchard mapping"
    request.speaker = nil
    request.app = "Mail"
    #expect(try await f.service().search(request).items.isEmpty)
}

@Test func phraseRequiresBodyTextOnBothSources() async throws {
    let f = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: f.folder) }
    let phrase = "summer garden"
    try f.addMoment("notes", title: phrase)
    try f.addMoment("minutes", app: phrase)
    try f.addTranscript("agenda", speaker: phrase)
    try f.addMoment("visit summer garden")
    try f.addTranscript("our summer garden", speaker: phrase)
    let service = f.service(useFake: false)
    var request = SearchRequest(query: phrase, mode: .keyword)
    let ordinary = try await service.search(request)
    #expect(ordinary.items.count == 5)
    request.phrase = true
    let hits = try await service.search(request)
    #expect(Set(hits.items.map(\.text)) == ["visit summer garden", "our summer garden"])
    request.speaker = phrase
    let filtered = try await service.search(request)
    #expect(filtered.items.map(\.text) == ["our summer garden"])
}

@Test func explicitPhrasePreservesStorageOrderAcrossLineBreaks() async throws {
    let f = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: f.folder) }
    let query = "winter trail"
    let strongest = "winter\ntrail"
    let weaker = "A long afternoon walk on the winter trail past the forest and river"
    try f.addMoment(strongest)
    try f.addMoment(weaker, minutes: 1)
    try f.addTranscript(strongest)
    try f.addTranscript(weaker, minutes: 1)
    let screen = try f.database.moments.search(query, phrase: true)
    let audio = try f.database.transcripts.search(query, phrase: true)
    try #require(screen.map(\.moment.text) == [strongest, weaker])
    try #require(audio.map(\.record.text) == [strongest, weaker])
    let service = f.service(useFake: false)
    for kind in [SearchKind.screen, .audio] {
        var request = SearchRequest(query: query, kind: kind, limit: 1)
        request.phrase = true
        let result = try await service.search(request)
        #expect(result.items.map(\.text) == [strongest])
    }
}

@Test(arguments: [SearchKind.all, .screen], ["orchard", "absent"])
func hybridFallbackDiscardsPartialMeaningResults(kind: SearchKind, query: String) async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    try fixture.addMoment("orchard schedule")
    try fixture.addMoment("telescope repair", minutes: 2)
    try fixture.addTranscript("orchard meeting")
    try await fixture.indexEverything()
    let service = fixture.service()
    var request = SearchRequest(query: query, mode: .keyword, kind: kind)
    let keyword = try await service.search(request)
    #expect(keyword.items.isEmpty == (query == "absent"))
    request.mode = .hybrid
    let healthy = try await service.search(request)
    try #require(healthy.items.contains { $0.foundBy == [.meaning] })

    let database = fixture.database.database
    try database.locked {
        try database.execute("CREATE TEMP TABLE transcript_embeddings (missing_columns INTEGER)")
    }
    let fallback = try await service.search(request)
    #expect(fallback.mode == .keyword)
    #expect(fallback.note == "Keyword search only. Meaning search failed.")
    #expect(fallback.items == keyword.items)
    request.mode = .meaning
    await #expect(throws: StorageError.self) { try await service.search(request) }
}

private struct CancelledQueryEngine: EmbeddingEngine {
    let cancelBeforeFailure: Bool
    let modelID = "cancelled-query"
    let dimensions = 1
    let maxCharacters = 100

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        #expect(!Task.isCancelled)
        if cancelBeforeFailure {
            withUnsafeCurrentTask { $0?.cancel() }
            throw URLError(.cancelled)
        }
        throw CancellationError()
    }
}

@Test(arguments: [false, true])
func hybridFallbackPropagatesCancellation(cancelBeforeFailure: Bool) async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    try fixture.addMoment("orchard schedule")
    let engine = CancelledQueryEngine(cancelBeforeFailure: cancelBeforeFailure)
    let service = fixture.service(engine: engine)
    let task = Task { try await service.search(SearchRequest(query: "orchard")) }
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func hybridSkipsQueryEmbeddingWhenAlreadyCancelled() async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let service = fixture.service(engine: CancelledQueryEngine(cancelBeforeFailure: false))
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await service.search(SearchRequest(query: "orchard"))
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}

private struct DeletingQueryEngine: EmbeddingEngine {
    let fixture: MeaningFixture
    let fails: Bool
    var modelID: String { fixture.engine.modelID }
    var dimensions: Int { fixture.engine.dimensions }
    var maxCharacters: Int { fixture.engine.maxCharacters }

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        let start = MeaningFixture.start
        _ = try fixture.database.deleteRecords(from: start, to: start.addingTimeInterval(10))
        if fails { throw URLError(.timedOut) }
        return try await fixture.engine.embed(texts, as: purpose)
    }
}

@Test(arguments: [false, true])
func hybridOmitsRowsDeletedDuringQueryEmbedding(fails: Bool) async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    try fixture.addMoment("orchard schedule")
    try fixture.addTranscript("orchard meeting")
    try fixture.addMoment("orchard harvest", minutes: 1)
    try await fixture.indexEverything()

    let engine = DeletingQueryEngine(fixture: fixture, fails: fails)
    let response = try await fixture.service(engine: engine).search(SearchRequest(query: "orchard"))

    #expect(response.mode == (fails ? .keyword : .hybrid))
    #expect(response.items.map(\.text) == ["orchard harvest"])
    #expect(response.items.first?.foundBy == (fails ? [.keyword] : [.keyword, .meaning]))
}

private final class Rounds: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

@Test(arguments: [SearchMode.keyword, .hybrid, .meaning])
func searchReadsAgainWhenRowsVanishBeforeTheAnswer(mode: SearchMode) async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    for index in 0..<3 { try fixture.addMoment("orchard draft \(index)", minutes: Double(index)) }
    try fixture.addTranscript("orchard meeting", minutes: 1)
    try fixture.addMoment("orchard harvest and a much longer page of notes", minutes: 60)
    try await fixture.indexEverything()
    let rounds = Rounds()
    let database = fixture.database
    var service = fixture.service()
    service.beforeCheck = {
        guard rounds.next() == 1 else { return }
        let start = MeaningFixture.start
        _ = try database.deleteRecords(from: start, to: start.addingTimeInterval(600))
    }

    let answer = try await service.search(SearchRequest(query: "orchard", mode: mode, limit: 1))

    #expect(answer.items.map(\.text) == ["orchard harvest and a much longer page of notes"])
    #expect(answer.items.first?.similar == 0)
    #expect(rounds.next() == 3)
}

@Test func searchReadsAgainWhenARowOnlyInTheNewestListVanishes() async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    for number in 0..<140 {
        try fixture.addMoment(
            "ledger note \(number)",
            title: "Note \(number)",
            minutes: -60 * 24 * 30 - Double(number)
        )
    }
    let page = String(repeating: "a long page about sheds and hedges\n", count: 30) + "ledger"
    try fixture.addMoment(page, title: "Garden")
    var request = SearchRequest(query: "ledger", mode: .keyword, limit: 20)
    request.newerFirst = NewerFirst.forPeople
    request.askedAt = MeaningFixture.start
    let rounds = Rounds()
    let database = fixture.database
    var service = fixture.service(useFake: false)
    let before = try await service.search(request)
    service.beforeCheck = {
        guard rounds.next() == 1 else { return }
        let start = MeaningFixture.start
        _ = try database.deleteRecords(from: start, to: start.addingTimeInterval(10))
    }

    let answer = try await service.search(request)

    #expect(before.items.contains { $0.text == page })
    #expect(!answer.items.contains { $0.text == page })
    #expect(answer.items.count == 20)
    #expect(rounds.next() == 3)
}

@Test func searchStopsReadingAndLeavesOutRowsThatKeepVanishing() async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    for index in 0..<6 { try fixture.addMoment("orchard \(index)", minutes: Double(index)) }
    let rounds = Rounds()
    let database = fixture.database
    var service = fixture.service(useFake: false)
    service.beforeCheck = {
        let start = MeaningFixture.start.addingTimeInterval(Double(rounds.next() - 1) * 60)
        _ = try database.deleteRecords(from: start, to: start.addingTimeInterval(10))
    }

    let answer = try await service.search(SearchRequest(query: "orchard"))

    #expect(Set(answer.items.map(\.text)) == ["orchard 3", "orchard 4", "orchard 5"])
}

@Test func searchLeavesOutSpeechWhoseIDWasReused() async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let first = try fixture.addTranscript("orchard meeting")
    let rounds = Rounds()
    let store = fixture.database.transcripts
    var service = fixture.service(useFake: false)
    service.beforeCheck = {
        guard rounds.next() == 1 else { return }
        try store.delete(from: first.startedAt, to: first.endedAt)
        var other = first
        other.text = "telescope repair"
        #expect(try store.insert(other).id == first.id)
    }

    let answer = try await service.search(SearchRequest(query: "orchard"))

    #expect(answer.items.isEmpty)
}

@Test func searchFailsWhenTheLastCheckCannotRead() async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    try fixture.addMoment("orchard schedule")
    let database = fixture.database
    var service = fixture.service(useFake: false)
    service.beforeCheck = {
        try database.database.execute("CREATE TEMP TABLE transcript_segments (missing INTEGER)")
    }

    await #expect(throws: StorageError.self) {
        try await service.search(SearchRequest(query: "orchard"))
    }
}

@Test(arguments: [SearchMode.keyword, .hybrid, .meaning])
func searchReadsAgainWhenAPageIsEmptiedBeforeTheAnswer(mode: SearchMode) async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let page = try fixture.addMoment("orchard draft")
    try fixture.addMoment("orchard harvest and a much longer page of notes", minutes: 60)
    try await fixture.indexEverything()
    let rounds = Rounds()
    let database = fixture.database
    var service = fixture.service()
    service.beforeCheck = {
        guard rounds.next() == 1 else { return }
        var emptied = page
        emptied.windowTitle = ""
        emptied.url = nil
        emptied.text = ""
        try database.moments.update(emptied)
    }

    let answer = try await service.search(SearchRequest(query: "orchard", mode: mode))

    #expect(answer.items.map(\.text) == ["orchard harvest and a much longer page of notes"])
    #expect(rounds.next() == 3)
}

@Test(arguments: [SearchMode.hybrid, .meaning], [true, false])
func searchJudgesWeakMatchesAfterRemovingVanishedResults(
    mode: SearchMode,
    keepWeakMatch: Bool
) async throws {
    let fixture = try MeaningFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let query = "zxqvbn flurbleglorp"
    let unrelated = "the dentist moved my appointment"
    let vanishingText = keepWeakMatch ? query : unrelated
    for index in 0..<SearchService.maximumReads {
        try fixture.addMoment(vanishingText, minutes: Double(index))
    }
    if keepWeakMatch { try fixture.addMoment(unrelated, minutes: 60) }
    let database = fixture.database
    let engine = HashingEmbeddingEngine(modelID: EmbeddingModel.bgeSmallEnglish.id)
    try await EmbeddingIndexer(database: database, engine: engine, battery: .never)
        .indexAll(now: { MeaningFixture.start.addingTimeInterval(86_400) })
    let rounds = Rounds()
    var service = fixture.service(engine: engine)
    service.beforeCheck = {
        let start = MeaningFixture.start.addingTimeInterval(Double(rounds.next() - 1) * 60)
        _ = try database.deleteRecords(from: start, to: start.addingTimeInterval(10))
    }

    let answer = try await service.search(SearchRequest(query: query, mode: mode))

    #expect(rounds.next() == SearchService.maximumReads + 1)
    #expect(answer.items.map(\.text) == (keepWeakMatch ? [unrelated] : []))
    #expect(answer.note == (keepWeakMatch ? SearchService.weakMatchNote : nil))
}
