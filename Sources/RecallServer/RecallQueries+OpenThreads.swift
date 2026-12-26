import Foundation
import RecallCore
import RecallKit
import RecallStorage

extension RecallQueries {
    static let openThreadSpan: TimeInterval = 3_600
    static let openThreadMaxSpan: TimeInterval = 14_400

    public func openThreads(_ parameters: QueryParameters) throws -> String {
        try underCurrentRules { try $0.builtOpenThreads(parameters) }
    }

    private func builtOpenThreads(_ parameters: QueryParameters) throws -> String {
        try parameters.requireOnly(["since", "until"])
        let range = try parameters.timeRange(defaultSpan: Self.openThreadSpan)
        guard range.until.timeIntervalSince(range.since) <= Self.openThreadMaxSpan else {
            throw APIError.badRequest("since must be at most 4h before until.")
        }
        let speech = try database.transcripts.segments(
            startedFrom: range.since,
            to: range.until,
            withTextOnly: true
        )
        let moments = try database.moments.moments(
            from: range.since,
            to: range.until,
            newestFirst: true
        )
        let found = try searches(
            from: range.since,
            to: range.until.addingTimeInterval(Self.searchWindow),
            limit: 1_000,
            repeats: true
        )
        return OpenThreadFinder.note(
            speech: speech,
            moments: moments,
            searches: found,
            timeZone: .current
        )
    }
}
