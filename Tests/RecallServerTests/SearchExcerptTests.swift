import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private let made = "notReal4Tests7Only2Zq9Wm5"
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private let page = """
    Harbor board
    SERVICE_API_KEY:

    \(made)
    notes for the deploy server
    Rollout starts after lunch and ends before the evening call with the whole team
    """

private let filler =
    String(repeating: "weather report for the northern coast ", count: 7) + "SERVICE_API_KEY:"

private let longPage = """
    \(filler)

    \(made)
    notes for the deploy server
    Rollout starts after lunch and ends before the evening call with the whole team
    """

private func shows(_ secret: String, in text: String) -> Bool {
    [secret, String(secret.prefix(8)), String(secret.suffix(8))].contains { text.contains($0) }
}

private struct GroupedWords: EmbeddingEngine {
    let modelID = "grouped-words"
    let dimensions = 8
    let maxCharacters = 400

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        texts.map { text in
            var vector = [Float](repeating: 0, count: dimensions)
            vector[7] = 0.1
            for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
                if ["deploy", "anchorage"].contains(word) { vector[0] += 1 }
                if ["weather", "northern"].contains(word) { vector[1] += 1 }
            }
            return VectorMath.normalized(vector)
        }
    }
}

private struct Place {
    let database: RecallDatabase
    let folder: URL
    let search: ServiceSearch
    let tools: MCPTools

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func answer(_ arguments: [String: JSONValue]) async throws -> String {
        let result = await tools.call("search", arguments: arguments)
        #expect(result.objectValue?["isError"] == nil)
        guard case .array(let blocks) = result.objectValue?["content"] else {
            throw APIError.badRequest("Missing content")
        }
        return try #require(blocks.first?.objectValue?["text"]?.stringValue)
    }

    func raw(_ query: String, mode: SearchMode, lines: Bool, phrase: Bool = false) async throws
        -> [String]
    {
        var request = SearchRequest(query: query, mode: mode)
        request.answerLines = lines
        request.phrase = phrase
        return try await search.search(request).results.map(\.snippet)
    }
}

private func place(
    _ pages: [String] = [],
    title: String = "Notes",
    app: String? = nil,
    url: String? = nil,
    speech: String? = nil,
    meaning: Bool = false
) async throws -> Place {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    for (index, text) in pages.enumerated() {
        try database.moments.insert(
            Moment(
                timestamp: start.addingTimeInterval(Double(index) * 3_600),
                appName: app ?? "Terminal\(index)",
                bundleID: app == nil ? "example.app\(index)" : "example.app",
                windowTitle: title,
                url: url,
                text: text,
                source: .accessibility
            )
        )
    }
    if let speech {
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .system,
                startedAt: start,
                endedAt: start.addingTimeInterval(20),
                speaker: "Speaker 1",
                text: speech
            )
        )
    }
    let engine = meaning ? GroupedWords() : nil
    if let engine {
        _ = try await EmbeddingIndexer(database: database, engine: engine, battery: .never)
            .indexAll(now: { Date(timeIntervalSince1970: 1_900_000_000) })
    }
    let search = ServiceSearch(database: database, engine: engine)
    let queries = RecallQueries(
        database: database,
        searcher: search,
        control: RecordingControl(dataDirectory: folder),
        dataDirectory: folder
    )
    return Place(
        database: database,
        folder: folder,
        search: search,
        tools: MCPTools(queries: queries, dataFolder: folder.path)
    )
}

private let forms: [[String: JSONValue]] = [
    [:],
    ["limit": .integer(20)],
    ["format": "lines"],
    ["format": "lines", "limit": .integer(20)],
    ["format": "compact", "limit": .integer(20)],
    ["group": "day"],
    ["format": "evidence"],
]

private func readsCut(_ form: [String: JSONValue]) -> Bool { form["format"] != "evidence" }

