import Foundation
import RecallCore
import RecallKit
import RecallTestSupport
import Testing

@testable import RecallServer
@testable import RecallStorage

private let utc = TimeZone(identifier: "UTC") ?? .current

@Test func recentActivityIsOneShortLinePerWindow() {
    let visits = [
        WindowVisit(
            app: "Google Chrome",
            windowTitle: "Write-Ahead Logging - Google Chrome",
            url: "https://sqlite.org/wal.html",
            firstSeen: Date(timeIntervalSince1970: 1_764_324_000),
            lastSeen: Date(timeIntervalSince1970: 1_764_325_200)
        ),
        WindowVisit(
            app: "Xcode",
            windowTitle: "Main.swift\nsecond line",
            url: nil,
            firstSeen: Date(timeIntervalSince1970: 1_764_320_400),
            lastSeen: Date(timeIntervalSince1970: 1_764_321_000)
        ),
    ]

    let note = RecallQueries.activityNote(visits, timeZone: utc)

    #expect(
        note == """
            Windows, most recent first, first and last seen, times in \(utc.identifier), \
            no screen text:
            11-28 10:00 to 10:20 Google Chrome: Write-Ahead Logging (sqlite.org)
            11-28 09:00 to 09:10 Xcode: Main.swift second line
            """
    )
    #expect(RecallQueries.activityNote([], timeZone: utc).hasPrefix("No windows"))
}

@Test func recentActivityNamesTheLastDayWhenAWindowWasSeenOnSeveral() {
    let start = Date(timeIntervalSince1970: 1_764_324_000)
    func note(lasting seconds: TimeInterval) -> String? {
        let visit = WindowVisit(
            app: "Xcode",
            windowTitle: "Main.swift",
            url: nil,
            firstSeen: start,
            lastSeen: start.addingTimeInterval(seconds)
        )
        return RecallQueries.activityNote([visit], timeZone: utc)
            .split(separator: "\n").last.map(String.init)
    }
    #expect(note(lasting: 49 * 3_600) == "11-28 10:00 to 11-30 11:00 Xcode: Main.swift")
    #expect(note(lasting: 14 * 3_600) == "11-28 10:00 to 11-29 00:00 Xcode: Main.swift")
    #expect(note(lasting: 14 * 3_600 - 60) == "11-28 10:00 to 23:59 Xcode: Main.swift")
}

@Test func recentActivityKeepsTheNewestTemporaryWindowForThreeMinutes() {
    let visits = [
        visit("Loading… - Safari", secondsAgo: 0),
        visit("Sign in", secondsAgo: 10),
        visit("SIGN IN...", secondsAgo: 20),
        visit("loading...", secondsAgo: 180),
        visit("Loading", secondsAgo: 181),
    ]

    let note = RecallQueries.activityNote(visits, timeZone: utc)

    #expect(
        note.split(separator: "\n").dropFirst() == [
            "11-28 10:00 to 10:00 Safari: Loading… (example.org)",
            "11-28 09:59 to 09:59 Safari: Sign in (example.org)",
            "11-28 09:56 to 09:56 Safari: Loading (example.org)",
        ]
    )
}

@Test func recentActivityKeepsTemporaryVisitsThatStartedBeforeTheNoiseWindow() {
    let latest = visit("Sign in", secondsAgo: 0)
    var earlier = visit("SIGN IN...", secondsAgo: 40)
    earlier.firstSeen = at(9, 30)
    let visits = [latest, visit("Sign in…", secondsAgo: 20), earlier]
    let note = RecallQueries.activityNote(visits, timeZone: utc)
    #expect(
        note.split(separator: "\n").dropFirst() == [
            "11-28 10:00 to 10:00 Safari: Sign in (example.org)",
            "11-28 09:30 to 09:59 Safari: SIGN IN... (example.org)",
        ]
    )
}

@Test func messagesPhoneTitlesStayVisibleInActivityAndSearch() {
    let title = "+1 (202) 555-0148"
    let window = WindowVisit(
        app: "Messages",
        windowTitle: title,
        url: nil,
        firstSeen: at(9, 0),
        lastSeen: at(9, 1)
    )
    let note = MCPTools.outgoing(RecallQueries.activityNote([window], timeZone: utc))
    #expect(note.contains(title))
    let hit = SearchResult(
        kind: .screen,
        startedAt: at(9, 0),
        snippet: "Draft",
        app: "Messages",
        windowTitle: title
    )
    let reply = SearchReply(mode: .keyword, results: [hit])
    #expect(MCPSearchLines.text(reply, preview: false, timeZone: utc).contains(title))
}

