import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private let noon = Date(timeIntervalSince1970: 1_743_854_400)

private func tab(_ dock: String, _ offset: TimeInterval, _ text: String) -> Moment {
    Moment(
        timestamp: noon.addingTimeInterval(offset),
        appName: "Browser",
        bundleID: "example.browser",
        windowTitle: "Dock \(dock)",
        url: "https://dock.example.test/\(dock)",
        text: text,
        source: .accessibility
    )
}

private func search(_ server: MCPServer, _ arguments: [String: JSONValue]) async throws -> String {
    var arguments = arguments
    arguments["mode"] = "keyword"
    arguments["limit"] = .integer(10)
    let call = JSONValue.object([
        "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
        "params": .object(["name": "search", "arguments": .object(arguments)]),
    ])
    let data = await server.handle(try ServerJSON.encoder.encode(call))
    let reply = try JSONDecoder().decode(JSONValue.self, from: #require(data))
    let result = try #require(reply.objectValue?["result"]?.objectValue)
    try #require(result["isError"] != .bool(true))
    guard case .array(let blocks) = result["content"] else { throw APIError.badRequest("") }
    return try #require(blocks.first?.objectValue?["text"]?.stringValue)
}

private func hits(_ server: MCPServer, _ arguments: [String: JSONValue]) async throws
    -> [SearchResult]
{
    let text = try await search(server, arguments)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(SearchReply.self, from: Data(text.utf8)).results
}

private func followUp(
    _ server: MCPServer,
    _ arguments: [String: JSONValue],
    label: String
) async throws -> [String: JSONValue] {
    var evidence = arguments
    evidence["format"] = "evidence"
    let text = try await search(server, evidence)
    #expect(text.contains("1 \(label)"))
    let line = try #require(text.components(separatedBy: "\n").first { $0.hasPrefix(" 2025-") })
    let range = try #require(line.split(separator: ",").first)
    let bounds = range.trimmingCharacters(in: .whitespaces).components(separatedBy: "..")
    try #require(bounds.count == 2)
    var replay = arguments
    replay["since"] = .string(bounds[0])
    replay["until"] = .string(bounds[1])
    return replay
}

@Test func boundedSearchReplaysTheSameTabWithAndWithoutPins() async throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let west = tab("West", 0.125, "cobalt mooring waiting for parts")
    let east = tab("East", 0.25, "cobalt mooring ready")
    let south = tab("South", 0.75, "cobalt mooring closed for maintenance")
    var hidden = tab("North", 0.5, "cobalt mooring restricted")
    hidden.url = "https://private.example.test/North"
    for moment in [west, east, south, hidden] { try database.moments.insert(moment) }

    let queries = RecallQueries(
        database: database,
        searcher: ServiceSearch(database: database, engine: nil),
        control: RecordingControl(dataDirectory: folder),
        dataDirectory: folder
    )
    let server = MCPServer(queries: queries)
    let settings = #"{"claudeHiddenHosts":["private.example.test"]}"#
    try Data(settings.utf8).write(to: folder.appendingPathComponent(UserSettings.fileName))
    let shared = try queries.refreshingClaudeFilter()
    let service = SearchService(database: shared.database, engine: nil)
    let start = noon.addingTimeInterval(60)
    let end = start.addingTimeInterval(4)
    var speech = TranscriptRecord(
        stream: .mic,
        startedAt: start,
        endedAt: end,
        speaker: "Me",
        text: "cobalt morning ready"
    )
    try database.transcripts.insert(speech)
    #expect(try await hits(server, ["q": "morning"]).count == 1)
    #expect(try database.transcripts.delete(from: start, to: end) == 1)
    speech.text = "cobalt mooring ready"
    let corrected = try database.transcripts.insert(speech)

    let phrase: [String: JSONValue] = [
        "q": "cobalt mooring", "phrase": .bool(true), "app": "Browser",
    ]
    var window = phrase
    window["since"] = "2025-04-05T12:00:00.250Z"
    window["until"] = "2025-04-05T12:00:00.750Z"
    var request = SearchRequest(query: "cobalt mooring", mode: .keyword, app: "Browser")
    request.phrase = true
    var bounded = request
    bounded.since = east.timestamp
    bounded.until = south.timestamp
    let ranked = [east, south, west]
    #expect(try database.moments.search("restricted").first?.moment.id == hidden.id)

    for pinned in [false, true] {
        if pinned {
            try database.pins.insert(
                Pin(
                    time: west.timestamp,
                    app: west.appName,
                    title: west.windowTitle,
                    url: west.url,
                    note: "cobalt mooring"
                )
            )
        }
        #expect(try database.pins.newest().count == (pinned ? 1 : 0))
        let items = try await service.search(request).items
        #expect(items.map(\.source) == ranked.map { SearchItem.Source.screen($0) })
        let results = try await hits(server, phrase)
        #expect(results.map(\.url) == ranked.map(\.url))
        #expect(results.map(\.app) == ranked.map(\.appName))
        #expect(results.map(\.windowTitle) == ranked.map(\.windowTitle))

        #expect(try await service.search(bounded).items.map(\.source) == [.screen(east)])
        let replay = try await followUp(server, window, label: "screen Browser | Dock East")
        #expect(replay == window)
        #expect(try await hits(server, replay).map(\.url) == [east.url])

        let audio = SearchRequest(
            query: "ready mooring",
            mode: .keyword,
            kind: .audio,
            since: start,
            until: end
        )
        #expect(try await service.search(audio).items.map(\.source) == [.audio(corrected)])
        var spoken: [String: JSONValue] = [
            "q": "ready mooring", "kind": "audio",
            "since": "2025-04-05T12:01:00Z", "until": "2025-04-05T12:01:04Z",
        ]
        let records = try await hits(server, spoken)
        #expect(records.map(\.startedAt) == [start])
        #expect(records.first?.endedAt == end)
        #expect(records.first?.stream == "mic")
        #expect(records.first?.speaker == "Me")
        spoken["phrase"] = .bool(true)
        #expect(try await hits(server, spoken).isEmpty)
        #expect(try await hits(server, ["q": "morning"]).isEmpty)
    }

    #expect(try database.moments.delete(from: east.timestamp, to: hidden.timestamp) == 1)
    #expect(try await service.search(bounded).items.isEmpty)
    #expect(try await hits(server, window).isEmpty)
    #expect(try await hits(server, phrase).map(\.url) == [south.url, west.url])
}

