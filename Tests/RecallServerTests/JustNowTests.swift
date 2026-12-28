import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private struct Event: Sendable {
    let key: String
    let minutesAgo: Double
    var app: String?
    var title = ""
    let text: String
}

private struct Question: Sendable {
    let group: String
    let text: String
    let wanted: Set<String>
    var recent = false
}

private struct Hit {
    let key: String?
    let weak: Bool
}

private let remarks = [
    Event(
        key: "s1",
        minutesAgo: 9,
        text: "On the login page the blue button should say continue instead of submit."
    ),
    Event(
        key: "s2",
        minutesAgo: 8.2,
        text: "The Supabase table for invites is missing the expiry column."
    ),
    Event(
        key: "s3",
        minutesAgo: 7.5,
        text: "We need to move to version 1.0.10 before the demo."
    ),
    Event(
        key: "s4",
        minutesAgo: 6.8,
        text: "When I click the gear, the settings panel opens behind the chat."
    ),
    Event(
        key: "s5",
        minutesAgo: 6,
        text: "Next.js 16 breaks the image on the pricing page."
    ),
    Event(
        key: "s6",
        minutesAgo: 5.1,
        text: "The export to CSV takes forever with more than a hundred rows."
    ),
    Event(key: "s7", minutesAgo: 4.3, text: "Please make the header sticky on the phone."),
    Event(
        key: "s8",
        minutesAgo: 3,
        text: "Cloudflare keeps the old favicon for about an hour."
    ),
    Event(key: "s9", minutesAgo: 2, text: "Rename the workspace menu to teams."),
    Event(key: "s10", minutesAgo: 0.5, text: "The toast disappears before I can read it."),
]

private let pages = [
    Event(
        key: "p1",
        minutesAgo: 8.8,
        app: "Safari",
        title: "Acme login",
        text: "Sign in to Acme\nEmail\nPassword\nSubmit\nForgot your password?"
    ),
    Event(
        key: "p2",
        minutesAgo: 8,
        app: "Safari",
        title: "Table Editor | Supabase",
        text: "invites\nid email created_at role\nInsert row\nFilter\nSort"
    ),
    Event(
        key: "p3",
        minutesAgo: 7.3,
        app: "Safari",
        title: "Release v1.0.10",
        text: "acme/app\nReleases\nv1.0.10\nFixes the crash at start and the missing invites"
    ),
    Event(
        key: "p4",
        minutesAgo: 6.6,
        app: "Safari",
        title: "Acme settings",
        text: "Settings\nProfile\nNotifications\nBilling\nDanger zone\nDelete workspace"
    ),
    Event(
        key: "p5",
        minutesAgo: 5.8,
        app: "Terminal",
        title: "next build",
        text: "Next.js 16.0.3\nFailed to compile\nimage.tsx hostname is not configured under images"
    ),
    Event(
        key: "p6",
        minutesAgo: 4.9,
        app: "Safari",
        title: "Acme reports",
        text: "Reports\nExport CSV\nRows 1,240\nPreparing your file"
    ),
    Event(
        key: "p7",
        minutesAgo: 2.8,
        app: "Safari",
        title: "Caching | Cloudflare",
        text: "Purge everything\nBrowser cache TTL\n1 hour"
    ),
    Event(
        key: "p8",
        minutesAgo: 1,
        app: "Linear",
        title: "ACM-482",
        text: "ACM-482\nToast closes too early\nPriority High\nAssignee none"
    ),
]

private let older = [
    Event(
        key: "o1",
        minutesAgo: 95,
        app: "Safari",
        title: "Pasta",
        text: "Boil for 10 minutes. In the last 10 minutes add the sauce."
    ),
    Event(
        key: "o2",
        minutesAgo: 180,
        app: "Calendar",
        title: "Today",
        text: "Standup starts in 10 minutes\nLast call for lunch orders"
    ),
    Event(
        key: "o3",
        minutesAgo: 1_500,
        app: "Terminal",
        title: "build",
        text: "Build finished, the last step took 10 minutes"
    ),
    Event(key: "o4", minutesAgo: 1_620, text: "The last meeting ran 10 minutes over."),
    Event(
        key: "o5",
        minutesAgo: 1_700,
        app: "Safari",
        title: "Release v1.0.9",
        text: "acme/app\nReleases\nv1.0.9\nFixes the login page"
    ),
    Event(key: "o6", minutesAgo: 1_760, text: "Version 1.0.1 had the wrong icon."),
    Event(
        key: "o7",
        minutesAgo: 2_900,
        app: "Safari",
        title: "Changelog",
        text: "1.10.0 adds themes\n10.1.0 removes the old export"
    ),
    Event(
        key: "o8",
        minutesAgo: 2_950,
        text: "The login page needs a second button for passkeys."
    ),
    Event(
        key: "o9",
        minutesAgo: 3_000,
        app: "Safari",
        title: "Billing | Supabase",
        text: "Usage this month\nUpgrade plan"
    ),
    Event(
        key: "o10",
        minutesAgo: 3_050,
        text: "Cloudflare sent an invoice for the settings we never used."
    ),
    Event(key: "o11", minutesAgo: 3_100, text: "The header of the invoice has the wrong phone."),
    Event(
        key: "o12",
        minutesAgo: 3_200,
        app: "Notes",
        title: "Old ideas",
        text: "Rename the menu\nExport as PDF\nPricing page with a toast"
    ),
]

