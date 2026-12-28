import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private enum Kind: Sendable {
    case screen(app: String, title: String)
    case mic
    case call
}

private struct Event: Sendable {
    let key: String
    let time: String
    let kind: Kind
    let text: String
}

private struct Question: Sendable {
    let group: String
    let text: String
    let wanted: Set<String>
    var first: Set<String> = []

    func isRight(_ shown: [String]) -> Bool {
        guard let top = shown.first, first.isEmpty || first.contains(top) else { return false }
        guard group == "everyday" else { return !first.isEmpty }
        let leading = shown.prefix(while: wanted.contains).count
        return leading >= min(3, wanted.count)
            && !shown.dropFirst(leading).contains(where: wanted.contains)
    }

    func isStrict(_ shown: [String]) -> Bool {
        isRight(shown) && shown.allSatisfy(wanted.contains)
    }
}

private let asked = "2026-12-23T22:00:00Z"

private func page(_ key: String, _ time: String, _ title: String, _ text: String) -> Event {
    Event(key: key, time: time, kind: .screen(app: "Safari", title: title), text: text)
}

private func mic(_ key: String, _ time: String, _ text: String) -> Event {
    Event(key: key, time: time, kind: .mic, text: text)
}

private func call(_ key: String, _ time: String, _ text: String) -> Event {
    Event(key: key, time: time, kind: .call, text: text)
}

private let today = [
    page("t1", "2026-12-23T14:20:00Z", "Coffee machine", "How it works\nFill the tank"),
    page("t2", "2026-12-23T15:10:00Z", "Museum map", "Floor plan\nEntrance\nGift shop"),
    mic("t3", "2026-12-23T16:30:00Z", "The museum ticket should cost nine euros."),
    page("t4", "2026-12-23T17:20:00Z", "Ticket printer", "Paper width 80 mm\nTest print done"),
    page("t5", "2026-12-23T19:40:00Z", "Roof offer", "Slate tiles\nDelivery in March"),
    mic("t6", "2026-12-23T20:25:00Z", "Paint the kiosk green before the opening."),
    page("t7", "2026-12-23T20:50:00Z", "Bike repair", "New chain\nBrake pads\nPickup on Friday"),
    page("t8", "2026-12-23T21:10:00Z", "Tide table", "High tide 18:20\nLow tide 00:35"),
    page("t9", "2026-12-23T21:44:00Z", "Ferry times", "Harbor line\nNext ferry 17:05"),
    page("t10", "2026-12-23T21:49:00Z", "Ferry prices", "Adults 4.50\nBikes free"),
    mic("t11", "2026-12-23T21:53:00Z", "The 3pm meeting moves to room four."),
    mic("t12", "2026-12-23T21:57:00Z", "Buy two tickets for the ferry."),
]

private let yesterday = [
    page("y1", "2026-12-22T15:20:00Z", "Morning report", "Morning report\nTwo lamps are broken"),
    mic("y2", "2026-12-22T16:15:00Z", "The rope for the curtain is too short."),
    call("y3", "2026-12-22T16:16:00Z", "We can order a longer rope on Monday."),
    page("y4", "2026-12-22T18:40:00Z", "Garden cafe", "Work with us\nTalk to our baker"),
    page("y5", "2026-12-22T20:20:00Z", "Crew list", "Dana late shift\nSam early shift"),
    call("y6", "2026-12-22T21:10:00Z", "The work plan needs one more night shift."),
    mic("y7", "2026-12-22T21:12:00Z", "Then Sam takes the late shift on Sunday."),
    mic("y9", "2026-12-22T23:20:00Z", "Work starts an hour later in January."),
    call("y10", "2026-12-22T23:40:00Z", "Miller wants the invoice before the holidays."),
    page("y8", "2026-12-23T02:30:00Z", "Roof gardens, a talk", "Talk\nRoof gardens in the city"),
]

private let before = [
    page("m1", "2026-12-21T16:00:00Z", "Lamp shop", "Brass lamp\nIn stock"),
    mic("m2", "2026-12-21T19:30:00Z", "The brass lamp fits the entrance."),
    page("m3", "2026-12-21T17:00:00Z", "Soup recipe", "Leeks\nPotatoes\nCream"),
    page("f1", "2026-12-18T15:30:00Z", "Train times", "Platform 3\nLeaves 9:45"),
    page("f2", "2026-12-18T19:10:00Z", "Paint colors", "Sage\nMoss\nOlive"),
    mic("f3", "2026-12-18T20:20:00Z", "Moss is too dark for the kiosk."),
    page("f4", "2026-12-18T21:40:00Z", "Paint order", "Two cans\nPickup on Saturday"),
]

private let older = [
    page("o1", "2026-12-10T16:00:00Z", "How to work well", "Work in the morning\nWork in peace"),
    mic("o2", "2026-12-10T17:00:00Z", "We should talk about the morning shift."),
    page("o3", "2026-12-09T17:00:00Z", "The last 3 days", "The last 3 days of the exhibition"),
    page("o4", "2026-12-09T18:00:00Z", "Looking for a reading lamp", "Looking good\nReading light"),
    mic("o5", "2026-12-08T18:00:00Z", "The last thing on the list is the museum meeting."),
    page("o6", "2026-12-08T19:00:00Z", "Miller and Sons", "Miller and Sons\nTalk to Miller"),
]

private let closedRecords: [Event] = []

private let all = today + yesterday + before + older + closedRecords

