import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit

private let strengths = [NewerFirst.forApps, NewerFirst.forPeople]

private struct MixedList {
    let items: [SearchItem]
    let alone: [[SearchItem]]

    init(pages: Int, lines: Int, now: Date, random: inout SeededGenerator) {
        func age() -> TimeInterval {
            let most = Int.random(in: 0..<3, using: &random) == 0 ? 3_600 : 30 * 86_400
            return Double(Int.random(in: 0..<most, using: &random))
        }
        func ranked(_ sources: [SearchItem.Source]) -> [SearchItem] {
            sources.enumerated().map { place, source in
                SearchItem(
                    source: source,
                    snippet: "",
                    score: 1 / (RankFusion.k + Double(place + 1)),
                    foundBy: [.keyword]
                )
            }
        }
        let screens = ranked(
            (0..<pages).map { number in
                .screen(
                    Moment(
                        timestamp: now.addingTimeInterval(-age()),
                        appName: "Notes",
                        bundleID: "example.notes",
                        windowTitle: "page \(number)",
                        text: "the ledger plan of page \(number)",
                        source: .accessibility
                    )
                )
            }
        )
        let speech = ranked(
            (0..<lines).map { number in
                let start = now.addingTimeInterval(-age())
                return .audio(
                    TranscriptRecord(
                        id: Int64(number + 1),
                        stream: .mic,
                        startedAt: start,
                        endedAt: start.addingTimeInterval(4),
                        text: number.isMultiple(of: 3)
                            ? "The ledger plan?" : "we talked about the ledger plan \(number)"
                    )
                )
            }
        )
        let lists = [screens, speech]
        alone = lists
        items = (0..<max(pages, lines)).flatMap { place in
            lists.compactMap { $0.indices.contains(place) ? $0[place] : nil }
        }
    }
}

@Test(arguments: strengths, ["ledger plan", "the ledger"])
func thePullNeverLiftsAnOlderAndWorseMatchPastANewerAndBetterOne(
    strength: Double,
    question: String
) {
    for seed in 1...8 {
        expectNewerAndBetterFirst(strength: strength, question: question, seed: seed)
    }
}

private func expectNewerAndBetterFirst(strength: Double, question: String, seed: Int) {
    var random = SeededGenerator(seed: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var moved = 0
    for round in 0..<80 {
        let list = MixedList(
            pages: Int.random(in: 1...40, using: &random),
            lines: Int.random(in: 1...40, using: &random),
            now: now,
            random: &random
        )
        let newer = NewerFirst(
            query: question,
            matches: Int.random(in: 5...200, using: &random),
            strength: strength,
            now: now,
            lists: 1
        )
        let ordered = newer.ordered(list.items)
        let keys = ordered.map { PlainSearch.key($0.source) }
        let before = list.items.map { PlainSearch.key($0.source) }
        let wrong = PlainSearch.order(
            of: ordered,
            alone: list.alone,
            rows: list.items.map(\.source),
            onlyNewer: true
        ).wrong
        #expect(
            keys.sorted() == before.sorted(),
            "strength \(strength), \(question), seed \(seed), \(round)"
        )
        #expect(
            wrong.isEmpty,
            "strength \(strength), \(question), seed \(seed), \(round): \(wrong)"
        )
        if keys != before { moved += 1 }
    }
    #expect(moved > 20)
}

@Test(arguments: strengths, [true, false])
func anOldPageTiedWithANewLineNeverPassesABetterMatch(strength: Double, isLine: Bool) throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func page(_ name: String, daysAgo: Double, place: Int) -> SearchItem {
        SearchItem(
            source: .screen(
                Moment(
                    timestamp: now.addingTimeInterval(-daysAgo * 86_400),
                    appName: "Notes",
                    bundleID: "example.notes",
                    windowTitle: name,
                    text: "the ledger plan of \(name)",
                    source: .accessibility
                )
            ),
            snippet: name,
            score: 1 / (RankFusion.k + Double(place)),
            foundBy: [.keyword]
        )
    }
    func line(_ name: String, daysAgo: Double, place: Int) -> SearchItem {
        let start = now.addingTimeInterval(-daysAgo * 86_400)
        return SearchItem(
            source: .audio(
                TranscriptRecord(
                    id: Int64(place),
                    stream: .mic,
                    startedAt: start,
                    endedAt: start.addingTimeInterval(4),
                    text: "we talked about the ledger plan of \(name)"
                )
            ),
            snippet: name,
            score: 1 / (RankFusion.k + Double(place)),
            foundBy: [.keyword]
        )
    }
    let best =
        isLine ? line("best", daysAgo: 1, place: 1) : page("best", daysAgo: 1, place: 1)
    let newer = NewerFirst(
        query: "ledger plan",
        matches: 200,
        strength: strength,
        now: now,
        lists: 1
    )
    let names = newer.ordered([
        best, page("old", daysAgo: 20, place: 2), line("new", daysAgo: 0.02, place: 2),
    ]).map(\.snippet)
    #expect(names.sorted() == ["best", "new", "old"])
    let first = try #require(names.firstIndex(of: "best"))
    let second = try #require(names.firstIndex(of: "old"))
    #expect(first < second)
}

