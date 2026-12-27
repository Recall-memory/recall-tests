import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private let dayStart = Date(timeIntervalSince1970: 1_741_078_800)

private func at(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    dayStart.addingTimeInterval(Double((hour - 9) * 3_600 + minute * 60 + second))
}

private func estimatedTokens(_ text: String) -> Int {
    let pattern = try? NSRegularExpression(pattern: "[A-Za-z]+|\\d|[^\\sA-Za-z\\d]")
    let range = NSRange(text.startIndex..., in: text)
    let pieces = pattern?.matches(in: text, range: range) ?? []
    let count = pieces.reduce(0) { total, match in
        let piece = (text as NSString).substring(with: match.range)
        let letters = piece.unicodeScalars.allSatisfy { $0.isASCII && $0.properties.isAlphabetic }
        return total + (letters ? (piece.count + 4) / 5 : 1)
    }
    return max(count, Int((Double(text.utf8.count) / 3.5).rounded(.up)))
}

private struct Workday {
    let folder: URL
    let database: RecallDatabase
    let queries: RecallQueries
    let server: MCPServer

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        queries = RecallQueries(
            database: database,
            searcher: ServiceSearch(database: database, engine: nil),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder
        )
        server = MCPServer(queries: queries)
        let windows: [(app: String, bundle: String, title: String, url: String?)] = [
            ("Editor", "example.editor", "board.mjs - atlas-board", nil),
            ("Terminal", "example.terminal", "atlas-board - npm test", nil),
            (
                "Browser", "example.browser", "Atlas sprint board",
                "https://board.example.test/atlas"
            ),
            ("Chat", "example.chat", "Team chat", nil),
        ]
        for minute in 0..<(8 * 60) where !(180..<240).contains(minute) {
            let window = windows[minute % windows.count]
            try insertScreen(
                at: dayStart.addingTimeInterval(Double(minute * 60)),
                window,
                "Sprint notes item \(minute). Review queue \(minute % 7) is steady."
            )
            if minute.isMultiple(of: 5) {
                try insertSpeech(
                    .mic,
                    at: dayStart.addingTimeInterval(Double(minute * 60 + 20)),
                    "Standup note \(minute) about the review queue."
                )
            }
        }
        let atlas = windows[2]
        try insertScreen(at: at(9, 5, 30), windows[1], "warning: retry jumped back to step 2")
        try insertScreen(at: at(10, 12, 5), atlas, "Card Fix login dragged to Done.")
        try insertScreen(at: at(10, 12, 40), atlas, "Card Fix login jumped back to Doing.")
        try insertScreen(
            at: at(10, 14),
            atlas,
            "Release check: drop on Done failed and the item jumped back to the previous column.",
            updatedAt: at(10, 14, 40)
        )
        try insertSpeech(.mic, at: at(10, 13, 20), "When I let go it jumped back again.")
        try insertSpeech(.mic, at: at(10, 13, 50), "When I let go it jumped back again.")
        try insertSpeech(.system, at: at(14, 10), "The card jumped back for me too.")
        try insertScreen(
            at: at(15, 40),
            (
                "Browser", "example.browser", "Beacon sprint board",
                "https://board.example.test/beacon"
            ),
            "Beacon payments ticket jumped back to Ready when released over Review."
        )
    }

    func insertScreen(
        at time: Date,
        _ window: (app: String, bundle: String, title: String, url: String?),
        _ text: String,
        updatedAt: Date? = nil
    ) throws {
        try database.moments.insert(
            Moment(
                timestamp: time,
                appName: window.app,
                bundleID: window.bundle,
                windowTitle: window.title,
                url: window.url,
                text: text,
                source: .accessibility,
                updatedAt: updatedAt
            )
        )
    }

    func insertSpeech(_ stream: AudioStream, at time: Date, _ text: String) throws {
        try database.transcripts.insert(
            TranscriptRecord(
                stream: stream,
                startedAt: time,
                endedAt: time.addingTimeInterval(6),
                speaker: stream == .mic ? "Me" : nil,
                text: text
            )
        )
    }

    func evidence(_ arguments: [String: JSONValue]) async throws -> String {
        var arguments = arguments
        arguments["format"] = "evidence"
        arguments["mode"] = "keyword"
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": "search", "arguments": .object(arguments)]),
        ])
        let reply = await server.handle(try ServerJSON.encoder.encode(request))
        let value = try JSONDecoder().decode(JSONValue.self, from: #require(reply))
        let result = try #require(value.objectValue?["result"]?.objectValue)
        try #require(result["isError"] != .bool(true))
        guard case .array(let blocks) = result["content"] else { throw APIError.badRequest("") }
        return try #require(blocks.first?.objectValue?["text"]?.stringValue)
    }

    func share(_ settings: String) throws {
        try Data(settings.utf8).write(
            to: folder.appendingPathComponent(UserSettings.fileName),
            options: .atomic
        )
    }
}

