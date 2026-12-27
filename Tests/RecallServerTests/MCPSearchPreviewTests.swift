import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private func searchTools(_ folder: URL) throws -> MCPTools {
    let db = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let queries = RecallQueries(
        database: db,
        searcher: ServiceSearch(database: db, engine: nil),
        control: RecordingControl(dataDirectory: folder),
        dataDirectory: folder
    )
    return MCPTools(queries: queries, dataFolder: folder.path)
}

private func search(_ tools: MCPTools, _ query: String, limit: Int? = nil) async throws
    -> SearchReply
{
    var arguments = ["q": JSONValue.string(query)]
    if let limit { arguments["limit"] = .integer(limit) }
    let result = await tools.call("search", arguments: arguments)
    guard case .array(let blocks) = result.objectValue?["content"] else {
        throw APIError.badRequest("Missing content")
    }
    let text = try #require(blocks.first?.objectValue?["text"]?.stringValue)
    if limit == nil { #expect(text.utf8.count <= 480) }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(SearchReply.self, from: Data(text.utf8))
}

@Test func shortSpeechCanFinishInsideTheHighlightedPreview() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let text = "If the shelves are full, just leave the returns on the blue cart."
    let record = TranscriptRecord(
        stream: .system,
        startedAt: start,
        endedAt: start + 5,
        speaker: "Guest",
        text: text
    )
    try queries.database.transcripts.insert(record)
    let query = "blue cart"
    let parameters = QueryParameters(["q": query])
    let plain = try await queries.search(parameters)
    var expected = try #require(plain.results.first)
    #expect(expected.snippet.hasPrefix("…"))
    #expect(expected.snippet.contains("**blue**"))
    #expect(text.utf8.count <= expected.snippet.utf8.count)
    expected.snippet = text
    #expect(try await search(tools, query).results == [expected])
    #expect(try await search(tools, query, limit: 5).results == [expected])
    let lines = await tools.call(
        "search",
        arguments: ["q": .string(query), "format": .string("lines")]
    )
    guard case .array(let parts) = lines.objectValue?["content"] else {
        Issue.record("Expected a search result")
        return
    }
    #expect(parts.first?.objectValue?["text"]?.stringValue?.contains(text) == true)

    var other = record
    other.startedAt = start + 60
    other.endedAt = start + 65
    other.speaker = "Host"
    other.text = "If the shelves are full, just leave the returns on the blue cart!"
    try queries.database.transcripts.insert(other)
    let multiple = try await queries.search(parameters)
    #expect(multiple.results.count == 2)
    #expect(try await search(tools, query, limit: 5).results == multiple.results)
    var first = try #require(multiple.results.first)
    first.snippet = first.startedAt == start ? text : other.text
    #expect(try await search(tools, query, limit: 1).results == [first])
}

@Test(arguments: [
    "4111111111111111", "hidden\u{200B} text", "[REDACTED:card]",
    "start " + String(repeating: "\"", count: 30) + " end",
])
func speechPreviewKeepsFilteredOrEscapedTailsOutOfTheAnswer(_ tail: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let text = String(repeating: "blue cart ", count: 6) + tail
    if tail.allSatisfy(\.isNumber) {
        #expect(MCPTools.outgoing(text).hasSuffix("[REDACTED:card]"))
    }
    try queries.database.transcripts.insert(
        TranscriptRecord(stream: .mic, startedAt: start, endedAt: start + 5, text: text)
    )
    let query = "blue cart"
    let plain = try await queries.search(QueryParameters(["q": query]))
    let snippet = try #require(plain.results.first?.snippet)
    #expect(snippet.hasSuffix("…"))
    #expect(text.utf8.count <= snippet.utf8.count)
    let shown = try await search(tools, query).results
    if tail.allSatisfy(\.isNumber) {
        #expect(shown.map(\.snippet) == [MCPTools.outgoing(text)])
    } else {
        #expect(shown == plain.results)
    }
}

@Test(arguments: [
    "Take the blue cart outside.",
    "If the shelves are full, just leave the returns on the blue cart…",
    "If the shelves are full, just leave the returns on the **blue cart.",
    "If there is no more space on any of the shelves upstairs, take the returns to the blue cart.",
])
func speechKeepsCompleteAmbiguousOrOverBudgetSnippets(_ text: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    try queries.database.transcripts.insert(
        TranscriptRecord(stream: .mic, startedAt: start, endedAt: start + 5, text: text)
    )
    let query = "blue cart"
    let plain = try await queries.search(QueryParameters(["q": query]))
    #expect(plain.results.count == 1)
    #expect(try await search(tools, query).results == plain.results)
}