@Test func theMadeUpKeyIsHiddenOnlyBesideItsName() {
    #expect(!shows(made, in: MCPTools.outgoing(page)))
    #expect(!shows(made, in: MCPTools.outgoing(longPage)))
    #expect(MCPTools.outgoing("\(made) / notes for the deploy server").contains(made))
}

@Test(arguments: forms) func aWordResultHidesAKeyFromAnOlderPage(
    _ form: [String: JSONValue]
) async throws {
    let place = try await place([page])
    defer { place.remove() }
    let raw = try await place.raw("deploy", mode: .keyword, lines: readsCut(form))
    #expect(raw.count == 1 && raw[0].contains(made) && !raw[0].contains("API_KEY"), "\(raw)")

    let text = try await place.answer(form.merging(["q": "deploy", "mode": "keyword"]) { $1 })
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.contains("deploy"), "\(text)")
    #expect(text.contains("Terminal0"), "\(text)")
}

@Test func aPhraseHidesAKeyFromAnOlderPage() async throws {
    let place = try await place(["deploy soon\n" + page])
    defer { place.remove() }
    let raw = try await place.raw("deploy server", mode: .keyword, lines: false, phrase: true)
    #expect(raw.count == 1 && raw[0].contains(made) && !raw[0].contains("API_KEY"), "\(raw)")

    let text = try await place.answer([
        "q": "deploy server", "phrase": .bool(true), "limit": .integer(20),
    ])
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.contains("deploy server"), "\(text)")
}

@Test func theCompactFormHidesAKeyFromAnOlderPage() async throws {
    let rooms = ["kitchen", "garage", "library", "workshop", "balcony", "cellar"]
    let place = try await place(
        rooms.map { room in
            page.replacingOccurrences(of: "Harbor board", with: "\(room) board")
                .replacingOccurrences(of: "Rollout", with: "\(room) \(room) work")
        },
        app: "Terminal"
    )
    defer { place.remove() }
    let text = try await place.answer([
        "q": "deploy", "mode": "keyword", "format": "compact", "limit": .integer(20),
    ])
    #expect(text.hasPrefix("Rank HHMM"), "\(text)")
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.components(separatedBy: "deploy").count == rooms.count + 1, "\(text)")
}

@Test(arguments: forms) func aMeaningResultHidesAKeyFromAnOlderPage(
    _ form: [String: JSONValue]
) async throws {
    let place = try await place([longPage], meaning: true)
    defer { place.remove() }
    let raw = try await place.raw("deploy", mode: .meaning, lines: readsCut(form))
    #expect(raw.count == 1 && raw[0].contains(made) && !raw[0].contains("API_KEY"), "\(raw)")

    let text = try await place.answer(form.merging(["q": "deploy", "mode": "meaning"]) { $1 })
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.contains("deploy"), "\(text)")
}

@Test(arguments: forms, ["anchorage", "where is the anchorage"])
func aStoredPieceHidesAKeyFromAnOlderPage(
    _ form: [String: JSONValue],
    _ query: String
) async throws {
    let place = try await place([longPage], meaning: true)
    defer { place.remove() }
    let raw = try await place.raw(query, mode: .meaning, lines: readsCut(form))
    #expect(raw.count == 1 && raw[0].hasPrefix(made), "\(raw)")

    let text = try await place.answer(
        form.merging(["q": .string(query), "mode": "meaning"]) { $1 }
    )
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.contains("deploy server"), "\(text)")
}

@Test func speechFoundByMeaningStaysAtItsPlace() async throws {
    let start = "We read the service key: \(made) and then "
    let talk = String(repeating: "the weather was calm and the boats were out all day ", count: 24)
    let place = try await place(speech: start + talk + "before we deploy it", meaning: true)
    defer { place.remove() }
    let query = "where is the anchorage"
    let raw = try #require(try await place.raw(query, mode: .meaning, lines: true).first)
    #expect(!raw.contains("service key"), "\(raw)")
    for form in forms {
        let text = try await place.answer(
            form.merging(["q": .string(query), "mode": "meaning"]) { $1 }
        )
        let first = raw.split(separator: " ").prefix(4).joined(separator: " ")
        #expect(text.contains(first), "\(first) \(text)")
        #expect(!text.contains("service key"), "\(text)")
        #expect(!shows(made, in: text), "\(text)")
    }
}

