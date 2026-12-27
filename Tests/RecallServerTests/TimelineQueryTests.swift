import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

private func timelineQueries(in folder: URL, screens: [TimeInterval]) throws -> RecallQueries {
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    for time in screens {
        try database.moments.insert(
            Moment(
                timestamp: Date(timeIntervalSince1970: time),
                appName: "Editor",
                bundleID: "com.example.editor",
                windowTitle: "Notes",
                text: String(repeating: "a", count: 2_500),
                source: .accessibility
            )
        )
    }
    return RecallQueries(
        database: database,
        searcher: ServiceSearch(database: database, engine: nil),
        control: RecordingControl(dataDirectory: folder),
        dataDirectory: folder
    )
}

@Test func timelineKeepsLongScreensTogetherAcrossTheByteAndRowLimits() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let times = [50, 100, 100.25, 100.5, 100.75, 100.875]
    let queries = try timelineQueries(in: folder, screens: times)
    let page = try queries.timeline(
        QueryParameters(["limit": "4"], now: Date(timeIntervalSince1970: 110))
    )

    let shown = page.entries.map { $0.startedAt.timeIntervalSince1970 }
    #expect(shown == [100.875, 100.75, 100.5, 100.25, 100])
    #expect(page.entries.allSatisfy { $0.truncated == true })
    #expect(page.hasMore)
    let next = try #require(page.nextUntil)
    #expect(next == Date(timeIntervalSince1970: 51))

    let older = try queries.timeline(
        QueryParameters(["limit": "4", "until": next.ISO8601Format()])
    )
    #expect(older.entries.map(\.startedAt) == [Date(timeIntervalSince1970: 50)])
    #expect(!older.hasMore)
    #expect(older.nextUntil == nil)
}

@Test func timelineOrdersTiedSpeechAfterTheScreenAndPointsToTheFirstOmittedScreen() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let queries = try timelineQueries(in: folder, screens: [10, 20, 30.5, 40, 50])
    let tie = Date(timeIntervalSince1970: 50)
    try queries.database.transcripts.insert(
        TranscriptRecord(
            stream: .mic,
            startedAt: tie,
            endedAt: tie.addingTimeInterval(1),
            text: "Hi"
        )
    )
    let page = try queries.timeline(QueryParameters([:], now: tie.addingTimeInterval(10)))

    let clipped =
        String(repeating: "a", count: 500) + "\n…\n" + String(repeating: "a", count: 1_497)
    #expect(page.entries.map(\.kind) == [.screen, .audio, .screen])
    #expect(page.entries.map(\.startedAt) == [tie, tie, Date(timeIntervalSince1970: 40)])
    #expect(page.entries.map(\.text) == [clipped, "Hi", clipped])
    #expect(page.hasMore)
    #expect(page.nextUntil == Date(timeIntervalSince1970: 31))
}

@Test(arguments: [0, 0.5], [2, 5_000])
func timelinePagesReachEveryEntryThatStartedBeforeSince(
    fraction: TimeInterval,
    letters: Int
) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let queries = try timelineQueries(in: folder, screens: [1_030])
    let since = Date(timeIntervalSince1970: 1_000 + fraction)
    for (start, name) in [(990.0, "oldest"), (995, "older")] {
        try queries.database.moments.insert(
            Moment(
                timestamp: Date(timeIntervalSince1970: start),
                appName: "Editor",
                bundleID: "com.example.editor",
                windowTitle: name,
                text: String(repeating: "b", count: letters),
                source: .accessibility,
                updatedAt: Date(timeIntervalSince1970: 1_010)
            )
        )
    }
    try queries.database.transcripts.insert(
        TranscriptRecord(
            stream: .mic,
            startedAt: Date(timeIntervalSince1970: 998),
            endedAt: Date(timeIntervalSince1970: 1_003),
            text: "Hi"
        )
    )
    var until = Date(timeIntervalSince1970: 1_100)
    var starts: [TimeInterval] = []
    var pages = 0
    while pages < 5 {
        pages += 1
        let page = try queries.timeline(
            QueryParameters([
                "since": since.ISO8601Format(.init(includingFractionalSeconds: true)),
                "until": until.ISO8601Format(), "limit": "1",
            ])
        )
        starts += page.entries.map(\.startedAt.timeIntervalSince1970)
        guard let next = page.nextUntil else { break }
        until = next
    }
    #expect(starts == [1_030, 998, 995, 990])
    #expect(pages == 2)
}

@Test(arguments: [0, 0.5], [[1_030], [1_040, 1_030]])
func fullTimelinePagesReachEveryEntryThatStartedBeforeSince(
    fraction: TimeInterval,
    screens: [TimeInterval]
) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let queries = try timelineQueries(in: folder, screens: screens)
    let since = Date(timeIntervalSince1970: 1_000 + fraction)
    for start in [990.0, 995, 998] {
        try queries.database.moments.insert(
            Moment(
                timestamp: Date(timeIntervalSince1970: start),
                appName: "Editor",
                bundleID: "com.example.editor",
                windowTitle: "Open since \(Int(start))",
                text: String(repeating: "b", count: 2_000),
                source: .accessibility,
                updatedAt: Date(timeIntervalSince1970: 1_010)
            )
        )
    }
    var until = Date(timeIntervalSince1970: 1_100)
    var starts: [TimeInterval] = []
    var pages = 0
    while pages < 5 {
        pages += 1
        let page = try queries.timeline(
            QueryParameters([
                "since": since.ISO8601Format(.init(includingFractionalSeconds: true)),
                "until": until.ISO8601Format(), "limit": "30",
            ])
        )
        starts += page.entries.map(\.startedAt.timeIntervalSince1970)
        guard let next = page.nextUntil else { break }
        until = next
    }
    #expect(starts == screens + [998, 995, 990])
    #expect(pages == screens.count)
}

@Test func theTimelineToolAsksForTheSameFixedStartOnEveryPage() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let start = Date(timeIntervalSince1970: 100_020)
    let queries = try timelineQueries(in: folder, screens: [100_070])
    try queries.database.moments.insert(
        Moment(
            timestamp: start.addingTimeInterval(-10),
            appName: "Editor",
            bundleID: "com.example.editor",
            windowTitle: "Older",
            text: "older",
            source: .accessibility,
            updatedAt: start.addingTimeInterval(3)
        )
    )
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    let fixed = formatter.string(from: start)
    func page(_ values: [String: String], after seconds: TimeInterval) throws -> TimelinePage {
        try queries.timeline(
            QueryParameters(
                values.merging(["limit": "1"]) { first, _ in first },
                now: start.addingTimeInterval(7_200 + seconds)
            )
        )
    }
    let first = try page(["since": fixed], after: 0)
    #expect(first.entries.map(\.startedAt) == [Date(timeIntervalSince1970: 100_070)])
    let next = try #require(first.nextUntil).ISO8601Format()
    let last = try page(["since": fixed, "until": next], after: 5)
    #expect(last.entries.map(\.startedAt) == [start.addingTimeInterval(-10)])
    #expect(!last.hasMore)
    #expect(throws: APIError.self) { try page(["since": "2h", "until": next], after: 5) }

    let tool = try #require(
        MCPTools.definitions.compactMap(\.objectValue).first { $0["name"] == "get_timeline" }
    )
    let text = try #require(tool["description"]?.stringValue)
    #expect(text.contains("one fixed since from the first call, like 2026-11-28 14:05 "))
    #expect(text.contains("(user's local time). While hasMore, add until=nextUntil. "))
    #expect(text.contains("2h or no since would move. "))
    #expect(text.hasSuffix(MCPTools.savedInPart))
}