private func heads(_ text: String) -> [Substring] {
    text.split(separator: "\n").filter { $0.first?.isNumber == true }
}

@Test func evidenceGroupsAWorkdayIntoAtMostThreeDistinctCheapMoments() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let text = try await day.evidence(["q": "jumped back"])
    #expect(text.hasPrefix("Evidence as of "))
    #expect(text.contains(": best 7 results, 5 moments, 3 shown. Ranked by match, not confirmed."))
    #expect(estimatedTokens(text) <= 500)
    #expect(text.contains(MCPSearchEvidence.ambiguous))
    #expect(text.contains(MCPSearchEvidence.caveats))
    let shown = heads(text)
    #expect(shown.count == 3)
    let labels = shown.map { $0.split(separator: " ", maxSplits: 1)[1] }
    #expect(Set(labels).count == labels.count)
    for forbidden in ["frame", "image available", ".mp4", ".heic", "base64", "file"] {
        #expect(!text.lowercased().contains(forbidden))
    }
}

@Test func evidenceCountsOnlyTheResultsItGotAndSaysWhenOneWasAskedFor() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let bestOnly = "Only the best result was asked for."
    let one = try await day.evidence(["q": "jumped back", "limit": .integer(1)])
    #expect(one.contains(": best 1 result, 1 moment. Ranked by match, not confirmed."))
    #expect(one.contains(bestOnly))
    #expect(!one.contains(MCPSearchEvidence.ambiguous))
    let two = try await day.evidence(["q": "jumped back", "limit": .integer(2)])
    #expect(two.contains(": best 2 results, "))
    #expect(!two.contains(bestOnly))
    let all = try await day.evidence(["q": "jumped back"])
    #expect(all.contains(MCPSearchEvidence.ambiguous))
    #expect(!all.contains(bestOnly))
    for text in [one, two, all] {
        #expect(!text.contains(" hit") && estimatedTokens(text) <= 500)
    }
}

@Test func evidenceNarrowsToOneMomentAndItsTimesRoundTrip() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let window: [String: JSONValue] = [
        "q": "jumped back", "app": "Browser",
        "since": "2025-03-04T10:00:00Z", "until": "2025-03-04T10:30:00Z",
    ]
    let text = try await day.evidence(window)
    let expected = """
        1 screen Browser | Atlas sprint board (board.example.test), 2 results
         2025-03-04T10:12:40Z..2025-03-04T10:14:01Z, seen to 10:14:40Z
        """
    #expect(text.contains(expected))
    #expect(text.contains(": best 2 results, 1 moment. Ranked"))
    #expect(!text.contains(MCPSearchEvidence.ambiguous))
    #expect(text.split(separator: "\n").filter { $0.hasPrefix(" \"") }.count == 2)

    let again = try await day.evidence([
        "q": "jumped back", "app": "Browser",
        "since": "2025-03-04T10:12:40Z", "until": "2025-03-04T10:14:01Z",
    ])
    #expect(again.contains(expected))

    let speech = try await day.evidence([
        "q": "jumped back", "kind": "audio",
        "since": "2025-03-04T10:00:00Z", "until": "2025-03-04T10:30:00Z",
    ])
    #expect(
        speech.contains(
            "1 speech mic Me, 2 results\n 2025-03-04T10:13:20Z..2025-03-04T10:13:51Z, heard to 10:13:56Z"
        )
    )
    #expect(speech.components(separatedBy: "When I let go").count == 2)

    let call = try await day.evidence([
        "q": "jumped back", "kind": "audio", "since": "2025-03-04T14:00:00Z",
    ])
    #expect(call.contains("1 speech system audio, 1 result"))
}

