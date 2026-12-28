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

private func hasWord(_ event: Event, of question: AskQuestion) -> Bool {
    var text = event.text
    if case .screen(_, let title) = event.kind { text += " " + title }
    let tokens = AskQuestion.fold(text)
    return question.terms.contains { term in
        term.pieces.count == 1 && tokens.contains { term.matches($0, at: 0) }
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

private let closedRecords: [Event] = [
    page(
        "h1",
        "2026-12-11T17:10:00Z",
        "Sort out the shed",
        "Sort screws by size\nOld paint goes out"
    ),
    page(
        "h2",
        "2026-12-11T23:00:00Z",
        "What to buy for winter",
        "Buy salt early\nBuy a second shovel"
    ),
    page("h3", "2026-12-10T23:30:00Z", "Evening plan", "Plan the evening\nPlan for Sunday"),
    call("h4", "2026-12-14T16:10:00Z", "The others say the gate is fine."),
    page(
        "h5",
        "2026-12-12T03:00:00Z",
        "Get up earlier",
        "Get up with the sun\nSleep well last night?"
    ),
    page(
        "h6",
        "2026-12-09T15:00:00Z",
        "How to write a letter",
        "Write short sentences\nWrite by hand"
    ),
    mic("h7", "2026-12-11T16:20:00Z", "Get the floor done before lunch."),
    page("h8", "2026-12-08T16:00:00Z", "A busy Monday", "What kept the bakery busy\nMonday rush"),
    mic("h9", "2026-12-09T20:00:00Z", "Did I mention the broken bell the day before?"),
    page(
        "h10",
        "2026-12-10T15:00:00Z",
        "Catch up on sleep",
        "An extra hour\nThe last hour before bed"
    ),
    call("h11", "2026-12-14T16:30:00Z", "The same question came up on the last call."),
    page(
        "h12",
        "2026-12-09T21:00:00Z",
        "Stage rental",
        "Return by December 15\nCall before pickup"
    ),
    page(
        "h13",
        "2026-12-10T21:00:00Z",
        "Screen cleaning",
        "Wipe the screen\nBest done in the morning"
    ),
    call("h14", "2026-12-14T16:32:00Z", "How was your weekend over there?"),
    mic("h15", "2026-12-10T19:00:00Z", "I can hear the pump every half an hour."),
    page(
        "h16",
        "2026-12-09T22:00:00Z",
        "Dentist reminder",
        "Time for a checkup\nBook an appointment"
    ),
    page("h17", "2026-12-08T21:00:00Z", "Kitchen sale", "Kitchen chairs to buy\nUntil Saturday"),
    call("h20", "2026-12-15T16:02:00Z", "A question came up about the stage lights."),
    mic("h21", "2026-12-15T16:04:00Z", "The lights are rented until Sunday."),
    call("h22", "2026-12-15T16:07:00Z", "Then we need someone to carry them back."),
    mic("h23", "2026-12-15T16:09:00Z", "I can bring the van after five."),
    call("h24", "2026-12-15T16:12:00Z", "Good, the deposit is eighty euros."),
    page("h25", "2026-12-15T19:00:00Z", "Call list", "Call the caterer\nCame up twice"),
    page(
        "h30",
        "2026-12-17T15:30:00Z",
        "Draft to the landlord",
        "Dear landlord\nI write to you because the heating stays cold"
    ),
    page(
        "h31",
        "2026-12-17T17:00:00Z",
        "Speech for the opening",
        "Dear guests\nThank you for coming tonight"
    ),
    mic("h35", "2026-12-17T18:15:00Z", "I still have to write to the school."),
    page(
        "h32",
        "2026-12-17T19:20:00Z",
        "Choir newsletter, draft",
        "Dear singers\nWe start again in January"
    ),
    page(
        "h33",
        "2026-12-17T21:05:00Z",
        "Note to the neighbors",
        "The music ends at ten\nPlease ring if it is too loud"
    ),
    page("h34", "2026-12-17T22:40:00Z", "Birthday card", "Happy birthday, Dana\nSee you soon"),
    page("h40", "2026-12-18T14:40:00Z", "Dentist", "Appointment booked\nJanuary 7 at 8:15"),
    mic("h41", "2026-12-18T16:05:00Z", "Sort the spare keys by floor and label them."),
    call("h42", "2026-12-18T16:45:00Z", "Fine, the piano tuner can come on the 29th."),
    page("h43", "2026-12-18T17:15:00Z", "Insurance change", "New address saved\nConfirmation sent"),
    page("h44", "2026-12-18T20:50:00Z", "Weekend weather", "Sleet on Saturday\nSun on Sunday"),
    page("h45", "2026-12-18T22:20:00Z", "Hair salon", "Appointment booked\nJanuary 4 at 10:00"),
    page(
        "h50",
        "2026-12-19T16:20:00Z",
        "Weekend market",
        "Candles 6.40\nWool socks 9.00\nPaid in cash"
    ),
    page("h51", "2026-12-19T17:30:00Z", "Order confirmed", "Kitchen scale\nArrives on Tuesday"),
    mic("h52", "2026-12-19T18:10:00Z", "I took the blue coat, it was half price."),
    page(
        "h53",
        "2026-12-19T20:00:00Z",
        "Shoe shop",
        "Buy one pair, get laces free\nReceipt: winter boots"
    ),
    page("h54", "2026-12-19T22:15:00Z", "Receipt", "Linen blanket 35.00\nThank you"),
    page("h60", "2026-12-20T17:00:00Z", "Grey sofa", "Three seats\n490 euros"),
    page("h61", "2026-12-20T17:25:00Z", "Armchair", "Green velvet\n180 euros"),
    call("h62", "2026-12-20T20:10:00Z", "Come over for cake at four."),
    page("h63", "2026-12-21T01:10:00Z", "Guest list", "Twelve adults\nFour children"),
    mic("h64", "2026-12-21T01:20:00Z", "We could start with soup and sing after that."),
    call("h65", "2026-12-21T01:24:00Z", "The plan is good, I bring the folding chairs."),
    page(
        "h66",
        "2026-12-21T02:00:00Z",
        "New Year's Eve",
        "Arrive at seven\nFireworks at the harbor"
    ),
    mic("h67", "2026-12-21T02:15:00Z", "Then the choir comes at nine."),
    page("h71", "2026-12-21T15:10:00Z", "Phone line", "Line busy\nTry again later"),
    page("h70", "2026-12-21T18:30:00Z", "Corner sofa", "Five seats\n890 euros"),
    mic("h72", "2026-12-21T20:15:00Z", "Mention the loose step to the caretaker."),
    mic("h73", "2026-12-21T21:30:00Z", "Parking near the hall costs four euros now."),
    call("h74", "2026-12-21T21:34:00Z", "You did not mention that last week."),
    mic("h75", "2026-12-21T22:20:00Z", "The heating in the hall smells a bit burnt."),
    page("h80", "2026-12-22T17:03:00Z", "Screen door", "Fly screen\n80 by 200 cm"),
    call("h81", "2026-12-22T19:15:00Z", "The heating gets a new pump on the 4th."),
    page("h82", "2026-12-22T19:50:00Z", "Radiator prices", "White\nFrom 120 euros"),
    page(
        "h83",
        "2026-12-23T01:15:00Z",
        "Message to the choir",
        "Rehearsal moves to the old gym\nBring water"
    ),
    page(
        "h84",
        "2026-12-23T03:20:00Z",
        "Evening stretches",
        "Get up from the chair\nHold for ten breaths"
    ),
    mic("h85", "2026-12-23T04:05:00Z", "One more episode and then I go to bed."),
    page("h86", "2026-12-23T04:30:00Z", "Crossword", "7 across\nRiver in the north"),
    call("h90", "2026-12-23T15:30:00Z", "The others say the stage is too small."),
    mic("h91", "2026-12-23T15:32:00Z", "Tell the others to bring their own lamps."),
    call("h92", "2026-12-23T15:36:00Z", "The parking sign behind the hall is missing."),
    mic("h93", "2026-12-23T15:38:00Z", "Parking behind the hall is only for the band."),
    call("h94", "2026-12-23T15:41:00Z", "Then we print a new one today."),
    call("h95", "2026-12-23T15:45:00Z", "My train gets in at six."),
    page("h96", "2026-12-23T16:57:00Z", "Seating chart", "Row A\nRow B\nAisle"),
    page("h97", "2026-12-23T17:01:00Z", "Screen printing", "Ink\nFrame\nDry for one day"),
    page("h98", "2026-12-23T17:09:00Z", "Lunch menu", "Lentil soup\nBread"),
    page("h100", "2026-12-23T21:20:00Z", "Fish stand", "Catch of the day\nHerring"),
    call("h101", "2026-12-23T21:28:00Z", "The bell in the tower rings again."),
    call("h102", "2026-12-23T21:30:00Z", "You can hear it down at the harbor."),
    mic("h103", "2026-12-23T21:31:00Z", "I can't hear it with the windows shut."),
    call("h104", "2026-12-23T21:33:00Z", "Open them at five and listen."),
]

private let all = today + yesterday + before + older + closedRecords

private func keys(_ events: [Event], _ from: String = "", _ until: String = "~") -> Set<String> {
    Set(events.filter { $0.time >= from && $0.time < until }.map(\.key))
}

private func isSpeech(_ event: Event) -> Bool {
    if case .screen = event.kind { return false }
    return true
}

private let closedQuestions: [Question] = [
    Question(
        group: "everyday",
        text: "What did I buy on Saturday?",
        wanted: ["h50", "h51", "h52", "h53", "h54"]
    ),
    Question(
        group: "everyday",
        text: "What did we plan on Sunday evening?",
        wanted: ["h63", "h64", "h65", "h66", "h67"]
    ),
    Question(
        group: "everyday",
        text: "What did the others say this morning?",
        wanted: ["h90", "h92", "h94", "h95"]
    ),
    Question(
        group: "topic",
        text: "What did I say about parking this morning?",
        wanted: ["h93"],
        first: ["h93"]
    ),
    Question(
        group: "everyday",
        text: "What did I get up to last night?",
        wanted: ["y8", "y9", "y10", "h83", "h84", "h85", "h86"]
    ),
    Question(
        group: "topic",
        text: "What did I write to the choir last night?",
        wanted: ["h83"],
        first: ["h83"]
    ),
    Question(
        group: "everyday",
        text: "What did I write on Thursday?",
        wanted: ["h30", "h31", "h32", "h33", "h34"]
    ),
    Question(
        group: "everyday",
        text: "What did I get done before lunch today?",
        wanted: [
            "t1", "t2", "t3", "t4", "h90", "h91", "h92", "h93", "h94", "h95", "h96", "h97", "h98",
        ]
    ),
    Question(
        group: "topic",
        text: "What did I buy for the kitchen on Saturday?",
        wanted: ["h51"],
        first: ["h51"]
    ),
    Question(
        group: "everyday",
        text: "What kept me busy on Monday?",
        wanted: ["m1", "m2", "m3", "h70", "h71", "h72", "h73", "h74", "h75"]
    ),
    Question(
        group: "everyday",
        text: "What did I mention the day before yesterday?",
        wanted: ["m2", "h72", "h73", "h75"]
    ),
    Question(
        group: "topic",
        text: "What did they say about the heating yesterday?",
        wanted: ["h81"],
        first: ["h81"]
    ),
    Question(
        group: "everyday",
        text: "Catch me up on the last hour.",
        wanted: ["t8", "t9", "t10", "t11", "t12", "h100", "h101", "h102", "h103", "h104"]
    ),
    Question(
        group: "everyday",
        text: "What came up on the call on December 15?",
        wanted: ["h20", "h21", "h22", "h23", "h24"]
    ),
    Question(
        group: "topic",
        text: "When is the dentist appointment I booked on Friday?",
        wanted: ["h40"],
        first: ["h40"]
    ),
    Question(
        group: "everyday",
        text: "What did I have on my screen at 11 this morning?",
        wanted: ["t4", "h96", "h97", "h98"],
        first: ["h96", "h97"]
    ),
    Question(
        group: "everyday",
        text: "What did I sort out on Friday morning?",
        wanted: ["f1", "h40", "h41", "h42", "h43"]
    ),
    Question(
        group: "everyday",
        text: "What did I do over the weekend?",
        wanted: [
            "h50", "h51", "h52", "h53", "h54", "h60", "h61", "h62", "h63", "h64", "h65", "h66",
            "h67",
        ]
    ),
    Question(
        group: "topic",
        text: "How much was the sofa I looked at on Sunday?",
        wanted: ["h60"],
        first: ["h60"]
    ),
    Question(
        group: "everyday",
        text: "What did I hear half an hour ago?",
        wanted: ["h101", "h102", "h104"]
    ),
]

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
        let sorted = Set(
            all.filter { question.wanted.contains($0.key) && hasWord($0, of: read) }.map(\.key)
        )
        let places = shown.indices.filter { sorted.contains(shown[$0]) }.map { String($0 + 1) }
        let verdict = question.isRight(shown) ? "right" : "wrong"
        let strict = question.isStrict(shown) ? "right" : "wrong"
        let place = places.isEmpty ? "none" : places.joined(separator: ",")
        let list = shown.isEmpty ? "nothing" : shown.joined(separator: ",")
        var time = "none"
        if let given = read.time { time = "'\(given.said)' \(given.since) to \(given.until)" }
        let fields: [String] = [
            "HIDDEN \(number + 1) \(question.group) \(verdict)", "strict=\(strict)",
            "places=\(place) of \(sorted.count)", "shown=\(list)", "time=\(time)",
            "words=\(words.isEmpty ? "none" : words)", "| \(question.text)",
        ]
        print(fields.joined(separator: " "))
    }
    print("HIDDEN COMPLETE \(closedQuestions.count)")
}