@Test func aSingleLineHidesItsKey() async throws {
    let long = String(repeating: "calm water near the old harbor ", count: 8)
    let place = try await place([
        "Harbor board\nSERVICE_API_KEY:\n\(made) notes for the deploy server\n\(long)"
    ])
    defer { place.remove() }
    let raw = try await place.raw("deploy", mode: .keyword, lines: true)
    #expect(raw == ["\(made) notes for the deploy server"])

    let text = try await place.answer(["q": "deploy", "mode": "keyword", "limit": .integer(20)])
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.contains("deploy"), "\(text)")
}

@Test func speechHidesAKeyFromAnOlderPage() async throws {
    let place = try await place(
        speech: "Before the break we read the service key: \(made) notes for the deploy server "
            + "and then everybody talked about the weather and the harbor for a long while"
    )
    defer { place.remove() }
    let raw = try await place.raw("deploy", mode: .keyword, lines: true)
    #expect(raw.count == 1 && raw[0].contains(made) && !raw[0].contains("key:"), "\(raw)")

    let text = try await place.answer(["q": "deploy", "mode": "keyword", "limit": .integer(20)])
    #expect(!shows(made, in: text), "\(text)")
    #expect(text.contains("deploy"), "\(text)")
}

@Test func anAddressInAnExcerptHidesItsKey() async throws {
    var cutOff = 0
    for gap in 0...12 {
        let between = (0..<gap).map { "p\($0)" }.joined(separator: "/")
        let after = (0..<14).map { "z\($0)" }.joined(separator: "/")
        let place = try await place(
            ["Nothing but boats here"],
            url: "https://build.test/a/b/c/d/e/f/run?access_token=\(made)&next=\(between)/marina/"
                + after
        )
        defer { place.remove() }
        let raw = try await place.raw("marina", mode: .keyword, lines: true)
        try #require(raw.count == 1)
        if raw[0].contains(made), !raw[0].contains("token") { cutOff += 1 }
        for form in forms {
            let text = try await place.answer(form.merging(["q": "marina"]) { $1 })
            #expect(!shows(made, in: text), "\(gap) \(text)")
            #expect(text.contains("Terminal0"), "\(gap) \(text)")
        }
    }
    #expect(cutOff > 0)
}

@Test func starsInsideAKeyKeepItsEndHidden() async throws {
    let place = try await place([
        "Harbor board\nSERVICE_API_KEY: \(made)**tail9876 deploy\nRollout starts after lunch "
            + "and ends before the evening call with the whole team"
    ])
    defer { place.remove() }
    for form in forms {
        let text = try await place.answer(form.merging(["q": "deploy"]) { $1 })
        #expect(!shows(made, in: text), "\(text)")
        #expect(!text.contains("tail9876"), "\(text)")
        #expect(text.contains(MCPTools.withheldSnippet), "\(text)")
    }
}

@Test func starsAroundANameStillHideItsKey() async throws {
    let place = try await place([
        "Harbor board\n**SERVICE_API_KEY**: \(made)\nnotes for the deploy server"
    ])
    defer { place.remove() }
    for form in forms {
        let text = try await place.answer(form.merging(["q": "deploy"]) { $1 })
        #expect(!shows(made, in: text), "\(text)")
        #expect(text.contains("deploy"), "\(text)")
    }
}

@Test func searchingForTheKeyItselfHidesIt() async throws {
    let place = try await place([page])
    defer { place.remove() }
    for form in forms {
        let text = try await place.answer(form.merging(["q": .string(made)]) { $1 })
        #expect(!shows(made, in: text), "\(text)")
    }
}