@Test func evidenceSeparatesNoMatchFromAGapAndFromAllHistory() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let unmatched = try await day.evidence([
        "q": "zebra", "since": "2025-03-04T09:00:00Z", "until": "2025-03-04T10:00:00Z",
    ])
    #expect(
        unmatched.hasPrefix(
            "No match. Recall has permitted records starting from 2025-03-04T09:00:00Z to 2025-03-04T10:00:00Z,"
        )
    )
    let gap = try await day.evidence([
        "q": "zebra", "since": "2025-03-04T12:05:00Z", "until": "2025-03-04T12:55:00Z",
    ])
    #expect(
        gap
            == "No match. No permitted screen text or speech starts from 2025-03-04T12:05:00Z "
            + "to 2025-03-04T12:55:00Z. Earlier text or speech may run into it, so try an earlier "
            + "since. Otherwise it may have been paused, hidden, deleted or not captured."
    )
    try day.insertScreen(
        at: at(11, 59, 30),
        ("Editor", "example.editor", "lunch notes", nil),
        "Long lived lunch window",
        updatedAt: at(12, 40)
    )
    let lingering = try await day.evidence([
        "q": "zebra", "since": "2025-03-04T12:05:00Z", "until": "2025-03-04T12:55:00Z",
    ])
    #expect(lingering == gap)
    let earlier = try await day.evidence([
        "q": "lunch window", "since": "2025-03-04T11:50:00Z", "until": "2025-03-04T12:55:00Z",
    ])
    #expect(earlier.contains("screen Editor | lunch notes, 1 result"))
    #expect(earlier.contains("seen to 12:40:00Z"))
    let anywhere = try await day.evidence(["q": "zebra"])
    #expect(anywhere.hasPrefix("No match in permitted history."))
    for reply in [unmatched, gap, anywhere] { #expect(estimatedTokens(reply) <= 500) }
}

@Test func evidenceMakesNoRangeClaimUnderNarrowerScopesOrUnboundedRanges() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let morning: [String: JSONValue] = [
        "since": "2025-03-04T09:00:00Z", "until": "2025-03-04T10:00:00Z",
    ]
    let lunch: [String: JSONValue] = [
        "since": "2025-03-04T12:05:00Z", "until": "2025-03-04T12:55:00Z",
    ]
    let scopes: [[String: JSONValue]] = [
        ["app": "Browser"], ["kind": "audio"], ["kind": "screen"], ["speaker": "Me"],
        ["cwd": "/work/atlas-board"],
    ]
    for range in [morning, lunch] {
        for scope in scopes {
            let reply = try await day.evidence(
                range.merging(scope) { $1 }.merging(["q": "zebra"]) { $1 }
            )
            #expect(reply.hasPrefix("No match for these words and filters from "))
            #expect(!reply.contains("permitted records"))
            #expect(!reply.contains("speech starts"))
        }
    }
    for range: [String: JSONValue] in [
        ["until": "2025-03-04T10:00:00Z"],
        ["since": "2025-02-01T00:00:00Z", "until": "2025-03-04T10:00:00Z"],
    ] {
        let reply = try await day.evidence(range.merging(["q": "zebra"]) { $1 })
        #expect(reply.hasPrefix("No match for these words and filters "))
    }
    let ahead = try await day.evidence(["q": "zebra", "since": "2099-01-01T00:00:00Z"])
    #expect(
        ahead
            == "No match. The range from 2099-01-01T00:00:00Z to now starts after "
            + "this call's clock."
    )
    let later = try await day.evidence([
        "q": "zebra", "since": "2099-01-01T00:00:00Z", "until": "2099-01-02T00:00:00Z",
    ])
    #expect(later.hasSuffix("starts after this call's clock."))
    let scopedLater = try await day.evidence([
        "q": "zebra", "app": "Browser", "since": "2099-01-01T00:00:00Z",
        "until": "2099-01-02T00:00:00Z",
    ])
    #expect(scopedLater == later)
    let all = try await day.evidence(morning.merging(["q": "zebra", "kind": "all"]) { $1 })
    #expect(all.hasPrefix("No match. Recall has permitted records"))
}

