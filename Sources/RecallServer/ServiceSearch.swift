import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage

public struct ServiceSearch: SearchProviding {
    private let database: RecallDatabase
    let engine: (any EmbeddingEngine)?
    private let isReady: @Sendable () -> Bool
    private let unavailableReason: @Sendable () -> String
    private let repeatedLines = RepeatedLines()
    static let missingWordNote =
        "Some results may lack one word of the question. Check that they are about the same thing."
    var hasExcerptTime: @Sendable (ContinuousClock.Instant) -> Bool = {
        $0.duration(to: .now) < .seconds(2)
    }
    var readLines: @Sendable (Moment, SearchRequest, String) -> String? = {
        AnswerLines.excerpt(of: $0.text, for: $1.query, preserving: $2)
    }

    public init(
        database: RecallDatabase,
        engine: (any EmbeddingEngine)?,
        isReady: @escaping @Sendable () -> Bool = { true },
        unavailableReason: @escaping @Sendable () -> String = { "Meaning search is off." }
    ) {
        self.database = database
        self.engine = engine
        self.isReady = isReady
        self.unavailableReason = unavailableReason
    }

    public func reading(_ database: RecallDatabase) -> any SearchProviding {
        var search = ServiceSearch(
            database: database,
            engine: engine,
            isReady: isReady,
            unavailableReason: unavailableReason
        )
        search.hasExcerptTime = hasExcerptTime
        search.readLines = readLines
        return search
    }

    private var readyEngine: (any EmbeddingEngine)? { isReady() ? engine : nil }

    public var supportedModes: [SearchMode] {
        readyEngine == nil ? [.hybrid, .keyword] : [.hybrid, .keyword, .meaning]
    }

    public var meaningNote: String? {
        readyEngine == nil ? unavailableReason() : nil
    }

    public func search(_ asked: SearchRequest) async throws -> SearchReply {
        var request = asked
        var answer: SearchResponse
        var added = 0
        do {
            let rows = try rowsWithTheQuestion(asked)
            if !rows.isEmpty { request.question = rows }
            answer = try await localSearch(request)
            if let again = Self.withoutFillers(request, after: answer) {
                let found = try await localSearch(again).items
                if !found.isEmpty {
                    request = again
                    answer.items = found
                    let kept = answer.note == SearchService.weakMatchNote ? nil : answer.note
                    let missing = again.looseWords?.mayMissOne == true ? Self.missingWordNote : nil
                    let notes = [missing, kept].compactMap { $0 }
                    answer.note = notes.isEmpty ? nil : notes.joined(separator: " ")
                }
            }
            if !rows.isEmpty {
                if answer.items.allSatisfy(\.belowFloor) {
                    request = asked
                    answer = try await localSearch(asked)
                } else {
                    let pages = try QuestionPages(
                        in: database,
                        for: asked,
                        among: rows,
                        behind: answer.items.count
                    )
                    let kept = max(1, asked.limit - pages.places)
                    answer.items = Array(answer.items.prefix(kept))
                    let behind = pages.items.prefix(asked.limit - answer.items.count)
                    answer.items += behind
                    added = behind.count
                }
            }
        } catch let error as SearchError {
            throw APIError.badRequest(error.description)
        }
        let started = ContinuousClock.now
        var reply = SearchReply(
            mode: answer.mode,
            results: try answer.items.map { item in
                var result = Self.result(item)
                if request.excerptLength != nil {
                    try Task.checkCancellation()
                    guard hasExcerptTime(started) else {
                        result.snippet = MCPTools.withheldSnippet
                        return result
                    }
                }
                if request.answerLines, case .screen(let moment) = item.source,
                    let lines = readLines(moment, request, item.snippet)
                {
                    result.snippet = lines
                }
                if let length = request.excerptLength,
                    let safe = Self.replacement(
                        for: item,
                        shownSoFar: result.snippet,
                        request,
                        length: length
                    )
                {
                    result.snippet = safe
                }
                return result
            },
            note: answer.note
        )
        if request.answerLines, !request.phrase, answer.items.count - added == 1,
            let item = answer.items.first, item.foundBy.contains(.keyword),
            case .audio(let record) = item.source,
            Self.fitsSpeech(record.text, as: reply.results[0], in: reply)
        {
            reply.results[0].snippet = record.text
        }
        if request.excerptLength != nil {
            let present = try database.present(answer.items.map(\.source))
            reply.results = zip(answer.items, reply.results)
                .filter { present.has($0.0.source) }.map(\.1)
        }
        return reply
    }

    private func rowsWithTheQuestion(_ request: SearchRequest) throws -> QuestionRows {
        guard request.looksAgainWithoutFillers, request.mode == .hybrid, !request.phrase,
            WholeQuestion.isAsked(request.query)
        else { return QuestionRows() }
        return try database.rows(withQuestion: request)
    }