@Test func anUnendedPrivateKeyHidesTheRestOfThePage() async throws {
    let place = try await place([
        "Harbor board\n-----BEGIN PRIVATE KEY-----\nboats and ropes\nnotes for the deploy server"
    ])
    defer { place.remove() }
    let text = try await place.answer(["q": "deploy", "limit": .integer(20)])
    #expect(text.contains(MCPTools.withheldSnippet), "\(text)")
    #expect(!text.contains("boats") && !text.contains("deploy"), "\(text)")
    #expect(text.contains("Terminal0"), "\(text)")
}

@Test func aFindBelowAnUnendedPrivateKeyLosesItsExcerpt() async throws {
    let start = String(repeating: "calm water near the old harbor ", count: 8)
    let place = try await place([
        start + "\n-----BEGIN PRIVATE KEY-----\n" + start + "\nnotes for the deploy server"
    ])
    defer { place.remove() }
    for form in forms {
        let text = try await place.answer(form.merging(["q": "deploy"]) { $1 })
        #expect(!text.contains("deploy") && !text.contains("harbor"), "\(text)")
        #expect(text.contains(MCPTools.withheldSnippet), "\(text)")
        #expect(text.contains("Terminal0"), "\(text)")
    }
}

private let passwordPage = """
    Password:
    hunter2-Zebra invoice for the garden club, sent by post on Tuesday afternoon
    token: \(made)
    next words
    other words
    last words
    more words
    api notes
    key notes
    """

@Test func aNewExcerptShowsNothingMore() async throws {
    let place = try await place([passwordPage])
    defer { place.remove() }
    for form in forms {
        let raw = try await place.raw("invoice api key", mode: .keyword, lines: readsCut(form))
        let before = MCPTools.outgoingSnippet(try #require(raw.first))
        let text = try await place.answer(form.merging(["q": "invoice api key"]) { $1 })
        for word in ["hunter2", "Zebra"] where !before.contains(word) {
            #expect(!text.contains(word), "\(word) \(text)")
        }
        #expect(!shows(made, in: text), "\(text)")
    }
}

private let harmless = [
    "Harbor board\nnotes for the deploy server\nRollout starts after lunch and ends before the "
        + "evening call with the whole team",
    "a **bold** word\nnotes for the deploy server with a soft\u{AD}hyphen\nand the end of it all "
        + "comes long after the evening call with the team",
]

private let alreadyMasked = Set(RedactionRule.builtIn.map(\.mask)).sorted().map { mask in
    "SERVICE_API_KEY: \(mask)\npassword: \(mask)\nnotes for the deploy server\n"
        + "Rollout starts after lunch and ends before the evening call with the whole team"
}

@Test func pagesWithNothingToHideKeepTheirExcerpts() async throws {
    #expect(alreadyMasked.count == 7)
    for text in harmless + alreadyMasked {
        #expect(MCPTools.outgoingSnippet(text) == MCPTools.visible(text), "\(text)")
        let mask = text.components(separatedBy: "\n")[0].components(separatedBy: ": ").last ?? ""
        let address = "https://build.test/run?access_token=\(mask)&view=deploy"
        let place = try await place([text], url: text.contains("REDACTED") ? address : nil)
        defer { place.remove() }
        for lines in [true, false] {
            let raw = try await place.raw(
                "deploy server",
                mode: .keyword,
                lines: lines,
                phrase: !lines
            )
            let form: [String: JSONValue] =
                lines ? ["limit": .integer(20)] : ["limit": .integer(20), "phrase": .bool(true)]
            let shown = try await place.answer(form.merging(["q": "deploy server"]) { $1 })
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let reply = try decoder.decode(SearchReply.self, from: Data(shown.utf8))
            #expect(reply.results.map(\.snippet) == raw.map(MCPTools.outgoingSnippet), "\(text)")
        }
    }
}

@Test func theLocalPageStillShowsSavedText() async throws {
    let place = try await place([page])
    defer { place.remove() }
    let raw = try await place.raw("deploy", mode: .keyword, lines: true)
    #expect(
        raw == [
            "\(made) / notes for the deploy server / Rollout starts after lunch and ends "
                + "before the evening call with the whole team"
        ]
    )
}
