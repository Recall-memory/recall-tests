import Foundation
import RecallCore
import RecallKit
import RecallServer
import RecallStorage

enum PanelRowKey: Hashable, Sendable {
    case screen(UUID)
    case audio(Int64?)
}

extension SearchItem {
    var rowKey: PanelRowKey {
        switch source {
        case .screen(let moment): .screen(moment.id)
        case .audio(let record): .audio(record.id)
        }
    }
}

private struct ShownRow: Hashable {
    let key: PanelRowKey
    let time: Date
}

extension SearchItem {
    fileprivate var shownRow: ShownRow { ShownRow(key: rowKey, time: time) }
}

struct PanelPage: Sendable {
    var items: [SearchItem] = []
    var similar: [PanelRowKey: Int] = [:]
    var mode: SearchMode
    var note: String?
    var next: PanelCursor?
}

struct LatestMark: Equatable, Sendable {
    var speech: TranscriptStore.Mark?
    var screen: RecentPosition?
    var pages: [Int64: Double] = [:]
    var pagesFrom = Date.distantPast

    func hasMore(than earlier: LatestMark?) -> Bool {
        guard let earlier else { return true }
        return (speech != nil && speech != earlier.speech)
            || pages.contains { earlier.pages[$0.key] != $0.value }
    }
}

struct LatestArrivals: Equatable, Sendable {
    var count = 0
    var more = false
}

struct LatestPage: Sendable {
    var page: PanelPage
    var arrivals: LatestArrivals
}

struct LatestCheck: Sendable {
    var shown: [SearchItem]
    var rows: [SearchItem]
}

extension PanelPage {
    fileprivate mutating func addSimilar(_ count: Int, to key: PanelRowKey) {
        if let index = items.lastIndex(where: { $0.rowKey == key }) {
            items[index].similar += count
        } else {
            similar[key, default: 0] += count
        }
    }

    func extend(_ rows: inout [SearchItem]) {
        for (key, added) in similar {
            if let index = rows.firstIndex(where: { $0.rowKey == key }) {
                rows[index].similar += added
            }
        }
        rows += items
    }
}

struct PanelCursor: Sendable {
    fileprivate struct Feed: Sendable {
        var after: RecentPosition?
        var done: Bool
    }

    fileprivate struct Ranked: Sendable {
        var seen: [PanelRowKey: Int] = [:]
        var depth: Int
        var shortCandidates: Int?

        mutating func alreadyShown(_ item: SearchItem, on page: inout PanelPage) -> Bool {
            var row: PanelRowKey? = seen[item.rowKey] == nil ? nil : item.rowKey
            var counted = seen[item.rowKey] ?? 0
            for id in item.groupedScreenIDs {
                guard let count = seen[.screen(id)] else { continue }
                row = row ?? .screen(id)
                counted += count
            }
            guard let row else { return false }
            let added = 1 + item.similar - counted
            if added > 0 {
                page.addSimilar(added, to: row)
                seen[row, default: 0] += added
            }
            return true
        }
    }

    fileprivate enum Order: Sendable {
        case recent(start: Date, end: Date, screens: Feed, audio: Feed)
        case ranked(Ranked)
    }

    fileprivate var request: SearchRequest
    fileprivate var order: Order
    fileprivate var folds: Folds
}

struct PanelSearch: Sendable {
    let context: CaptureContext
    let offloaded: OffloadedMedia?
    private let search: ServiceSearch
    private static let longestSave: TimeInterval = 300

    init(context: CaptureContext, search: ServiceSearch, offloaded: OffloadedMedia? = nil) {
        self.context = context
        self.offloaded = offloaded
        self.search = search
    }

    func results(_ request: RecallKit.SearchRequest) async throws -> RecallKit.SearchResponse {
        let page = try await page(request)
        return RecallKit.SearchResponse(items: page.items, mode: page.mode, note: page.note)
    }

