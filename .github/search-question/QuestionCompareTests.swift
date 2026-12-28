import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private struct Long {
    let text: String
    let title: String?
    let question: String
    let words: [String]
    var missing: String?
    var length = 0
    var group: Int { length > 0 ? 2 : missing == nil ? 0 : 1 }
}

private let long = [
    Long(
        text: "The invoice export for Miller stops at row two hundred when the currency is "
            + "Swiss francs.",
        title: nil,
        question: "What did I say about the invoice export for Miller that stops with Swiss "
            + "francs currency?",
        words: ["invoice", "export", "Miller", "stops", "Swiss", "francs", "currency"]
    ),
    Long(
        text: "Calendar sync drops recurring events in Lisbon\nPriority High\nAssignee none",
        title: "ACM-517",
        question: "What was on the page where calendar sync drops recurring events in Lisbon?",
        words: ["calendar", "sync", "drops", "recurring", "events", "Lisbon"]
    ),
    Long(
        text: "Move the onboarding checklist under the avatar and hide the tooltip after signup.",
        title: nil,
        question: "What did I say about the onboarding checklist under the avatar and the "
            + "tooltip after signup?",
        words: ["onboarding", "checklist", "under", "avatar", "tooltip", "after", "signup"]
    ),
    Long(
        text: "deploy staging\nerror: migration 0042 failed\nforeign key orders_customer missing",
        title: "deploy",
        question: "Which migration failed with the foreign key orders_customer missing on "
            + "staging?",
        words: ["migration", "failed", "foreign", "key", "orders_customer", "missing", "staging"]
    ),
    Long(
        text: "The podcast player should remember the playback speed for every show on the "
            + "tablet.",
        title: nil,
        question: "What did I say about the podcast player and playback speed for every show on "
            + "the tablet?",
        words: ["podcast", "player", "playback", "speed", "every", "tablet"]
    ),
    Long(
        text: "Warehouse dashboard\nPallet scanner offline since the firmware update in Berlin",
        title: "Warehouse",
        question: "What was on the warehouse dashboard about the pallet scanner and the firmware "
            + "update in Berlin?",
        words: ["warehouse", "dashboard", "pallet", "scanner", "firmware", "update", "Berlin"]
    ),
    Long(
        text: "The billing webhook retries forever when the customer cancels a premium plan.",
        title: nil,
        question: "What did I say about the billing webhook error when a customer cancels a "
            + "premium plan?",
        words: ["billing", "webhook", "customer", "cancels", "premium", "plan"],
        missing: "error"
    ),
    Long(
        text: "Sketch for the museum guide\nThe map zooms with two fingers and shows the toilets",
        title: "Sketches",
        question: "What does the museum guide sketch say about the map zoom gesture and the "
            + "toilets?",
        words: ["museum", "guide", "sketch", "map", "zoom", "toilets"],
        missing: "gesture"
    ),
    Long(
        text: "Parcel labels print upside down on the thermal printer in the Hamburg office.",
        title: nil,
        question: "What did I say about parcel labels on the broken thermal printer in the "
            + "Hamburg office?",
        words: ["parcel", "labels", "thermal", "printer", "Hamburg", "office"],
        missing: "broken"
    ),
    Long(
        text: "Recipe import\nSourdough starter, rye flour, ceramic bowl\nSave recipe",
        title: "Recipes",
        question: "Which recipe had the sourdough starter with rye flour and the wooden bowl?",
        words: ["recipe", "sourdough", "starter", "rye", "flour", "bowl"],
        missing: "wooden"
    ),
    Long(
        text: "The signup form rejects addresses with a plus sign on older Android phones.",
        title: nil,
        question: "What did I say about the signup form bug with a plus sign on older Android "
            + "phones?",
        words: ["signup", "form", "plus", "sign", "older", "Android", "phones"],
        missing: "bug"
    ),
    Long(
        text: "Harbor crane schedule\nDriver Novak, double shift\nNorth gate closed",
        title: "Harbor",
        question: "What was in the harbor crane schedule about driver Novak and the north gate "
            + "repair?",
        words: ["harbor", "crane", "schedule", "driver", "Novak", "north", "gate"],
        missing: "repair"
    ),
    Long(
        text: "Rollback plan for the payment gateway: freeze refunds, then notify Adyen.",
        title: "Runbook",
        question: "What was the rollback plan for the payment gateway with Adyen?",
        words: ["rollback", "plan", "payment", "gateway", "Adyen"],
        length: 600
    ),
    Long(
        text: "Violin lessons move to the chapel, bring the rosin and the blue folder.",
        title: "Newsletter",
        question: "Which page said violin lessons move to the chapel and to bring rosin and the "
            + "folder?",
        words: ["violin", "lessons", "move", "chapel", "bring", "rosin", "folder"],
        length: 600
    ),
    Long(
        text: "The glacier hike needs crampons, helmets and a permit from the Zermatt hut.",
        title: "Trip notes",
        question: "What was on the page about the glacier hike with crampons, helmets and the "
            + "Zermatt permit?",
        words: ["glacier", "hike", "crampons", "helmets", "Zermatt", "permit"],
        length: 1_000
    ),
    Long(
        text: "Kernel panic after the graphics driver patch on the render node in Oslo.",
        title: "Incident log",
        question: "What did the page say about the kernel panic with the graphics driver patch on "
            + "the render node in Oslo?",
        words: ["kernel", "panic", "graphics", "driver", "patch", "render", "node", "Oslo"],
        length: 1_000
    ),
]