@Test func recentActivityKeepsDistinctAppsSitesAndSpecificTitles() {
    let visits = [
        visit("Sign in", secondsAgo: 0),
        visit("Sign in", secondsAgo: 1, app: "Chrome"),
        visit("Sign in", secondsAgo: 2, host: "other.example"),
        visit("Sign in to your account", secondsAgo: 3),
        visit("Sign in to your account", secondsAgo: 4),
        visit("Loading data in Swift", secondsAgo: 5),
        visit("Loading data in Swift", secondsAgo: 6),
        visit("Sign in - Safari help", secondsAgo: 7),
    ]

    let note = RecallQueries.activityNote(visits, timeZone: utc)

    #expect(note.split(separator: "\n").count == visits.count + 1)
}

private func visit(
    _ title: String,
    secondsAgo: TimeInterval,
    app: String = "Safari",
    host: String = "example.org"
) -> WindowVisit {
    let seen = Date(timeIntervalSince1970: 1_764_324_000 - secondsAgo)
    return WindowVisit(
        app: app,
        windowTitle: title,
        url: "https://\(host)/\(Int(secondsAgo))",
        firstSeen: seen,
        lastSeen: seen
    )
}

private func at(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    Date(timeIntervalSince1970: 1_764_288_000 + Double(hour * 3_600 + minute * 60 + second))
}

private func workdayQueries() throws -> RecallQueries {
    let folder = temporaryFolder()
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let seen: [(String, String, String?, Date, Date)] = [
        ("Xcode", "Main.swift", nil, at(9, 0), at(9, 5)),
        ("Safari", "Docs", "https://example.org/docs", at(9, 5), at(9, 10)),
        ("Xcode", "Main.swift", nil, at(17, 0), at(17, 3)),
        ("Terminal", "zsh", nil, at(17, 3), at(17, 3, 20)),
    ]
    for (app, title, url, start, end) in seen {
        try database.moments.insert(
            Moment(
                timestamp: start,
                appName: app,
                bundleID: "com.example.\(app)",
                windowTitle: title,
                url: url,
                text: "",
                source: .accessibility,
                updatedAt: end
            )
        )
    }
    try database.moments.recordAway(from: at(9, 10), to: at(17, 0))
    return RecallQueries(
        database: database,
        searcher: ServiceSearch(database: database, engine: nil),
        control: RecordingControl(dataDirectory: folder),
        dataDirectory: folder
    )
}

@Test(arguments: [
    (
        "2025-11-27T18:00:00Z",
        [
            "Windows, most recent first, first and last seen, time on screen, times in",
            "Terminal: zsh (<1 min on screen)",
            "Xcode: Main.swift (8 min on screen)",
            "Safari: Docs (example.org) (5 min on screen)",
        ]
    ),
    (
        "2025-11-27T17:59:00Z",
        [
            "Windows, most recent first, first and last seen, times in",
            "Terminal: zsh",
            "Xcode: Main.swift",
            "Safari: Docs (example.org)",
        ]
    ),
])
func recentActivityShowsMinutesOnScreenForADayOrLess(since: String, expected: [String]) throws {
    let queries = try workdayQueries()
    let parameters = QueryParameters(["since": since, "until": "2025-11-28T18:00:00Z"])

    let note = try queries.recentActivityNote(parameters)

    let lines = note.split(separator: "\n").map(String.init)
    #expect(lines.first?.hasPrefix(expected[0]) == true)
    let windows = lines.dropFirst().map { $0.replacing(/^[-0-9: to]+/, with: "") }
    #expect(windows == Array(expected.dropFirst()))
}

@Test func recentActivityCountsOnlyTimeInsideTheRequestedRange() throws {
    let queries = try workdayQueries()
    let parameters = QueryParameters([
        "since": "2025-11-28T09:01:00Z", "until": "2025-11-28T09:02:00Z",
    ])

    let note = try queries.recentActivityNote(parameters)

    #expect(note.contains("Xcode: Main.swift (1 min on screen)"))
}