    private static func withoutFillers(
        _ request: SearchRequest,
        after answer: SearchResponse
    ) -> SearchRequest? {
        guard request.looksAgainWithoutFillers, request.mode == .hybrid, !request.phrase,
            answer.items.allSatisfy(\.belowFloor)
        else { return nil }
        let question = AskQuestion(request.query, now: request.askedAt ?? Date(), zone: .current)
        let terms = question.phrases + question.terms
        let leftOut = AskQuestion.fold(request.query).contains { word in
            word != "s" && AskQuestion.isFiller(word)
                && !terms.contains { term in
                    term.pieces.contains(word)
                        || (term.prefix && term.pieces.contains(where: word.hasPrefix))
                }
        }
        guard !terms.isEmpty, leftOut else { return nil }
        var again = request
        again.query = terms.map(\.shown).joined(separator: " ")
        again.mode = .keyword
        again.looseWords = LooseWords(
            all: question.phrases.map(\.search),
            most: question.terms.map(\.search)
        )
        return again
    }

    private static func replacement(
        for item: SearchItem,
        shownSoFar: String,
        _ request: SearchRequest,
        length: Int
    ) -> String? {
        var excerpt = PageExcerpt(query: request.query, phrase: request.phrase, length: length)
        switch item.source {
        case .screen(let moment):
            excerpt.answerLines = request.answerLines
            return excerpt.replacement(
                for: item.snippet,
                shownSoFar: shownSoFar,
                text: moment.text,
                title: moment.windowTitle,
                url: moment.url
            )
        case .audio(let record):
            return excerpt.replacement(for: item.snippet, text: record.text)
        }
    }

    private static func fitsSpeech(
        _ text: String,
        as hit: SearchResult,
        in reply: SearchReply
    ) -> Bool {
        let snippet = hit.snippet
        let alone = SearchReply(mode: reply.mode, results: [hit], note: reply.note)
        guard snippet.hasPrefix("…") || snippet.hasSuffix("…"), snippet.contains("**"),
            snippet.utf8.count <= MCPSearchPreview.budget, text.utf8.count <= snippet.utf8.count,
            text.count <= AnswerLines.maxCharacters, !text.contains("…"), !text.contains("**"),
            !text.contains("[REDACTED:"),
            MCPSearchLines.flat(text) == text, MCPSearchLines.flat(snippet) == snippet,
            hit.speaker.map({ MCPTools.outgoing($0) }) == hit.speaker,
            reply.note.map({ MCPTools.outgoing($0) }) == reply.note,
            let original = try? ServerJSON.encoder.encode(alone),
            original.count <= MCPSearchPreview.budget,
            let encoded = try? ServerJSON.encoder.encode(text)
        else { return false }
        return encoded.count == text.utf8.count + 2
    }

    public func localSearch(_ request: SearchRequest) async throws -> SearchResponse {
        try Task.checkCancellation()
        let service = SearchService(
            database: database,
            engine: readyEngine,
            unavailableReason: unavailableReason(),
            repeatedLines: repeatedLines
        )
        let answer = try await service.search(request)
        try Task.checkCancellation()
        return answer
    }

    static func result(_ item: SearchItem) -> SearchResult {
        switch item.source {
        case .screen(let moment):
            SearchResult(
                kind: .screen,
                startedAt: moment.timestamp,
                endedAt: moment.updatedAt,
                snippet: item.snippet,
                app: moment.appName,
                windowTitle: moment.windowTitle,
                url: moment.url
            )
        case .audio(let record):
            SearchResult(
                kind: .audio,
                startedAt: record.startedAt,
                endedAt: record.endedAt,
                snippet: item.snippet,
                speaker: record.speaker,
                stream: record.stream.rawValue
            )
        }
    }
}

extension ServiceSearch {
    public static func installed(
        database: RecallDatabase,
        dataDirectory: URL,
        quietLimit: Duration? = nil
    ) -> ServiceSearch {
        guard let setup = try? MeaningSetup.load(dataDirectory: dataDirectory) else {
            return ServiceSearch(database: database, engine: nil)
        }
        return installed(database: database, setup: setup, quietLimit: quietLimit)
    }

    static func installed(
        database: RecallDatabase,
        setup: MeaningSetup,
        quietLimit: Duration? = nil
    ) -> ServiceSearch {
        ServiceSearch(
            database: database,
            engine: setup.installedEngine(quietLimit: quietLimit),
            isReady: { setup.folder.isDownloaded(setup.model) },
            unavailableReason: { setup.unavailableReason }
        )
    }
}