    func page(_ request: RecallKit.SearchRequest) async throws -> PanelPage {
        try await settled {
            var request = request
            request.matchLastWordPrefix = request.completesLastWord
            request.query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
            request.limit = min(max(request.limit, 1), 100)
            request.newerFirst = NewerFirst.forPeople
            request.realMatchesFirst = true
            request.askedAt = request.askedAt ?? Date()
            if request.query.isEmpty && !request.phrase {
                return try recent(Self.recentCursor(request))
            }
            var answer = try await search.localSearch(request)
            if let note = answer.note, note != SearchService.weakMatchNote {
                if answer.mode == .keyword {
                    answer.note = "Showing keyword matches. Meaning search is unavailable."
                } else {
                    answer.note =
                        "Meaning search is still indexing. Try keyword search for recorded text."
                }
            }
            request.mode = answer.mode
            var ranked = PanelCursor.Ranked(depth: request.limit * 2)
            var folds = Folds(window: request.limit * 3)
            var page = PanelPage(mode: answer.mode, note: answer.note)
            for item in answer.items {
                ranked.seen[item.rowKey] = 1 + item.similar
                folds.place(item, on: &page)
            }
            if answer.items.count < request.limit {
                ranked.shortCandidates = Self.candidates(answer.items)
                if let probe = try? await rank(request, limit: ranked.depth) {
                    guard probe.candidates != ranked.shortCandidates else {
                        return page
                    }
                    ranked.depth *= 2
                    ranked.shortCandidates = probe.candidates
                }
            }
            page.next = PanelCursor(request: request, order: .ranked(ranked), folds: folds)
            return page
        }
    }

    func page(after cursor: PanelCursor) async throws -> PanelPage {
        try await settled {
            guard case .ranked(var ranked) = cursor.order else {
                return try recent(cursor)
            }
            var cursor = cursor
            let size = cursor.request.limit
            var page = PanelPage(mode: cursor.request.mode)
            while page.items.count < size {
                let limit = max(ranked.depth, ranked.seen.count + size)
                let answer = try await rank(cursor.request, limit: limit)
                var finished = true
                for item in answer.items {
                    if ranked.alreadyShown(item, on: &page) { continue }
                    guard page.items.count < size else {
                        finished = false
                        break
                    }
                    ranked.seen[item.rowKey] = 1 + item.similar
                    cursor.folds.place(item, on: &page)
                }
                if finished && answer.items.count < limit {
                    if ranked.shortCandidates == answer.candidates { return page }
                    ranked.shortCandidates = answer.candidates
                    ranked.depth = limit * 2
                } else {
                    ranked.shortCandidates = nil
                    ranked.depth = limit
                }
            }
            cursor.order = .ranked(ranked)
            page.next = cursor
            return page
        }
    }

    func present(_ rows: [SearchItem]) async throws -> PresentRows {
        try await detached(priority: .utility) {
            try context.database.present(rows.map(\.source))
        }
    }

    private func settled(
        _ read: @escaping @Sendable () async throws -> PanelPage
    ) async throws -> PanelPage {
        try await detached {
            for _ in 1..<SearchService.maximumReads {
                let page = try await read()
                let present = try context.database.present(page.items.map(\.source))
                if page.items.allSatisfy({ present.has($0.source) }) { return page }
                try Task.checkCancellation()
            }
            var page = try await read()
            let present = try context.database.present(page.items.map(\.source))
            page.items.removeAll { !present.has($0.source) }
            return page
        }
    }

    private func rank(
        _ request: SearchRequest,
        limit: Int
    ) async throws -> (items: [SearchItem], candidates: Int) {
        var deeper = request
        deeper.limit = limit
        let answer = try await search.localSearch(deeper)
        guard answer.mode == request.mode else { throw PanelSearchError.unavailable }
        return (answer.items, Self.candidates(answer.items))
    }

    private static func candidates(_ items: [SearchItem]) -> Int {
        items.reduce(0) { $0 + 1 + $1.similar }
    }

