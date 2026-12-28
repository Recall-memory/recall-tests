import AppKit
import Combine
import Foundation
import RecallKit
import RecallStorage
import SwiftUI

enum SearchPeriod: String, CaseIterable {
    case all = "Any time"
    case today = "Today"
    case yesterday = "Yesterday"
    case week = "Past week"
    case month = "Past month"

    func apply(to request: inout SearchRequest, now: Date = Date(), calendar: Calendar = .current) {
        request.until = nil
        switch self {
        case .all: request.since = nil
        case .today: request.since = calendar.startOfDay(for: now)
        case .yesterday:
            let today = calendar.startOfDay(for: now)
            request.since = calendar.date(byAdding: .day, value: -1, to: today)
            request.until = today
        case .week: request.since = calendar.date(byAdding: .day, value: -7, to: now)
        case .month: request.since = calendar.date(byAdding: .month, value: -1, to: now)
        }
    }
}

@MainActor
final class SearchPanelModel: ObservableObject {
    @Published private(set) var settings: SettingsModel?
    private(set) var searchStarted = true

    init() {
        marks.used = { [weak self] in
            self?.isTouched = true
            self?.usedAt = .now
            self?.stopWaiting()
        }
    }

    var visibleTimeline: TimelineSession? { settings == nil ? timeline : nil }

    func showSettings(_ settings: SettingsModel, starting: Bool) {
        openWhenReady = nil
        isTouched = true
        timeline?.player.setReplayCovered(true)
        timeline?.player.pause()
        timeline?.player.mute()
        detailPlayer?.cancelSound()
        if detailPlayer?.playing == true { detailPlayer?.togglePlayback() }
        if starting { searchStarted = false }
        self.settings?.quickSearchShortcut?.cancel()
        self.settings = settings
    }

    func returnToSearch() {
        guard let settings else { return }
        settings.closePage()
        settings.quickSearchShortcut?.cancel()
        searchStarted = true
        self.settings = nil
        timeline?.player.setReplayCovered(false)
        visibleTimeline?.requestSelectionFrames?()
        returned = true
        focus += 1
    }

    var access: @MainActor () -> Bool = { false }
    var timelineOpened: @MainActor (TimelineSession) -> Void = { _ in }
    struct CopyNotice: Equatable {
        let id = UUID()
        let text: String
        let worked: Bool
    }

    @Published private(set) var copied: CopyNotice?
    var clipboard: @MainActor () -> NSPasteboard = { .general }
    struct Waiting: Equatable {
        let request: SearchRequest
        let timeline: Bool
    }

    @Published var openWhenReady: Waiting?
    private var queuedMoves = 0
    var returned = false
    @Published private(set) var attempt = 0
    private(set) var pictures: SearchPictures?
    let picturesChange = PassthroughSubject<Void, Never>()

    func showPictures(from context: CaptureContext) -> SearchPictures {
        if let pictures { return pictures }
        let made = SearchPictures(context: context) { [weak self] in self?.access() == true }
        made.changing = { [weak self] in self?.picturesChange.send() }
        pictures = made
        return made
    }

    func retry() {
        guard error != nil, !loading else { return }
        error = nil
        completed = nil
        choice = .top
        attempt += 1
    }
    @Published var request = SearchRequest(query: "", limit: 40) {
        didSet {
            if oldValue != request {
                keepDay()
                openWhenReady = nil
                queuedMoves = 0
                if error != nil {
                    error = nil
                    completed = nil
                }
                stopPage()
                typed()
            }
        }
    }
    @Published var period = SearchPeriod.all {
        didSet { period.apply(to: &request, now: now()) }
    }
    var now: @MainActor () -> Date = { Date() }

