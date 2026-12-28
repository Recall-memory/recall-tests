import Foundation
import RecallCore
import RecallStorage

public enum SearchMode: String, CaseIterable, Sendable, Codable {
    case hybrid
    case keyword
    case meaning
}

public enum SearchKind: String, CaseIterable, Sendable, Codable {
    case screen
    case audio
    case all
}

public struct SearchRequest: Equatable, Sendable {
    public var query: String
    package var phrase = false
    package var matchLastWordPrefix = false
    package var groupsRepeatedSpeech = false
    package var newerFirst = 0.0
    package var realMatchesFirst = false
    package var askedAt: Date?
    package var looksAgainWithoutFillers = false
    package var looseWords: LooseWords?
    package var question: QuestionRows?
    public var answerLines = false
    package var excerptLength: Int?
    public var mode: SearchMode
    public var kind: SearchKind
    public var app: String?
    public var speaker: String?
    public var since: Date?
    public var until: Date?
    public var limit: Int
    public var titleOrURLContains: [String]

    public init(
        query: String,
        mode: SearchMode = .hybrid,
        kind: SearchKind = .all,
        app: String? = nil,
        speaker: String? = nil,
        since: Date? = nil,
        until: Date? = nil,
        limit: Int = 20,
        titleOrURLContains: [String] = []
    ) {
        self.query = query
        self.mode = mode
        self.kind = kind
        self.app = app
        self.speaker = speaker
        self.since = since
        self.until = until
        self.limit = limit
        self.titleOrURLContains = titleOrURLContains
    }

    var hasWords: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var searchesScreen: Bool { kind == .screen || (kind == .all && (speaker == nil || app != nil)) }
    var searchesAudio: Bool {
        titleOrURLContains.isEmpty
            && (kind == .audio || (kind == .all && (app == nil || speaker != nil)))
    }

    func keeps(_ moment: Moment) -> Bool {
        guard !titleOrURLContains.isEmpty else { return true }
        return titleOrURLContains.contains { word in
            [moment.windowTitle, moment.url ?? ""].contains {
                $0.range(of: word, options: .caseInsensitive) != nil
            }
        }
    }

    var vectorFilter: VectorFilter {
        VectorFilter(app: app, speaker: speaker, since: since, until: until)
    }
}

public struct SearchItem: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case screen(Moment)
        case audio(TranscriptRecord)
    }

    public var source: Source
    public var snippet: String
    public var score: Double
    public var foundBy: Set<SearchMode>
    public var similar: Int
    package var groupedScreenIDs: [UUID] = []
    package var belowFloor = false

    public init(
        source: Source,
        snippet: String,
        score: Double,
        foundBy: Set<SearchMode>,
        similar: Int = 0
    ) {
        self.source = source
        self.snippet = snippet
        self.score = score
        self.foundBy = foundBy
        self.similar = similar
    }

    public var time: Date {
        switch source {
        case .screen(let moment): moment.timestamp
        case .audio(let record): record.startedAt
        }
    }
}

public struct SearchResponse: Equatable, Sendable {
    public var items: [SearchItem]
    public var mode: SearchMode
    public var note: String?

    public init(items: [SearchItem], mode: SearchMode, note: String? = nil) {
        self.items = items
        self.mode = mode
        self.note = note
    }
}
