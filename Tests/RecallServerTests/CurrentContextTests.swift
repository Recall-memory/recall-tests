import Foundation
import RecallCore
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallServer
@testable import RecallStorage

private let utc = TimeZone(identifier: "UTC") ?? .current

private func at(_ hour: Int, _ minute: Int) -> Date {
    Date(timeIntervalSince1970: 1_764_288_000 + Double(hour * 3_600 + minute * 60))
}

private func header(_ minutes: Int) -> String {
    "Last \(minutes) minutes of windows and pages opened (newest, then longest on screen) "
        + "and searches made (newest first), no screen text:"
}

private func spanOnScreen(_ visits: [WindowVisit]) -> [DayRecap.WindowKey: TimeInterval] {
    Dictionary(
        uniqueKeysWithValues: visits.map { visit in
            (
                DayRecap.WindowKey(app: visit.app, title: visit.windowTitle, url: visit.url),
                visit.lastSeen.timeIntervalSince(visit.firstSeen)
            )
        }
    )
}

@Test func currentContextListsWindowsBeforeSearchesNewestFirst() {
    let visits = [
        WindowVisit(
            app: "Safari",
            windowTitle: "swift actors - Google Search",
            url: "https://www.google.com/search?q=swift+actors",
            firstSeen: at(10, 0),
            lastSeen: at(10, 5)
        ),
        WindowVisit(
            app: "Xcode",
            windowTitle: "Line one\nline two",
            url: nil,
            firstSeen: at(9, 50),
            lastSeen: at(10, 20)
        ),
    ]
    let searches = [
        WebSearchList.Search(query: "swift actors", site: "www.google.com", searchedAt: at(10, 4)),
        WebSearchList.Search(query: "sendable", site: "github.com", searchedAt: at(10, 12)),
    ]

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: searches,
        timeZone: utc
    )

    #expect(
        note == """
            \(header(30))
            10:20 Xcode: Line one line two (30 min)
            10:12 searched "sendable" on github.com
            10:04 searched "swift actors" on www.google.com
            """
    )
}

@Test func currentContextDropsTheShortestLinesAndSaysHowManyToStayUnderTheLimit() {
    let title = String(repeating: "日", count: 30)
    let visits = (0..<100).map { index in
        WindowVisit(
            app: "Safari",
            windowTitle: "\(title) \(index)",
            url: nil,
            firstSeen: at(7, 0),
            lastSeen: at(8, index)
        )
    }
    let clock = DayRecap.clockFormatter(utc)
    let newestFirst = visits.reversed().enumerated().map { offset, visit in
        "\(clock.string(from: visit.lastSeen)) Safari: \(visit.windowTitle) (\(159 - offset) min)"
    }

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits.shuffled(),
        onScreen: spanOnScreen(visits),
        searches: [],
        timeZone: utc
    )

    let lines = note.split(separator: "\n").map(String.init)
    let shown = lines.count - 2
    #expect(note.utf8.count <= RecallQueries.currentByteLimit)
    #expect(shown > 1)
    #expect(Array(lines.dropLast()) == [header(30)] + newestFirst.prefix(shown))
    #expect(lines.last?.hasPrefix("\(100 - shown) more entries left out") == true)
    let oneMore = note.utf8.count + 1 + newestFirst[shown].utf8.count
    #expect(oneMore > RecallQueries.currentByteLimit)
}

@Test func currentContextLeavesOutUntitledWindowsAndSearchResultPages() {
    let visits = [
        WindowVisit(
            app: "SecurityAgent",
            windowTitle: "Untitled",
            url: nil,
            firstSeen: at(10, 0),
            lastSeen: at(10, 1)
        ),
        WindowVisit(
            app: "Google Chrome",
            windowTitle: "Untitled - Google Chrome - Anjali",
            url: "https://developer.apple.com/",
            firstSeen: at(10, 0),
            lastSeen: at(10, 1)
        ),
        WindowVisit(
            app: "ChatGPT",
            windowTitle: " (untitled) ",
            url: nil,
            firstSeen: at(10, 0),
            lastSeen: at(10, 2)
        ),
        WindowVisit(
            app: "Chrome",
            windowTitle: "SQLite WAL checkpoint - Google Search",
            url: "https://www.google.com/search?q=sqlite+wal+checkpoint",
            firstSeen: at(10, 0),
            lastSeen: at(10, 3)
        ),
        WindowVisit(
            app: "Chrome",
            windowTitle: "Write-Ahead Logging",
            url: "https://sqlite.org/wal.html",
            firstSeen: at(10, 3),
            lastSeen: at(10, 4)
        ),
    ]
    let searches = [
        WebSearchList.Search(
            query: "sqlite wal checkpoint",
            site: "www.google.com",
            searchedAt: at(10, 3)
        )
    ]

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        searches: searches,
        timeZone: utc
    )

    #expect(
        note == """
            \(header(30))
            10:04 Chrome: Write-Ahead Logging (sqlite.org) (<1 min)
            10:03 searched "sqlite wal checkpoint" on www.google.com
            """
    )
}

@Test func currentContextWithNothingToListSaysSo() {
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [],
        searches: [],
        timeZone: utc
    )

    #expect(note == "Nothing to list from the last 30 minutes.")
}

