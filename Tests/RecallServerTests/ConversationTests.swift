import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private typealias Read = (texts: [String], error: String?)

private func speech(_ start: Double, _ end: Double, _ text: String = "") -> TranscriptRecord {
    TranscriptRecord(
        stream: .mic,
        startedAt: Date(timeIntervalSince1970: start),
        endedAt: Date(timeIntervalSince1970: end),
        speaker: "me",
        text: text.isEmpty ? "at \(start)" : text
    )
}

private func at(_ seconds: Double) -> String {
    Date(timeIntervalSince1970: seconds).ISO8601Format()
}

private func transcript(_ tools: MCPTools, _ args: [String: JSONValue]) async throws -> Read {
    let result = await tools.call("get_transcript", arguments: args)
    guard case .array(let blocks) = result.objectValue?["content"] else {
        throw APIError.badRequest("Missing content")
    }
    let text = try #require(blocks.first?.objectValue?["text"]?.stringValue)
    if result.objectValue?["isError"] == .bool(true) { return ([], text) }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let page = try decoder.decode(RecordPage.self, from: Data(text.utf8))
    return (page.entries.map(\.text), nil)
}

@Test func aSilenceOfFiveMinutesOrMoreStartsANewConversation() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let store = test.database.transcripts
    let until = Date(timeIntervalSince1970: 3_000)
    #expect(try store.speechGroupStart(1, before: until) == nil)

    for record in [
        speech(0, 10),
        speech(310, 320),
        speech(619.9, 630),
        speech(1_000, 2_000),
        speech(1_010, 1_015),
        speech(2_100, 2_110),
        speech(2_410, 2_420),
    ] {
        try store.insert(record)
    }

    let starts = try (1...4).compactMap { try store.speechGroupStart($0, before: until) }
    #expect(starts == [2_410, 1_000, 310, 0].map(Date.init(timeIntervalSince1970:)))
}

@Test func getTranscriptReadsTheLastConversations() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    for record in [
        speech(1_000, 1_005, "first hello"),
        speech(1_100, 1_105, "first bye"),
        speech(1_500, 1_505, "second hello"),
        speech(1_600, 1_605, "second bye"),
    ] {
        try test.database.transcripts.insert(record)
    }
    let tools = MCPTools(queries: test.queries, dataFolder: test.folder.path)
    func read(_ count: Int, until: Double) async throws -> Read {
        try await transcript(
            tools,
            ["conversations": .integer(count), "until": .string(at(until))]
        )
    }

    let last = try await read(1, until: 2_000)
    let two = try await read(2, until: 2_000)
    let all = try await read(9, until: 2_000)
    let earlier = try await read(1, until: 1_400)
    let none = try await read(1, until: 900)

    #expect(last.texts == ["second hello", "second bye"])
    #expect(two.texts == ["first hello", "first bye", "second hello", "second bye"])
    #expect(all.texts == two.texts)
    #expect(earlier.texts == ["first hello", "first bye"])
    #expect(none.texts == [] && none.error == nil)
}

@Test func getTranscriptLastConversationEndsAtNowByDefault() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let tools = MCPTools(queries: test.queries, dataFolder: test.folder.path)

    let last = try await transcript(tools, ["conversations": .integer(1)])

    #expect(last.texts == ["the budget looks fine to me"])
}

@Test func getTranscriptRejectsBadConversations() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let tools = MCPTools(queries: test.queries, dataFolder: test.folder.path)

    let both = try await transcript(tools, ["conversations": .integer(1), "since": "2h"])
    let zero = try await transcript(tools, ["conversations": .integer(0)])

    #expect(both.error == "Use since or conversations, not both.")
    #expect(zero.error == "conversations must be a whole number of 1 or more.")
}

