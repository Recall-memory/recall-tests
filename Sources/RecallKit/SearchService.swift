import Foundation
import RecallCore
import RecallEmbeddings
import RecallStorage

public struct SearchService: Sendable {
    static let candidateFactor = 3
    static let speechLead: Float = 0.03
    package static let maximumReads = 3
    public static let weakMatchNote =
        "No close match. These are only the nearest by meaning and may be unrelated."

    package static let nothingIndexedNote =
        "Nothing is indexed for meaning search yet. Keep Recall.app open and it does this by itself."

    private let database: RecallDatabase
    private let engine: (any EmbeddingEngine)?
    private let unavailableReason: String
    private let repeatedLines: RepeatedLines
    var beforeCheck: (@Sendable () throws -> Void)?

    public init(
        database: RecallDatabase,
        engine: (any EmbeddingEngine)?,
        unavailableReason: String = "Meaning search is off.",
        repeatedLines: RepeatedLines = RepeatedLines()
    ) {
        self.database = database
        self.engine = engine
        self.unavailableReason = unavailableReason
        self.repeatedLines = repeatedLines
    }

    public func search(_ request: SearchRequest) async throws -> SearchResponse {
        var mode: SearchMode = request.phrase ? .keyword : request.mode
        var note: String?
        if mode != .keyword, engine == nil {
            guard mode == .hybrid else { throw SearchError.meaningUnavailable(unavailableReason) }
            mode = .keyword
            note = "Keyword search only. \(unavailableReason)"
        }
        var query: [Float]?
        if mode != .keyword, let engine, request.hasWords {
            try Task.checkCancellation()
            do {
                query = try await engine.embed([request.query], as: .query).first
            } catch {
                note = try Self.keywordNote(after: error, mode: mode)
                mode = .keyword
            }
        }
        var reads = 0
        while true {
            try Task.checkCancellation()
            let (lists, found) = try read(request, query: query, mode: mode, note: note)
            var answer = found
            reads += 1
            let sources = lists.sources
            try beforeCheck?()
            let present = try database.present(sources)
            if sources.allSatisfy(present.has) { return answer }
            if reads == Self.maximumReads {
                answer.items.removeAll { !present.has($0.source) }
                return answer
            }
        }
    }

    private static func keywordNote(after error: any Error, mode: SearchMode) throws -> String {
        guard mode == .hybrid, !(error is CancellationError) else { throw error }
        try Task.checkCancellation()
        return "Keyword search only. Meaning search failed."
    }

    private func read(
        _ request: SearchRequest,
        query: [Float]?,
        mode: SearchMode,
        note: String?
    ) throws -> (ResultLists, SearchResponse) {
        var mode = mode
        var note = note
        var lists = ResultLists()
        if mode != .meaning {
            try addKeywordResults(for: request, to: &lists)
        }
        if mode != .keyword, let engine {
            do {
                var combined = lists
                if let query {
                    try addMeaningResults(for: request, query: query, engine: engine, to: &combined)
                }
                let indexed = try database.embeddings.hasIndexedContent(model: engine.modelID)
                lists = combined
                if !indexed {
                    note = Self.nothingIndexedNote
                }
            } catch {
                note = try Self.keywordNote(after: error, mode: mode)
                mode = .keyword
            }
        }
        let items = lists.fused(
            limit: request.limit,
            groupingSpeech: request.groupsRepeatedSpeech,
            query: request.query,
            newerFirst: request.newerFirst,
            lastWordUnfinished: Self.looksForLongerWords(request),
            realMatchesFirst: request.realMatchesFirst,
            now: request.askedAt ?? Date()
        )
        if note == nil, lists.onlyWeakMatches(items) {
            note = Self.weakMatchNote
        }
        return (lists, SearchResponse(items: items, mode: mode, note: note))
    }

