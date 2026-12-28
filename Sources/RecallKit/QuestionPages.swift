import Foundation
import RecallStorage

package struct QuestionPages: Sendable {
    package var items: [SearchItem] = []
    package var places = 0
    private static let fewestForTwoPlaces = 10

    package init(
        in database: RecallDatabase,
        for request: SearchRequest,
        among rows: QuestionRows,
        behind others: Int
    ) throws {
        let pages = try database.pages(among: rows, for: request)
        guard let newest = pages.first else { return }
        let older = pages.dropFirst()
        let elsewhere =
            older.first { $0.app != newest.app } ?? older.first { $0.title != newest.title }
        places = elsewhere == nil || request.limit < Self.fewestForTwoPlaces ? 1 : 2
        let first = [newest, elsewhere].compactMap { $0 }
        let room = max(places, request.limit - others)
        items = try database.items(
            (first + Self.otherWindowsFirst(pages, after: first)).prefix(room),
            withQuestion: request.query
        )
    }

    private static func otherWindowsFirst(
        _ pages: [QuestionPage],
        after first: [QuestionPage]
    ) -> [QuestionPage] {
        var seen = Set(first.map(\.window))
        var windows: [QuestionPage] = []
        var repeats: [QuestionPage] = []
        for page in pages where !first.contains(page) {
            if seen.insert(page.window).inserted {
                windows.append(page)
            } else {
                repeats.append(page)
            }
        }
        return windows + repeats
    }
}

extension RecallDatabase {
    package func rows(withQuestion request: SearchRequest) throws -> QuestionRows {
        QuestionRows(
            moments: request.searchesScreen
                ? try moments.rowIDs(withQuestion: request.query) : [],
            transcripts: request.searchesAudio
                ? try transcripts.rowIDs(withQuestion: request.query) : []
        )
    }

    fileprivate func pages(
        among rows: QuestionRows,
        for request: SearchRequest
    ) throws -> [QuestionPage] {
        let screens = try moments.pages(
            among: rows.moments,
            app: request.app,
            since: request.since,
            until: request.until,
            mentioning: request.titleOrURLContains
        )
        let speech = try transcripts.pages(
            among: rows.transcripts,
            since: request.since,
            until: request.until,
            speaker: request.speaker
        )
        return (screens + speech).sorted { ($0.time, $0.row) > ($1.time, $1.row) }
    }

    fileprivate func items(
        _ pages: some Collection<QuestionPage>,
        withQuestion text: String
    ) throws -> [SearchItem] {
        let screens = try moments.hits(
            withQuestion: text,
            among: pages.filter { !$0.isSpeech }.map(\.row)
        )
        let speech = try transcripts.hits(
            withQuestion: text,
            among: pages.filter(\.isSpeech).map(\.row)
        )
        let items = pages.compactMap { page -> SearchItem? in
            if page.isSpeech {
                guard let hit = speech[page.row] else { return nil }
                return Self.item(.audio(hit.record), hit.snippet)
            }
            guard let hit = screens[page.row] else { return nil }
            return Self.item(.screen(hit.moment), hit.snippet)
        }
        return Diversify.groupSpeech(Diversify.apply(items))
    }

    private static func item(_ source: SearchItem.Source, _ snippet: String) -> SearchItem {
        SearchItem(source: source, snippet: snippet, score: 0, foundBy: [.keyword])
    }
}