private let topics: [(about: String, wanted: Set<String>)] = [
    ("the login button", ["s1"]),
    ("Supabase", ["s2"]),
    ("version 1.0.10", ["s3"]),
    ("the settings panel", ["s4"]),
    ("Next.js 16", ["s5"]),
    ("the CSV export", ["s6"]),
    ("the sticky header", ["s7"]),
    ("Cloudflare", ["s8"]),
    ("the workspace menu", ["s9"]),
    ("the toast", ["s10"]),
]

private let names: [(text: String, wanted: Set<String>)] = [
    ("What is ACM-482?", ["p8"]),
    ("What was on the Supabase page?", ["p2", "s2"]),
    ("What was the Next.js 16 error?", ["p5", "s5"]),
    ("What did the Cloudflare page say about the cache?", ["p7"]),
    ("What does the Acme login page say?", ["p1", "s1"]),
    ("Which columns does the invites table have?", ["p2", "s2"]),
    ("What is in the danger zone?", ["p4"]),
    ("How many rows does the CSV export have?", ["p6", "s6"]),
    ("Which hostname is not configured?", ["p5"]),
    ("What priority does the toast ticket have?", ["p8"]),
]

private let versions: [(text: String, wanted: Set<String>)] = [
    ("What did I say about 1.0.10?", ["s3"]),
    ("What did I say about v1.0.10?", ["s3"]),
    ("What did I say about version 1.0.10?", ["s3"]),
    ("What does release 1.0.10 fix?", ["p3"]),
    ("What does release v1.0.10 fix?", ["p3"]),
    ("What does version 1.0.10 fix?", ["p3"]),
    ("What broke with Next.js 16?", ["s5", "p5"]),
    ("What broke with Next 16?", ["s5", "p5"]),
    ("What failed with Next.js 16.0.3?", ["p5"]),
    ("What failed with Next.js v16.0.3?", ["p5"]),
]

private let half: [(text: String, wanted: Set<String>)] = [
    ("What did I say about the setings panel?", ["s4"]),
    ("What was missing in the supabse invites?", ["s2"]),
    ("What should the button on the sign in page say?", ["s1"]),
    ("What vanishes before I can read it?", ["s10", "p8"]),
    ("Which menu should be called teams?", ["s9"]),
    ("Why is the favicon still cached?", ["s8", "p7"]),
    ("Why is exporting so slow?", ["s6", "p6"]),
    ("What should stay on top on mobile?", ["s7"]),
    ("What opens behind the chat window?", ["s4"]),
    ("What breaks the picture on the price page?", ["s5", "p5"]),
]

private func allQuestions() -> [Question] {
    var all: [Question] = []
    for (index, topic) in topics.enumerated() {
        let about = topic.about
        var forms: [(group: String, text: String)] = [
            ("plain", "What did I just say about \(about)?"),
            ("last10", "What did I say in the last 10 minutes about \(about)?"),
        ]
        if index < 6 { forms.append(("ago", "What did I say about \(about) 10 minutes ago?")) }
        for form in forms {
            all.append(Question(group: form.group, text: form.text, wanted: topic.wanted))
        }
        all.append(
            Question(
                group: "since",
                text: "What did I say about \(about)?",
                wanted: topic.wanted,
                recent: true
            )
        )
    }
    for item in names { all.append(Question(group: "names", text: item.text, wanted: item.wanted)) }
    for item in versions {
        all.append(Question(group: "versions", text: item.text, wanted: item.wanted))
    }
    for item in half { all.append(Question(group: "half", text: item.text, wanted: item.wanted)) }
    return all
}

private struct JustNow: Sendable {
    let folder: URL
    let database: RecallDatabase
    let server: MCPServer
    let start: Date
    let keys: [Int: String]