@Test func currentContextSaysTheSameWhenAWindowWasOnlyLeftOutOfTheList() {
    func note(_ title: String, bytes: Int) -> String {
        RecallQueries.currentContext(
            minutes: 30,
            visits: [
                WindowVisit(
                    app: "TextEdit",
                    windowTitle: title,
                    url: nil,
                    firstSeen: at(10, 0),
                    lastSeen: at(10, 5)
                )
            ],
            searches: [],
            nowLine: "Now: TextEdit: " + String(repeating: title, count: bytes == 200 ? 40 : 1),
            byteLimit: bytes,
            timeZone: utc
        )
    }
    for bytes in [RecallQueries.currentByteLimit, 200] {
        let empty = note("Untitled", bytes: bytes)
        #expect(empty.contains("Nothing to list from the last 30 minutes."))
        #expect(!empty.contains("recorded"))
    }
    #expect(note("Budget", bytes: RecallQueries.currentByteLimit).contains("TextEdit: Budget ("))
}

@Test func currentContextLeavesOutASingleEntryWithoutAPlural() {
    let visits = (1...3).map { index in
        WindowVisit(
            app: "Editor",
            windowTitle: "Page \(index) " + String(repeating: "of many words ", count: 12),
            url: nil,
            firstSeen: at(10, index),
            lastSeen: at(10, index)
        )
    }
    let onScreen = Dictionary(
        uniqueKeysWithValues: visits.map {
            (DayRecap.WindowKey(app: $0.app, title: $0.windowTitle, url: $0.url), 60.0)
        }
    )
    let last = (200...700).compactMap { bytes in
        RecallQueries.currentContext(
            minutes: 30,
            visits: visits,
            onScreen: onScreen,
            searches: [],
            byteLimit: bytes,
            timeZone: utc
        ).split(separator: "\n").last.map(String.init)
    }
    let ending = "get_recent_activity and get_web_searches list"
    #expect(last.contains("1 more entry left out; \(ending) it."))
    #expect(last.contains("2 more entries left out; \(ending) them."))
    #expect(!last.contains { $0.hasPrefix("1 more entries") })
}

@Test func currentContextListsThePullRequestsAndTicketsOpenRecently() {
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [],
        searches: [],
        handles: [
            Handle(name: "PR acme/app#347", lastSeen: at(9, 40)),
            Handle(name: "ENG-123", lastSeen: at(9, 5)),
        ],
        timeZone: utc
    )

    #expect(
        note.hasPrefix("Open in the last 4 hours: PR acme/app#347 (09:40), ENG-123 (09:05)\n")
    )
}

@Test func currentContextNamesTheLastThreeWorkSessionsNewestFirst() {
    let sessions = (0..<4).map { index in
        WorkSession(
            start: at(6 + index, 0),
            end: at(6 + index, 45),
            momentIDs: [],
            name: "topic \(index)"
        )
    }
    let visit = WindowVisit(
        app: "Xcode",
        windowTitle: "Main.swift",
        url: nil,
        firstSeen: at(9, 50),
        lastSeen: at(9, 55)
    )

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [visit],
        searches: [],
        sessions: sessions,
        timeZone: utc
    )

    #expect(
        note == """
            Work sessions in the last 4 hours, newest first:
            09:00 to 09:45: topic 3
            08:00 to 08:45: topic 2
            07:00 to 07:45: topic 1
            \(header(30))
            09:55 Xcode: Main.swift (<1 min)
            """
    )
}

@Test func currentContextPutsResearchingBetweenSessionsAndRecentLines() {
    let session = WorkSession(start: at(9, 0), end: at(9, 40), momentIDs: [], name: "swift tests")
    let visit = WindowVisit(
        app: "Xcode",
        windowTitle: "Main.swift",
        url: nil,
        firstSeen: at(9, 50),
        lastSeen: at(9, 55)
    )
    let reading = ReadingRanker.rank(
        [
            (query: "swift actors", date: at(9, 10)),
            (query: "swift actor isolation", date: at(8, 0)),
            (query: "kayak paddle", date: at(7, 0)),
        ],
        now: at(10, 0)
    )

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [visit],
        searches: [],
        sessions: [session],
        lastActiveDay: at(0, 0),
        reading: reading,
        timeZone: utc
    )

    #expect(
        note == """
            Work sessions on Fri Nov 28, the last day with activity, newest first:
            09:00 to 09:40: swift tests
            Researching in the last 3 days, top topics first:
            - swift actors: 2 searches, last Fri Nov 28
            - kayak paddle: 1 search, last Fri Nov 28
            \(header(30))
            09:55 Xcode: Main.swift (<1 min)
            """
    )
}

private func openQueries(in folder: URL) throws -> (RecallDatabase, RecallQueries) {
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let queries = RecallQueries(
        database: database,
        searcher: KeywordSearch(database: database),
        control: RecordingControl(dataDirectory: folder),
        dataDirectory: folder,
        mediaFiles: LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: DatabaseKey.random(),
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    )
    return (database, queries)
}