    func newestSpeech() async throws -> TranscriptStore.Mark? {
        try Task.checkCancellation()
        let task = Task.detached(priority: .utility) {
            do {
                return try context.database.transcripts.newestMark()
            } catch {
                throw PanelSearchError.unavailable
            }
        }
        return try await withTaskCancellationHandler {
            let answer = try await task.value
            try Task.checkCancellation()
            return answer
        } onCancel: {
            task.cancel()
        }
    }

    func latestMark(_ request: SearchRequest) async throws -> LatestMark {
        try await detached(priority: .utility) {
            let feeds = Self.feeds(request)
            var mark = LatestMark()
            if feeds.audio { mark.speech = try context.database.transcripts.newestMark() }
            if feeds.screens {
                let end = request.until ?? Date()
                mark.screen = try context.database.moments.recentMoments(
                    from: max(request.since ?? .distantPast, end.addingTimeInterval(-60)),
                    to: end,
                    app: request.app,
                    before: nil,
                    limit: 1
                ).first?.position
            }
            return mark
        }
    }

    func savedMark(
        _ request: SearchRequest,
        after earlier: LatestMark? = nil
    ) async throws -> LatestMark {
        try await detached(priority: earlier == nil ? .userInitiated : .utility) {
            let feeds = Self.feeds(request)
            let now = Date()
            var mark = LatestMark(pagesFrom: now.addingTimeInterval(-Self.longestSave))
            if feeds.audio { mark.speech = try context.database.transcripts.newestMark() }
            if feeds.screens {
                let start = min(earlier?.pagesFrom ?? mark.pagesFrom, mark.pagesFrom)
                let pages = try context.database.moments.lastSeen(
                    from: start,
                    through: now,
                    app: request.app
                )
                for page in pages { mark.pages[page.row] = page.time }
            }
            return mark
        }
    }

    func latest(_ request: SearchRequest, over shown: [SearchItem]) async throws -> LatestPage {
        let page = try await page(request)
        return try await detached(priority: .utility) {
            LatestPage(page: page, arrivals: Self.arrivals(in: page, over: shown))
        }
    }

    func stillShown(
        _ shown: [SearchItem],
        with rows: [SearchItem],
        for request: SearchRequest
    ) async throws -> LatestCheck {
        try await detached {
            let database = context.database
            var ids: [Int64] = []
            var rowIDs: [Int64] = []
            for item in shown + rows {
                switch item.source {
                case .audio(let record):
                    if let id = record.id { ids.append(id) }
                case .screen(let moment):
                    try Task.checkCancellation()
                    if let rowID = try database.moments.rowID(for: moment.id) {
                        rowIDs.append(rowID)
                    }
                }
            }
            var speech: [Int64: TranscriptRecord] = [:]
            for start in stride(from: 0, to: ids.count, by: 400) {
                try Task.checkCancellation()
                let chunk = Array(ids[start..<min(start + 400, ids.count)])
                speech.merge(try database.transcripts.segments(ids: chunk)) { _, new in new }
            }
            var screens: [UUID: Moment] = [:]
            for start in stride(from: 0, to: rowIDs.count, by: 400) {
                try Task.checkCancellation()
                let chunk = Array(rowIDs[start..<min(start + 400, rowIDs.count)])
                for moment in try database.moments.moments(rowIDs: chunk).values {
                    screens[moment.id] = moment
                }
            }
            let stored = (speech: speech, screens: screens)
            return LatestCheck(
                shown: shown.compactMap { current($0, in: stored, for: request) },
                rows: rows.compactMap { current($0, in: stored, for: request) }
            )
        }
    }

    private func current(
        _ item: SearchItem,
        in stored: (speech: [Int64: TranscriptRecord], screens: [UUID: Moment]),
        for request: SearchRequest
    ) -> SearchItem? {
        var item = item
        switch item.source {
        case .audio(let record):
            guard let id = record.id, let now = stored.speech[id], !now.text.isEmpty,
                now.startedAt == record.startedAt, now.stream == record.stream
            else { return nil }
            if let speaker = request.speaker,
                now.speaker?.caseInsensitiveCompare(speaker) != .orderedSame
            {
                return nil
            }
            if now != record {
                item.source = .audio(now)
                item.snippet = snippet(now.text)
            }
        case .screen(let moment):
            guard let now = stored.screens[moment.id], !now.isEmptied else { return nil }
            if now != moment {
                item.source = .screen(now)
                item.snippet = snippet(now.text)
            }
        }
        return item
    }