    private func keepDay() {
        guard period == .today || period == .yesterday else { return }
        var current = request
        period.apply(to: &current, now: now())
        if current != request { request = current }
    }
    @Published private(set) var search: PanelSearch?
    @Published private(set) var historyUnavailable: String?
    var openFailed: Bool { historyUnavailable != nil }
    @Published var paused = false
    @Published private var screenTextFails = false
    @Published private(set) var systemAudioWarning: String?
    private(set) var audioCapture = AudioCapture.unknown
    @Published var shortcutIssue: String?
    @Published var apps: [String] = []
    @Published var speakers: [String] = []
    @Published var selection = 0 {
        didSet {
            if oldValue != selection, detail == nil { copied = nil }
            selectionLostAt = nil
        }
    }
    static let selectionGrace: TimeInterval = 0.25
    var clock: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var selectionLostAt: TimeInterval?
    @Published var detail: SearchItem? {
        didSet {
            if oldValue?.rowKey != detail?.rowKey { copied = nil }
            if detail != nil { isTouched = true }
        }
    }
    weak var detailPlayer: MomentDetailModel? {
        willSet { if newValue !== detailPlayer { objectWillChange.send() } }
    }
    @Published var timeline: TimelineSession? {
        didSet {
            guard timeline == nil else {
                isTouched = true
                return
            }
            typedUnderTimeline = false
            uncover()
        }
    }
    @Published var focus = 0
    let marks = SearchSelectionModel()
    @Published private(set) var items: [SearchItem] = [] {
        didSet {
            marks.sync(items: items, scope: completed ?? request)
            pictures?.keepOnly(items)
        }
    }
    @Published private(set) var note: String?
    @Published private(set) var error: String?
    @Published private(set) var completed: SearchRequest?
    @Published private(set) var hasMore = false
    @Published private(set) var loadingMore = false
    @Published private(set) var pageError: String?
    @Published private(set) var pageDemand: Int?
    @Published private(set) var shown = 0
    @Published private(set) var arrivals = LatestArrivals()
    @Published private(set) var latestDemand: Int?
    @Published private(set) var latestLoaded = 0
    @Published private(set) var latestFailed = false
    private(set) var opened: SearchRequest?
    private var choice = Choice.top
    private var running: Running?
    private var runs = 0
    private var typedAt = ContinuousClock.now
    private var typedUnderTimeline = false
    private var uncovered: CheckedContinuation<Void, Never>?
    var typingPause: Duration = .milliseconds(130)
    var longestEarlySearch: Duration = .milliseconds(250)
    private var shownEarly = false
    private var hasLeft = false
    private var cleared = false
    private var typedOver = SearchSelection()
    var longestHeldAnswer: Duration = .seconds(3)
    @Published private(set) var held: Hold?
    private var cursor: PanelCursor?
    private var session = 0
    private var demands = 0
    private var furthest = 0
    private var latestMark: LatestMark?
    private var counted: LatestMark?
    private var catchUp: CatchUp?
    private var lastRead: ContinuousClock.Instant?
    private var isTouched = false
    private(set) var returnLook: Task<Void, Never>?
    private var usedAt = ContinuousClock.now
    private var lastWordCheck: ContinuousClock.Instant?
    private var lastWordLook: ContinuousClock.Instant?
    var screenPause: Duration = .seconds(3)
    var quietAfter: Duration = .seconds(180)
    var quietPause: Duration = .seconds(30)
    private var version = 0
    private var deferred: Deferred?
    private var extended = false
    private static let lookahead = 15
    static let latestInterval: Duration = .seconds(1)
    private static let shortestEarlyQuery = 4

    enum Hold {
        case scrolled
        case marked
    }

    private enum Choice {
        case top
        case picked
        case cleared
    }

    private struct Running {
        let id: Int
        let input: SearchRequest
        let since = ContinuousClock.now
        let task: Task<Void, Never>
    }

    private struct Deferred: Equatable {
        let mark: LatestMark?
        let selection: Int
        let height: CGFloat?
    }

    private struct CatchUp {
        let request: SearchRequest
        let mark: LatestMark?
        var rows: [SearchItem]
        var next: PanelCursor?
    }

    struct LatestWatch: Equatable {
        let request: SearchRequest
        let shown: Int
    }

    enum LatestOffer: Equatable {
        case arrivals(LatestArrivals)
        case top
        case loading(Int)
        case failed
    }

    var loading: Bool { completed != request }
    var showsProgress: Bool { loading || openWhenReady != nil }
    var showsOlderResults: Bool { searching && !items.isEmpty }

    var isCleared: Bool { searching && cleared }

    var showsMore: Bool { hasMore && !loading }

    var searching: Bool { loading && !showsEarlierWords }

    private var showsEarlierWords: Bool {
        guard let completed, !items.isEmpty, error == nil, !hasLeft,
            shownEarly || completed.mode == request.mode
        else { return false }
        return Self.follows(completed, request)
    }

    static func follows(_ shown: SearchRequest, _ typed: SearchRequest) -> Bool {
        var same = shown
        same.query = typed.query
        if same.mode == .keyword, typed.mode == .hybrid { same.mode = .hybrid }
        let from = shown.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = typed.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard same == typed, let first = from.first, let next = to.first else { return false }
        return first.lowercased() == next.lowercased()
    }

    private static func early(_ request: SearchRequest) -> SearchRequest? {
        let words = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.count >= shortestEarlyQuery, request.phrase || request.mode != .meaning
        else { return nil }
        var early = request
        if !early.phrase { early.mode = .keyword }
        return early
    }

    static func isLatest(_ request: SearchRequest) -> Bool {
        !request.phrase && isBlank(request)
    }

