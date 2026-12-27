import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit

private func check(
    _ holds: Bool,
    _ label: String,
    at location: SourceLocation = #_sourceLocation
) {
    #expect(holds, "\(label)", sourceLocation: location)
}

private let questions = [
    "ledger", "zoe", "ledger plan", "plan budget ledger", "ledg*", "plan led*",
]

private func requests(_ query: String, _ mode: SearchMode, times: [Date]) -> [SearchRequest] {
    func time(_ part: Double) -> Date { times[Int(part * Double(times.count - 1))] }
    return [
        SearchRequest(query: query, mode: mode, limit: 1_000),
        SearchRequest(query: query, mode: mode, kind: .screen, limit: 1_000),
        SearchRequest(query: query, mode: mode, kind: .audio, limit: 1_000),
        SearchRequest(query: query, mode: mode, app: "browser", limit: 1_000),
        SearchRequest(query: query, mode: mode, speaker: "speaker 1", limit: 1_000),
        SearchRequest(query: query, mode: mode, since: time(0.3), limit: 1_000),
        SearchRequest(query: query, mode: mode, since: time(0.1), until: time(0.9), limit: 1_000),
        SearchRequest(query: query, mode: mode, since: time(0.6), until: time(0.7), limit: 1_000),
    ]
}

@Test(arguments: 1...6)
func aWordSearchFindsWhatReadingEverythingFinds(seed: UInt64) async throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(90)
    try history.deleteSome()
    try history.add(20)
    try await history.index()
    let saved = try PlainSearch.rows(in: history.database)
    let pages = saved.compactMap { if case .screen(let page) = $0 { page } else { nil } }
    let byID = { (pages: [Moment]) in pages.sorted { $0.id.uuidString < $1.id.uuidString } }
    #expect(byID(pages) == byID(history.pages))
    let times = pages.map(\.timestamp).sorted()
    var found = 0
    for rule in history.hideRules() {
        let database = rule.isEmpty ? history.database : history.database.hiding(rule.filter)
        let rows = try PlainSearch.rows(in: history.database, hiding: rule)
        let stored = Dictionary(uniqueKeysWithValues: rows.map { (PlainSearch.key($0), $0) })
        let lonely = PlainSearch.inLonelyWindows(saved)
        let service = SearchService(database: database, engine: history.engine)
        for question in questions {
            for mode in [SearchMode.keyword, .hybrid] {
                for request in requests(question, mode, times: times) {
                    let label = failureText("seed \(seed)", "\(rule), \(request)")
                    let allowed = rows.filter { PlainSearch.fits($0, request) }
                    let plain = allowed.filter {
                        PlainSearch.hasEveryWord(of: question, in: $0)
                    }
                    let expected = Set(plain.map(PlainSearch.key))
                    let answer = try await service.search(request)
                    let keys = PlainSearch.found(by: answer.items)
                    check(answer.mode == mode, label)
                    check(Set(keys).count == keys.count, label)
                    check(
                        answer.items.reduce(0) { $0 + 1 + $1.similar } == keys.count,
                        label
                    )
                    check(
                        Set(keys)
                            == (mode == .keyword
                                ? expected : Set(allowed.map(PlainSearch.key))),
                        label
                    )
                    for item in answer.items {
                        let key = PlainSearch.key(item.source)
                        check(stored[key] == item.source, label)
                        check(
                            item.foundBy.contains(.keyword) == expected.contains(key),
                            label
                        )
                        check(
                            PlainSearch.strangeWords(in: item.snippet, of: item.source).isEmpty,
                            label
                        )
                        for copy in item.groupedScreenIDs {
                            let row = try #require(stored["screen \(copy)"])
                            check(PlainSearch.isCopy(row, of: item.source), label)
                        }
                    }
                    let isMatch = answer.items
                        .filter { lonely.contains(PlainSearch.key($0.source)) }
                        .map { $0.foundBy.contains(.keyword) }
                    check(!isMatch.drop { $0 }.contains(true), label)
                    found += expected.count
                }
            }
        }
    }
    #expect(found > 1_000)
}