    static func merge(_ rows: [SearchItem], into shown: [SearchItem]) -> [SearchItem] {
        guard let oldest = shown.last else { return rows }
        let known = Set(shown.map(\.shownRow))
        var added = rows.filter { $0.time > oldest.time && !known.contains($0.shownRow) }[...]
        var items: [SearchItem] = []
        for item in shown {
            while let next = added.first, next.time >= item.time {
                items.append(next)
                added.removeFirst()
            }
            items.append(item)
        }
        return items
    }

    static func arrivals(in page: PanelPage, over shown: [SearchItem]) -> LatestArrivals {
        let known = Set(shown.map(\.shownRow))
        let reach = page.items.lastIndex { known.contains($0.shownRow) }
        var folds = Folds(window: .max)
        for item in shown.prefix(max(page.items.count, 1) * 3) {
            _ = folds.representative(for: item)
        }
        let newest = reach == nil ? shown.first?.time : nil
        var arrivals = LatestArrivals()
        for item in page.items[..<(reach ?? page.items.count)]
        where !known.contains(item.shownRow) {
            if let newest, item.time <= newest { continue }
            if folds.representative(for: item) == nil { arrivals.count += 1 }
        }
        arrivals.more = arrivals.count > 0 && reach == nil && page.next != nil
        return arrivals
    }

    func filters() async throws -> (apps: [String], speakers: [String]) {
        try Task.checkCancellation()
        let task = Task.detached(priority: .utility) {
            do {
                try Task.checkCancellation()
                let apps = try context.database.moments.appNames(limit: 100)
                try Task.checkCancellation()
                let speakers = try context.database.transcripts.speakerNames(limit: 100)
                return (apps: apps, speakers: speakers)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PanelSearchError.unavailable
            }
        }
        return try await withTaskCancellationHandler {
            let answer = try await task.value
            try Task.checkCancellation()
            return answer
        } onCancel: {
            task.cancel()
        }
    }