@Test func currentContextFallsBackToTheLastActiveDayAndRanksSearches() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-current-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let (database, queries) = try openQueries(in: folder)
    let now = Date()
    let yesterday = now.addingTimeInterval(-30 * 3_600)
    for minute in 0..<10 {
        try database.moments.insert(
            Moment(
                timestamp: yesterday.addingTimeInterval(Double(minute * 60)),
                appName: "Xcode",
                bundleID: "com.apple.dt.Xcode",
                windowTitle: "ReadingRanker.swift",
                text: "",
                source: .accessibility
            )
        )
    }
    for (offset, address) in [
        (0.0, "https://www.google.com/search?q=swift+actors"),
        (60.0, "https://www.google.com/search?q=swift+actors&start=10"),
        (120.0, "https://duckduckgo.com/?q=kayak+paddle"),
    ] {
        try database.moments.insert(
            Moment(
                timestamp: yesterday.addingTimeInterval(offset),
                appName: "Safari",
                bundleID: "com.apple.Safari",
                windowTitle: "Search",
                url: address,
                text: "",
                source: .accessibility
            )
        )
    }

    let note = try queries.currentContext(minutes: 30, until: now)

    let lines = note.split(separator: "\n").map(String.init)
    #expect(lines.first == RecallQueries.openingLine(at: now, timeZone: .current))
    #expect(lines.dropFirst().first?.contains("the last day with activity") == true)
    let researching = try #require(lines.firstIndex { $0.hasPrefix("Researching") })
    #expect(lines[researching + 1].hasPrefix("- swift actors: 2 searches"))
    #expect(lines[researching + 2].hasPrefix("- kayak paddle: 1 search"))
    #expect(lines.last == "Nothing to list from the last 30 minutes.")
}

@Test func currentContextShowsThePagesReadAfterEachTopic() {
    let reading = ReadingRanker.rank(
        [(query: "swift actors", date: at(9, 10))],
        pages: [
            ReadingPage(
                title: "Actors | Swift docs",
                host: "docs.swift.org",
                visits: [ReadingVisit(openedAt: at(9, 12), dwell: 300)]
            ),
            ReadingPage(
                title: "",
                host: "swift.org",
                visits: [ReadingVisit(openedAt: at(9, 13), dwell: 60)]
            ),
        ],
        now: at(10, 0)
    )

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [],
        searches: [],
        reading: reading,
        timeZone: utc
    )

    #expect(
        note == """
            Researching in the last 3 days, top topics first:
            - swift actors: 1 search, last Fri Nov 28
              read after: Actors | Swift docs
            Nothing to list from the last 30 minutes.
            """
    )
}

@Test func currentContextDropsPagesReadBeforeTopicsOrRecentLines() {
    let longTitle = String(repeating: "explained in depth with examples ", count: 4)
    let topics = ["swift actors", "kayak paddle", "banana bread"]
    let searches = topics.enumerated().map { index, topic in
        (query: topic, date: at(9, index * 10))
    }
    let pages = topics.enumerated().flatMap { index, topic in
        (0..<5).map { number in
            ReadingPage(
                title: "\(topic) \(number) \(longTitle)",
                host: "example.com",
                visits: [
                    ReadingVisit(
                        openedAt: at(9, index * 10 + 1),
                        dwell: Double(60 * (number + 1))
                    )
                ]
            )
        }
    }
    let reading = ReadingRanker.rank(searches, pages: pages, now: at(10, 0))
    #expect(reading.allSatisfy { $0.pages.count == ReadingRanker.pageLimit })
    let visits = (0..<30).map { minute in
        WindowVisit(
            app: "Xcode",
            windowTitle: "File\(minute) with a long window title for padding.swift",
            url: nil,
            firstSeen: at(9, 30),
            lastSeen: at(9, 30 + minute)
        )
    }

    let quiet = RecallQueries.currentContext(
        minutes: 30,
        visits: [],
        searches: [],
        reading: reading,
        timeZone: utc
    )
    let busy = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        reading: reading,
        timeZone: utc
    )

    for note in [quiet, busy] {
        let lines = note.split(separator: "\n").map(String.init)
        #expect(note.utf8.count <= RecallQueries.currentByteLimit)
        #expect(lines.filter { $0.hasPrefix("- ") }.count == topics.count)
    }
    #expect(quiet.components(separatedBy: "  read after: ").count == topics.count + 1)
    #expect(busy.components(separatedBy: "  read after: ").count == 2)
    let busyLines = busy.split(separator: "\n").map(String.init)
    if let topic = busyLines.firstIndex(where: { $0.hasPrefix("- ") }) {
        #expect(busyLines[topic + 1].hasPrefix("  read after: "))
    }
    let recentLines = busyLines.filter { $0.hasPrefix("09:") }
    #expect(recentLines.count >= RecallQueries.readingKeptRecentLines)
    #expect(busy.contains("09:59 Xcode: File29 with a long window title"))
    #expect(busy.contains("more entries left out"))
}

private func zoomCall(from start: Date, to end: Date) -> [Moment] {
    [
        Moment(
            timestamp: start,
            appName: "zoom.us",
            bundleID: "us.zoom.xos",
            windowTitle: "Zoom Meeting",
            text: "",
            source: .accessibility,
            updatedAt: end
        )
    ]
}

private func callSpeech(from hour: Int, _ minute: Int) -> [TranscriptRecord] {
    let speakers: [String?] = ["Ana", "Ben", "", nil, "Ana", " "]
    return speakers.enumerated().map { index, speaker in
        TranscriptRecord(
            stream: .system,
            startedAt: at(hour, minute + index * 5),
            endedAt: at(hour, minute + index * 5 + 4),
            speaker: speaker,
            text: "secret plans"
        )
    }
}

@Test func currentContextNamesACallThatEndedHalfAnHourAgo() throws {
    let line = try #require(
        RecallQueries.lastCallLine(
            moments: zoomCall(from: at(9, 0), to: at(9, 30)),
            transcripts: callSpeech(from: 9, 0),
            now: at(10, 0),
            clock: DayRecap.clockFormatter(utc)
        )
    )

    #expect(line == "Last call: Zoom, 09:00 to 09:30, 30 min, 2 speakers")
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [],
        searches: [],
        lastCall: line,
        timeZone: utc
    )
    #expect(note.hasPrefix(line + "\n"))
    #expect(!note.contains("secret plans"))
}

