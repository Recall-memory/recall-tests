import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

private func queries(for history: RandomHistory) -> RecallQueries {
    RecallQueries(
        database: history.database,
        searcher: ServiceSearch(database: history.database, engine: history.engine),
        control: RecordingControl(dataDirectory: history.folder),
        dataDirectory: history.folder
    )
}

private func labels(_ item: SearchItem) -> SearchResult {
    switch item.source {
    case .screen(let page):
        SearchResult(
            kind: .screen,
            startedAt: page.timestamp,
            endedAt: page.updatedAt,
            snippet: item.snippet,
            app: page.appName,
            windowTitle: page.windowTitle,
            url: page.url
        )
    case .audio(let line):
        SearchResult(
            kind: .audio,
            startedAt: line.startedAt,
            endedAt: line.endedAt,
            snippet: item.snippet,
            speaker: line.speaker,
            stream: line.stream.rawValue
        )
    }
}

@Test(arguments: [true, false], 1...4)
func anAIAppGetsTheSearchServicesMomentsAndLabels(
    asAnAIApp: Bool,
    seed: Int
) async throws {
    var history = try RandomHistory(seed: UInt64(seed))
    defer { history.remove() }
    try history.add(120)
    try history.addEchoes(10)
    try await history.index()
    let since = history.now.addingTimeInterval(-15 * 86_400)
    var found = 0
    var grouped = 0
    for rule in history.hideRules() {
        let database = rule.isEmpty ? history.database : history.database.hiding(rule.filter)
        let asked = rule.isEmpty ? queries(for: history) : queries(for: history).hiding(rule.filter)
        let service = SearchService(database: database, engine: history.engine)
        for question in ["ledger", "zoe budget", "plan led*", "garden plans"] {
            for mode in SearchMode.allCases {
                for limit in [3, 20, 100] {
                    let values = [
                        "q": question, "mode": mode.rawValue, "limit": "\(limit)",
                        "since": since.formatted(.iso8601),
                    ]
                    var request = SearchRequest(
                        query: question,
                        mode: mode,
                        since: since,
                        limit: limit
                    )
                    request.groupsRepeatedSpeech = asAnAIApp
                    request.newerFirst = NewerFirst.forApps
                    request.askedAt = history.now
                    let reply = try await asked.search(
                        QueryParameters(values, now: history.now),
                        answerLines: asAnAIApp,
                        phrase: false,
                        groupsRepeatedSpeech: asAnAIApp,
                        excerptLength: asAnAIApp ? PageExcerpt.standard : nil
                    )
                    let plain = try await service.search(request)
                    let label = failureText("seed \(seed)", "\(rule), \(values)")
                    var expected = plain.items.map(labels)
                    if asAnAIApp {
                        check(reply.results.count == expected.count, label)
                        for (place, result) in reply.results.enumerated().prefix(expected.count) {
                            expected[place].snippet = result.snippet
                        }
                    }
                    check(reply.results == expected, label)
                    for (result, item) in zip(reply.results, plain.items) {
                        check(
                            PlainSearch.strangeWords(in: result.snippet, of: item.source).isEmpty,
                            label
                        )
                    }
                    #expect(reply.mode == plain.mode)
                    #expect(reply.note == plain.note)
                    found += reply.results.count
                    grouped += plain.items.count {
                        if case .audio = $0.source { $0.similar > 0 } else { false }
                    }
                }
            }
        }
    }
    #expect(found > 500)
    #expect((grouped > 0) == asAnAIApp)
}

@Test(arguments: 1...16)
func errorsReadInPagesAreThoseOfReadingEveryRow(seed: UInt64) throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(120)
    try history.deleteSome()
    let edges = history.pages.flatMap { [$0.timestamp, $0.updatedAt ?? $0.timestamp] }
    var found = 0
    for rule in history.hideRules() {
        let asked = rule.isEmpty ? queries(for: history) : queries(for: history).hiding(rule.filter)
        let pages = try PlainSearch.rows(in: history.database, hiding: rule).compactMap { row in
            if case .screen(let page) = row, page.bundleID != OwnApp.bundleID { page } else { nil }
        }
        for _ in 0..<12 {
            let ends = [history.pick(edges), history.pick(edges)].sorted()
            let whole = pages.filter { page in
                page.timestamp < ends[1] && (page.updatedAt ?? page.timestamp) >= ends[0]
            }
            let expected = Dictionary(
                uniqueKeysWithValues: whole.map {
                    ($0.id, ErrorLineDetector.errors(in: $0.text, title: $0.windowTitle))
                }
            )
            for pageSize in [1, 2, 7, 200] {
                let scan = try asked.errorScan(from: ends[0], to: ends[1], pageSize: pageSize)
                let label = failureText("seed \(seed)", "\(rule), \(ends), \(pageSize)")
                check(scan.moments.count == whole.count, label)
                check(
                    Dictionary(
                        zip(scan.moments.map(\.id), scan.errors),
                        uniquingKeysWith: { $0 + $1 }
                    ) == expected,
                    label
                )
                let times = scan.moments.map(\.timestamp)
                check(times == times.sorted(by: >), label)
            }
            found += expected.values.count { !$0.isEmpty }
        }
    }
    #expect(found > 20)
}