@Test func evidenceReadsAndPrintsTheExactFractionalRange() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let window = ("Editor", "example.editor", "lunch notes", Optional<String>.none)
    try day.insertScreen(at: at(12, 5).addingTimeInterval(0.2), window, "Before the bound")
    let range: [String: JSONValue] = [
        "q": "zebra", "since": "2025-03-04T12:05:00.500Z", "until": "2025-03-04T12:55:00Z",
    ]
    let before = try await day.evidence(range)
    #expect(
        before.hasPrefix(
            "No match. No permitted screen text or speech starts from "
                + "2025-03-04T12:05:00.500Z to 2025-03-04T12:55:00Z."
        )
    )
    try day.insertScreen(at: at(12, 5).addingTimeInterval(0.7), window, "After the bound")
    let after = try await day.evidence(range)
    #expect(
        after.hasPrefix(
            "No match. Recall has permitted records starting from "
                + "2025-03-04T12:05:00.500Z to 2025-03-04T12:55:00Z, but none matched"
        )
    )
}

@Test func evidencePinsRelativeBoundsToTheMillisecondItPrints() throws {
    let now = Date(timeIntervalSince1970: 1_741_080_332.722_6)
    let parameters = QueryParameters(["q": "zebra", "since": "2h", "until": "1h"], now: now)
    let pinned = try MCPSearchEvidence.pinned(parameters)
    #expect(pinned.values["since"] == "2025-03-04T07:25:32.723Z")
    #expect(pinned.values["until"] == "2025-03-04T08:25:32.723Z")
    #expect(pinned.values["q"] == "zebra")
    let since = try #require(try pinned.time("since"))
    #expect(abs(since.timeIntervalSince(now.addingTimeInterval(-7_200))) < 0.001)
    #expect(try MCPSearchEvidence.pinned(pinned).values == pinned.values)
    let whole = QueryParameters(["since": "2025-03-04T12:05:00Z"], now: now)
    #expect(try MCPSearchEvidence.pinned(whole).values["since"] == "2025-03-04T12:05:00Z")
    let ancient = QueryParameters(["since": "9999999d"], now: now)
    #expect(try MCPSearchEvidence.pinned(ancient).values["since"] == "9999999d")
}