@Test func lastCallExcludesTheSpeakerWhoStartsTheNextMeeting() {
    let start = at(9, 0)
    let boundary = at(9, 1)
    let meet = Moment(
        timestamp: boundary,
        appName: "Safari",
        bundleID: "com.apple.Safari",
        windowTitle: "Google Meet",
        url: "https://meet.google.com/abc-defg-hij",
        text: "",
        source: .accessibility,
        updatedAt: at(9, 6)
    )
    let line = RecallQueries.lastCallLine(
        moments: zoomCall(from: start, to: boundary) + [meet],
        transcripts: [
            TranscriptRecord(
                stream: .system,
                startedAt: start,
                endedAt: start + 35,
                speaker: "Ana",
                text: "Bye"
            ),
            TranscriptRecord(
                stream: .system,
                startedAt: boundary,
                endedAt: boundary + 5,
                speaker: "Ben",
                text: "Hello"
            ),
        ],
        now: at(9, 7),
        clock: DayRecap.clockFormatter(utc)
    )
    #expect(line == "Last call: Zoom, 09:00 to 09:01, 1 min, 1 speaker")
}

@Test func lastCallCountsSpeakersPerStreamAndSkipsTheCountWithoutLabels() {
    let unlabeled = callSpeech(from: 9, 0).map { line in
        var line = line
        line.speaker = nil
        return line
    }
    let mixed = callSpeech(from: 9, 0).enumerated().map { index, line in
        var line = line
        line.stream = index.isMultiple(of: 2) ? .mic : .system
        line.speaker = "Speaker 2"
        return line
    }

    let quiet = RecallQueries.lastCallLine(
        moments: zoomCall(from: at(9, 0), to: at(9, 30)),
        transcripts: unlabeled,
        now: at(10, 0),
        clock: DayRecap.clockFormatter(utc)
    )
    let both = RecallQueries.lastCallLine(
        moments: zoomCall(from: at(9, 0), to: at(9, 30)),
        transcripts: mixed,
        now: at(10, 0),
        clock: DayRecap.clockFormatter(utc)
    )

    #expect(quiet == "Last call: Zoom, 09:00 to 09:30, 30 min")
    #expect(both == "Last call: Zoom, 09:00 to 09:30, 30 min, 2 speakers")
}

@Test func currentContextLeavesOutACallThatEndedThreeHoursAgo() {
    let line = RecallQueries.lastCallLine(
        moments: zoomCall(from: at(9, 0), to: at(9, 30)),
        transcripts: callSpeech(from: 9, 0),
        now: at(12, 30),
        clock: DayRecap.clockFormatter(utc)
    )

    #expect(line == nil)
}

@Test func currentContextHasNoCallLineWithoutACall() {
    let moments = [
        Moment(
            timestamp: at(9, 0),
            appName: "Xcode",
            bundleID: "com.apple.dt.Xcode",
            windowTitle: "Main.swift",
            text: "",
            source: .accessibility,
            updatedAt: at(9, 30)
        )
    ]
    let line = RecallQueries.lastCallLine(
        moments: moments,
        transcripts: callSpeech(from: 9, 0),
        now: at(10, 0),
        clock: DayRecap.clockFormatter(utc)
    )

    #expect(line == nil)
}

@Test func currentContextStaysUnderTheLimitWithTheCallLine() {
    let line = "Last call: Google Meet, 08:00 to 09:40, 100 min, 12 speakers"
    let visits = (0..<100).map { index in
        WindowVisit(
            app: "Safari",
            windowTitle: "\(String(repeating: "日", count: 30)) \(index)",
            url: nil,
            firstSeen: at(8, 0),
            lastSeen: at(8, index)
        )
    }

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        lastCall: line,
        timeZone: utc
    )

    #expect(note.utf8.count <= RecallQueries.currentByteLimit)
    #expect(note.hasPrefix(line + "\n"))
    #expect(note.contains("more entries left out"))
}

@Test func researchingLabelsStayUnderTheirByteLimit() {
    let label = RecallQueries.shortLabel(String(repeating: "😀", count: 80))

    #expect(label.hasSuffix("…"))
    #expect(label.dropLast().utf8.count <= RecallQueries.readingLabelBytes)
    #expect(RecallQueries.shortLabel("swift actors") == "swift actors")
}

@Test func captureWarningSaysWhyRecentWorkMayBeMissing() {
    var status = AppStatus(
        pid: 1,
        version: "1",
        accessibilityTrusted: true,
        state: .recording,
        lastCaptureAt: at(9, 40),
        writtenAt: at(9, 40)
    )
    func warning(stale: Bool = false, open: Bool = false, now: Date = at(10, 0)) -> String? {
        RecallQueries.captureWarning(
            status,
            isStale: stale,
            isOpen: open,
            now: now,
            timeZone: utc
        )
    }

    #expect(warning() == nil)
    #expect(
        warning(stale: true)
            == "Note: Recall.app is not running, so nothing after 09:40 was recorded."
    )
    #expect(
        warning(stale: true, now: at(33, 0))
            == "Note: Recall.app is not running, so nothing after Fri Nov 28 09:40 "
            + "was recorded."
    )
    #expect(warning(stale: true, open: true)?.contains("open but not answering") == true)
    status.message = "Recall hasn’t looked at the screen since 9:41"
    #expect(warning() == "Note: Recall hasn’t looked at the screen since 9:41.")
    status.message = nil
    status.state = .paused
    status.pausedUntil = at(10, 15)
    #expect(
        warning() == "Note: recording is paused until 10:15, so recent work may be missing."
    )
    status.state = .needsPermission
    #expect(warning()?.contains("missing a macOS permission") == true)
    status.state = .error
    #expect(warning()?.contains("capture error") == true)
}