@Test func defaultSearchPreviewPreservesRankAndExplicitLimits() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    for index in 0..<24 {
        try queries.database.moments.insert(
            Moment(
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                appName: "Notebook",
                bundleID: "example.notebook",
                windowTitle: "Shared",
                text: "Project item\(index) detail\(index) report\(index)",
                source: .accessibility
            )
        )
    }
    let preview = try await search(tools, "Project")
    let full = try await search(tools, "Project", limit: 20)
    let more = try await search(tools, "Project", limit: 100)
    let ordinary = try await queries.search(QueryParameters(["q": "Project"]), answerLines: true)
    #expect(ordinary == full)
    #expect(full.results.count == 20)
    #expect(more.results.count == 24)
    #expect(full.results == Array(more.results.prefix(20)))
    #expect(preview.mode == full.mode)
    #expect(preview.note?.contains("Keyword search only") == true)
    #expect(preview.note?.contains("limit=20") == true)
    #expect(!preview.results.isEmpty && preview.results.count < 20)
    #expect(preview.results == Array(full.results.prefix(preview.results.count)))
    let omitted = await tools.call("search", arguments: ["q": "Project"])
    let blank = await tools.call("search", arguments: ["q": "Project", "limit": " "])
    #expect(blank == omitted)
    let miss = try await search(tools, "Absent")
    #expect(miss.results.isEmpty && miss.note == full.note)
    let invalid = await tools.call("search", arguments: ["q": "Project", "limit": .integer(0)])
    #expect(invalid.objectValue?["isError"] == .bool(true))
}

@Test func defaultSearchMasksBeforeShorteningEscapedEvidence() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let secret = "sk-" + String(repeating: "X", count: 25)
    let heavy = String(repeating: "\"\\\t雪", count: 44)
    let row = Moment(
        timestamp: Date(timeIntervalSince1970: 1_800_000_000),
        appName: "Notebook",
        bundleID: "example.notebook",
        windowTitle: heavy,
        url: "https://example.test/" + String(repeating: "x", count: 600),
        text: "Evidence \(secret) \(heavy) end",
        source: .accessibility
    )
    try queries.database.moments.insert(row)
    let preview = try await search(tools, "Evidence")
    let full = try await search(tools, "Evidence", limit: 20)
    let first = try #require(preview.results.first)
    let original = try #require(full.results.first)
    #expect(first.startedAt == row.timestamp && first.kind == .screen)
    #expect(first.app == row.appName)
    #expect(first.windowTitle == nil && first.url == nil)
    #expect(first.snippet.hasPrefix("Evidence [REDACTED:api-key] "))
    #expect(first.snippet.hasSuffix("…"))
    #expect(original.snippet == "Evidence [REDACTED:api-key] \(heavy) end")
    #expect(original.snippet.hasPrefix(String(first.snippet.dropLast())))
    #expect(original.windowTitle == heavy && original.url == row.url)
    #expect(preview.note?.contains("limit=20") == true)
}

@Test func defaultWebSearchPreviewKeepsTheNewestTopicsAndExplicitLimits() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    func searches(limit: JSONValue? = nil) async throws -> String {
        let arguments = limit.map { ["limit": $0] } ?? [:]
        let result = await tools.call("get_web_searches", arguments: arguments)
        guard case .array(let blocks) = result.objectValue?["content"] else {
            throw APIError.badRequest("Missing content")
        }
        return try #require(blocks.first?.objectValue?["text"]?.stringValue)
    }

    let now = Date().addingTimeInterval(-60)
    let marker = "sk-" + String(repeating: "X", count: 25)
    let detail = String(repeating: "雪\"\\", count: 120)
    for index in 0..<21 {
        var url = URLComponents(string: "https://www.google.com/search")
        let query = "topic \(index)" + (index == 0 ? "" : " \(marker) " + detail)
        url?.queryItems = [URLQueryItem(name: "q", value: query)]
        try queries.database.moments.insert(
            Moment(
                timestamp: now.addingTimeInterval(Double(index)),
                appName: "Safari",
                bundleID: "com.apple.Safari",
                windowTitle: "Research",
                url: try #require(url?.string),
                text: "Notes",
                source: .accessibility
            )
        )
        if index == 0 {
            let small = try await searches()
            #expect(try await searches(limit: .integer(20)) == small)
            #expect(!small.contains("limit=20"))
        }
    }
    let preview = try await searches()
    let full = try await searches(limit: .integer(20))
    #expect(try await searches(limit: " ") == preview)
    #expect(preview.utf8.count <= 4_000)
    #expect(preview.contains("limit=20"))
    #expect(!full.contains("limit=20"))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let rows = try decoder.decode(WebSearchList.self, from: Data(preview.utf8)).searches
    let originals = try decoder.decode(WebSearchList.self, from: Data(full.utf8)).searches
    try #require(rows.count == 20 && originals.count == 20)
    for (index, row) in rows.enumerated() {
        let original = originals[index]
        #expect(row.site == original.site && row.searchedAt == original.searchedAt)
        let topic = "topic \(20 - index) [REDACTED:api-key] "
        #expect(original.query == topic + detail)
        #expect(row.query.hasPrefix(topic) && row.query.hasSuffix("…"))
        #expect(original.query.hasPrefix(row.query.dropLast()))
    }
}