@Test(arguments: 1...6)
func theQuickWordSearchGivesTheSlowOnesAnswer(seed: UInt64) async throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(140)
    var found = 0
    for rule in history.hideRules() {
        let database = rule.isEmpty ? history.database : history.database.hiding(rule.filter)
        let service = SearchService(database: database, engine: nil)
        for question in ["ledg*", "zo*", "plan led*", "ledger bud*"] {
            for limit in [1, 3, 10, 200] {
                let quick = SearchRequest(query: question, mode: .keyword, limit: limit)
                var slow = quick
                slow.since = .distantPast
                let answer = try await service.search(quick).items
                let expected = try await service.search(slow).items
                check(answer == expected, failureText("seed \(seed)", "\(rule), \(quick)"))
                found += answer.count
            }
        }
    }
    #expect(found > 200)
}

@Test(arguments: 1...6)
func hidingAPageLeavesTheOthersInTheirOrder(seed: UInt64) async throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(160)
    let saved = try PlainSearch.rows(in: history.database)
    let lonely = PlainSearch.inLonelyWindows(saved)
    var compared = 0
    for rule in history.hideRules() where !rule.isEmpty {
        let shown = Set(
            try PlainSearch.rows(in: history.database, hiding: rule).map(PlainSearch.key)
        )
        for question in questions {
            let request = SearchRequest(
                query: question,
                mode: .keyword,
                kind: .screen,
                limit: 1_000
            )
            func search(_ database: RecallDatabase) async throws -> [SearchItem] {
                try await SearchService(database: database, engine: nil).search(request).items
            }
            let whole = try await search(history.database)
            let rest = try await search(history.database.hiding(rule.filter))
            let joined = Set(
                whole.filter { $0.similar > 0 }.flatMap { PlainSearch.found(by: [$0]) }
            )
            func order(_ items: [SearchItem]) -> [String] {
                items.map { PlainSearch.key($0.source) }.filter {
                    shown.contains($0) && lonely.contains($0) && !joined.contains($0)
                }
            }
            check(
                order(rest) == order(whole),
                failureText("seed \(seed)", "\(rule), \(question)")
            )
            compared += order(rest).count
        }
    }
    #expect(compared > 50)
}

@Test(arguments: 1...6)
func ofTwoPagesOfOneLengthTheOneWithMoreMatchesComesFirst(seed: UInt64) async throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(200)
    let lonely = PlainSearch.inLonelyWindows(try PlainSearch.rows(in: history.database))
    let service = SearchService(database: history.database, engine: nil)
    var compared = 0
    for word in ["ledger", "plan", "budget"] {
        let request = SearchRequest(query: word, mode: .keyword, kind: .screen, limit: 1_000)
        let counts = try await service.search(request).items
            .filter { $0.similar == 0 && lonely.contains(PlainSearch.key($0.source)) }
            .map { PlainSearch.count(of: word, in: $0.source) }
        for (place, first) in counts.enumerated() {
            for second in counts[(place + 1)...] where second.all == first.all {
                #expect(second.matches <= first.matches, "seed \(seed), \(word)")
                if second.matches < first.matches { compared += 1 }
            }
        }
    }
    #expect(compared > 5)
}

@Test(arguments: 1...6)
func aBetterMatchNeverComesAfterAWorseOne(seed: UInt64) async throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(160)
    try await history.index()
    let service = SearchService(database: history.database, engine: history.engine)
    let rows = try PlainSearch.rows(in: history.database)
    for mode in SearchMode.allCases {
        var compared = 0
        for question in questions {
            func items(_ kind: SearchKind, _ limit: Int) async throws -> [SearchItem] {
                try await service.search(
                    SearchRequest(query: question, mode: mode, kind: kind, limit: limit)
                ).items.filter { mode != .hybrid || $0.foundBy.contains(.keyword) }
            }
            for limit in [5, 10, 40, 1_000] {
                let order = PlainSearch.order(
                    of: try await items(.all, limit),
                    alone: [try await items(.screen, limit), try await items(.audio, limit)],
                    rows: rows
                )
                #expect(order.wrong.isEmpty, "seed \(seed), \(question), \(mode), \(limit)")
                compared += order.compared
            }
        }
        #expect(compared > 500, "seed \(seed), \(mode)")
    }
}
