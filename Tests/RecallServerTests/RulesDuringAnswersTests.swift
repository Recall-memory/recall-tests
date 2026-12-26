import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallServer

enum MidAnswerRule: CaseIterable, Sendable {
    case app, site, time
}

private struct OneKey: KeyStore, Sendable {
    let key = DatabaseKey.random()

    func readKey(named name: KeyName) throws -> Data? { key }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool { false }
}

private struct Rig: Sendable {
    let folder = temporaryFolder()
    let keys = OneKey()
    let database: RecallDatabase
    let queries: RecallQueries
    let now = Date()

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: keys)
        queries = RecallQueries(
            database: database,
            searcher: ServiceSearch(database: database, engine: nil),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder
        )
        try add("Walnut", url: "https://walnut.example/page", text: "notes", before: 1_200)
        try add(
            "Maple search",
            url: "https://www.google.com/search?q=maple+syrup",
            text: "results",
            before: 900
        )
        let row = try add(
            "Maple",
            url: "https://maple.example/page",
            text: "TypeError: maple is not a function",
            before: 600,
            lasting: 30
        )
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: now.addingTimeInterval(-595),
                endedAt: now.addingTimeInterval(-585),
                text: "hello there"
            )
        )
        let segment = try database.video.insertSegment(
            VideoSegment(
                displayID: 1,
                file: "media/video/day/made-up.mov.enc",
                startedAt: now.addingTimeInterval(-1_800),
                endedAt: now,
                bytes: 1_000,
                width: 1_920,
                height: 1_080
            )
        )
        try database.video.insertFrame(
            FrameRecord(
                capturedAt: now.addingTimeInterval(-599),
                displayID: 1,
                videoSegmentID: try #require(segment.id),
                offsetMilliseconds: 1_201_000,
                momentRowID: row
            )
        )
    }

    @discardableResult
    private func add(
        _ title: String,
        url: String,
        text: String,
        before: TimeInterval,
        lasting: TimeInterval = 240
    ) throws -> Int64? {
        let name = String(title.prefix { $0 != " " })
        let start = now.addingTimeInterval(-before)
        let moment = Moment(
            timestamp: start,
            appName: name,
            bundleID: "com.example.\(name)",
            windowTitle: title,
            url: url,
            text: text,
            source: .accessibility,
            updatedAt: start.addingTimeInterval(lasting)
        )
        try database.moments.insert(moment)
        return try database.moments.rowID(for: moment.id)
    }

    func hide(_ rule: MidAnswerRule) throws {
        var settings: [String: Any] = [:]
        switch rule {
        case .app: settings["claudeHiddenBundleIDs"] = ["com.example.Maple"]
        case .site: settings["claudeHiddenHosts"] = ["maple.example", "google.com"]
        case .time:
            let hidden = AppHideInterval(
                bundleID: "com.example.Maple",
                start: now.addingTimeInterval(-1_000),
                end: now
            )
            settings["aiHiddenIntervals"] = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode([hidden])
            )
        }
        try JSONSerialization.data(withJSONObject: settings).write(
            to: folder.appendingPathComponent(UserSettings.fileName),
            options: .atomic
        )
    }

    var day: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now.addingTimeInterval(-600))
    }

    func mcp(_ method: String, _ name: String) async throws -> String {
        let arguments: [String: JSONValue] =
            switch name {
            case "get_digest", "standup": ["date": .string(day)]
            case "ask": ["q": "What is not a function?"]
            default: [:]
            }
        let params: JSONValue =
            method == "resources/read"
            ? .object(["uri": .string(name)])
            : .object(["name": .string(name), "arguments": .object(arguments)])
        let message = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": .string(method), "params": params,
        ])
        let request = try ServerJSON.encoder.encode(message)
        let reply = try #require(await MCPServer(queries: queries).handle(request))
        let text = String(decoding: reply, as: UTF8.self)
        #expect(!text.contains("isError") && !text.contains(#""error""#))
        return text.lowercased()
    }

    func http(_ path: String) throws -> String {
        let shared = try queries.refreshingClaudeFilter()
        let none = QueryParameters([:], now: now)
        func text(_ value: some Encodable) throws -> String {
            String(decoding: try ServerJSON.encoder.encode(value), as: UTF8.self).lowercased()
        }
        switch path {
        case "/v1/timeline": return try text(shared.timeline(none))
        case "/v1/transcript": return try text(shared.transcript(none))
        case "/v1/digest":
            return try text(shared.digest(QueryParameters(["date": day], now: now)))
        case "/v1/apps": return try text(shared.apps(none))
        case "/v1/activity": return try text(shared.recentActivity(none))
        case "/v1/searches": return try text(shared.webSearches(none))
        case "/v1/frames":
            return try shared.frames(none).frames.isEmpty ? "none" : "maple"
        default:
            let at = ISO8601DateFormatter().string(from: now.addingTimeInterval(-500))
            return try text(shared.context(QueryParameters(["at": at], now: now)))
        }
    }

    func hiding<Answer>(
        _ rule: MidAnswerRule,
        during answer: () async throws -> Answer
    ) async throws -> Answer {
        try await RecallQueries.$whileAnswering.withValue({ try hide(rule) }) {
            try await answer()
        }
    }
}