@Test func defaultSearchKeepsAudioIdentityAndWholeMasks() throws {
    let mask = "[REDACTED:api-key]"
    let start = "2025-01-01T00:00:00Z"
    let end = "2025-01-01T00:00:30Z"
    for padding in 0...mask.count {
        let prefix = "Speech " + String(repeating: "x", count: padding)
        let hit: JSONValue = .object([
            "kind": "audio", "startedAt": .string(start), "endedAt": .string(end),
            "stream": "system", "speaker": .string(String(repeating: "雪", count: 500)),
            "snippet": .string(prefix + String(repeating: mask, count: 30)),
        ])
        let data = try MCPSearchPreview.encode(
            .object(["mode": "keyword", "results": .array([hit])])
        )
        #expect(data.count <= 480)
        let reply = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case .array(let shown) = reply.objectValue?["results"] else {
            throw APIError.badRequest("Missing audio results")
        }
        let first = try #require(shown.first?.objectValue)
        #expect(first["kind"] == "audio" && first["stream"] == "system")
        #expect(first["startedAt"] == .string(start) && first["endedAt"] == .string(end))
        #expect(first["speaker"] == nil)
        let snippet = try #require(first["snippet"]?.stringValue)
        #expect(snippet.contains(mask))
        #expect(snippet.replacingOccurrences(of: mask, with: "") == prefix + "…")
    }
}

@Test func defaultSearchPreservesAdjacentEvidenceOnLongLines() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let earlier = "amber " + String(repeating: "lane ", count: 18) + "harbor"
    let later = "amber harbor " + String(repeating: "details ", count: 50)
    try queries.database.moments.insert(
        Moment(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            appName: "Notes",
            bundleID: "test.notes",
            windowTitle: "Map",
            text: earlier + "\n" + later,
            source: .accessibility
        )
    )
    let matches = try queries.database.moments.search("amber harbor")
    let snippet = try #require(matches.first?.snippet)
    #expect(snippet.replacingOccurrences(of: "**", with: "").contains("amber harbor"))
    let reply = try await search(tools, "amber harbor")
    let hit = try #require(reply.results.first)
    #expect(hit.snippet.replacingOccurrences(of: "**", with: "").contains("amber harbor"))
}

@Test func phraseSearchUsesTheRankedExcerptAndExistingPreviewBudget() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let phrase = "winter trail"
    let marker = "sk-" + String(repeating: "X", count: 25)
    for text in ["trail winter", "winter along the trail\nDetails\nMore\nwinter trail \(marker)"] {
        try queries.database.moments.insert(
            Moment(
                timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                appName: "Notes",
                bundleID: "test.notes",
                windowTitle: "Route",
                text: text,
                source: .accessibility
            )
        )
    }
    let args: [String: JSONValue] = ["q": .string(phrase), "phrase": .bool(true)]
    let reply = await tools.call("search", arguments: args)
    guard case .array(let parts) = reply.objectValue?["content"] else {
        Issue.record("Expected a search result")
        return
    }
    let text = try #require(parts.first?.objectValue?["text"]?.stringValue)
    #expect(text.utf8.count <= 480)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let body = try decoder.decode(SearchReply.self, from: Data(text.utf8))
    #expect(!text.contains("**"))
    #expect(!text.contains(marker))
    #expect(text.contains("[REDACTED:api-key]"))
    #expect(body.mode == .keyword)
    #expect(body.results.count == 1)
    #expect(body.results.first?.snippet.contains(phrase) == true)
    for invalid in [["mode": JSONValue.string("meaning")], ["phrase": .string("yes")]] {
        let rejected = await tools.call(
            "search",
            arguments: args.merging(invalid) { _, new in new }
        )
        #expect(rejected.objectValue?["isError"] == .bool(true))
    }
}

@Test func phraseSearchBoundsLongEvidenceBeforeReturningIt() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tools = try searchTools(folder)
    let queries = try #require(tools.queries)
    let phrase = (1...15).map { String(repeating: "a", count: 30) + String($0) }.joined(
        separator: " "
    )
    let time = Date(timeIntervalSince1970: 1_800_000_000)
    try queries.database.transcripts.insert(
        TranscriptRecord(
            stream: .system,
            startedAt: time,
            endedAt: time.addingTimeInterval(2),
            text: phrase
        )
    )
    let reply = await tools.call(
        "search",
        arguments: ["q": .string(phrase), "phrase": .bool(true)]
    )
    guard case .array(let parts) = reply.objectValue?["content"] else {
        Issue.record("Expected a search result")
        return
    }
    let output = try #require(parts.first?.objectValue?["text"]?.stringValue)
    #expect(output.utf8.count <= 480)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let body = try decoder.decode(SearchReply.self, from: Data(output.utf8))
    #expect(body.results.count == 1)
    #expect(body.results.first?.startedAt == time)
    #expect(body.results.first?.kind == .audio)
    #expect(!output.contains(phrase))
    #expect(body.note?.contains("Preview") == true)
}