    private static func isBlank(_ request: SearchRequest) -> Bool {
        request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var latestWatch: LatestWatch? {
        guard search != nil, !listCovered, let completed, completed == request,
            Self.isLatest(completed)
        else { return nil }
        return LatestWatch(request: completed, shown: shown)
    }

    private var watched: SearchRequest? {
        guard let completed, completed == request, Self.isLatest(completed), !listCovered,
            marks.phase == .idle
        else { return nil }
        return completed
    }

    private var renewable: SearchRequest? {
        guard let input = watched, latestDemand == nil, !extended, !loadingMore,
            pageDemand == nil, marks.selection.isEmpty, (marks.viewport ?? 0) < 1
        else { return nil }
        return input
    }

    var latestOffer: LatestOffer? {
        guard watched != nil, !items.isEmpty else { return nil }
        if latestDemand != nil, latestLoaded > 0 { return .loading(latestLoaded) }
        if latestFailed { return .failed }
        if arrivals.count > 0 { return .arrivals(arrivals) }
        return marks.away ? .top : nil
    }

    var searchBy: SearchMode? {
        get { request.phrase ? nil : request.mode }
        set {
            request.mode = newValue ?? .keyword
            request.phrase = newValue == nil
        }
    }

    var filtered: Bool {
        period != .all || request.app != nil || request.speaker != nil
            || request.kind != .all || request.mode != .hybrid
    }

    var noMatchAdvice: String {
        var filters: [String] = []
        if period != .all { filters.append(period.rawValue) }
        if request.kind != .all { filters.append(request.kind.rawValue.capitalized) }
        if let app = request.app { filters.append(app) }
        if let speaker = request.speaker { filters.append(speaker) }
        if request.phrase { filters.append("Phrase") }
        guard !filters.isEmpty else { return note ?? "Try different or fewer words." }
        let advice =
            filters.count == 1
            ? "The \(filters[0]) filter is on. Try without it."
            : "These filters are on: \(filters.formatted(.list(type: .and))). Try without them."
        return [advice, note].compactMap { $0 }.joined(separator: " ")
    }

    var listTitle: String {
        if loading, !items.isEmpty, let completed {
            guard !Self.isLatest(completed) else { return "Latest moments" }
            let words = completed.query.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind =
                completed.phrase
                ? "Phrase" : onlyNearest ? "Nearest" : shownEarly ? "Word" : "Top"
            let title = "\(kind) matches for “\(words)”"
            return switch held {
            case .scrolled: "\(title) · Scroll up for all matches"
            case .marked: "\(title) · Clear the selection for all matches"
            case nil: title
            }
        }
        if request.phrase { return "Phrase matches · Previews may omit words" }
        if onlyNearest { return "No close match · These are the nearest and may be unrelated" }
        if !request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Top matches · \(period.rawValue)"
        }
        if period == .all { return "Latest moments · Type to search all of your history" }
        return "Latest moments · \(period.rawValue)"
    }

    func update(_ state: MenuState, search: PanelSearch?) {
        if historyUnavailable != state.historyUnavailable {
            historyUnavailable = state.historyUnavailable
        }
        if !openFailed, state.isDatabaseOpen, self.search == nil, let search {
            self.search = search
        }
        if paused != state.control.paused { paused = state.control.paused }
        if screenTextFails != state.screenTextFails { screenTextFails = state.screenTextFails }
        audioCapture = AudioCapture(state)
        let warning = state.systemAudioWarning
        if systemAudioWarning != warning { systemAudioWarning = warning }
    }

    var emptyAdvice: String {
        if paused { return "Resume recording to capture new moments." }
        if screenTextFails {
            return "New screens may not be saved right now. Settings → Status says why."
        }
        return "Your recent screen and audio moments will appear here."
    }

    func resetFilters() {
        period = .all
        request = SearchRequest(query: request.query, limit: 40)
    }

