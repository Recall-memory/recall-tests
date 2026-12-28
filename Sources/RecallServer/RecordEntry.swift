import Foundation
import RecallCore
import RecallKit
import RecallStorage

public struct RecordEntry: Codable, Equatable, Sendable {
    public static let maxTextLength = TimelineText.limit
    public static let pageByteBudget = 6_000

    static func pageCount(of all: [RecordEntry], limit: Int, since: Date = .distantPast) -> Int {
        let end = min(limit, all.count)
        let encoder = ServerJSON.encoder
        var used = 0
        for (index, entry) in all.prefix(end).enumerated() {
            used += (try? encoder.encode(entry).count) ?? entry.text.utf8.count
            if used > pageByteBudget, index > 0 {
                let next = endOfSecond(all, from: index, before: end, since: since)
                return startOfSecond(all, at: next, since: since)
            }
        }
        return startOfSecond(all, at: end, since: since)
    }

    private func second(since: Date) -> TimeInterval {
        max(startedAt, since).timeIntervalSince1970.rounded(.down)
    }

    fileprivate static func startOfSecond(
        _ all: [RecordEntry],
        at end: Int,
        since: Date = .distantPast
    ) -> Int {
        guard end > 0, end < all.count else { return end }
        let second = all[end].second(since: since)
        var cut = end
        while cut > 0, all[cut - 1].second(since: since) == second {
            cut -= 1
        }
        return cut > 0 ? cut : endOfSecond(all, from: end, before: all.count, since: since)
    }

    private static func endOfSecond(
        _ all: [RecordEntry],
        from index: Int,
        before end: Int,
        since: Date
    ) -> Int {
        let second = all[index - 1].second(since: since)
        var cut = index
        while cut < end, all[cut].second(since: since) == second {
            cut += 1
        }
        return cut
    }

    public var kind: SearchResult.Kind
    public var startedAt: Date
    public var endedAt: Date?
    public var text: String
    public var truncated: Bool?
    public var app: String?
    public var windowTitle: String?
    public var sameWindow: Bool?
    public var url: String?
    public var speaker: String?
    public var stream: String?

    init(moment: Moment, headAndTail: Bool = true) {
        kind = .screen
        startedAt = moment.timestamp
        endedAt = moment.updatedAt
        if moment.text.count <= Self.maxTextLength {
            text = moment.text
        } else if headAndTail {
            let masked = MCPTools.outgoing(moment.text)
            text = TimelineText.clip(masked)
            truncated = text != masked ? true : nil
        } else {
            text = String(moment.text.prefix(Self.maxTextLength))
            truncated = true
        }
        app = moment.appName
        windowTitle = moment.windowTitle
        url = moment.url
    }

    init(transcript: TranscriptRecord) {
        kind = .audio
        startedAt = transcript.startedAt
        endedAt = transcript.endedAt
        text = transcript.text
        speaker = transcript.speaker
        stream = transcript.stream.rawValue
    }
}

public struct RecordPage: Codable, Equatable, Sendable {
    public var entries: [RecordEntry]
    public var hasMore: Bool
    public var nextSince: Date?
    public var note: String?

    init(sorted all: [RecordEntry], limit: Int, budgetNote: String? = nil) {
        let count = RecordEntry.pageCount(of: all, limit: limit)
        entries = Array(all.prefix(count))
        hasMore = all.count > count
        nextSince =
            hasMore
            ? Date(
                timeIntervalSince1970: all[count].startedAt.timeIntervalSince1970.rounded(.down)
            ) : nil
        if hasMore, count < limit, count < RecordEntry.startOfSecond(all, at: min(limit, all.count))
        {
            note = budgetNote
        }
    }
}

public struct TimelinePage: Codable, Equatable, Sendable {
    public var entries: [RecordEntry]
    public var hasMore: Bool
    public var nextUntil: Date?

    init(newestFirst all: [RecordEntry], limit: Int, since: Date) {
        let count = RecordEntry.pageCount(of: all, limit: limit, since: since)
        entries = Array(all.prefix(count))
        hasMore = all.count > count
        let next = hasMore ? max(all[count].startedAt, since).timeIntervalSince1970 : nil
        nextUntil = next.map { Date(timeIntervalSince1970: $0.rounded(.down) + 1) }
    }
}

public struct SearchReply: Codable, Equatable, Sendable {
    public var mode: SearchMode
    public var results: [SearchResult]
    public var note: String?

    public init(mode: SearchMode, results: [SearchResult], note: String? = nil) {
        self.mode = mode
        self.results = results
        self.note = note
    }
}

public struct DigestResponse: Codable, Equatable, Sendable {
    public var date: String
    public var markdown: String
}
