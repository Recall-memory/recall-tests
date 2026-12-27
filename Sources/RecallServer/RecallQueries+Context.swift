import Foundation
import RecallScreen

extension RecallQueries {
    static let defaultContextSpan: TimeInterval = 60
    static let maxContextSpan: TimeInterval = 600
    static let maxContextSegments = 200

    public func context(_ parameters: QueryParameters) throws -> ContextResponse {
        try underCurrentRules { try $0.builtContext(parameters) }
    }

    private func builtContext(_ parameters: QueryParameters) throws -> ContextResponse {
        try parameters.requireOnly(["at", "span"])
        guard let at = try parameters.time("at") else {
            throw APIError.badRequest("at is required: a time like 2026-11-28T14:30:00Z.")
        }
        let span = try contextSpan(parameters)
        let linkTime = at.addingTimeInterval(SegmentSaver.momentLinkAllowance)
        let moment = try database.moments.rowID(atOrBefore: linkTime).flatMap { rowID in
            try database.moments.moments(rowIDs: [rowID])[rowID]
        }
        let segments = try database.transcripts.segments(
            from: at.addingTimeInterval(-span),
            to: at.addingTimeInterval(span),
            withTextOnly: true
        )
        return ContextResponse(
            at: at,
            moment: moment.map { RecordEntry(moment: $0, headAndTail: false) },
            transcript: RecordPage(
                sorted: segments.map(RecordEntry.init(transcript:)),
                limit: Self.maxContextSegments
            )
        )
    }

    private func contextSpan(_ parameters: QueryParameters) throws -> TimeInterval {
        guard let text = try parameters.string("span") else { return Self.defaultContextSpan }
        guard let seconds = Int(text), seconds >= 1 else {
            throw APIError.badRequest("span must be a whole number of seconds, 1 or more.")
        }
        return min(TimeInterval(seconds), Self.maxContextSpan)
    }
}

public struct ContextResponse: Codable, Equatable, Sendable {
    public var at: Date
    public var moment: RecordEntry?
    public var transcript: RecordPage
}