    func refresh(_ input: SearchRequest, using search: PanelSearch) async {
        guard completed != input else {
            stopSearching()
            return
        }
        if running?.input != input {
            if !input.query.isEmpty {
                if let running, running.input != Self.early(running.input) { stopSearching() }
                if running == nil, let early = Self.early(input), completed != early || hasLeft {
                    start(early, using: search)
                }
                do {
                    try await Task.sleep(for: typingPause)
                    while let running, running.input != input,
                        ContinuousClock.now - running.since < longestEarlySearch
                    {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, input == request, completed != input else { return }
            if running?.input != input { start(input, using: search) }
        }
        await running?.task.value
    }

    func stopSearching() {
        returnLook?.cancel()
        stopWaiting()
        running?.task.cancel()
        running = nil
        if held != nil { held = nil }
        uncover()
    }

    private func uncover() {
        uncovered?.resume()
        uncovered = nil
    }

    private var holding: Hold? {
        guard loading, showsEarlierWords else { return nil }
        if let viewport = marks.viewport, !marks.isPlaced(viewport) { return .scrolled }
        let isMarked = !marks.selection.isEmpty && marks.selection.marks != typedOver.marks
        return isMarked ? .marked : nil
    }

    private func typed() {
        typedAt = .now
        usedAt = .now
        typedUnderTimeline = timeline != nil
        if typedUnderTimeline { uncover() }
        marks.placed = marks.viewport
        typedOver = marks.selection
        if held != nil { held = nil }
        if let completed {
            if completed == request {
                (shownEarly, hasLeft, cleared) = (false, false, false)
                stopSearching()
                reachedRow(furthest)
            } else if !Self.follows(completed, request) {
                hasLeft = true
                if Self.isBlank(request), !Self.isBlank(completed) { cleared = true }
            }
        }
        if let running, !Self.follows(running.input, request) { stopSearching() }
        if choice == .cleared, !items.isEmpty { selection = 0 }
        if choice == .cleared || !showsEarlierWords { choice = .top }
    }

    private func start(_ input: SearchRequest, using search: PanelSearch) {
        stopSearching()
        runs += 1
        let id = runs
        let isAsked = input == request
        let task = Task { [weak self] in
            var mark: LatestMark?
            let found: Result<PanelPage, any Error>
            do {
                if Self.isLatest(input) {
                    mark = try? await search.latestMark(input)
                } else if isAsked {
                    mark = try? await search.savedMark(input)
                }
                found = .success(try await search.page(input))
            } catch {
                found = .failure(error)
            }
            await self?.finish(id, input, found, mark: mark, using: search)
        }
        running = Running(id: id, input: input, task: task)
    }

    private func finish(
        _ id: Int,
        _ input: SearchRequest,
        _ found: Result<PanelPage, any Error>,
        mark: LatestMark?,
        using search: PanelSearch
    ) async {
        let count: Int? = if case .success(let page) = found { page.items.count } else { nil }
        let isEmpty = count == 0
        let since = ContinuousClock.now
        while running?.id == id {
            let hold = holding
            let hint = (count ?? 0) > 0 ? hold : nil
            if held != hint { held = hint }
            let isTooSoon =
                isEmpty && input == request && !Self.isBlank(input)
                && ContinuousClock.now - typedAt < typingPause
            guard marks.phase != .idle || hold != nil || isTooSoon else { break }
            let pause: Duration =
                isTooSoon ? .milliseconds(5) : .milliseconds(hold == nil ? 50 : 200)
            do { try await Task.sleep(for: pause, tolerance: pause / 4) } catch { return }
        }
        guard running?.id == id else { return }
        if timeline != nil, !typedUnderTimeline { await withCheckedContinuation { uncovered = $0 } }
        guard running?.id == id else { return }
        let isOld = ContinuousClock.now - since >= longestHeldAnswer
        guard input != request || !isOld else {
            start(input, using: search)
            return
        }
        running = nil
        switch found {
        case .success(let page):
            let result = SearchResponse(items: page.items, mode: page.mode, note: page.note)
            if input == request {
                accept(result, for: input, next: page.next, mark: mark)
            } else if !isOld, !page.items.isEmpty, openWhenReady == nil,
                Self.follows(input, request)
            {
                show(result, for: input, next: page.next, mark: mark)
            }
        case .failure(let failure) where input == request && !(failure is CancellationError):
            accept(SearchResponse(items: [], mode: input.mode), for: input)
            error = (failure as? PanelSearchError)?.errorDescription ?? "Search unavailable."
        case .failure: break
        }
        guard loading, ContinuousClock.now - typedAt < typingPause,
            let early = Self.early(request), early != input, completed != early || hasLeft
        else { return }
        start(early, using: search)
    }

    func accept(
        _ result: SearchResponse,
        for input: SearchRequest,
        next: PanelCursor? = nil,
        mark: LatestMark? = nil
    ) {
        guard request == input else { return }
        show(result, for: input, next: next, mark: mark)
        openWaiting()
    }

    private func openWaiting() {
        guard let waiting = openWhenReady, waiting.request == completed else { return }
        openWhenReady = nil
        guard items.indices.contains(selection) else { return }
        let chosen = items[selection]
        if waiting.timeline {
            showMoment(chosen)
        } else {
            opened = completed
            detail = chosen
        }
    }

    private func stopWaiting() {
        if openWhenReady?.request == completed { openWhenReady = nil }
    }

    private func lookOnceMore(using search: PanelSearch) {
        waitToOpen(timeline: false)
        returnLook?.cancel()
        returnLook = Task { [weak self] in
            guard let self else { return }
            await findNewWords(using: search, onReturn: true, allowed: access)
            guard !Task.isCancelled else { return }
            if access(), !listCovered { openWaiting() } else { stopWaiting() }
        }
    }

    var newWordsWatch: SearchRequest? {
        guard search != nil, !listCovered, error == nil, !loading, !Self.isBlank(request),
            items.isEmpty || onlyNearest, request.phrase || request.mode != .meaning,
            request.until.map({ $0 > Date() }) ?? true
        else { return nil }
        return completed
    }

    private var takesNewWords: Bool {
        guard marks.phase == .idle else { return false }
        return items.isEmpty
            || (choice == .top && !isTouched && marks.selection.isEmpty
                && (marks.viewport ?? 0) < 1)
    }

    private var isTimeForNewWords: Bool {
        if let lastWordLook, .now - lastWordLook < screenPause { return false }
        guard let lastWordCheck, .now - usedAt >= quietAfter else { return true }
        return .now - lastWordCheck >= quietPause
    }

    func watchNewWords(
        using search: PanelSearch,
        every interval: Duration = SearchPanelModel.latestInterval,
        allowed: @MainActor () -> Bool = { true }
    ) async {
        while !Task.isCancelled {
            if allowed() { await findNewWords(using: search, allowed: allowed) }
            do { try await Task.sleep(for: interval, tolerance: interval / 4) } catch { return }
        }
    }

    func findNewWords(
        using search: PanelSearch,
        onReturn: Bool = false,
        allowed: @MainActor () -> Bool = { true }
    ) async {
        guard let input = newWordsWatch, takesNewWords, onReturn || isTimeForNewWords
        else { return }
        lastWordCheck = .now
        let (version, seen) = (self.version, latestMark)
        func isStillAsked() -> Bool {
            !Task.isCancelled && self.version == version && newWordsWatch == input && takesNewWords
        }
        guard let mark = try? await search.savedMark(input, after: seen),
            mark.hasMore(than: seen), isStillAsked()
        else { return }
        lastWordLook = .now
        var words = input
        words.mode = .keyword
        guard var page = try? await search.page(words), allowed(), isStillAsked() else { return }
        guard page.items.contains(where: { $0.foundBy.contains(.keyword) }) else {
            latestMark = mark
            return
        }
        let (pressedReturn, reached) = (openWhenReady != nil, furthest)
        let top = items.first?.rowKey
        openWhenReady = nil
        if items.isEmpty { choice = .top }
        if note != SearchService.weakMatchNote, page.note == nil { page.note = note }
        show(
            SearchResponse(items: page.items, mode: page.mode, note: page.note),
            for: input,
            next: page.next,
            mark: mark
        )
        if items.first?.rowKey != top { selectionLostAt = clock() }
        reachedRow(min(reached, items.count - 1))
        if pressedReturn { speak(listTitle) }
    }

    private func show(
        _ result: SearchResponse,
        for input: SearchRequest,
        next: PanelCursor?,
        mark: LatestMark?
    ) {
        let kept =
            choice == .picked && completed.map { Self.follows($0, request) } == true
                && items.indices.contains(selection) ? items[selection].rowKey : nil
        stopPage()
        furthest = 0
        current(mark)
        extended = false
        isTouched = false
        if hasLeft { marks.startOver() }
        completed = input
        shownEarly = input.mode != request.mode
        (hasLeft, cleared) = (false, false)
        items = result.items
        typedOver = SearchSelection()
        note = result.note
        error = nil
        if let kept {
            let index = items.firstIndex { $0.rowKey == kept }
            if index == nil { choice = .cleared }
            selection = index ?? -1
        } else if choice == .cleared {
            selection = -1
        } else {
            choice = queuedMoves > 0 ? .picked : .top
            selection = max(0, min(items.count - 1, queuedMoves))
        }
        queuedMoves = 0
        cursor = next
        hasMore = next != nil
    }

    func pick(_ index: Int) {
        openWhenReady = nil
        selection = index
        choice = .picked
    }

    func step(_ delta: Int) {
        guard let detail, detailPlayer?.sound != .asking, !searching, canStep(delta),
            items[selection].rowKey == detail.rowKey
        else { return }
        move(delta)
        opened = completed
        self.detail = items[selection]
    }

    func canStep(_ delta: Int) -> Bool {
        detail != nil && items.indices.contains(selection)
            && items.indices.contains(selection + delta)
    }

    var onlyNearest: Bool { note == SearchService.weakMatchNote && !items.isEmpty }

    struct Kept {
        let request: SearchRequest
        let period: SearchPeriod
    }

    var kept: Kept? {
        guard filtered || !request.query.isEmpty else { return nil }
        return Kept(request: request, period: period)
    }

    func resume(_ kept: Kept) {
        request = kept.request
        if kept.period != .all { period = kept.period }
    }

    func move(_ delta: Int) {
        usedAt = .now
        guard !searching else {
            if !request.query.isEmpty { queuedMoves = max(0, queuedMoves + delta) }
            return
        }
        guard !items.isEmpty else { return }
        pick(max(0, min(items.count - 1, selection + delta)))
        reachedRow(selection)
    }

    func reachedRow(_ index: Int) {
        furthest = max(furthest, index)
        guard cursor != nil, !loading, pageDemand == nil, !loadingMore, pageError == nil,
            furthest >= items.count - Self.lookahead
        else { return }
        demands += 1
        pageDemand = demands
    }

    var listCovered: Bool {
        settings != nil || (search != nil && (detail != nil || timeline != nil))
    }

    func retryPage() {
        guard !listCovered else { return }
        pageError = nil
        reachedRow(items.count)
    }

    func loadMore(using search: PanelSearch, allowed: @MainActor () -> Bool = { true }) async {
        guard pageDemand != nil, !loadingMore, let cursor else { return }
        guard allowed() else {
            pageDemand = nil
            return
        }
        let session = self.session
        loadingMore = true
        var page: PanelPage?
        var failure: String?
        do {
            page = try await search.page(after: cursor)
        } catch is CancellationError {
        } catch {
            failure = (error as? PanelSearchError)?.errorDescription ?? "Search unavailable."
        }
        guard self.session == session else { return }
        loadingMore = false
        pageDemand = nil
        guard !Task.isCancelled else { return }
        if let failure {
            pageError = failure
            return
        }
        guard let page, allowed() else { return }
        var rows = items
        page.extend(&rows)
        extended = true
        items = rows
        self.cursor = page.next
        hasMore = page.next != nil
        reachedRow(furthest)
    }

    func presented() {
        usedAt = .now
        returned = false
        shown += 1
    }

    func watchLatest(
        using search: PanelSearch,
        every interval: Duration = SearchPanelModel.latestInterval,
        allowed: @escaping @MainActor () -> Bool = { true }
    ) async {
        while !Task.isCancelled {
            if allowed() { await renewLatest(using: search, allowed: allowed) }
            do {
                try await Task.sleep(for: interval, tolerance: interval / 4)
            } catch {
                return
            }
        }
    }

    func renewLatest(
        using search: PanelSearch,
        allowed: @MainActor () -> Bool = { true }
    ) async {
        guard let input = watched, latestDemand == nil else { return }
        let session = self.session
        let version = self.version
        let seen = counted ?? latestMark
        let mark: LatestMark
        let fresh: LatestPage
        do {
            mark = try await search.latestMark(input)
            guard watched == input, self.session == session, self.version == version
            else { return }
            if mark != seen, mark.speech == seen?.speech {
                if mark.screen == nil, arrivals.count == 0 {
                    if counted == nil { latestMark = mark } else { counted = mark }
                    return
                }
                if mark.screen != nil, let lastRead, ContinuousClock.now - lastRead < screenPause {
                    return
                }
            }
            if mark == seen {
                let waiting = Deferred(
                    mark: mark,
                    selection: selection,
                    height: marks.viewportHeight
                )
                guard counted != nil, renewable == input, deferred != waiting else { return }
            }
            lastRead = .now
            fresh = try await search.latest(input, over: items)
            if try await keepsChosenRow(missingFrom: fresh.page, using: search, for: input) {
                guard !Task.isCancelled, self.session == session, self.version == version,
                    watched == input, latestDemand == nil, allowed()
                else { return }
                deferred = Deferred(
                    mark: mark,
                    selection: selection,
                    height: marks.viewportHeight
                )
                counted = mark
                if arrivals != fresh.arrivals { arrivals = fresh.arrivals }
                return
            }
        } catch {
            return
        }
        guard !Task.isCancelled, self.session == session, self.version == version,
            watched == input, latestDemand == nil, allowed()
        else { return }
        if renew(with: fresh.page, for: input, mark: mark) { return }
        counted = mark
        if arrivals != fresh.arrivals { arrivals = fresh.arrivals }
    }

    private func keepsChosenRow(
        missingFrom page: PanelPage,
        using search: PanelSearch,
        for input: SearchRequest
    ) async throws -> Bool {
        guard renewable == input, selection > 0, items.indices.contains(selection) else {
            return false
        }
        let row = selection
        let chosen = items[row]
        guard !page.items.contains(where: { $0.rowKey == chosen.rowKey }) else { return false }
        let checked = try await search.stillShown([chosen], with: [], for: input)
        return selection == row && items.indices.contains(row)
            && items[row].rowKey == chosen.rowKey && !checked.shown.isEmpty
    }

    private func lostSelection() -> Bool {
        guard let selectionLostAt, clock() - selectionLostAt < Self.selectionGrace else {
            return false
        }
        announce("That result just changed. Try again.", worked: false)
        return true
    }

    func watchRows(
        using search: PanelSearch,
        every interval: Duration = .seconds(2),
        allowed: @MainActor () -> Bool = { true }
    ) async {
        while !Task.isCancelled {
            if allowed() { await dropGoneRows(using: search) }
            do { try await Task.sleep(for: interval, tolerance: interval / 4) } catch { return }
        }
    }

    func dropGoneRows(using search: PanelSearch) async {
        let asked = items
        guard !asked.isEmpty, !listCovered, marks.phase == .idle,
            let present = try? await search.present(asked), !Task.isCancelled,
            !listCovered, marks.phase == .idle
        else { return }
        var gone: [PanelRowKey: SearchItem.Source] = [:]
        for item in asked where !present.has(item.source) { gone[item.rowKey] = item.source }
        guard !gone.isEmpty else { return }
        let chosen = items.indices.contains(selection) ? items[selection].rowKey : nil
        let left = items.filter { gone[$0.rowKey] != $0.source }
        guard left.count < items.count else { return }
        let index = chosen.flatMap { key in left.firstIndex { $0.rowKey == key } }
        items = left
        selection = index ?? min(selection, max(left.count - 1, 0))
        if chosen != nil, index == nil {
            selectionLostAt = clock()
            stopWaiting()
        }
        reachedRow(min(furthest, max(left.count - 1, 0)))
    }

    @discardableResult
    func renew(
        with page: PanelPage,
        for input: SearchRequest,
        mark: LatestMark?
    ) -> Bool {
        guard renewable == input else { return false }
        let kept = items.indices.contains(selection) ? items[selection].rowKey : nil
        let index = kept.flatMap { key in page.items.firstIndex { $0.rowKey == key } }
        let hidden =
            index.map { moved in
                guard moved != selection, let height = marks.viewportHeight else { return false }
                return SearchRowLayout().frame(moved, width: 0).maxY > height
            } ?? false
        if hidden, selection > 0 {
            deferred = Deferred(mark: mark, selection: selection, height: marks.viewportHeight)
            return false
        }
        current(mark)
        items = page.items
        note = page.note
        error = nil
        cursor = page.next
        hasMore = page.next != nil
        selection = hidden ? 0 : index ?? min(selection, max(items.count - 1, 0))
        furthest = selection
        if kept != nil, index == nil || hidden { selectionLostAt = clock() }
        return true
    }

    func requestLatest() {
        guard let offer = latestOffer else { return }
        if latestDemand != nil {
            if case .loading = offer { latestDemand = nil }
            return
        }
        demands += 1
        if latestLoaded != 0 { latestLoaded = 0 }
        latestDemand = demands
    }

    func showLatest(
        using search: PanelSearch,
        allowed: @MainActor () -> Bool = { true }
    ) async {
        guard let demand = latestDemand else { return }
        defer {
            if latestDemand == demand { latestDemand = nil }
        }
        guard let input = watched, allowed() else { return }
        let session = self.session
        let version = self.version
        if latestFailed { latestFailed = false }
        var state = catchUp.flatMap { $0.request == input ? $0 : nil }
        let resumed = marks.selection.isEmpty ? 0 : state?.rows.count ?? 0
        if latestLoaded != resumed { latestLoaded = resumed }
        do {
            while true {
                if marks.selection.isEmpty {
                    let mark = try await search.latestMark(input)
                    let page = try await search.page(input)
                    guard self.session == session, self.version == version, allowed(),
                        latestDemand == demand, !Task.isCancelled, watched == input
                    else { return }
                    guard marks.selection.isEmpty else { continue }
                    accept(
                        SearchResponse(items: page.items, mode: page.mode, note: page.note),
                        for: input,
                        next: page.next,
                        mark: mark
                    )
                    marks.scrollToTop()
                    return
                }
                if let ready = state, caughtUp(ready) {
                    let shown = items
                    let checked = try await search.stillShown(shown, with: ready.rows, for: input)
                    guard self.session == session, self.version == version, allowed(),
                        latestDemand == demand, !Task.isCancelled, watched == input
                    else { return }
                    guard !marks.selection.isEmpty, items == shown else { continue }
                    let joined = PanelSearch.merge(checked.rows, into: checked.shown)
                    furthest = 0
                    current(ready.mark)
                    marks.settle(items: checked.shown, scope: request)
                    items = joined
                    selection = 0
                    marks.scrollToTop()
                    return
                }
                if var known = state, let next = known.next {
                    let page = try await search.page(after: next)
                    guard self.session == session, self.version == version else { return }
                    page.extend(&known.rows)
                    known.next = page.next
                    state = known
                } else {
                    let mark = try await search.latestMark(input)
                    let page = try await search.page(input)
                    guard self.session == session, self.version == version else { return }
                    state = CatchUp(request: input, mark: mark, rows: page.items, next: page.next)
                }
                catchUp = state
                guard allowed(), latestDemand == demand, !Task.isCancelled, watched == input
                else { return }
                let loaded = state?.rows.count ?? 0
                if latestLoaded != loaded { latestLoaded = loaded }
            }
        } catch is CancellationError {
        } catch {
            guard self.session == session, self.version == version, latestDemand == demand
            else { return }
            latestFailed = true
        }
    }

    private func caughtUp(_ state: CatchUp) -> Bool {
        guard state.next != nil, let last = state.rows.last, let newest = items.first
        else { return true }
        return last.time <= newest.time
    }

    private func current(_ mark: LatestMark?) {
        version += 1
        latestMark = mark
        counted = nil
        deferred = nil
        catchUp = nil
        if latestFailed { latestFailed = false }
        if arrivals != LatestArrivals() { arrivals = LatestArrivals() }
    }

    private func stopPage() {
        session += 1
        if loadingMore { loadingMore = false }
        if pageError != nil { pageError = nil }
        if pageDemand != nil { pageDemand = nil }
        if latestDemand != nil { latestDemand = nil }
    }

    private func waitToOpen(timeline: Bool) {
        guard !request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        openWhenReady = Waiting(request: request, timeline: timeline)
    }

    func openTimeline(at index: Int? = nil) {
        guard settings == nil, timeline == nil else { return }
        if let detail {
            showMoment(detail)
            return
        }
        guard !searching else {
            waitToOpen(timeline: true)
            return
        }
        if index == nil, !marks.selection.isEmpty, let search {
            if let chosen = marks.handoff(
                context: search.context,
                canAccess: { [weak self] _ in self?.access() == true }
            ) {
                showTimeline(chosen.items, canAccess: chosen.canAccess)
            }
            return
        }
        if index == nil, lostSelection() { return }
        let row = index ?? selection
        guard items.indices.contains(row) else { return }
        pick(row)
        showMoment(items[row])
    }

    var showsDetail: Bool { settings == nil && timeline == nil && detail != nil }

    func canCopyText() -> Bool {
        guard showsDetail, access() else { return false }
        if let problem = detailPlayer?.message {
            announce(problem.hasSuffix(".") ? String(problem.dropLast()) : problem, worked: false)
            return false
        }
        guard detailPlayer?.canShowDetails == true else {
            speak("Still opening. Try again.")
            return false
        }
        do {
            guard try detailPlayer?.isSaved() == true else {
                announce("This moment is no longer available", worked: false)
                return false
            }
        } catch {
            announce(Self.copyFailed, worked: false)
            return false
        }
        return true
    }

    @discardableResult
    func copyText(at index: Int? = nil) -> Bool {
        guard detail == nil else {
            guard canCopyText(), let detail else { return false }
            return copy([detail])
        }
        guard settings == nil, timeline == nil, access(), !searching else { return false }
        let chosen: [SearchItem]
        if index == nil, !marks.selection.isEmpty {
            chosen = marks.selection.items(in: marks.rows).sorted { $0.time < $1.time }
        } else {
            if index == nil, lostSelection() { return false }
            let row = index ?? selection
            guard items.indices.contains(row) else { return false }
            chosen = [items[row]]
        }
        let saved: [SearchItem]
        do { saved = try chosen.filter(isSaved) } catch {
            announce(Self.copyFailed, worked: false)
            return false
        }
        guard !saved.isEmpty else {
            announce("No longer available", worked: false)
            return false
        }
        return copy(saved)
    }

    private static let copyFailed = "Couldn’t copy. Try again."

    private func isSaved(_ item: SearchItem) throws -> Bool {
        guard let database = search?.context.database else { return false }
        return try TimelineEvidence.checkSaved(item.source, database: database)
    }

    private func copy(_ chosen: [SearchItem]) -> Bool {
        let text = chosen.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !text.isEmpty else {
            announce("No text to copy", worked: false)
            return false
        }
        let board = clipboard()
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            announce(Self.copyFailed, worked: false)
            return false
        }
        announce(
            chosen.count == 1 ? "Copied text" : "Copied text from \(chosen.count) moments",
            worked: true
        )
        return true
    }

    private func announce(_ text: String, worked: Bool) {
        let notice = CopyNotice(text: text, worked: worked)
        copied = notice
        speak(text)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.copied == notice { self?.copied = nil }
        }
    }

    private func speak(_ text: String) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    var place: String {
        if let settings { return settings.page == nil ? "settings" : "settings page" }
        if let timeline {
            return
                "timeline \(ObjectIdentifier(timeline).hashValue) \(timeline.player.sound == .asking)"
        }
        if detail != nil { return "detail \(detailPlayer?.sound == .asking)" }
        return "list"
    }

    func open() {
        guard detail == nil, timeline == nil else { return }
        if searching {
            waitToOpen(timeline: false)
            return
        }
        usedAt = .now
        guard !lostSelection() else { return }
        if let search, newWordsWatch != nil, takesNewWords, openWhenReady == nil {
            lookOnceMore(using: search)
            return
        }
        guard items.indices.contains(selection) else { return }
        openWhenReady = nil
        choice = .picked
        opened = completed
        detail = items[selection]
    }

    func back() {
        openWhenReady = nil
        timeline?.player.stop()
        timeline = nil
        detail = nil
        returned = true
        opened = nil
        focus += 1
    }
}

extension SearchItem {
    var text: String {
        switch source {
        case .screen(let moment): moment.text
        case .audio(let record): record.text
        }
    }
}
