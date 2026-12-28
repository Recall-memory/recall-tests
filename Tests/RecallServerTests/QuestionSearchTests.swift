import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
private let question = "What did I just say about the login button?"

private struct FarAway: EmbeddingEngine {
    let modelID = EmbeddingModel.potionBase8M.id
    let dimensions = 256
    let maxCharacters = 400
    var near = ""

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        texts.map { text in
            var vector = [Float](repeating: 0, count: dimensions)
            let isNear = purpose == .query || (!near.isEmpty && text.contains(near))
            vector[isNear ? 0 : 1] = 1
            return vector
        }
    }
}

private struct History {
    let folder: URL
    let database: RecallDatabase

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func say(_ text: String, minutesAgo: Double = 1) throws {
        let time = now.addingTimeInterval(-minutesAgo * 60)
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: time,
                endedAt: time.addingTimeInterval(4),
                speaker: "Me",
                text: text
            )
        )
    }

    func show(
        _ text: String,
        app: String = "Safari",
        title: String = "Page",
        url: String? = nil,
        ago: Double = 2
    ) throws {
        try database.moments.insert(
            Moment(
                timestamp: now.addingTimeInterval(-ago * 60),
                appName: app,
                bundleID: "example." + app,
                windowTitle: title,
                url: url,
                text: text,
                source: .accessibility
            )
        )
    }

    func index(_ engine: FarAway) async throws {
        _ = try await EmbeddingIndexer(database: database, engine: engine, battery: .never)
            .indexAll(now: { Date(timeIntervalSince1970: 1_900_000_000) })
    }

    func queries(hiding filter: ShareFilter? = nil, engine: FarAway? = nil) -> RecallQueries {
        let seen = filter.map(database.hiding) ?? database
        return RecallQueries(
            database: seen,
            searcher: ServiceSearch(database: seen, engine: engine),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder
        )
    }

    func answer(
        _ query: String,
        _ others: [String: JSONValue] = [:],
        hiding filter: ShareFilter? = nil,
        engine: FarAway? = nil
    ) async throws -> SearchReply {
        let tools = MCPTools(
            queries: queries(hiding: filter, engine: engine),
            dataFolder: folder.path
        )
        let result = await tools.call(
            "search",
            arguments: ["q": .string(query), "limit": .integer(20)].merging(others) { $1 }
        )
        guard result.objectValue?["isError"] == nil,
            case .array(let blocks) = result.objectValue?["content"],
            let text = blocks.first?.objectValue?["text"]?.stringValue
        else { throw APIError.badRequest("\(result)") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SearchReply.self, from: Data(text.utf8))
    }
}

@Test(arguments: [
    question,
    "What did I say about the login button 10 minutes ago?",
    "Did I say anything about \"the blue button\"?",
])
func anAIAppFindsARemarkByAWholeQuestion(_ asked: String) async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue in 1.0.10.")
    try history.say("Rename the workspace menu to teams.", minutesAgo: 3)

    let reply = try await history.answer(asked)
    #expect(reply.results.map(\.speaker) == ["Me"])
    #expect(reply.results.first?.snippet.contains("continue") == true)
    #expect(reply.mode == .keyword)
    #expect(reply.note?.hasPrefix("Keyword search only.") == true)
}

@Test(arguments: [
    "What was the Supabase login error?", "What did I say about login buttons and v1.0.10?",
])
func anAnswerSaysWhenAWordOfTheQuestionMayBeMissing(_ asked: String) async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("Cloudflare login error", title: "Cloudflare")
    try history.say("The login buttons are red in 1.0.10.")
    let note = ServiceSearch.missingWordNote

    let reply = try await history.answer(asked)
    #expect(reply.results.count == 1)
    #expect(reply.note?.hasPrefix(note + " Keyword search only.") == true)
    let tools = MCPTools(queries: history.queries(), dataFolder: history.folder.path)
    for format in ["json", "lines", "compact", "evidence"] {
        let arguments: [String: JSONValue] = ["q": .string(asked), "format": .string(format)]
        let text = "\(await tools.call("search", arguments: arguments))"
        #expect(text.contains(note), "\(format): \(text)")
    }

    let two = try await history.answer("What was the login error?")
    #expect(two.results.map(\.app) == ["Safari"])
    #expect(two.note?.contains(note) == false)
}

@Test func theShortPreviewKeepsTheNoteAboutAMissingWord() async throws {
    let history = try History()
    defer { history.remove() }
    let services = ["Cloudflare", "Heroku", "Netlify"]
    for (index, service) in services.enumerated() {
        let tail = String(repeating: "\(service.lowercased()) status row, ", count: 6)
        try history.show(
            "\(service) login error, \(tail)",
            title: service,
            ago: Double(index * 40 + 2)
        )
    }
    let tools = MCPTools(queries: history.queries(), dataFolder: history.folder.path)
    let asked: [String: JSONValue] = ["q": "What was the Supabase login error?"]
    let text = "\(await tools.call("search", arguments: asked))"
    #expect(text.contains(MCPSearchPreview.hint), "\(text)")
    let notes = ServiceSearch.missingWordNote + " Search warning omitted."
    #expect(text.contains(notes), "\(text)")
}

@Test func quotedWordsMustAlwaysMatch() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("Miller called about Berlin and the train.")

    let quoted = "Did I say \"blue button\" to Miller in Berlin on the train?"
    #expect(try await history.answer(quoted).results.isEmpty)
    let loose = "Did I say something blue to Miller in Berlin on the train?"
    #expect(try await history.answer(loose).results.count == 1)
}