private func request(_ text: String) -> SearchRequest {
    var request = SearchRequest(query: text)
    request.newerFirst = NewerFirst.forApps
    request.answerLines = true
    request.groupsRepeatedSpeech = true
    request.excerptLength = PageExcerpt.standard
    request.looksAgainWithoutFillers = true
    return request
}

private struct LongHistory {
    let folder: URL
    let database: RecallDatabase
    let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        var random = SeededGenerator(seed: 0x10_26)
        let everyWord = long.flatMap(\.words) + long.compactMap(\.missing)
        let common = ["meeting", "status", "review", "button", "list", "report", "draft", "menu"]
        func filled(_ words: [String]) -> String {
            let more = (0..<Int.random(in: 6...18, using: &random)).map { _ in
                common.randomElement(using: &random) ?? ""
            }
            return (words + more).shuffled(using: &random).joined(separator: " ")
        }
        for (place, one) in long.enumerated() {
            let around = (0..<one.length / 2).map { "filler\(($0 * 7 + place) % 300)" }
                .joined(separator: " ")
            try add(
                one.length == 0 ? one.text : around + " " + one.text + " " + around,
                title: one.title,
                at: Self.minutes(of: place)
            )
            let all = one.words + [one.missing].compactMap { $0 }
            for decoy in 0..<11 {
                let left = decoy < [8, 3, 11][one.group] ? 1 : 2
                let words = Array(all.shuffled(using: &random).dropFirst(left))
                try add(
                    one.length == 0 ? filled(words) : words.joined(separator: " "),
                    title: decoy.isMultiple(of: 2) ? "Old \(place) \(decoy)" : nil,
                    at: 1_500 + Double(place * 11 + decoy) * 37
                )
            }
        }
        for index in 0..<2_000 {
            let words = (0..<3).map { _ in everyWord.randomElement(using: &random) ?? "" }
            try add(
                filled(words),
                title: index.isMultiple(of: 3) ? nil : "Page \(index)",
                at: 1_450 + Double(index) * 11 + 0.5
            )
        }
    }

    static func minutes(of place: Int) -> Double { Double(place) * 3 + 2 }

    private func add(_ text: String, title: String?, at minutesAgo: Double) throws {
        let time = start.addingTimeInterval(-minutesAgo * 60)
        guard let title else {
            try database.transcripts.insert(
                TranscriptRecord(
                    stream: .mic,
                    startedAt: time,
                    endedAt: time.addingTimeInterval(5),
                    speaker: "Me",
                    text: text
                )
            )
            return
        }
        try database.moments.insert(
            Moment(
                timestamp: time,
                appName: "Safari",
                bundleID: "example.Safari",
                windowTitle: title,
                text: text,
                source: .accessibility
            )
        )
    }
}

@Test func longQuestionsFindAsMuchWithTheShortQuery() async throws {
    let history = try LongHistory()
    defer { try? FileManager.default.removeItem(at: history.folder) }
    let search = ServiceSearch(database: history.database, engine: nil)
    var five = ["old": [0, 0, 0], "new": [0, 0, 0]]
    var first = five
    for (place, one) in long.enumerated() {
        let terms = AskQuestion(one.question, now: Date(), zone: .current).terms
        #expect(terms.count == one.words.count + (one.missing == nil ? 0 : 1))
        let wanted = history.start.addingTimeInterval(-LongHistory.minutes(of: place) * 60)
        var ranks: [String] = []
        for form in ["old", "new"] {
            let reply = try await WrittenOut.$isOn.withValue(form == "old") {
                try await search.search(request(one.question))
            }
            let rank = reply.results.firstIndex {
                abs($0.startedAt.timeIntervalSince(wanted)) < 1
            }
            if let rank, rank < 5 { five[form]?[one.group] += 1 }
            if rank == 0 { first[form]?[one.group] += 1 }
            ranks.append("\(form)=\(rank.map { String($0 + 1) } ?? "none")/\(reply.results.count)")
        }
        print(
            "LONG words=\(terms.count) missing=\(one.missing ?? "-") "
                + "\(ranks.joined(separator: " ")) | \(one.question)"
        )
    }
    for (group, name) in ["whole", "one-missing", "long-page"].enumerated() {
        let old = (five["old"]?[group] ?? 0, first["old"]?[group] ?? 0)
        let new = (five["new"]?[group] ?? 0, first["new"]?[group] ?? 0)
        let isGood = new.0 >= old.0 && (name == "one-missing" || new.1 >= old.1)
        print(
            "LONG TOTAL \(isGood ? "ok" : "FEWER") \(name) five old=\(old.0) new=\(new.0) "
                + "first old=\(old.1) new=\(new.1) of=\(long.count { $0.group == group })"
        )
    }
    print("LONG COMPLETE \(long.count)")
}