@Test func evidenceFollowsSharingReloadsAndDeletion() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let window: [String: JSONValue] = [
        "q": "jumped back", "since": "2025-03-04T10:00:00Z", "until": "2025-03-04T10:30:00Z",
    ]
    #expect(try await day.evidence(window).contains("Atlas sprint board"))
    try day.share(#"{"claudeHiddenHosts":["board.example.test"]}"#)
    let hidden = try await day.evidence(window)
    #expect(!hidden.contains("Atlas sprint board"))
    #expect(!hidden.contains("to **Doing**") && !hidden.contains("to Doing"))
    try day.share("{}")
    #expect(try await day.evidence(window).contains("Atlas sprint board"))

    try day.insertScreen(
        at: at(12, 30),
        ("Browser", "example.browser", "Atlas roadmap", "https://board.example.test/roadmap"),
        "Quarterly roadmap draft"
    )
    let lunch: [String: JSONValue] = [
        "since": "2025-03-04T12:05:00Z", "until": "2025-03-04T12:55:00Z",
    ]
    let shown = try await day.evidence(lunch.merging(["q": "zebra"]) { $1 })
    #expect(shown.hasPrefix("No match. Recall has permitted records"))
    try day.share(#"{"claudeHiddenHosts":["board.example.test"]}"#)
    for query: JSONValue in ["zebra", "roadmap"] {
        let reply = try await day.evidence(lunch.merging(["q": query]) { $1 })
        #expect(reply.hasPrefix("No match. No permitted screen text or speech starts from"))
        #expect(!reply.contains("roadmap") && !reply.contains("Roadmap"))
    }
    try day.share("{}")

    _ = try day.database.moments.delete(from: at(9, 59), to: at(10, 31))
    _ = try day.database.transcripts.delete(from: at(9, 59), to: at(10, 31))
    let deleted = try await day.evidence(window)
    #expect(deleted.hasPrefix("No match. No permitted screen text or speech starts from"))
}

@Test func evidenceStaysWithinBudgetForLongDigitHeavyHits() {
    let digits = String(repeating: "0123456789", count: 30)
    let hits = (0..<40).map { index in
        SearchResult(
            kind: index.isMultiple(of: 2) ? .screen : .audio,
            startedAt: Date(timeIntervalSince1970: 1_741_078_800 + Double(index) * 90_000),
            endedAt: Date(timeIntervalSince1970: 1_741_078_800 + Double(index) * 90_000 + 86_000),
            snippet: "\"" + digits + "\" \(index)",
            app: "App \(digits)",
            windowTitle: "Title \(index) \(digits)",
            url: "https://\(digits.prefix(50)).example.test/\(index)",
            speaker: "Speaker \(digits)",
            stream: "system"
        )
    }
    let reply = SearchReply(
        mode: .keyword,
        results: hits,
        note: String(repeating: "Note 12. ", count: 40)
    )
    let text = MCPSearchEvidence.text(reply, now: Date(timeIntervalSince1970: 1_940_000_000))
    #expect(estimatedTokens(text) <= 500)
    #expect(estimatedTokens(text) <= MCPSearchEvidence.estimatedTokens(text))
    #expect(heads(text).count >= 1)
    #expect(text.contains("best 40 results, 40 moments, \(heads(text).count) shown. Ranked"))
}

@Test func evidenceRedactsSecretsThatMatchTheQuery() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let token = "ghp_" + String(repeating: "a1B2", count: 9)
    try day.insertScreen(
        at: at(16, 30, 5),
        ("Terminal", "example.terminal", "deploy", nil),
        "deploy notes\npassword: hunter2xyz\ntoken \(token) bearer"
    )
    for query: JSONValue in ["password", "hunter2xyz", "token", "deploy notes"] {
        let reply = try await day.evidence(["q": query])
        #expect(!reply.contains("hunter2xyz"))
        #expect(!reply.contains(token))
        #expect(!reply.contains("**"))
    }
}

@Test func evidenceEstimateNeverUndercountsUnicodeText() {
    let samples = [
        "雪が降る日に**カード**が戻った", "👩‍💻🚀 deploy ✅ done", "e\u{301}te\u{301} cafe\u{301}",
        "٠١٢٣٤٥٦٧٨٩ ۱۲۳", "שלום עולם مرحبا", "Ελληνικά кириллица", "\u{1F1FA}\u{1F1F8} 🏳️‍🌈",
        "x\u{200B}y\u{00A0}z\u{3000}w", String(repeating: "𝔘𝔫𝔦", count: 40),
        "Z" + String(repeating: "\u{301}\u{316}\u{35C}", count: 400),
        String(repeating: "👨‍👩‍👧‍👦", count: 60),
    ]
    let start = Date(timeIntervalSince1970: 1_741_078_800)
    let hits = samples.enumerated().map { index, text in
        SearchResult(
            kind: .screen,
            startedAt: start.addingTimeInterval(Double(index) * 3_600),
            snippet: text + " " + text,
            app: "アプリ \(index)",
            windowTitle: text
        )
    }
    for sample in samples {
        #expect(estimatedTokens(sample) <= MCPSearchEvidence.estimatedTokens(sample))
    }
    let text = MCPSearchEvidence.text(SearchReply(mode: .keyword, results: hits), now: start)
    #expect(estimatedTokens(text) <= MCPSearchEvidence.estimatedTokens(text))
    #expect(estimatedTokens(text) <= 500)
    #expect(heads(text).count == 3)
    let heavy = MCPSearchEvidence.text(
        SearchReply(mode: .keyword, results: hits.reversed()),
        now: start
    )
    #expect(estimatedTokens(heavy) <= MCPSearchEvidence.estimatedTokens(heavy))
    #expect(estimatedTokens(heavy) <= 500)
    #expect(heads(heavy).count >= 1)
}