@Test func aPageShowsTheLinesWithTheWordsThatWereUsed() async throws {
    let history = try History()
    defer { history.remove() }
    let filler = (1...40).map { "What did it say about row \($0)" }.joined(separator: "\n")
    try history.show(filler + "\nToast closes too early\nPriority High\n" + filler)

    let reply = try await history.answer("What priority does the toast ticket have?")
    #expect(reply.results.count == 1)
    let snippet = try #require(reply.results.first?.snippet)
    #expect(snippet.contains("Toast closes too early"), "\(snippet)")
}

@Test func aQuestionThatFindsItsOwnWordsStaysAsItIs() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("Notes\n" + question)
    try history.say("The login page needs a second button.")

    let reply = try await history.answer(question)
    #expect(reply.results.map(\.kind) == [.screen])
}

@Test func onlyADroppedFillerWordStartsASecondLook() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("invoices for the harbor")

    #expect(try await history.answer("harbor invoice").results.isEmpty)
    #expect(try await history.answer("harbor harbor invoice").results.isEmpty)
    #expect(try await history.answer("harbor's invoice").results.isEmpty)
    #expect(try await history.answer("harbor window").results.isEmpty)
    #expect(try await history.answer("the harbor invoice").results.count == 1)
    #expect(try await history.answer("What did I just say?").results.isEmpty)
    #expect(try await history.answer("What did I say about unicorns?").results.isEmpty)
    #expect(try await history.answer("What about the harbor unicorn?").results.isEmpty)
}

@Test func otherSearchesKeepLookingForEveryWord() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("On the login page the blue button should say continue.")

    #expect(try await history.answer(question).results.count == 1)
    #expect(try await history.answer(question, ["mode": "keyword"]).results.isEmpty)
    #expect(try await history.answer(question, ["phrase": .bool(true)]).results.isEmpty)
    #expect(try await history.queries().search(QueryParameters(["q": question])).results.isEmpty)
    let panel = ServiceSearch(database: history.database, engine: nil)
    #expect(try await panel.localSearch(SearchRequest(query: question)).items.isEmpty)
}

@Test func theSecondLookKeepsEveryLimit() async throws {
    let history = try History()
    defer { history.remove() }
    try history.say("The login page needs a button.", minutesAgo: 90)
    try history.show("login button of the bank", app: "Vault", title: "Bank", ago: 80)
    try history.show("green login button, draft two", title: "Sketches", ago: 70)
    func found(_ others: [String: JSONValue], hiding filter: ShareFilter? = nil) async throws
        -> [String]
    {
        try await history.answer(question, others, hiding: filter).results
            .map { $0.app ?? "speech" }.sorted()
    }
    func ago(_ minutes: Double) -> JSONValue {
        .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutes * 60)))
    }

    #expect(try await found([:]) == ["Safari", "Vault", "speech"])
    #expect(try await found(["kind": "audio"]) == ["speech"])
    #expect(try await found(["app": "Safari"]) == ["Safari"])
    #expect(try await found(["since": ago(75)]) == ["Safari"])
    #expect(try await found(["until": ago(85)]) == ["speech"])
    #expect(try await found(["speaker": "Somebody", "kind": "audio"]) == [])
    let vault = ShareFilter(bundleIDs: ["example.Vault"], hosts: [])
    #expect(try await found([:], hiding: vault) == ["Safari", "speech"])
    #expect(try await found(["app": "Vault"], hiding: vault) == [])
    try history.show(
        "login button for the account",
        app: "Browser",
        title: "Account",
        url: "https://bank.example/start",
        ago: 60
    )
    #expect(try await found([:]) == ["Browser", "Safari", "Vault", "speech"])
    let website = ShareFilter(hosts: ["bank.example"])
    #expect(try await found([:], hiding: website) == ["Safari", "Vault", "speech"])
}

@Test(arguments: [nil, "lines", "evidence"] as [String?])
func theSecondLookHidesAKeyBesideItsName(_ format: String?) async throws {
    let history = try History()
    defer { history.remove() }
    let made = "notReal4Tests7Only2Zq9Wm5"
    try history.show("Harbor board\nSERVICE_API_KEY:\n\n\(made)\nnotes for the deploy server")

    let tools = MCPTools(queries: history.queries(), dataFolder: history.folder.path)
    var arguments: [String: JSONValue] = ["q": "What did I say about the deploy server?"]
    arguments["format"] = format.map { .string($0) }
    let text = "\(await tools.call("search", arguments: arguments))"
    #expect(text.contains("deploy server"), "\(text)")
    #expect(!text.contains(made.prefix(8)) && !text.contains(made.suffix(8)), "\(text)")
}

@Test func onlyCloseMatchesByMeaningKeepTheSecondLookAway() async throws {
    let history = try History()
    defer { history.remove() }
    try history.show("harbor crew list", title: "Crew")
    try history.say("On the login page the blue button should say continue.")
    var engine = FarAway()
    try await history.index(engine)

    let far = try await history.answer(question, engine: engine)
    #expect(far.results.map(\.speaker) == ["Me"])
    #expect(far.note == nil)
    let nothing = try await history.answer("What did I say about unicorns?", engine: engine)
    #expect(nothing.results.count == 2)
    #expect(nothing.note == SearchService.weakMatchNote)

    engine.near = "harbor"
    let other = try History()
    defer { other.remove() }
    try other.show("harbor crew list", title: "Crew")
    try await other.index(engine)
    try other.say("On the login page the blue button should say continue.")
    let close = try await other.answer(question, engine: engine)
    #expect(close.results.map(\.kind) == [.screen])
}