@Test(
    arguments: [
        "tools/call get_timeline", "tools/call get_transcript", "tools/call get_digest",
        "tools/call get_web_searches", "tools/call get_recent_activity",
        "tools/call get_current_context", "tools/call get_recent_errors",
        "tools/call get_open_threads", "tools/call ask", "prompts/get standup", "prompts/get week",
        "prompts/get now", "resources/read recall://context/current",
    ],
    MidAnswerRule.allCases
)
func anAIAppsAnswerFollowsARuleAddedMeanwhile(call: String, rule: MidAnswerRule) async throws {
    let rig = try Rig()
    let parts = call.split(separator: " ").map(String.init)
    #expect(try await rig.mcp(parts[0], parts[1]).contains("maple"))

    let answer = try await rig.hiding(rule) { try await rig.mcp(parts[0], parts[1]) }

    #expect(!answer.contains("maple"))
}

@Test(
    arguments: [
        "/v1/timeline", "/v1/transcript", "/v1/digest", "/v1/apps", "/v1/activity",
        "/v1/searches", "/v1/frames", "/v1/context",
    ],
    MidAnswerRule.allCases
)
func aServerAnswerFollowsARuleAddedMeanwhile(path: String, rule: MidAnswerRule) async throws {
    let rig = try Rig()
    #expect(try rig.http(path).contains("maple"))

    let answer = try await rig.hiding(rule) { try rig.http(path) }

    #expect(!answer.contains("maple"))
}

@Test(arguments: MidAnswerRule.allCases)
func theEmptySearchCheckFollowsARuleAddedMeanwhile(rule: MidAnswerRule) async throws {
    let rig = try Rig()
    func evidence() async throws -> String {
        let since = ISO8601DateFormatter().string(from: rig.now.addingTimeInterval(-700))
        let until = ISO8601DateFormatter().string(from: rig.now.addingTimeInterval(-596))
        let queries = try rig.queries.refreshingClaudeFilter()
        let parameters = QueryParameters(
            ["q": "zebra", "since": since, "until": until],
            now: rig.now
        )
        let reply = try await queries.search(parameters)
        try #require(reply.results.isEmpty)
        return try MCPSearchEvidence.answer(reply, parameters: parameters, queries: queries)
    }
    let whole = try await evidence()

    let answer = try await rig.hiding(rule) { try await evidence() }

    #expect(answer != whole)
    #expect(try await evidence() == answer)
}

private func noteWindowCopy(row: Int64, through: Int64, in folder: URL) throws {
    let rules = WindowCopyRules(
        rules: try WindowCopyRules.fingerprint(ConfigFile.load(dataDirectory: folder)),
        row: row,
        through: through,
        newest: UUID()
    )
    try JSONEncoder().encode(rules).write(to: WindowCopyRules.url(in: folder), options: .atomic)
}