@Test func evidenceKeepsSourcesApartWhenTheirShownLabelsCoincide() {
    let start = Date(timeIntervalSince1970: 1_741_078_800)
    let shared = String(repeating: "Quarterly planning board ", count: 4)
    let hits = [
        SearchResult(
            kind: .screen,
            startedAt: start,
            snippet: "one",
            app: "Browser",
            windowTitle: shared + "Atlas",
            url: "https://board.example.test/a"
        ),
        SearchResult(
            kind: .screen,
            startedAt: start,
            snippet: "two",
            app: "Browser",
            windowTitle: shared + "Beacon",
            url: "https://board.example.test/b"
        ),
        SearchResult(kind: .audio, startedAt: start, snippet: "three", speaker: "A", stream: "mic"),
        SearchResult(
            kind: .audio,
            startedAt: start,
            snippet: "four",
            speaker: "A",
            stream: "system"
        ),
        SearchResult(
            kind: .screen,
            startedAt: start,
            snippet: "five",
            app: "Browser",
            windowTitle: shared + "Atlas",
            url: "https://other.example.test/a"
        ),
    ]
    let moments = MCPSearchEvidence.moments(hits)
    #expect(moments.count == 5)
    #expect(moments[0].label == moments[1].label)
    #expect(moments.allSatisfy { $0.hits == 1 })

    let chain = [0, 540, 240, 0].map { offset in
        SearchResult(
            kind: .screen,
            startedAt: start.addingTimeInterval(Double(offset)),
            endedAt: start.addingTimeInterval(Double(offset) + 1),
            snippet: "step \(offset)",
            app: "Editor",
            windowTitle: "\u{200B}\u{200B}"
        )
    }
    let merged = MCPSearchEvidence.moments(chain)
    #expect(merged.count == 1)
    #expect(merged.first?.hits == 4)
    #expect(merged.first?.label == "screen Editor")
    #expect(merged.first?.excerpts.first == "step 0")
    #expect(merged.first?.excerpts.count == 2)
    let reply = MCPSearchEvidence.text(SearchReply(mode: .keyword, results: [chain[0]]), now: start)
    #expect(reply.contains("2025-03-04T09:00:00Z..2025-03-04T09:00:01Z\n"))
    #expect(!reply.contains("seen to"))
}

@Test func evidenceKeepsDefaultFormatsAndRejectsDayGroups() async throws {
    let day = try Workday()
    defer { try? FileManager.default.removeItem(at: day.folder) }
    let tools = MCPTools(queries: day.queries, dataFolder: "")
    let grouped = await tools.call(
        "search",
        arguments: ["q": "jumped", "format": "evidence", "group": "day"]
    )
    #expect(grouped.objectValue?["isError"] == .bool(true))
    let wrong = await tools.call("search", arguments: ["q": "jumped", "format": "xml"])
    guard case .array(let blocks) = wrong.objectValue?["content"] else {
        Issue.record("Missing content")
        return
    }
    #expect(
        blocks.first?.objectValue?["text"]
            == .string("format must be json, lines, compact or evidence.")
    )
}
