import Foundation
import RecallCore
import RecallKit
import RecallStorage

public struct HideRule: Sendable, CustomStringConvertible {
    public struct Span: Sendable {
        let bundleID: String
        let start: Date
        let end: Date
    }

    public var bundleIDs: Set<String> = []
    public var hosts: Set<String> = []
    public var spans: [Span] = []

    public init() {}

    public var isEmpty: Bool { bundleIDs.isEmpty && hosts.isEmpty && spans.isEmpty }
    public var description: String { "\(bundleIDs) \(hosts) \(spans)" }

    public var filter: ShareFilter {
        ShareFilter(
            bundleIDs: bundleIDs.sorted(),
            hosts: hosts.sorted(),
            intervals: spans.map { .init(bundleID: $0.bundleID, start: $0.start, end: $0.end) }
        )
    }

    public func hides(_ page: Moment) -> Bool {
        guard !isEmpty else { return false }
        if let end = page.updatedAt, end < page.timestamp { return true }
        if page.bundleID == OwnApp.bundleID || bundleIDs.contains(page.bundleID) { return true }
        if let host = page.url.flatMap(URL.init)?.host, hosts.contains(host) { return true }
        let end = max(page.timestamp, page.updatedAt ?? page.timestamp)
        return spans.contains {
            $0.bundleID == page.bundleID && $0.start <= end && page.timestamp < $0.end
        }
    }
}

public enum PlainSearch {
    public static func key(_ source: SearchItem.Source) -> String {
        switch source {
        case .screen(let page): "screen \(page.id)"
        case .audio(let line): "speech \(line.id ?? -1)"
        }
    }

    public static func lastSeen(_ source: SearchItem.Source) -> Date {
        switch source {
        case .screen(let page): max(page.timestamp, page.updatedAt ?? page.timestamp)
        case .audio(let line): line.startedAt
        }
    }

    public static func rows(
        in database: RecallDatabase,
        hiding rule: HideRule = HideRule()
    ) throws -> [SearchItem.Source] {
        let pages = try database.moments.moments(from: .distantPast, to: .distantFuture)
        let lines = try database.transcripts.segments(from: .distantPast, to: .distantFuture)
        return pages.filter { !rule.hides($0) }.map(SearchItem.Source.screen)
            + lines.map(SearchItem.Source.audio)
    }

    public static func fits(_ source: SearchItem.Source, _ request: SearchRequest) -> Bool {
        let start: Date
        switch source {
        case .screen(let page):
            guard request.kind != .audio, request.speaker == nil else { return false }
            if let app = request.app {
                guard page.appName.lowercased() == app.lowercased() || page.bundleID == app else {
                    return false
                }
            } else if page.bundleID == OwnApp.bundleID {
                return false
            }
            start = page.timestamp
        case .audio(let line):
            guard request.kind != .screen, request.app == nil else { return false }
            if let speaker = request.speaker, line.speaker?.lowercased() != speaker.lowercased() {
                return false
            }
            start = line.startedAt
        }
        return start >= request.since ?? .distantPast && start < request.until ?? .distantFuture
    }

    public static func hasEveryWord(of query: String, in source: SearchItem.Source) -> Bool {
        let known = Set(texts(source).flatMap(words))
        return query.split(separator: " ").allSatisfy { part in
            guard let word = words(String(part)).first else { return true }
            return part.hasSuffix("*")
                ? known.contains { $0.hasPrefix(word) } : known.contains(word)
        }
    }

    private static func texts(_ source: SearchItem.Source) -> [String] {
        switch source {
        case .screen(let page): [page.text, page.windowTitle, page.appName, page.url ?? ""]
        case .audio(let line): [line.text, line.speaker ?? ""]
        }
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    public static func found(by items: [SearchItem]) -> [String] {
        items.flatMap { item in
            [key(item.source)] + item.groupedScreenIDs.map { "screen \($0)" }
        }
    }

    public static func inLonelyWindows(_ rows: [SearchItem.Source]) -> Set<String> {
        var windows: [[String]: Int] = [:]
        func window(_ page: Moment) -> [String] { [page.appName, page.windowTitle] }
        for case .screen(let page) in rows { windows[window(page), default: 0] += 1 }
        return Set(
            rows.filter { row in
                guard case .screen(let page) = row else { return true }
                return windows[window(page)] == 1
            }.map(key)
        )
    }

    public struct Order {
        public var compared = 0
        public var wrong: [String] = []
    }

    public static func order(
        of joint: [SearchItem],
        alone lists: [[SearchItem]],
        rows: [SearchItem.Source],
        onlyNewer: Bool = false
    ) -> Order {
        let lonely = inLonelyWindows(rows)
        let alone = lists.joined().filter { $0.similar == 0 && lonely.contains(key($0.source)) }
        let shown = Dictionary(
            joint.enumerated().map { (key($0.element.source), $0.offset) },
            uniquingKeysWith: min
        )
        var order = Order()
        for worse in alone {
            guard let place = shown[key(worse.source)] else { continue }
            for better in alone where better.score > worse.score {
                if onlyNewer, lastSeen(better.source) <= lastSeen(worse.source) { continue }
                order.compared += 1
                if shown[key(better.source)] ?? .max > place {
                    order.wrong.append("\(key(worse.source)) before \(key(better.source))")
                }
            }
        }
        return order
    }

    public static func count(of word: String, in source: SearchItem.Source) -> (
        matches: Int, all: Int
    ) {
        let known = texts(source).flatMap(words)
        return (known.count { $0 == word }, known.count)
    }

    public static func strangeWords(in snippet: String, of source: SearchItem.Source) -> [String] {
        let own = Set(texts(source).flatMap(words))
        return words(snippet).filter { word in
            word.count == RandomHistory.wordLength && word.hasPrefix("q") && word.hasSuffix("x")
                && !own.contains(word)
        }
    }

    public static func isCopy(_ row: SearchItem.Source, of other: SearchItem.Source) -> Bool {
        switch (row, other) {
        case (.screen(let page), .screen(let shown)):
            page.text == shown.text
        case (.audio(let line), .audio(let shown)): line.text == shown.text
        default: false
        }
    }
}

extension RandomHistory {
    public mutating func hideRules() -> [HideRule] {
        var app = HideRule()
        app.bundleIDs = [pick(["example.chat", "example.notes"])]
        var site = HideRule()
        site.hosts = ["bank.example"]
        var span = HideRule()
        let edge = pick(pages)
        let end = edge.timestamp.addingTimeInterval(pick([0, 1, 86_400, 864_000]))
        span.spans = ["example.notes", "example.browser"].map {
            .init(bundleID: $0, start: end.addingTimeInterval(-864_000), end: end)
        }
        return [HideRule(), app, site, span]
    }
}