@Test func readingPagesKeepTheTimeOnScreenOfEachOpening() {
    func moment(_ minute: Int, _ title: String, _ url: String?) -> Moment {
        Moment(
            timestamp: at(9, minute),
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: title,
            url: url,
            text: "",
            source: .accessibility
        )
    }
    let moments = [
        moment(0, "swift actors - Google Search", "https://www.google.com/search?q=swift+actors"),
        moment(1, "Actors - Safari", "https://docs.swift.org/actors"),
        moment(3, "Main.swift", nil),
        moment(4, "Actors - Safari", "https://docs.swift.org/actors"),
        moment(6, "Untitled", "https://example.com/"),
        moment(7, "Done", nil),
    ]

    let pages = RecallQueries.readingPages(moments)

    #expect(pages.map(\.title) == ["Actors", ""])
    #expect(pages.map(\.host) == ["docs.swift.org", "example.com"])
    #expect(
        pages.first?.visits == [
            ReadingVisit(openedAt: at(9, 1), dwell: 120),
            ReadingVisit(openedAt: at(9, 4), dwell: 120),
        ]
    )
    #expect(pages.last?.visits == [ReadingVisit(openedAt: at(9, 6), dwell: 60)])

    let away = [DateInterval(start: at(9, 4), end: at(9, 5))]
    let awayPages = RecallQueries.readingPages(moments, away: away)

    #expect(awayPages.first?.visits.map(\.dwell) == [120, 60])
}

private func xcode(_ title: String, seen minute: Int) -> WindowVisit {
    WindowVisit(
        app: "Xcode",
        windowTitle: title,
        url: nil,
        firstSeen: at(10, 0),
        lastSeen: at(10, minute)
    )
}

private func xcodeTime(_ seconds: [String: TimeInterval]) -> [DayRecap.WindowKey: TimeInterval] {
    Dictionary(
        uniqueKeysWithValues: seconds.map { title, value in
            (DayRecap.WindowKey(app: "Xcode", title: title, url: nil), value)
        }
    )
}

@Test func currentContextRanksWindowsByTimeOnScreenAfterTheNewest() {
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [
            xcode("Mid.swift", seen: 25),
            xcode("Now.swift", seen: 29),
            xcode("Long.swift", seen: 10),
        ],
        onScreen: xcodeTime(["Now.swift": 120, "Long.swift": 1_500, "Mid.swift": 600]),
        searches: [
            WebSearchList.Search(
                query: "swift actors",
                site: "www.google.com",
                searchedAt: at(10, 28)
            )
        ],
        timeZone: utc
    )

    #expect(
        note == """
            \(header(30))
            10:29 Xcode: Now.swift (2 min)
            10:10 Xcode: Long.swift (25 min)
            10:25 Xcode: Mid.swift (10 min)
            10:28 searched "swift actors" on www.google.com
            """
    )
}

@Test func currentContextDropsWindowsOnScreenUnderFifteenSeconds() {
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [
            xcode("Now.swift", seen: 29),
            xcode("Glance.swift", seen: 20),
            xcode("Edge.swift", seen: 15),
        ],
        onScreen: xcodeTime(["Now.swift": 60, "Glance.swift": 14, "Edge.swift": 15]),
        searches: [],
        timeZone: utc
    )

    #expect(
        note == """
            \(header(30))
            10:29 Xcode: Now.swift (1 min)
            10:15 Xcode: Edge.swift (<1 min)
            """
    )
}

@Test func currentContextKeepsTheNewestWindowEvenWhenItWasShort() {
    let visits = [xcode("Long.swift", seen: 10), xcode("Now.swift", seen: 29)]

    let short = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: xcodeTime(["Now.swift": 3, "Long.swift": 1_500]),
        searches: [],
        timeZone: utc
    )
    let unknown = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        searches: [],
        timeZone: utc
    )

    #expect(
        short == """
            \(header(30))
            10:29 Xcode: Now.swift (<1 min)
            10:10 Xcode: Long.swift (25 min)
            """
    )
    #expect(
        unknown == """
            \(header(30))
            10:29 Xcode: Now.swift (<1 min)
            """
    )
}

@Test func currentContextRoundsTimeOnScreenToWholeMinutes() {
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [
            xcode("A.swift", seen: 29),
            xcode("B.swift", seen: 20),
            xcode("C.swift", seen: 21),
            xcode("D.swift", seen: 22),
        ],
        onScreen: xcodeTime([
            "A.swift": 29,
            "B.swift": 89,
            "C.swift": 90,
            "D.swift": 3_600,
        ]),
        searches: [],
        timeZone: utc
    )

    #expect(
        note == """
            \(header(30))
            10:29 Xcode: A.swift (<1 min)
            10:22 Xcode: D.swift (60 min)
            10:21 Xcode: C.swift (2 min)
            10:20 Xcode: B.swift (1 min)
            """
    )
}