@Test func boundedSearchReplaysFractionalSpeechByStartTime() async throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let service = ServiceSearch(database: database, engine: nil)
    let server = MCPServer(
        queries: RecallQueries(
            database: database,
            searcher: service,
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder
        )
    )
    func speech(_ start: TimeInterval, _ end: TimeInterval, _ text: String) throws
        -> TranscriptRecord
    {
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: noon.addingTimeInterval(start),
                endedAt: noon.addingTimeInterval(end),
                speaker: "Pilot",
                text: text
            )
        )
    }
    let early = try speech(0.125, 0.25, "buoy check amber")
    let middle = try speech(0.25, 0.75, "buoy check green")
    let late = try speech(0.75, 2, "buoy check blue")
    var request = SearchRequest(
        query: "buoy check",
        mode: .keyword,
        kind: .audio,
        since: middle.startedAt,
        until: late.startedAt
    )
    request.phrase = true
    let cancelled = Task { [request] in
        withUnsafeCurrentTask { $0?.cancel() }
        return try await service.localSearch(request)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let items = try await service.localSearch(request).items
    #expect(items.map(\.source) == [.audio(middle)])
    #expect(items.map(\.time) == [noon.addingTimeInterval(0.25)])

    let start = "2025-04-05T12:00:00Z"
    let lower = "2025-04-05T12:00:00.250Z"
    let upper = "2025-04-05T12:00:00.750Z"
    let end = "2025-04-05T12:00:01Z"
    let cases: [(String?, String?, [TranscriptRecord])] = [
        (lower, upper, [middle]),
        (lower, nil, [middle, late]),
        (nil, upper, [early, middle]),
        (start, end, [early, middle, late]),
    ]
    for (since, until, expected) in cases {
        var arguments: [String: JSONValue] = [
            "q": "buoy check", "kind": "audio", "phrase": .bool(true),
        ]
        arguments["since"] = since.map(JSONValue.string)
        arguments["until"] = until.map(JSONValue.string)
        let replay = try await followUp(
            server,
            arguments,
            label: "speech mic Pilot, \(expected.count) result"
        )
        #expect(replay["since"] == .string(since ?? start))
        #expect(replay["until"] == .string(until ?? end))
        let records = try await hits(server, replay)
        #expect(records.map(\.snippet).sorted() == expected.map(\.text).sorted())
        #expect(records.allSatisfy { $0.stream == "mic" && $0.speaker == "Pilot" })
    }
}