@Test func getTranscriptFindsTheStartOfAConversationLongerThanOneRead() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    try test.database.transcripts.insert(speech(0, 5, "before"))
    for index in 0..<700 {
        let start = 1_000 + Double(index) * 10
        try test.database.transcripts.insert(speech(start, start + 5))
    }
    let tools = MCPTools(queries: test.queries, dataFolder: test.folder.path)

    let last = try await transcript(
        tools,
        ["conversations": .integer(1), "until": .string(at(10_000))]
    )

    #expect(last.texts.first == "at 1000.0")
}

@Test func anOlderSegmentCanBridgeAGapInTheNewestFiveHundredLines() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let store = test.database.transcripts
    try store.insert(speech(0, 5, "earlier group"))
    try store.insert(speech(1_000, 2_000, "long segment"))
    try store.insert(speech(1_010, 1_015, "overlap"))
    for index in 0..<499 {
        let start = 2_100 + Double(index)
        try store.insert(speech(start, start + 1))
    }

    let tools = MCPTools(queries: test.queries, dataFolder: test.folder.path)
    let last = try await transcript(
        tools,
        ["conversations": .integer(1), "until": .string(at(3_000)), "limit": .integer(2)]
    )
    #expect(last.texts == ["long segment", "overlap"])
}

private func oldestFirstGroupStart(
    _ lines: [TranscriptRecord],
    count: Int,
    before until: Date
) -> Date? {
    let speech =
        lines
        .filter { $0.startedAt < until && !$0.text.isEmpty }
        .sorted { ($0.startedAt, $0.endedAt) < ($1.startedAt, $1.endedAt) }
    var latestEnd = -Double.infinity
    var starts: [Date] = []
    for line in speech {
        let gap = line.startedAt.timeIntervalSince1970 - latestEnd
        latestEnd = max(latestEnd, line.endedAt.timeIntervalSince1970)
        if gap >= 300 { starts.append(line.startedAt) }
    }
    return starts.isEmpty ? nil : starts[max(0, starts.count - count)]
}

@Test(arguments: 1...150) func aConversationStartMatchesAnOldestFirstWalk(seed: UInt64) throws {
    var rng = SeededGenerator(seed: seed &* 0x9E37_79B9_7F4A_7C15)
    let steps = [0, 0, 0.5, 5, 60, 299.9, 300, 300.1, 301, 900]
    let lengths = [-900, -300.1, -300, -1, 0, 0.1, 5, 15, 299.9, 300, 600, 2_000]
    var time = Double(Int.random(in: 0...400, using: &rng))
    var lines: [TranscriptRecord] = []
    for _ in 0..<Int.random(in: 0...70, using: &rng) {
        time += steps[Int.random(in: 0..<steps.count, using: &rng)]
        let length = lengths[Int.random(in: 0..<lengths.count, using: &rng)]
        lines.append(
            TranscriptRecord(
                stream: Bool.random(using: &rng) ? .mic : .system,
                startedAt: Date(timeIntervalSince1970: time),
                endedAt: Date(timeIntervalSince1970: time + length),
                text: Int.random(in: 0...4, using: &rng) == 0 ? "" : "words"
            )
        )
    }
    if Int.random(in: 0...9, using: &rng) == 0 {
        lines.append(
            TranscriptRecord(
                stream: .mic,
                startedAt: Date(timeIntervalSince1970: -.infinity),
                endedAt: Date(timeIntervalSince1970: Double(Int.random(in: 0...900, using: &rng))),
                text: "words"
            )
        )
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    try database.inTransaction {
        for line in lines.shuffled(using: &rng) { try database.transcripts.insert(line) }
    }

    var untils = [Date(timeIntervalSince1970: time + 1_000), Date(timeIntervalSince1970: 0)]
    for line in lines.prefix(6) {
        untils.append(line.startedAt)
        untils.append(line.startedAt.addingTimeInterval(0.25))
    }
    for until in untils {
        for count in [1, 2, 3, 5, 100] {
            let found = try database.transcripts.speechGroupStart(count, before: until)
            #expect(found == oldestFirstGroupStart(lines, count: count, before: until))
        }
    }
}
