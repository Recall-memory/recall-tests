import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit

struct SidebarPages {
    private(set) var shared: RandomHistory
    private(set) var own: RandomHistory

    init(seed: UInt64, repeating: Bool = true) throws {
        shared = try RandomHistory(seed: seed)
        own = try RandomHistory(seed: seed)
        for window in ["Zoë", "Garden group", "Budget group"] {
            var said: [String] = []
            let name = shared.newWord()
            let old = (0..<Int.random(in: 0...8, using: &shared.random)).map {
                "Zoë: message \($0) about the budget"
            }
            for view in 0..<8 {
                let news = "Zoë: the budget is \(shared.newWord())"
                let line =
                    repeating && !said.isEmpty && shared.chance(3) ? shared.pick(said) : news
                said.append(line)
                let answers = (0..<Int.random(in: 0...3, using: &shared.random)).map { _ in
                    "Sam: \(shared.newWord()) \(shared.newWord())"
                }
                try save(
                    lines: old + [line, "seen \(shared.newWord())"] + answers,
                    title: "\(window) \(name)",
                    ownTitle: repeating ? nil : "\(window) \(own.newWord())",
                    secondsAgo: Double(view) * 5_000 + shared.seconds(0..<4_000)
                )
            }
        }
        for _ in 0..<30 {
            try save(
                lines: ["Zoë and the budget of \(shared.newWord())", shared.newWord()],
                title: shared.newWord(),
                secondsAgo: shared.seconds(0..<2_000_000)
            )
        }
    }

    func remove() {
        shared.remove()
        own.remove()
    }

    private mutating func save(
        lines: [String],
        title: String,
        ownTitle: String? = nil,
        secondsAgo: TimeInterval
    ) throws {
        var page = Moment(
            timestamp: shared.now.addingTimeInterval(-secondsAgo),
            appName: "Chat",
            bundleID: "example.chat",
            windowTitle: title,
            text: (lines + (0..<30).map { "channel number\($0) general" }).joined(separator: "\n"),
            source: .accessibility
        )
        try shared.save(page)
        let sidebar = (0..<30).map { _ in "\(own.newWord()) \(own.newWord()) \(own.newWord())" }
        page.text = (lines + sidebar).joined(separator: "\n")
        page.windowTitle = ownTitle ?? title
        try own.save(page)
    }
}

@Test(arguments: [true, false], 1...6)
func onlyLinesWithTheWordDecideWhichPagesAreCopies(repeating: Bool, seed: Int) async throws {
    let pages = try SidebarPages(seed: UInt64(seed), repeating: repeating)
    defer { pages.remove() }
    for question in ["zoe", "budget", "the budget", "zoe budget"] {
        for limit in [5, 10, 20, 40] {
            let request = SearchRequest(query: question, mode: .keyword, limit: limit)
            let shared = try await SearchService(database: pages.shared.database, engine: nil)
                .search(request)
            let own = try await SearchService(database: pages.own.database, engine: nil)
                .search(request)
            #expect(shared.items.count == limit)
            #expect(
                PlainSearch.found(by: shared.items) == PlainSearch.found(by: own.items),
                "seed \(seed), \(question), limit \(limit)"
            )
        }
    }
}