    private func detached<Answer: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ work: @escaping @Sendable () async throws -> Answer
    ) async throws -> Answer {
        try Task.checkCancellation()
        let task = Task.detached(priority: priority) {
            try Task.checkCancellation()
            do {
                return try await work()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as PanelSearchError {
                throw error
            } catch is SearchError {
                throw PanelSearchError.meaningUnavailable
            } catch {
                throw PanelSearchError.unavailable
            }
        }
        return try await withTaskCancellationHandler {
            let answer = try await task.value
            try Task.checkCancellation()
            return answer
        } onCancel: {
            task.cancel()
        }
    }

    private static func feeds(_ request: SearchRequest) -> (screens: Bool, audio: Bool) {
        (
            screens: request.kind == .screen
                || (request.kind == .all && (request.speaker == nil || request.app != nil)),
            audio: request.kind == .audio
                || (request.kind == .all && (request.app == nil || request.speaker != nil))
        )
    }

    private static func recentCursor(_ request: SearchRequest) -> PanelCursor {
        let end = request.until ?? Date()
        let start = request.since ?? .distantPast
        let feeds = feeds(request)
        return PanelCursor(
            request: request,
            order: .recent(
                start: start,
                end: end,
                screens: PanelCursor.Feed(after: nil, done: !feeds.screens || start >= end),
                audio: PanelCursor.Feed(after: nil, done: !feeds.audio || start >= end)
            ),
            folds: Folds(window: request.limit * 3)
        )
    }

    private func recent(_ cursor: PanelCursor) throws -> PanelPage {
        guard case .recent(let start, let end, var screens, var audio) = cursor.order else {
            throw PanelSearchError.unavailable
        }
        var cursor = cursor
        let request = cursor.request
        let batch = request.limit * 3
        let database = context.database
        var page = PanelPage(mode: .keyword)
        var screenRows: ArraySlice<(position: RecentPosition, moment: Moment)> = []
        var audioRows: ArraySlice<(position: RecentPosition, record: TranscriptRecord)> = []
        while page.items.count < request.limit {
            try Task.checkCancellation()
            if screenRows.isEmpty && !screens.done {
                screenRows = try database.moments.recentMoments(
                    from: start,
                    to: end,
                    app: request.app,
                    before: screens.after,
                    limit: batch
                )[...]
                screens.done = screenRows.count < batch
            }
            if audioRows.isEmpty && !audio.done {
                audioRows = try database.transcripts.recentSegments(
                    from: start,
                    to: end,
                    speaker: request.speaker,
                    before: audio.after,
                    limit: batch
                )[...]
                audio.done = audioRows.count < batch
            }
            let item: SearchItem
            if let screen = screenRows.first,
                audioRows.first.map({ screen.position.time >= $0.position.time }) ?? true
            {
                screenRows.removeFirst()
                screens.after = screen.position
                item = SearchItem(
                    source: .screen(screen.moment),
                    snippet: snippet(screen.moment.text),
                    score: 0,
                    foundBy: []
                )
            } else if let record = audioRows.first {
                audioRows.removeFirst()
                audio.after = record.position
                item = SearchItem(
                    source: .audio(record.record),
                    snippet: snippet(record.record.text),
                    score: 0,
                    foundBy: []
                )
            } else {
                break
            }
            cursor.folds.place(item, on: &page)
        }
        screens.done = screens.done && screenRows.isEmpty
        audio.done = audio.done && audioRows.isEmpty
        cursor.order = .recent(start: start, end: end, screens: screens, audio: audio)
        page.next = screens.done && audio.done ? nil : cursor
        return page
    }

    private func snippet(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }
}

private struct Folds: Sendable {
    private struct SpeechKey: Hashable, Sendable {
        let stream: AudioStream
        let speaker: String?
        let text: String
    }

    private let window: Int
    private var screens: [(ordinal: Int, hash: UInt64, key: PanelRowKey)] = []
    private var speech: [(ordinal: Int, text: SpeechKey, key: PanelRowKey)] = []
    private var screenCount = 0
    private var speechCount = 0

    init(window: Int) {
        self.window = window
    }

    mutating func place(_ item: SearchItem, on page: inout PanelPage) {
        guard let into = representative(for: item) else {
            page.items.append(item)
            return
        }
        page.addSimilar(item.similar + 1, to: into)
    }

    fileprivate mutating func representative(for item: SearchItem) -> PanelRowKey? {
        switch item.source {
        case .screen(let moment):
            guard item.foundBy.isEmpty else { return nil }
            screenCount += 1
            screens.removeAll { $0.ordinal <= screenCount - window }
            guard let hash = SimHash.of(moment.text) else { return nil }
            if let match = screens.first(where: {
                SimHash.distance($0.hash, hash) <= Diversify.nearDistance
            }) {
                return match.key
            }
            screens.append((screenCount, hash, item.rowKey))
        case .audio(let record):
            speechCount += 1
            speech.removeAll { $0.ordinal <= speechCount - window }
            let words = record.text.split(whereSeparator: \.isWhitespace)
            guard words.count >= 4 else { return nil }
            let key = SpeechKey(
                stream: record.stream,
                speaker: record.speaker,
                text: words.joined(separator: " ").lowercased()
            )
            if let match = speech.first(where: { $0.text == key }) { return match.key }
            speech.append((speechCount, key, item.rowKey))
        }
        return nil
    }
}

enum PanelSearchError: LocalizedError {
    case meaningUnavailable
    case unavailable

    var errorDescription: String? {
        switch self {
        case .meaningUnavailable:
            "Meaning search is unavailable. Try keyword search while the index gets ready."
        case .unavailable:
            "Recall could not read search results. Try again."
        }
    }
}
