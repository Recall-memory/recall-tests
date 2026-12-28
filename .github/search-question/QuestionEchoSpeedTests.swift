import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private let common = [
    "what", "did", "i", "say", "about", "the", "and", "is", "in", "a", "was", "on",
]
private let vocabulary =
    (0..<400).map { "word\($0)" } + [
        "login", "button", "invoice", "harbor", "table", "column", "version", "release",
    ]

private func fill(_ database: RecallDatabase, _ count: Int, before end: Date) throws {
    var random = SeededGenerator(seed: 11)
    func words(_ count: Int) -> String {
        (0..<count).map { place in
            (place % 2 == 0 ? common : vocabulary).randomElement(using: &random) ?? ""
        }.joined(separator: " ")
    }
    for index in 0..<count {
        let time = end.addingTimeInterval(-Double(index) * 60 - 4_000)
        try database.moments.insert(
            Moment(
                timestamp: time,
                appName: "Notes",
                bundleID: "example.Notes",
                windowTitle: "Page \(index)",
                text: words(150),
                source: .accessibility
            )
        )
        try database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: time,
                endedAt: time.addingTimeInterval(20),
                speaker: "Me",
                text: words(40)
            )
        )
    }
}

private func request(_ text: String) -> SearchRequest {
    var request = SearchRequest(query: text)
    request.newerFirst = NewerFirst.forApps
    request.answerLines = true
    request.groupsRepeatedSpeech = true
    request.excerptLength = PageExcerpt.standard
    return request
}

private func timed(_ work: () async throws -> Int) async throws
    -> (text: String, found: Int, most: Double)
{
    var times: [Double] = []
    var found = 0
    for _ in 0..<10 {
        let start = ContinuousClock.now
        found = try await work()
        times.append(start.duration(to: .now) / .milliseconds(1))
    }
    times.sort()
    return ("\(Int(times[5].rounded())) most \(Int(times[9].rounded()))", found, times[9])
}

@Test func aQuestionInALongHistoryIsTimed() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let search = ServiceSearch(database: database, engine: nil)
    let end = Date()
    try fill(database, 100_000, before: end)
    let ordinary = try await timed {
        try await search.search(request("login button")).results.count
    }
    print("ECHO SPEED ordinary whole=\(ordinary.text) found=\(ordinary.found)")
    let questions = [
        "What did I say about the login?",
        "What did I say about the login button?",
        "What did I say about the login button and the harbor invoice?",
        "What did I say about the login button, harbor invoice, table column and version release?",
        "What did I say about unicorns?",
    ]
    for pages in [0, 60] {
        for text in questions where pages > 0 {
            for page in 0..<pages {
                try database.moments.insert(
                    Moment(
                        timestamp: end.addingTimeInterval(Double(page - 3_600)),
                        appName: "Claude",
                        bundleID: "example.Claude",
                        windowTitle: "New chat",
                        text: "New chat\n\(text)\nReply line \(page)",
                        source: .accessibility
                    )
                )
            }
        }
        for text in questions {
            var asked = request(text)
            asked.looksAgainWithoutFillers = true
            let both = asked
            let alone = request(text)
            let look = try await timed { try database.rows(withQuestion: alone).moments.count }
            let old = try await timed {
                try await EchoSwitch.$isOff.withValue(true) {
                    try await search.search(both).results.count
                }
            }
            let new = try await timed { try await search.search(both).results.count }
            print(
                "ECHO SPEED pages=\(pages) look=\(look.text) old=\(old.text) new=\(new.text) "
                    + "found=\(old.found),\(new.found) | \(text)"
            )
            let more = new.most - ordinary.most
            let oldMore = old.most - ordinary.most
            print(
                "ECHO LIMIT pages=\(pages) \(more <= 300 ? "ok" : "TOO SLOW") "
                    + "more=\(Int(more.rounded())) before=\(Int(oldMore.rounded())) limit=300 | \(text)"
            )
        }
    }
    print("ECHO SPEED COMPLETE")
}
