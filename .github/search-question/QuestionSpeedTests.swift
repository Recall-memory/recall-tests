import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private let vocabulary =
    (0..<400).map { "word\($0)" } + [
        "login", "button", "invoice", "harbor", "table", "column", "version", "release",
    ]

private func fill(_ database: RecallDatabase, _ range: Range<Int>, before end: Date) throws {
    var random = SeededGenerator(seed: UInt64(range.lowerBound) + 7)
    func words(_ count: Int) -> String {
        (0..<count).map { _ in vocabulary.randomElement(using: &random) ?? "" }
            .joined(separator: " ")
    }
    for index in range {
        let time = end.addingTimeInterval(-Double(index) * 60 - 90)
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

@Test func aSecondLookInALongHistoryIsTimed() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let search = ServiceSearch(database: database, engine: nil)
    let end = Date()
    var filled = 0
    for size in [20_000, 100_000] {
        try fill(database, filled..<size, before: end)
        filled = size
        var ordinary = 0.0
        for text in ["login", "login button", "login button invoice"] {
            let look = try await timed { try await search.localSearch(request(text)).items.count }
            let whole = try await timed { try await search.search(request(text)).results.count }
            if text == "login button" { ordinary = whole.most }
            print(
                "QUESTION SPEED \(size) ordinary look=\(look.text) whole=\(whole.text) "
                    + "found=\(whole.found) | \(text)"
            )
        }
        for text in [
            "What did I say about the login?",
            "What did I say about the login button?",
            "What did I say about the login button and the harbor invoice?",
            "What did I say about the login button, harbor invoice, table column and version "
                + "release?",
            "What did I say about unicorns?",
        ] {
            let question = AskQuestion(text, now: Date(), zone: .current)
            var second = request(question.terms.map(\.shown).joined(separator: " "))
            second.looseWords = LooseWords(all: [], most: question.terms.map(\.search))
            let again = second
            var asked = request(text)
            asked.looksAgainWithoutFillers = true
            let both = asked
            let first = try await timed { try await search.localSearch(request(text)).items.count }
            let oldLook = try await timed {
                try await WrittenOut.$isOn.withValue(true) {
                    try await search.localSearch(again).items.count
                }
            }
            let look = try await timed { try await search.localSearch(again).items.count }
            let oldWhole = try await timed {
                try await WrittenOut.$isOn.withValue(true) {
                    try await search.search(both).results.count
                }
            }
            let whole = try await timed { try await search.search(both).results.count }
            print(
                "QUESTION SPEED \(size) question first=\(first.text) "
                    + "second old=\(oldLook.text) new=\(look.text) "
                    + "whole old=\(oldWhole.text) new=\(whole.text) "
                    + "words=\(question.terms.count) "
                    + "found=\(whole.found) | \(text)"
            )
            let more = whole.most - ordinary
            print(
                "QUESTION LIMIT \(size) \(more <= 300 ? "ok" : "TOO SLOW") "
                    + "more=\(Int(more.rounded())) limit=300 | \(text)"
            )
        }
        print("QUESTION SPEED COMPLETE \(size)")
    }
}