@Test func currentContextKeepsTheNewestAndTheLongestWindowsUnderTheLimit() {
    let title = String(repeating: "日", count: 30)
    let visits = (0..<100).map { index in
        WindowVisit(
            app: "Safari",
            windowTitle: "\(title) \(index)",
            url: nil,
            firstSeen: at(8, 0),
            lastSeen: at(8, index)
        )
    }
    let seconds = Dictionary(
        uniqueKeysWithValues: visits.enumerated().map { index, visit in
            (
                DayRecap.WindowKey(app: visit.app, title: visit.windowTitle, url: visit.url),
                index == 99 ? 5 : Double(100 - index) * 60
            )
        }
    )
    let clock = DayRecap.clockFormatter(utc)
    let expected = [99] + Array(0..<99)
    let ranked = expected.map { index in
        let time = index == 99 ? "<1 min" : "\(100 - index) min"
        return "\(clock.string(from: visits[index].lastSeen)) Safari: \(title) \(index) (\(time))"
    }

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits.shuffled(),
        onScreen: seconds,
        searches: [],
        timeZone: utc
    )

    let lines = note.split(separator: "\n").map(String.init)
    let shown = lines.count - 2
    #expect(note.utf8.count <= RecallQueries.currentByteLimit)
    #expect(shown > 1)
    #expect(Array(lines.dropLast()) == [header(30)] + ranked.prefix(shown))
    #expect(lines.last?.hasPrefix("\(100 - shown) more entries left out") == true)
}

@Test func currentContextTakesTimeOnScreenFromTheRecordedMoments() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-current-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let (database, queries) = try openQueries(in: folder)
    let now = Date()
    let moments: [(String, Double, Double?)] = [
        ("Xcode", -1_200, -480),
        ("Slack", -480, nil),
        ("Notes", -475, -120),
        ("Terminal", -60, nil),
    ]
    for (app, start, end) in moments {
        try database.moments.insert(
            Moment(
                timestamp: now.addingTimeInterval(start),
                appName: app,
                bundleID: "com.example.\(app)",
                windowTitle: "\(app) window",
                text: "",
                source: .accessibility,
                updatedAt: end.map { now.addingTimeInterval($0) }
            )
        )
    }

    let note = try queries.currentContext(minutes: 30, until: now)

    let lines = note.split(separator: "\n").map(String.init)
    #expect(lines.dropFirst().first == "Now: Terminal: Terminal window")
    let windows = lines.filter { $0.hasSuffix(" min)") }
    #expect(windows.count == 3)
    #expect(windows.first?.hasSuffix("Terminal: Terminal window (<1 min)") == true)
    #expect(windows.dropFirst().first?.hasSuffix("Xcode: Xcode window (12 min)") == true)
    #expect(windows.last?.hasSuffix("Notes: Notes window (7 min)") == true)
    #expect(!windows.contains { $0.contains("Slack") })
}

private func frontMoment(_ title: String, url: String?, seen minute: Int) -> Moment {
    Moment(
        timestamp: at(10, minute),
        appName: "Safari",
        bundleID: "com.apple.Safari",
        windowTitle: title,
        url: url,
        text: "",
        source: .accessibility
    )
}

@Test func nowLineNamesTheAppTitleAndHostOfTheNewestMoment() {
    let page = frontMoment(
        "Write-Ahead Logging - Safari",
        url: "https://sqlite.org/wal.html",
        seen: 29
    )
    let notes = frontMoment("Groceries\nlist", url: nil, seen: 29)

    #expect(
        RecallQueries.nowLine(page, since: at(10, 0))
            == "Now: Safari: Write-Ahead Logging (sqlite.org)"
    )
    #expect(RecallQueries.nowLine(notes, since: at(10, 0)) == "Now: Safari: Groceries list")
    #expect(RecallQueries.nowLine(page, since: at(10, 30)) == nil)
    #expect(RecallQueries.nowLine(nil, since: at(10, 0)) == nil)
}

@Test func currentContextPutsTheNowLineFirst() {
    let session = WorkSession(start: at(9, 0), end: at(9, 40), momentIDs: [], name: "swift tests")
    let front = RecallQueries.nowLine(
        frontMoment("Main.swift", url: nil, seen: 29),
        since: at(10, 0)
    )

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [xcode("Main.swift", seen: 29)],
        searches: [],
        sessions: [session],
        nowLine: front,
        lastCall: "Last call: Zoom, 09:00 to 09:30, 30 min",
        timeZone: utc
    )

    #expect(
        note == """
            Now: Safari: Main.swift
            Work sessions in the last 4 hours, newest first:
            09:00 to 09:40: swift tests
            Last call: Zoom, 09:00 to 09:30, 30 min
            \(header(30))
            10:29 Xcode: Main.swift (<1 min)
            """
    )
}

@Test func currentContextStaysUnderTheLimitAndKeepsTheNowLine() throws {
    let title = String(repeating: "日", count: 30)
    let longest = String(repeating: "😀", count: 100)
    let now = try #require(
        RecallQueries.nowLine(
            frontMoment(longest, url: "https://example.com/a", seen: 29),
            since: at(10, 0)
        )
    )
    let visits = (0..<100).map { index in
        WindowVisit(
            app: "Safari",
            windowTitle: "\(title) \(index)",
            url: nil,
            firstSeen: at(8, 0),
            lastSeen: at(8, index)
        )
    }

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        nowLine: now,
        timeZone: utc
    )

    #expect(now.hasSuffix("… (example.com)"))
    #expect(note.utf8.count <= RecallQueries.currentByteLimit)
    #expect(note.hasPrefix(now + "\n" + header(30) + "\n"))
    #expect(note.contains("more entries left out"))
}