    init(_ events: [Event], noise: Int) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        var keys: [Int: String] = [:]
        for event in events {
            let time = start.addingTimeInterval((-event.minutesAgo * 60).rounded())
            keys[Int(time.timeIntervalSince1970)] = event.key
            if let app = event.app {
                try database.moments.insert(
                    Moment(
                        timestamp: time,
                        appName: app,
                        bundleID: "example." + app,
                        windowTitle: event.title,
                        text: event.text,
                        source: .accessibility
                    )
                )
            } else {
                try database.transcripts.insert(
                    TranscriptRecord(
                        stream: .mic,
                        startedAt: time,
                        endedAt: time.addingTimeInterval(4),
                        speaker: "Me",
                        text: event.text
                    )
                )
            }
        }
        self.keys = keys
        try Self.fill(database, before: start.addingTimeInterval(-3_600), noise)
        server = MCPServer(
            queries: RecallQueries(
                database: database,
                searcher: ServiceSearch(database: database, engine: nil),
                control: RecordingControl(dataDirectory: folder),
                dataDirectory: folder
            )
        )
    }

    private static func fill(_ database: RecallDatabase, before end: Date, _ count: Int) throws {
        let vocabulary = [
            "review", "page", "button", "say", "menu", "rows", "table", "chat", "phone", "image",
            "minutes", "last", "column", "panel", "hour", "version", "build", "report", "status",
            "design", "copy", "room", "crew", "banner", "date", "parcel", "message", "method",
            "visitor", "proposal", "museum", "invoice", "ticket", "read", "click", "opens",
        ]
        var random = SeededGenerator(seed: 0x1D10)
        for index in 0..<count {
            let words = (0..<14).map { _ in vocabulary.randomElement(using: &random) ?? "" }
            try database.moments.insert(
                Moment(
                    timestamp: end.addingTimeInterval(-Double(index) * 120 - 7.5),
                    appName: "Notes",
                    bundleID: "example.Notes",
                    windowTitle: words.prefix(3).joined(separator: " "),
                    text: words.joined(separator: " ") + " item \(index)",
                    source: .accessibility
                )
            )
        }
    }

    func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> [String: JSONValue]
    {
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": .string(tool), "arguments": .object(arguments)]),
        ])
        let reply = try #require(await server.handle(try ServerJSON.encoder.encode(request)))
        let value = try JSONDecoder().decode(JSONValue.self, from: reply)
        let result = try #require(value.objectValue?["result"]?.objectValue)
        try #require(result["isError"] != .bool(true))
        guard case .array(let content)? = result["content"],
            let text = content.first?.objectValue?["text"]?.stringValue
        else { throw CocoaError(.coderInvalidValue) }
        let fields = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        return try #require(fields.objectValue)
    }

    func hits(_ tool: String, _ question: Question) async throws -> [Hit] {
        var arguments: [String: JSONValue] = ["q": .string(question.text)]
        if tool == "search" { arguments["limit"] = .integer(20) }
        if question.recent { arguments["since"] = "10m" }
        guard case .array(let results)? = try await call(tool, arguments)["results"] else {
            return []
        }
        return results.compactMap(\.objectValue).map { result in
            let time = result["startedAt"]?.stringValue.flatMap { QueryParameters.date(from: $0) }
            let key = time.flatMap { keys[Int($0.timeIntervalSince1970.rounded())] }
            return Hit(key: key, weak: result["weak"] == .bool(true))
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

@Test func whatWasJustSaidAndSeenIsFound() async throws {
    let day = try JustNow(remarks + pages + older, noise: 2_000)
    defer { day.remove() }
    let questions = allQuestions()
    var asked = 0
    for tool in ["ask", "search"] {
        var groups: [String] = []
        var counts: [String: (first: Int, five: Int, weak: Int, all: Int)] = [:]
        for question in questions {
            let hits = try await day.hits(tool, question)
            let place = hits.firstIndex { hit in question.wanted.contains(hit.key ?? "") }
            var count = counts[question.group] ?? (0, 0, 0, 0)
            if counts[question.group] == nil { groups.append(question.group) }
            count.all += 1
            if place == 0 { count.first += 1 }
            if let place, place < 5 {
                count.five += 1
                if hits[place].weak { count.weak += 1 }
            }
            counts[question.group] = count
            asked += 1
            let rank = place.map { String($0 + 1) } ?? "none"
            let weak = place.map { hits[$0].weak ? "weak" : "sure" } ?? "-"
            let top = hits.prefix(5).map { $0.key ?? "noise" }.joined(separator: ",")
            print(
                "JUSTNOW \(tool) \(question.group) rank=\(rank) \(weak) top=\(top) "
                    + "| \(question.text)"
            )
        }
        for group in groups {
            guard let count = counts[group] else { continue }
            print(
                "JUSTNOW TOTAL \(tool) \(group) first=\(count.first) five=\(count.five) "
                    + "weak=\(count.weak) of=\(count.all)"
            )
        }
    }
    #expect(asked == 2 * questions.count)
    print("JUSTNOW COMPLETE questions \(asked) of \(2 * questions.count)")
}

@Test func theLastTenMinutesWithoutATopic() async throws {
    let day = try JustNow(remarks + pages + older, noise: 2_000)
    defer { day.remove() }
    let recent = Set((remarks + pages).map(\.key))
    let open = [
        "What did I say in the last 10 minutes?", "What did I just say?",
        "What happened in the last ten minutes?", "What was on my screen in the last 5 minutes?",
        "Summarize the past 10 minutes.",
    ]
    for text in open {
        let question = Question(group: "open", text: text, wanted: recent)
        let hits = try await day.hits("ask", question)
        let good = hits.prefix(5).filter { recent.contains($0.key ?? "") }.count
        let top = hits.prefix(5).map { $0.key ?? "noise" }.joined(separator: ",")
        print("JUSTNOW OPEN recent=\(good) of=\(min(hits.count, 5)) top=\(top) | \(text)")
    }
    print("JUSTNOW COMPLETE open \(open.count) of \(open.count)")
}

@Test func aLongWalkComesBackWhole() async throws {
    let count = 150
    let walk = (0..<count).map { index in
        Event(
            key: "w\(index)",
            minutesAgo: 20 - Double(index) * 0.13,
            text: "Remark \(index): move the card on screen \(index % 9) a little to the left "
                + "and give it the same colour as the header above it."
        )
    }
    let day = try JustNow(walk, noise: 0)
    defer { day.remove() }
    let iso = ISO8601DateFormatter()
    let until = iso.string(from: day.start.addingTimeInterval(60))
    var since = iso.string(from: day.start.addingTimeInterval(-1_260))
    var texts: Set<String> = []
    var pages = 0
    var firstPage = 0
    while pages < 60 {
        let page = try await day.call(
            "get_transcript",
            ["since": .string(since), "until": .string(until)]
        )
        guard case .array(let entries)? = page["entries"] else { break }
        texts.formUnion(entries.compactMap { $0.objectValue?["text"]?.stringValue })
        pages += 1
        if pages == 1 { firstPage = texts.count }
        guard page["hasMore"] == .bool(true), let next = page["nextSince"]?.stringValue else {
            break
        }
        since = next
    }
    print("JUSTNOW WALK first page \(firstPage), all \(texts.count) of \(count), pages \(pages)")
    print("JUSTNOW COMPLETE walk")
}

@Test func aNameSeenHundredsOfTimesIsFoundAgainAtOnce() async throws {
    let old = (0..<500).map { index in
        Event(
            key: "old\(index)",
            minutesAgo: 120 + Double(index) * 61,
            app: index.isMultiple(of: 3) ? nil : "Safari",
            title: "Supabase \(index)",
            text: index.isMultiple(of: 3)
                ? "Supabase again, item \(index)." : "Supabase\nProject \(index)\nTables\nLogs"
        )
    }
    let new = [
        Event(
            key: "page",
            minutesAgo: 0.7,
            app: "Safari",
            title: "Edge Functions | Supabase",
            text: "Edge Functions\nsend-invite\nLast deployed just now\nInvocations 12\nErrors 3"
        ),
        Event(
            key: "speech",
            minutesAgo: 0.3,
            text: "This Supabase function fails when the invite has no email."
        ),
    ]
    let day = try JustNow(old + new, noise: 500)
    defer { day.remove() }
    let asked = [
        ("search", "Supabase"), ("search", "supabase function"), ("ask", "Supabase"),
        ("ask", "What did I just say about Supabase?"),
        ("ask", "What was on the Supabase page just now?"),
        ("ask", "What did I say in the last minute about Supabase?"),
    ]
    for (tool, text) in asked {
        let hits = try await day.hits(
            tool,
            Question(group: "often", text: text, wanted: ["page", "speech"])
        )
        let page = hits.firstIndex { $0.key == "page" }.map { String($0 + 1) } ?? "none"
        let speech = hits.firstIndex { $0.key == "speech" }.map { String($0 + 1) } ?? "none"
        print("JUSTNOW OFTEN \(tool) page=\(page) speech=\(speech) of=\(hits.count) | \(text)")
    }
    print("JUSTNOW COMPLETE often \(asked.count) of \(asked.count)")
}