private func keys(_ events: [Event], _ from: String = "", _ until: String = "~") -> Set<String> {
    Set(events.filter { $0.time >= from && $0.time < until }.map(\.key))
}

private func isSpeech(_ event: Event) -> Bool {
    if case .screen = event.kind { return false }
    return true
}

private let closedQuestions: [Question] = []

private struct Everyday: Sendable {
    let folder: URL
    let database: RecallDatabase
    let server: MCPServer
    let clock: AskTool.Clock

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        let now = try #require(QueryParameters.date(from: asked))
        clock = AskTool.Clock(now: now, zone: try #require(TimeZone(identifier: "America/Chicago")))
        server = MCPServer(
            queries: RecallQueries(
                database: database,
                searcher: ServiceSearch(database: database, engine: nil),
                control: RecordingControl(dataDirectory: folder),
                dataDirectory: folder
            )
        )
        for event in all { try insert(event) }
        try fill(before: try #require(QueryParameters.date(from: "2026-12-17T06:00:00Z")))
    }

    private func insert(_ event: Event) throws {
        let time = try #require(QueryParameters.date(from: event.time))
        switch event.kind {
        case .screen(let app, let title):
            try database.moments.insert(
                Moment(
                    timestamp: time,
                    appName: app,
                    bundleID: "example." + app,
                    windowTitle: title,
                    text: event.text,
                    source: .accessibility
                )
            )
        case .mic, .call:
            let own = if case .mic = event.kind { true } else { false }
            try database.transcripts.insert(
                TranscriptRecord(
                    stream: own ? .mic : .system,
                    startedAt: time,
                    endedAt: time.addingTimeInterval(4),
                    speaker: own ? "Me" : "Speaker 2",
                    text: event.text
                )
            )
        }
    }

    private func fill(before end: Date) throws {
        let vocabulary = [
            "work", "worked", "talk", "talked", "discuss", "looking", "reading", "morning",
            "afternoon", "days", "last", "thing", "summarize", "meeting", "report", "plan",
            "museum", "garden", "roof", "shift", "lamp", "page", "table", "letter", "bridge",
            "window", "river", "paper", "ticket", "order", "crew", "color",
        ]
        var random = SeededGenerator(seed: 0x3E7D)
        for index in 0..<1_000 {
            let words = (0..<14).map { _ in vocabulary.randomElement(using: &random) ?? "" }
            try database.moments.insert(
                Moment(
                    timestamp: end.addingTimeInterval(-Double(index) * 900 - 7),
                    appName: "Notes",
                    bundleID: "example.Notes",
                    windowTitle: words.prefix(3).joined(separator: " "),
                    text: words.joined(separator: " ") + " item \(index)",
                    source: .accessibility
                )
            )
        }
    }

    func shown(_ text: String) async throws -> [String] {
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .integer(1), "method": "tools/call",
            "params": .object(["name": "ask", "arguments": .object(["q": .string(text)])]),
        ])
        let data = try ServerJSON.encoder.encode(request)
        let server = server
        let answer = await AskTool.$clock.withValue(clock) { await server.handle(data) }
        let reply = try #require(answer)
        let value = try JSONDecoder().decode(JSONValue.self, from: reply)
        let result = try #require(value.objectValue?["result"]?.objectValue)
        try #require(result["isError"] != .bool(true))
        guard case .array(let content)? = result["content"],
            let body = content.first?.objectValue?["text"]?.stringValue
        else { throw CocoaError(.coderInvalidValue) }
        let fields = try JSONDecoder().decode(JSONValue.self, from: Data(body.utf8))
        guard case .array(let results)? = fields.objectValue?["results"] else { return [] }
        let known = Dictionary(
            uniqueKeysWithValues: all.compactMap { event in
                QueryParameters.date(from: event.time).map { ($0, event.key) }
            }
        )
        return results.map { item in
            let time = item.objectValue?["startedAt"]?.stringValue
            return time.flatMap { QueryParameters.date(from: $0) }.flatMap { known[$0] } ?? "noise"
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

@Test func hiddenEverydayQuestionsAboutATime() async throws {
    #expect(Set(all.map(\.time)).count == all.count)
    #expect(Set(all.map(\.key)).count == all.count)
    #expect(closedQuestions.filter { $0.group == "everyday" }.count == 14)
    #expect(closedQuestions.filter { $0.group == "topic" }.count == 6)
    let known = Set(all.map(\.key))
    let day = try Everyday()
    defer { day.remove() }
    for (number, question) in closedQuestions.enumerated() {
        #expect(
            !question.wanted.isEmpty && question.wanted.union(question.first).isSubset(of: known)
        )
        let shown = Array(try await day.shown(question.text).prefix(5))
        let read = AskQuestion(question.text, now: day.clock.now, zone: day.clock.zone)
        let words = read.terms.map(\.shown).joined(separator: ",")
        print(
            "HIDDEN \(number + 1) \(question.group) \(question.isRight(shown) ? "right" : "wrong") "
                + "strict=\(question.isStrict(shown) ? "right" : "wrong") "
                + "shown=\(shown.isEmpty ? "nothing" : shown.joined(separator: ",")) "
                + "time=\(read.time.map { "'\($0.said)' \($0.since) to \($0.until)" } ?? "none") "
                + "words=\(words.isEmpty ? "none" : words) | \(question.text)"
        )
    }
    print("HIDDEN COMPLETE \(closedQuestions.count)")
}