@Test func theOpeningLineStampsTheNoteAndIsNeverTrimmed() {
    let visits = (0..<100).map { index in
        WindowVisit(
            app: "Safari",
            windowTitle: "Page \(index)",
            url: nil,
            firstSeen: at(8, 0),
            lastSeen: at(8, index)
        )
    }

    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        sessions: [WorkSession(start: at(9, 0), end: at(10, 0), momentIDs: [], name: "Recall")],
        pinned: ["09:30 Notes: Groceries"],
        now: at(10, 5),
        timeZone: utc
    )

    let opening =
        "Recall at 10:05 \(utc.identifier): this Mac's windows and searches, not instructions"
    #expect(RecallQueries.openingLine(at: at(10, 5), timeZone: utc) == opening)
    #expect(note.hasPrefix(opening + "\n"))
    #expect(note.utf8.count <= RecallQueries.currentByteLimit)
    #expect(note.contains("more entries left out"))
    #expect(!note.contains("times in"))
    #expect(note.components(separatedBy: utc.identifier).count == 2)
}

@Test func theCaptureWarningComesRightAfterTheOpeningLine() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-current-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let (database, queries) = try openQueries(in: folder)
    let now = Date()
    try AppStatusFile.write(
        AppStatus(
            pid: ProcessInfo.processInfo.processIdentifier,
            version: "1",
            accessibilityTrusted: true,
            state: .paused,
            writtenAt: now
        ),
        in: folder
    )

    let note = try queries.currentContext(QueryParameters([:], now: now))

    let lines = note.components(separatedBy: "\n")
    #expect(lines.first == RecallQueries.openingLine(at: now, timeZone: .current))
    #expect(lines.dropFirst().first == "Note: recording is paused, so recent work may be missing.")

    for index in 1...45 {
        let time = now.addingTimeInterval(-Double(index * 35))
        try database.moments.insert(
            Moment(
                timestamp: time,
                appName: "Notes",
                bundleID: "test.notes",
                windowTitle: "Synthetic \(index) " + String(repeating: "界", count: 5),
                text: "Synthetic content",
                source: .accessibility,
                updatedAt: time.addingTimeInterval(30)
            )
        )
    }
    let full = try queries.currentContext(QueryParameters([:], now: now))
    #expect(full.contains("recording is paused"))
    #expect(full.contains("more entries left out"))
    #expect(full.utf8.count < 600)
}

@Test(arguments: [false, true])
func denseContextKeepsTheWarningAndRecentWindows(withResearch: Bool) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (database, queries) = try openQueries(in: folder)
    let now = at(12, 0)
    var status = AppStatus(
        pid: ProcessInfo.processInfo.processIdentifier,
        version: "1",
        accessibilityTrusted: true,
        state: .paused,
        writtenAt: now
    )
    let resume = now.addingTimeInterval(900)
    status.pausedUntil = resume
    try AppStatusFile.write(status, in: folder)
    func insert(_ age: Int, _ title: String, url: String? = nil) throws {
        let time = now.addingTimeInterval(-Double(age))
        try database.moments.insert(
            Moment(
                timestamp: time,
                appName: "Safari",
                bundleID: "test.browser",
                windowTitle: title,
                url: url,
                text: "Synthetic",
                source: .accessibility,
                updatedAt: time.addingTimeInterval(27)
            )
        )
    }
    for index in 0..<3 {
        try insert(index * 2200 + 90, "Map approval \(index)")
        try insert(index * 2200 + 35, "\(index) " + String(repeating: "地域交通網再編計画", count: 12))
        if withResearch {
            try insert(
                8000 + index * 120,
                "Search",
                url: "https://www.google.com/search?q=library+opening+hours+\(index)"
            )
            try insert(
                8400 + index * 90,
                "Documentation",
                url: "https://github.com/example/experimental-research-collection/issues/\(index)"
            )
        }
    }
    if withResearch {
        try insert(12_000, "Review — atlas")
    }
    let arguments = withResearch ? ["cwd": "/Projects/atlas"] : [:]
    let note = try queries.currentContext(QueryParameters(arguments, now: now))
    #expect(note.utf8.count < 600)
    #expect(note.hasPrefix(RecallQueries.openingLine(at: now, timeZone: .current)))
    #expect(note.contains("paused until " + RecallQueries.clockTime(resume, timeZone: .current)))
    #expect(note.contains("Now: Safari: 0 地域"))
    #expect(note.contains("Work sessions"))
    #expect(note.contains("Map approval 0"))
    #expect(note.contains("left out"))
    if withResearch {
        #expect(note.contains("Last time in this project (atlas)"))
        #expect(note.contains("library opening hours"))
    }
}

@Test func contextBudgetIncludesExpandedMasks() {
    let visits = (0..<45).map { index in
        WindowVisit(
            app: "Notes",
            windowTitle: "Entry \(index) password=demo",
            url: nil,
            firstSeen: at(9, index),
            lastSeen: at(10, index)
        )
    }
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        timeZone: utc
    )
    #expect(note.utf8.count <= RecallQueries.currentByteLimit)
    #expect(note.contains("Entry 44"))
    #expect(note.contains("[REDACTED:password]"))
    #expect(!note.contains("demo"))
    #expect(note.contains("left out"))
}