@Test(arguments: [true, false])
func aNewRecallWindowDoesNotCountAsARuleChange(hides: Bool) throws {
    let rig = try Rig()
    if hides {
        try rig.hide(.app)
    } else {
        try Data("{}".utf8)
            .write(to: rig.folder.appendingPathComponent(UserSettings.fileName))
    }
    try noteWindowCopy(row: 5, through: 6, in: rig.folder)
    let queries = try rig.queries.refreshingClaudeFilter()
    try #require(queries.database.sharingRules.windowCopies?.through == 6)
    var built = 0
    try queries.underCurrentRules { _ in
        built += 1
        try noteWindowCopy(row: 5, through: 6 + Int64(built), in: rig.folder)
    }
    #expect(built == 1)
}

@Test func onlyALaterEndOfTheSharedRecallWindowsKeepsAnAnswer() {
    func rules(_ after: Int64, _ through: Int64) -> ShareFilter {
        var filter = ShareFilter(bundleIDs: ["com.example.Maple"])
        filter.windowCopies = WindowCopyRange(after: after, through: through, newest: UUID())
        return filter
    }
    #expect(rules(5, 6).stillHolds(under: rules(5, 9)))
    #expect(!rules(5, 6).stillHolds(under: rules(8, 9)))
    #expect(!rules(5, 6).stillHolds(under: rules(5, 5)))
    #expect(!rules(5, 6).stillHolds(under: ShareFilter(bundleIDs: ["com.example.Maple"])))
    #expect(!rules(5, 6).stillHolds(under: ShareFilter()))
}

@Test func recallWindowsThatMayNoLongerBeSharedCountAsARuleChange() throws {
    let rig = try Rig()
    try rig.hide(.app)
    try noteWindowCopy(row: 5, through: 6, in: rig.folder)
    var built = 0
    let shared = try rig.queries.refreshingClaudeFilter().underCurrentRules {
        built += 1
        let settings =
            #"{"claudeHiddenBundleIDs":["com.example.Maple"],"#
            + #""excludedBundleIDs":["com.example.Willow"]}"#
        try Data(settings.utf8).write(
            to: rig.folder.appendingPathComponent(UserSettings.fileName),
            options: .atomic
        )
        return $0.database.sharingRules.windowCopies != nil
    }
    #expect(built == 2)
    #expect(!shared)
}

@Test(arguments: MidAnswerRule.allCases)
func noAnswerComesWhenTheHistoryIsMovedAndARuleIsAddedMeanwhile(rule: MidAnswerRule) throws {
    let rig = try Rig()
    let aside = rig.folder.appendingPathExtension("aside")
    #expect(throws: HistoryMoved.self) {
        try RecallQueries.$whileAnswering.withValue({
            try rig.hide(rule)
            try FileManager.default.moveItem(at: rig.folder, to: aside)
        }) { try rig.http("/v1/timeline") }
    }
}

@Test func anErrorFollowsARuleAddedMeanwhile() throws {
    let rig = try Rig()
    let answer = try rig.queries.refreshingClaudeFilter().underCurrentRules {
        guard $0.database.sharingRules.isEmpty else { return "hidden" }
        try rig.hide(.app)
        throw APIError.badRequest("Maple")
    }
    #expect(answer == "hidden")
}

@Test func aRuleThatChangesDuringEveryBuildGivesNoAnswer() throws {
    let rig = try Rig()
    var built = 0
    let error = #expect(throws: APIError.self) {
        try rig.queries.refreshingClaudeFilter().underCurrentRules { _ in
            built += 1
            let settings = #"{"claudeHiddenBundleIDs":["com.example.app\#(built)"]}"#
            try Data(settings.utf8).write(
                to: rig.folder.appendingPathComponent(UserSettings.fileName),
                options: .atomic
            )
        }
    }
    #expect(built == 3)
    #expect(error?.message == SharingRulesChanging().description)
}

@Test func anUnreadableRuleFileGivesNoAnswer() async throws {
    let rig = try Rig()
    let error = await #expect(throws: APIError.self) {
        try await RecallQueries.$whileAnswering.withValue({
            try Data("{".utf8).write(to: rig.folder.appendingPathComponent(UserSettings.fileName))
        }) { try rig.http("/v1/timeline") }
    }
    #expect(error?.message == "Cannot read the sharing settings.")
}