    private func addKeywordResults(for request: SearchRequest, to lists: inout ResultLists) throws {
        let candidates = Self.candidates(for: request)
        let keywords =
            request.matchLastWordPrefix && !request.phrase ? request.query + "*" : request.query
        let words = request.phrase ? "" : request.query
        if request.searchesScreen {
            let hits = try screenHits(keywords, candidates, for: request)
            lists.add(
                hits.best.map { (.screen($0.moment), $0.snippet) },
                foundBy: .keyword,
                query: words
            )
            lists.addUnranked(hits.newest.map { (.screen($0.moment), $0.snippet) })
            let sources = (hits.best + hits.newest).map { SearchItem.Source.screen($0.moment) }
            if missesWholeWords(sources, best: hits.best.count, for: request) {
                let whole = try database.moments.search(
                    request.query,
                    limit: request.limit,
                    app: request.app,
                    since: request.since,
                    until: request.until,
                    mentioning: request.titleOrURLContains
                )
                lists.addUnranked(whole.map { (.screen($0.moment), $0.snippet) })
            }
        }
        try Task.checkCancellation()
        if request.searchesAudio {
            let hits = try speechHits(keywords, candidates, for: request)
            lists.add(
                hits.best.map { (.audio($0.record), $0.snippet) },
                foundBy: .keyword,
                query: words
            )
            lists.addUnranked(hits.newest.map { (.audio($0.record), $0.snippet) })
            let sources = (hits.best + hits.newest).map { SearchItem.Source.audio($0.record) }
            if missesWholeWords(sources, best: hits.best.count, for: request) {
                let whole = try database.transcripts.search(
                    request.query,
                    limit: request.limit,
                    since: request.since,
                    until: request.until,
                    speaker: request.speaker
                )
                lists.addUnranked(whole.map { (.audio($0.record), $0.snippet) })
            }
        }
    }

    private func missesWholeWords(
        _ found: [SearchItem.Source],
        best: Int,
        for request: SearchRequest
    ) -> Bool {
        guard request.realMatchesFirst, best == Self.candidates(for: request),
            Self.looksForLongerWords(request), SearchQuery.looksUpLastWord(of: request.query),
            let word = NewerFirst.lastWord(of: request.query)
        else { return false }
        var whole = 0
        for source in found where NewerFirst.has(word, in: source) {
            whole += 1
            if whole == request.limit { return false }
        }
        return true
    }

    private static func looksForLongerWords(_ request: SearchRequest) -> Bool {
        request.matchLastWordPrefix && !request.phrase
            && SearchQuery.looksUpLastWord(of: request.query + "*")
    }

    private func screenHits(
        _ keywords: String,
        _ candidates: Int,
        for request: SearchRequest
    ) throws -> BestAndNewest<SearchHit> {
        guard request.newerFirst > 0 || request.looseWords != nil else {
            return BestAndNewest(
                best: try database.moments.search(
                    keywords,
                    limit: candidates,
                    app: request.app,
                    since: request.since,
                    until: request.until,
                    mentioning: request.titleOrURLContains,
                    phrase: request.phrase,
                    leavingOut: request.question?.moments ?? []
                )
            )
        }
        return try database.moments.bestAndNewest(
            keywords,
            loosely: request.looseWords,
            best: candidates,
            newest: request.limit,
            app: request.app,
            since: request.since,
            until: request.until,
            mentioning: request.titleOrURLContains,
            phrase: request.phrase,
            leavingOut: request.question?.moments ?? []
        )
    }

    private func speechHits(
        _ keywords: String,
        _ candidates: Int,
        for request: SearchRequest
    ) throws -> BestAndNewest<TranscriptHit> {
        guard request.newerFirst > 0 || request.looseWords != nil else {
            return BestAndNewest(
                best: try database.transcripts.search(
                    keywords,
                    limit: candidates,
                    since: request.since,
                    until: request.until,
                    speaker: request.speaker,
                    phrase: request.phrase,
                    leavingOut: request.question?.transcripts ?? []
                )
            )
        }
        return try database.transcripts.bestAndNewest(
            keywords,
            loosely: request.looseWords,
            best: candidates,
            newest: request.limit,
            since: request.since,
            until: request.until,
            speaker: request.speaker,
            phrase: request.phrase,
            leavingOut: request.question?.transcripts ?? []
        )
    }

    static func candidates(for request: SearchRequest) -> Int {
        max(request.limit * candidateFactor, request.limit * 2 + 40)
    }

    typealias Found = (similarity: Float, source: SearchItem.Source)