@Test(arguments: strengths, 1...6)
func aNewerAndBetterMatchStaysAheadInAWholeSearchToo(strength: Double, seed: Int) async throws {
    var history = try RandomHistory(seed: UInt64(seed))
    defer { history.remove() }
    try history.add(200)
    try history.add(60, inLastDays: 1)
    let service = SearchService(database: history.database, engine: nil)
    let rows = try PlainSearch.rows(in: history.database)
    let now = history.now
    func items(
        _ query: String,
        _ kind: SearchKind,
        strength: Double,
        limit: Int,
        inQuickSearch: Bool
    ) async throws -> [SearchItem] {
        var request = SearchRequest(query: query, mode: .keyword, kind: kind, limit: limit)
        request.newerFirst = strength
        request.askedAt = now
        request.matchLastWordPrefix = inQuickSearch
        request.realMatchesFirst = inQuickSearch
        return try await service.search(request).items
    }
    var moved = 0
    var compared = 0
    var mixed = 0
    let lonely = PlainSearch.inLonelyWindows(rows)
    for question in ["ledger plan", "zoe budget", "plan garden", "plan ledger"] {
        for (limit, inQuickSearch) in [
            (10, false), (40, false), (300, false), (40, true), (300, true),
        ] {
            func ask(_ kind: SearchKind, _ strength: Double) async throws -> [SearchItem] {
                try await items(
                    question,
                    kind,
                    strength: strength,
                    limit: limit,
                    inQuickSearch: inQuickSearch
                )
            }
            let joint = try await ask(.all, strength)
            let still = try await ask(.all, 0)
            let screens = try await ask(.screen, 0)
            let speech = try await ask(.audio, 0)
            let label = "strength \(strength), seed \(seed), \(question), \(limit)"
            let word = try #require(question.split(separator: " ").last.map(String.init))
            let isWhole = { (item: SearchItem) in
                PlainSearch.count(of: word, in: item.source).matches > 0
            }
            for whole in [true, false] {
                func part(_ items: [SearchItem]) -> [SearchItem] {
                    items.filter { isWhole($0) == whole }
                }
                let order = PlainSearch.order(
                    of: part(joint),
                    alone: [part(screens), part(speech)],
                    rows: rows,
                    onlyNewer: true
                )
                #expect(order.wrong.isEmpty, "\(label): \(order.wrong)")
                compared += order.compared
            }
            let kinds = joint.filter { lonely.contains(PlainSearch.key($0.source)) }.map(isWhole)
            #expect(!kinds.drop { $0 }.contains(true), "\(label)")
            if Set(kinds).count == 2 { mixed += 1 }
            if limit == 300 {
                #expect(
                    PlainSearch.found(by: joint).sorted() == PlainSearch.found(by: still).sorted(),
                    "\(label)"
                )
            }
            if joint.map(\.source) != still.map(\.source) { moved += 1 }
        }
    }
    #expect(moved > 0)
    #expect(compared > 100)
    #expect(mixed > 0)
}

@Test(arguments: strengths, 1...8)
func aPageWithANewLineAboutTheWordIsNeverTakenForACopy(
    strength: Double,
    seed: Int
) async throws {
    let pages = try SidebarPages(seed: UInt64(seed), repeating: false)
    defer { pages.remove() }
    for question in ["zoe", "budget", "the budget", "zoe budget"] {
        for limit in [10, 20, 40] {
            var request = SearchRequest(query: question, mode: .keyword, limit: limit)
            request.newerFirst = strength
            request.askedAt = pages.shared.now
            let shared = try await SearchService(database: pages.shared.database, engine: nil)
                .search(request)
            let own = try await SearchService(database: pages.own.database, engine: nil)
                .search(request)
            #expect(shared.items.count == limit)
            #expect(
                PlainSearch.found(by: shared.items) == PlainSearch.found(by: own.items),
                "strength \(strength), seed \(seed), \(question), limit \(limit)"
            )
        }
    }
}