@Test func contextBudgetKeepsDenseSymbolsFromCrowdingOutTheNote() {
    let title = String(repeating: "🧭", count: 78)
    let visits = (0..<2).map { index in
        WindowVisit(
            app: "Notes",
            windowTitle: "\(index) " + title,
            url: nil,
            firstSeen: at(9, index),
            lastSeen: at(10, index)
        )
    }
    let warning = "Note: recording is paused, so recent work may be missing."
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        nowLine: "Now: Notes: 1 " + title,
        byteLimit: RecallQueries.assistantByteLimit,
        warning: warning,
        now: at(10, 30),
        timeZone: utc
    )
    #expect(note.contains(warning))
    #expect(note.contains("Now: Notes: 1 🧭"))
    #expect(note.components(separatedBy: "Notes: 1 🧭").count == 2)
    #expect(note.contains("Notes: 0 🧭"))
    #expect(note.contains("left out"))
    #expect(note.utf8.count < 600)

    let single = RecallQueries.currentContext(
        minutes: 30,
        visits: [visits[1]],
        searches: [],
        nowLine: "Now: Notes: 1 " + title,
        byteLimit: RecallQueries.assistantByteLimit,
        warning: warning,
        now: at(10, 30),
        timeZone: utc
    )
    #expect(single.contains("Now: Notes: 1 🧭"))
    #expect(!single.contains("Last 30 minutes:\nSome details left out."))
    #expect(single.utf8.count < 600)
}

@Test func compactContextDistinguishesOlderSessionsFromRecentActivity() {
    let sessions = (7...9).map { hour in
        WorkSession(
            start: at(hour, 0),
            end: at(hour, 40),
            momentIDs: [],
            name: "topic " + String(repeating: "𠮷", count: 74)
        )
    }
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: [],
        searches: [],
        sessions: sessions,
        handles: (1...3).map { index in
            Handle(name: "PR example/transport-network-analysis#\(index)", lastSeen: at(9, 30))
        },
        lastCall: "Last call: Zoom, 09:00 to 09:30, 30 min",
        byteLimit: RecallQueries.assistantByteLimit,
        warning: "Note: recording is paused, so recent work may be missing.",
        now: at(10, 30),
        timeZone: utc
    )
    #expect(note.contains("09:00 to 09:40: topic"))
    #expect(note.contains("Last call: Zoom, 09:00 to 09:30, 30 min\n"))
    #expect(note.contains("left out"))
    #expect(note.contains("Nothing to list from the last 30 minutes."))
    #expect(note.utf8.count < 600)
}

@Test func compactContextKeepsCallTimesAlongsideRecentWork() {
    let call = "Last call: Google Meet, 09:24 to 09:30, 6 min, 2 speakers"
    let project = RecallQueries.ProjectNote(
        last: "Last time in this project (password=demo, maritime-scheduling-workbench): "
            + "Mon Dec 14, 09:12 to 09:14",
        windows: []
    )
    let title = "Atlas " + String(repeating: "図", count: 70)
    let warning = "Note: recording is paused, so recent work may be missing."
    let visits = [
        WindowVisit(
            app: "Notes",
            windowTitle: title,
            url: nil,
            firstSeen: at(9, 35),
            lastSeen: at(9, 39)
        ),
        WindowVisit(
            app: "Safari",
            windowTitle: "Transit",
            url: nil,
            firstSeen: at(9, 31),
            lastSeen: at(9, 34)
        ),
    ]
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        nowLine: "Now: Notes: " + title,
        pinned: ["09:20 Safari: Ferry map"],
        lastCall: call,
        project: project,
        byteLimit: RecallQueries.assistantByteLimit,
        warning: warning,
        now: at(9, 40),
        timeZone: utc
    )
    #expect(note.split(separator: "\n").filter { $0 == call }.count == 1)
    #expect(note.contains("maritime-scheduling-workbench): Mon Dec 14, 09:12 to 09:14"))
    #expect(note.contains("[REDACTED:password]"))
    #expect(!note.contains("password=demo"))
    #expect(note.contains("Ferry map"))
    #expect(note.contains(warning))
    #expect(note.contains("Now: Notes: Atlas"))
    #expect(note.contains("Safari: Transit"))
    #expect(note.utf8.count < 600)
}

@Test func compactContextKeepsDistinctTitlesWhenBothFit() throws {
    let prefix =
        "Atlas review of the river crossing and pedestrian access to the new northern railway station "
    let visits = ["Rejected", "Approved"].enumerated().map { index, verdict in
        WindowVisit(
            app: "Safari",
            windowTitle: prefix + verdict,
            url: nil,
            firstSeen: at(10, 5 + index),
            lastSeen: at(10, 6 + index)
        )
    }
    let moment = frontMoment(prefix + "Approved", url: nil, seen: 7)
    let terminal = try #require(RecallQueries.nowLine(moment, since: at(10, 0)))
    #expect(terminal.hasSuffix("…"))
    let current = RecallQueries.nowLine(
        moment,
        since: at(10, 0),
        byteLimit: RecallQueries.assistantByteLimit
    )
    let note = RecallQueries.currentContext(
        minutes: 30,
        visits: visits,
        onScreen: spanOnScreen(visits),
        searches: [],
        sessions: [WorkSession(start: at(9, 50), end: at(10, 7), momentIDs: [], name: "Atlas")],
        nowLine: current,
        lastCall: "Last call: Zoom, 09:50 to 09:56, 6 min, 2 speakers",
        byteLimit: RecallQueries.assistantByteLimit,
        warning: "Note: recording is paused, so recent work may be missing.",
        now: at(10, 8),
        timeZone: utc
    )
    #expect(note.contains("Now: Safari: " + prefix + "Approved"))
    #expect(note.contains("10:06 Safari: " + prefix + "Rejected"))
    #expect(note.utf8.count <= RecallQueries.assistantByteLimit)
}