    private func addMeaningResults(
        for request: SearchRequest,
        query: [Float],
        engine: any EmbeddingEngine,
        to lists: inout ResultLists
    ) throws {
        let floor = MeaningSearch.weakMatchFloor(model: engine.modelID)
        let search = MeaningSearch(store: database.embeddings, model: engine.modelID)
        let candidates = Self.candidates(for: request)
        let filter = request.vectorFilter
        let leftOut = request.question ?? QuestionRows()
        var screens: [Found] = []
        var speech: [Found] = []
        if request.searchesScreen {
            let known = leftOut.moments
            let matches = try search.nearestMoments(
                to: query,
                filter: filter,
                limit: search.momentLimit(candidates, leavingOut: known.count)
            ).filter { !known.contains($0.ownerID) }.prefix(candidates)
            let moments = try database.moments.moments(rowIDs: matches.map(\.ownerID))
            let chrome = try repeatedLines.byApp(
                for: moments.values.filter { request.keeps($0) },
                in: database
            )
            screens = matches.compactMap { match in
                guard let moment = moments[match.ownerID], !moment.isEmptied, request.keeps(moment)
                else {
                    return nil
                }
                if let floor, match.similarity < floor { lists.markWeak(.screen(moment)) }
                lists.describe(.screen(moment)) {
                    let chunks = EmbeddingText.chunks(
                        of: moment,
                        maxCharacters: engine.maxCharacters,
                        chrome: chrome[EmbeddingIndexer.appKey(moment)] ?? []
                    )
                    return Self.snippet(chunks, match.chunk)
                }
                return (match.similarity, .screen(moment))
            }
        }
        if request.searchesAudio {
            let known = leftOut.transcripts
            let matches = try search.nearestTranscripts(
                to: query,
                filter: filter,
                limit: candidates + known.count
            ).filter { !known.contains($0.ownerID) }.prefix(candidates)
            let records = try database.transcripts.segments(ids: matches.map(\.ownerID))
            speech = matches.compactMap { match in
                guard let record = records[match.ownerID] else { return nil }
                if let floor, match.similarity < floor { lists.markWeak(.audio(record)) }
                lists.describe(.audio(record)) {
                    let chunks = EmbeddingText.chunks(
                        of: record,
                        maxCharacters: engine.maxCharacters
                    )
                    return Self.snippet(chunks, match.chunk)
                }
                return (match.similarity, .audio(record))
            }
        }
        guard !lists.hasKeywordMatches else {
            lists.add(screens.map { ($0.source, "") }, foundBy: .meaning)
            lists.add(speech.map { ($0.source, "") }, foundBy: .meaning)
            return
        }
        if request.mode == .hybrid {
            let share = WordShare(request.query)
            screens = Self.rewarding(share, in: screens)
            speech = Self.rewarding(share, in: speech)
        }
        lists.add(Self.alternating(screens, speech).map { ($0.source, "") }, foundBy: .meaning)
    }

    private static func rewarding(_ share: WordShare, in matches: [Found]) -> [Found] {
        matches
            .map { match -> Found in
                (match.similarity + share.bonus(for: match.source), match.source)
            }
            .enumerated()
            .sorted { ($1.element.similarity, $0.offset) < ($0.element.similarity, $1.offset) }
            .map(\.element)
    }

    static func alternating(_ screens: [Found], _ speech: [Found]) -> [Found] {
        guard let screen = screens.first, let remark = speech.first else { return screens + speech }
        let speechLeads = remark.similarity > screen.similarity + speechLead
        let (closer, other) = speechLeads ? (speech, screens) : (screens, speech)
        return (0..<max(closer.count, other.count)).flatMap { index in
            [closer, other].compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
    }

    static func snippet(_ chunks: [String], _ index: Int) -> String {
        let picked = chunks.indices.contains(index) ? index : 0
        guard chunks.indices.contains(picked) else { return "" }
        let chunk = chunks[picked]
        let lines = chunk.split(separator: "\n", maxSplits: 1)
        let body = lines.count == 2 ? String(lines[1]) : chunk
        return body.count > 160 ? String(body.prefix(160)) + "…" : body
    }
}

public enum SearchError: Error, Equatable, CustomStringConvertible {
    case meaningUnavailable(String)

    public var description: String {
        switch self {
        case .meaningUnavailable(let reason): "Meaning search is not available. \(reason)"
        }
    }
}
