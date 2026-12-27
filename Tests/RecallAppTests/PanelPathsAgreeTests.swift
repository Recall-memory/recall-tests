import Foundation
import RecallCore
import RecallKit
import RecallServer
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallApp

private func looksAlike(_ row: SearchItem.Source, _ other: SearchItem.Source) -> Bool {
    guard case .screen(let page) = row, case .screen(let shown) = other,
        let first = SimHash.of(page.text), let second = SimHash.of(shown.text)
    else { return false }
    return SimHash.distance(first, second) <= Diversify.nearDistance
}

@Test(arguments: 1...8)
func allPagesOfQuickSearchTogetherHoldEveryMomentOnce(seed: UInt64) async throws {
    var history = try RandomHistory(seed: seed)
    defer { history.remove() }
    try history.add(110)
    try history.deleteSome()
    try await history.index()
    let folder = history.folder
    let context = CaptureContext(
        config: RecallConfig(dataDirectory: folder),
        hardware: .heavy,
        database: history.database,
        mediaFiles: LazyMediaFiles {
            try EncryptedFileStore(dataDirectory: folder, key: DatabaseKey.random())
        }
    )
    let search = PanelSearch(
        context: context,
        search: ServiceSearch(database: history.database, engine: history.engine)
    )
    let rows = try PlainSearch.rows(in: history.database)
    let stored = Dictionary(uniqueKeysWithValues: rows.map { (PlainSearch.key($0), $0) })
    for (question, mode) in [
        ("", SearchMode.keyword), ("ledger", .keyword), ("zoe budget", .keyword),
        ("ledger", .hybrid), ("garden plans", .meaning),
    ] {
        for size in [1, 4, 9, 40] {
            var request = RecallKit.SearchRequest(
                query: question,
                mode: mode,
                until: history.now.addingTimeInterval(1),
                limit: size
            )
            request.askedAt = history.now
            var plain = rows.filter { PlainSearch.fits($0, request) }
            if mode == .keyword {
                let asked = request.completesLastWord ? question + "*" : question
                plain = plain.filter { PlainSearch.hasEveryWord(of: asked, in: $0) }
            }
            let expected = Set(plain.map(PlainSearch.key))
            let label = "seed \(seed), \(question), \(mode), \(size)"

            var page = try await search.page(request)
            var shown: [SearchItem] = []
            page.extend(&shown)
            var pages = 1
            while let next = page.next, pages <= rows.count + 2 {
                page = try await search.page(after: next)
                page.extend(&shown)
                pages += 1
            }

            let keys = shown.map { PlainSearch.key($0.source) }
            #expect(page.next == nil, "\(label)")
            #expect(!keys.isEmpty, "\(label)")
            #expect(Set(keys).count == keys.count, "\(label)")
            #expect(Set(keys).isSubset(of: expected), "\(label)")
            #expect(shown.reduce(0) { $0 + 1 + $1.similar } == expected.count, "\(label)")
            let heads = shown.map(\.source)
            for row in plain where !keys.contains(PlainSearch.key(row)) {
                let isFolded = heads.contains {
                    PlainSearch.isCopy(row, of: $0) || (question.isEmpty && looksAlike(row, $0))
                }
                #expect(isFolded, "\(label)")
            }
            if question.isEmpty {
                let times = shown.map(\.time)
                #expect(times == times.sorted(by: >), "\(label)")
            }
            #expect(
                shown.allSatisfy { stored[PlainSearch.key($0.source)] == $0.source },
                "\(label)"
            )
        }
    }
}
