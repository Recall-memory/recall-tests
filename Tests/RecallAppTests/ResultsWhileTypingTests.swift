import AppKit
import Combine
import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallServer
import RecallTestSupport
import Testing

@testable import RecallApp
@testable import RecallStorage

private actor Gate {
    private var asked: Set<String> = []
    private var open: Set<String> = []

    func pass(_ text: String) async throws {
        asked.insert(text)
        while !open.contains(text) { try await Task.sleep(for: .milliseconds(2)) }
    }

    func release(_ text: String) { open.insert(text) }

    func waitUntilAsked(_ text: String) async throws {
        for _ in 0..<5_000 where !asked.contains(text) {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(asked.contains(text))
    }
}

private struct GatedEngine: EmbeddingEngine {
    let gate: Gate
    let hashing = HashingEmbeddingEngine()
    var modelID: String { hashing.modelID }
    var dimensions: Int { hashing.dimensions }
    var maxCharacters: Int { hashing.maxCharacters }

    func prepare() async throws {}

    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        if purpose == .query { for text in texts { try await gate.pass(text) } }
        return try await hashing.embed(texts, as: purpose)
    }
}

@MainActor
private final class Typing {
    let fixture: PanelSearchFixture
    let gate = Gate()
    let model = SearchPanelModel()
    let search: PanelSearch
    private var tasks: [Task<Void, Never>] = []

    init() async throws {
        fixture = try PanelSearchFixture()
        for index in 0..<6 {
            try fixture.context.database.moments.insert(
                Moment(
                    timestamp: fixture.start.addingTimeInterval(Double(index) * 3_600),
                    appName: "Notes",
                    bundleID: "com.example.notes",
                    windowTitle: "Page \(index)",
                    text: "violet invoice \(index)",
                    source: .accessibility
                )
            )
        }
        let engine = GatedEngine(gate: gate)
        let later = fixture.start.addingTimeInterval(86_400)
        _ = try await EmbeddingIndexer(
            database: fixture.context.database,
            engine: engine,
            battery: .never
        ).indexAll(now: { later })
        search = PanelSearch(
            context: fixture.context,
            search: ServiceSearch(database: fixture.context.database, engine: engine)
        )
    }

    func type(_ words: String, pause: Duration = .zero) {
        model.typingPause = pause
        tasks.last?.cancel()
        model.request.query = words
        let input = model.request
        tasks.append(Task { [model, search] in await model.refresh(input, using: search) })
    }

    func waitFor(_ done: () -> Bool) async throws {
        for _ in 0..<5_000 where !done() { try await Task.sleep(for: .milliseconds(2)) }
        try #require(done())
    }

    func show(_ words: String) async throws {
        type(words)
        await gate.release(words)
        try await waitFor { !model.loading }
        #expect(!model.items.isEmpty)
    }

    func end() async {
        model.stopSearching()
        for task in tasks {
            task.cancel()
            await task.value
        }
        fixture.clean()
    }
}

@MainActor @Test func resultsShowWhileTypingAndTheLastListIsTheWholeAnswer() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("viol", pause: .seconds(60))
    #expect(model.searching)
    try await typing.waitFor { model.completed?.query == "viol" }
    #expect(model.loading)
    #expect(!model.searching)
    #expect(!model.items.isEmpty)
    #expect(model.listTitle == "Word matches for “viol”")

    typing.type("violet", pause: .seconds(60))
    #expect(!model.searching)
    try await typing.waitFor { model.completed?.query == "violet" }
    #expect(model.loading)
    #expect(model.listTitle == "Word matches for “violet”")

    typing.type("violet")
    await typing.gate.release("violet")
    try await typing.waitFor { !model.loading }
    #expect(model.listTitle == "Top matches · Any time")
    let whole = try await typing.search.results(model.request).items
    #expect(model.items == whole)
    await typing.end()
}

@MainActor @Test func listsKeepComingWhenEveryLetterOutlastsThePause() async throws {
    let typing = try await Typing()
    let model = typing.model
    model.longestEarlySearch = .seconds(60)
    for words in ["viol", "viole", "violet"] {
        typing.type(words, pause: .milliseconds(20))
        try await typing.waitFor { model.completed?.query == words }
        try await typing.gate.waitUntilAsked(words)
        #expect(model.loading)
        #expect(!model.searching)
    }
    await typing.end()
}

@MainActor @Test func anOlderSearchThatEndsLateNeverReplacesANewerOne() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    typing.type("violet invoice")
    try await typing.gate.waitUntilAsked("violet invoice")
    await typing.gate.release("violet invoice")
    try await typing.waitFor { !model.loading }
    let shown = model.items

    await typing.gate.release("violet")
    try await Task.sleep(for: .milliseconds(100))

    #expect(model.completed?.query == "violet invoice")
    #expect(model.items == shown)
    await typing.end()
}

@MainActor @Test func clearingOrReplacingTheWordsHidesTheListAtOnce() async throws {
    let typing = try await Typing()
    let model = typing.model
    try await typing.show("violet")
    model.request.query = "violet i"
    #expect(!model.searching)
    model.request.query = ""
    #expect(model.searching)
    model.request.query = "violet"
    #expect(!model.searching)
    model.request.query = "orange"
    #expect(model.searching)
    model.request.query = "violet"
    model.request.app = "Notes"
    #expect(model.searching)
    model.request.app = nil
    #expect(!model.searching)
    model.request.mode = .meaning
    #expect(model.searching)
    await typing.end()
}

@MainActor @Test(.timeLimit(.minutes(1)))
func clearingAPhraseNeverWaitsForThePause() async throws {
    let typing = try await Typing()
    let model = typing.model
    model.request.phrase = true
    typing.type("violet")
    try await typing.waitFor { !model.loading }
    #expect(!model.items.isEmpty)
    typing.type("", pause: .seconds(120))
    try await typing.waitFor { !model.loading }
    #expect(model.items.isEmpty)
    await typing.end()
}

@MainActor @Test func arrowKeysPressedBeforeAnEarlyListPickItsRow() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet", pause: .seconds(60))
    model.move(1)
    model.move(1)
    try await typing.waitFor { model.completed?.query == "violet" }
    #expect(model.loading && model.selection == 2)
    let picked = model.items[2].rowKey

    typing.type("violet")
    await typing.gate.release("violet")
    try await typing.waitFor { !model.loading }
    #expect(model.items[model.selection].rowKey == picked)
    await typing.end()
}

@MainActor @Test func aSearchForClearedWordsNeverShows() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    typing.type("")
    await typing.gate.release("violet")
    try await typing.waitFor { model.completed == model.request }
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.completed?.query == "")
    #expect(model.listTitle.hasPrefix("Latest moments"))
    await typing.end()
}

@MainActor @Test func anEarlySearchThatFindsNothingKeepsTheListBeforeIt() async throws {
    let typing = try await Typing()
    let model = typing.model
    model.request.app = "Nowhere"
    model.request.query = "vio"
    let kept = try typing.search.context.database.moments.search("violet").map {
        SearchItem(source: .screen($0.moment), snippet: "", score: 1, foundBy: [.keyword])
    }
    model.accept(SearchResponse(items: kept, mode: .hybrid), for: model.request)
    typing.type("violet", pause: .seconds(60))
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.completed?.query == "vio")
    #expect(model.items == kept)
    #expect(!model.searching)
    typing.type("violet")
    await typing.gate.release("violet")
    try await typing.waitFor { !model.loading }
    #expect(model.items.isEmpty)
    await typing.end()
}

@MainActor @Test func whatWasDeletedWhileTypingIsNotInTheNextList() async throws {
    let typing = try await Typing()
    let model = typing.model
    try await typing.show("viol")
    let kept = typing.fixture.start.addingTimeInterval(4 * 3_600)
    #expect(model.items.contains { $0.time < kept })
    _ = try typing.fixture.context.database.deleteRecords(from: .distantPast, to: kept)
    typing.type("violet", pause: .seconds(60))
    try await typing.waitFor { model.completed?.query == "violet" }
    #expect(!model.items.isEmpty)
    #expect(model.items.allSatisfy { $0.time >= kept })
    await typing.end()
}

@MainActor @Test func aListNeverChangesUnderAPressedPointer() async throws {
    let typing = try await Typing()
    let model = typing.model
    try await typing.show("violet")
    let shown = model.items
    model.marks.pointerDown(row: 1, modifiers: [])
    typing.type("violet invoice")
    await typing.gate.release("violet invoice")
    try await Task.sleep(for: .milliseconds(500))
    #expect(model.completed?.query == "violet")
    #expect(model.items == shown)
    #expect(model.marks.pointerUp(row: 1) == .open(1))
    model.pick(1)
    model.open()
    #expect(model.detail == shown[1])
    try await typing.waitFor { !model.loading }
    #expect(model.detail == shown[1])
    #expect(model.opened?.query == "violet")
    await typing.end()
}

@MainActor @Test(.timeLimit(.minutes(1)))
func aListWaitsForATimelineOpenedOverItButNotForANewSearchUnderIt() async throws {
    let typing = try await Typing()
    let model = typing.model
    try await typing.show("violet")
    typing.type("violet invoice")
    try await typing.gate.waitUntilAsked("violet invoice")
    let (early, shown) = (model.completed, model.items)
    #expect(model.loading)
    model.showTimeline(shown)
    await typing.gate.release("violet invoice")
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.completed == early)
    #expect(model.items == shown)
    #expect(model.loading)
    model.closeTimeline()
    try await typing.waitFor { !model.loading }
    #expect(model.completed?.query == "violet invoice")

    model.showTimeline(model.items)
    typing.type("violet")
    try await typing.waitFor { !model.loading }
    #expect(model.completed?.query == "violet")
    model.closeTimeline()
    await typing.end()
}

@MainActor @Test(.timeLimit(.minutes(1)))
func theNewestWordsAreSearchedWhenAnEarlySearchEnds() async throws {
    let typing = try await Typing()
    let model = typing.model
    let database = typing.fixture.context.database
    let (held, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    Thread.detachNewThread {
        database.database.locked {
            held.signal()
            release.wait()
        }
    }
    await Task.detached { waitFor(held) }.value
    for words in ["viol", "viole", "violet"] {
        typing.type(words, pause: .seconds(60))
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.completed == nil)
    release.signal()
    try await typing.waitFor { model.completed?.query == "violet" }
    #expect(model.loading)
    #expect(!model.items.isEmpty)
    await typing.end()
}

private func waitFor(_ semaphore: DispatchSemaphore) { semaphore.wait() }

@MainActor @Test func returnWithNothingShownWaitsForTheFullList() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    model.open()
    try await typing.gate.waitUntilAsked("violet")
    #expect(model.searching)
    #expect(model.items.isEmpty)
    await typing.gate.release("violet")
    try await typing.waitFor { !model.loading }
    #expect(model.detail == model.items.first)
    #expect(model.detail != nil)
    await typing.end()
}

private func row(_ name: String) -> SearchItem {
    SearchItem(
        source: .screen(
            Moment(
                timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                appName: name,
                bundleID: "test.typing",
                windowTitle: name,
                text: name,
                source: .accessibility
            )
        ),
        snippet: name,
        score: 1,
        foundBy: [.keyword]
    )
}

@MainActor @Test func aPickedRowStaysPickedOrTheChoiceClears() {
    let model = SearchPanelModel()
    let (first, second, third) = (row("first"), row("second"), row("third"))
    func list(_ words: String, _ items: [SearchItem]) {
        model.request.query = words
        model.accept(SearchResponse(items: items, mode: .hybrid), for: model.request)
    }
    list("vio", [first, second])
    model.move(1)
    list("viol", [third, first, second])
    #expect(model.selection == 2)

    list("viole", [first, third])
    #expect(model.selection == -1)
    model.open()
    #expect(model.detail == nil)

    model.accept(SearchResponse(items: [third, first], mode: .hybrid), for: model.request)
    #expect(model.selection == -1)
    model.move(1)
    #expect(model.selection == 0)

    list("orange", [first, second, third])
    #expect(model.selection == 0)
    model.move(1)
    list("vio", [second, first])
    #expect(model.selection == 0)
}

@MainActor @Test func returnOpensTheRowThatIsShownNotOneThatComesLater() {
    let model = SearchPanelModel()
    let (old, new) = (row("old"), row("new"))
    model.request.query = "vio"
    model.accept(SearchResponse(items: [old], mode: .hybrid), for: model.request)
    model.request.query = "violet"
    model.open()
    #expect(model.detail == old)
    #expect(model.opened?.query == "vio")
    model.accept(SearchResponse(items: [new], mode: .hybrid), for: model.request)
    #expect(model.detail == old)
    model.back()
    #expect(model.selection == -1)
    #expect(model.detail == nil)
}

@MainActor private func list(_ model: SearchPanelModel, _ words: String, _ items: [SearchItem]) {
    model.request.query = words
    model.accept(SearchResponse(items: items, mode: .hybrid), for: model.request)
}

@MainActor @Test func aClearedListNeverComesBack() {
    let model = SearchPanelModel()
    list(model, "violet", [row("first")])
    model.request.query = ""
    model.request.query = "v"
    #expect(model.searching)
    model.request.query = "vi"
    #expect(model.searching)
    model.request.query = "violet"
    #expect(!model.searching)
    model.request.query = "violet i"
    #expect(!model.searching)
    model.request.query = "orange"
    model.request.query = "vase"
    #expect(model.searching)
}

@MainActor @Test func choosingAnotherKindOfMatchHidesAFinishedList() {
    let model = SearchPanelModel()
    model.request.mode = .keyword
    list(model, "violet", [row("first")])
    #expect(!model.searching)
    model.request.mode = .hybrid
    #expect(model.searching)
}

@MainActor @Test func typingAfterAChoiceClearedPicksTheTopRowAgain() {
    let model = SearchPanelModel()
    let (first, second) = (row("first"), row("second"))
    list(model, "vio", [first, second])
    model.move(1)
    list(model, "viol", [first])
    #expect(model.selection == -1)
    model.request.query = "viole"
    model.request.query = "viol"
    #expect(model.selection == 0)
    model.open()
    #expect(model.detail == first)
}

@MainActor @Test func theFullListWaitsWhileSomeoneHasScrolledOrMarkedRows() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    #expect(model.completed?.mode == .keyword)
    try #require(model.items.count > 2)
    let shown = model.items
    model.marks.viewport = 900
    model.marks.setMarked(true, at: 1)
    model.marks.setMarked(true, at: 2)
    let marked = model.marks.selection

    await typing.gate.release("violet")
    try await typing.waitFor { model.held == .scrolled }
    #expect(model.listTitle == "Word matches for “violet” · Scroll up for all matches")
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.items == shown)
    #expect(model.marks.selection == marked)

    model.marks.viewport = 0
    try await typing.waitFor { model.held == .marked }
    #expect(model.listTitle == "Word matches for “violet” · Clear the selection for all matches")
    #expect(model.items == shown)
    #expect(model.marks.selection == marked)

    model.marks.clear()
    try await typing.waitFor { !model.loading }
    #expect(model.completed?.mode == .hybrid)
    #expect(model.held == nil)
    await typing.end()
}

@MainActor @Test func typingOnLetsGoOfAListSomeoneScrolled() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    model.marks.viewport = 900
    model.marks.setMarked(true, at: 1)
    await typing.gate.release("violet")
    try await typing.waitFor { model.held != nil }

    typing.type("violet in", pause: .seconds(60))
    #expect(model.held == nil)
    try await typing.waitFor { model.completed?.query == "violet in" }
    #expect(model.marks.selection.isEmpty)
    await typing.end()
}

@MainActor @Test(arguments: [true, false])
func noMatchesWaitsForAPauseWhenOnlyWordsCount(phrase: Bool) async throws {
    let typing = try await Typing()
    let model = typing.model
    if phrase { model.request.phrase = true } else { model.request.mode = .keyword }
    typing.type("orange", pause: .seconds(60))
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.searching)
    typing.type("violet", pause: .seconds(60))
    try await typing.waitFor { !model.items.isEmpty }
    #expect(model.completed?.query == "violet")

    typing.type("violet zebra", pause: .seconds(3))
    try await Task.sleep(for: .milliseconds(200))
    #expect(!model.searching)
    #expect(model.completed?.query == "violet")
    try await typing.waitFor { !model.loading }
    #expect(model.items.isEmpty)
    await typing.end()
}

@MainActor @Test func goingBackToAFinishedSearchKeepsItsList() async throws {
    let typing = try await Typing()
    let model = typing.model
    try await typing.show("violet")
    let shown = model.items
    typing.type("violets")
    try await typing.gate.waitUntilAsked("violets")
    model.request.query = "violet"
    await typing.gate.release("violets")
    try await Task.sleep(for: .milliseconds(200))
    #expect(!model.loading)
    #expect(model.items == shown)
    await typing.end()
}

@MainActor @Test func typingTheSameWordsAgainStartsAnEarlyListAfresh() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet", pause: .seconds(60))
    try await typing.waitFor { model.completed?.query == "violet" }
    model.marks.setMarked(true, at: 1)
    model.request.query = ""
    #expect(model.searching)

    typing.type("violet", pause: .seconds(60))
    #expect(model.searching)
    try await typing.waitFor { !model.searching }
    #expect(model.completed?.query == "violet")
    #expect(model.marks.selection.isEmpty)
    await typing.end()
}

@MainActor @Test(.timeLimit(.minutes(1)))
func aSecondTimelineAlsoHoldsTheList() async throws {
    let typing = try await Typing()
    let model = typing.model
    try await typing.show("viol")
    model.showTimeline(model.items)
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    model.closeTimeline()
    let (early, shown) = (model.completed, model.items)
    model.showTimeline(shown)
    await typing.gate.release("violet")
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.completed == early)
    #expect(model.items == shown)
    model.closeTimeline()
    try await typing.waitFor { !model.loading }
    await typing.end()
}

@MainActor
final class ListView {
    let model: SearchPanelModel
    let scroll: SearchResultsScrollView
    private let window: NSWindow

    init(_ model: SearchPanelModel, height: CGFloat = 150) {
        _ = NSApplication.shared
        self.model = model
        scroll = SearchResultsScrollView(marks: model.marks)
        let frame = NSRect(x: 0, y: 0, width: 480, height: height)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        scroll.frame = frame
        let content = NSView(frame: frame)
        content.addSubview(scroll)
        window.contentView = content
        draw()
    }

    var offset: CGFloat { scroll.contentView.bounds.minY }

    func draw() {
        scroll.rows.update(
            query: model.request.query,
            cursor: model.selection,
            completed: model.completed
        )
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func wheel(to y: CGFloat) {
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func close() { window.close() }
}

@MainActor @Test func aListThatScrollsItselfToThePickedRowDoesNotHoldTheNextOne() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("viol", pause: .seconds(60))
    try await typing.waitFor { model.completed?.query == "viol" }
    let list = ListView(model)
    model.move(4)
    list.draw()
    #expect(list.offset > 0)

    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    #expect(model.completed?.query == "violet")
    #expect(model.selection > 1)
    list.draw()
    #expect(list.offset > 0)
    #expect(model.marks.viewport == list.offset)

    await typing.gate.release("violet")
    try await typing.waitFor { !model.loading }
    #expect(model.held == nil)
    list.close()
    await typing.end()
}

@MainActor @Test func aListSomeoneScrolledThemselvesHoldsTheNextOne() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    let list = ListView(model)
    list.wheel(to: 80)
    #expect(model.marks.viewport == 80)

    await typing.gate.release("violet")
    try await typing.waitFor { model.held == .scrolled }
    #expect(model.loading)

    list.wheel(to: 0)
    try await typing.waitFor { !model.loading }
    list.close()
    await typing.end()
}

@MainActor @Test func aScrolledListStaysHeldWhenAnArrowKeyMovesIt() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    let list = ListView(model)
    list.wheel(to: 80)
    model.move(4)
    list.draw()
    #expect(list.offset > 80)

    await typing.gate.release("violet")
    try await typing.waitFor { model.held == .scrolled }
    #expect(model.loading)

    list.wheel(to: 0)
    try await typing.waitFor { !model.loading }
    list.close()
    await typing.end()
}

@MainActor @Test func anAnswerHeldForLongIsLookedUpAgain() async throws {
    let typing = try await Typing()
    let model = typing.model
    model.longestHeldAnswer = .milliseconds(100)
    typing.type("violet")
    try await typing.gate.waitUntilAsked("violet")
    model.marks.viewport = 900
    await typing.gate.release("violet")
    try await typing.waitFor { model.held == .scrolled }
    try await Task.sleep(for: .milliseconds(200))
    let kept = typing.fixture.start.addingTimeInterval(4 * 3_600)
    _ = try typing.fixture.context.database.deleteRecords(from: .distantPast, to: kept)

    model.marks.viewport = 0
    try await typing.waitFor { !model.loading }

    #expect(!model.items.isEmpty)
    #expect(model.items.allSatisfy { $0.time >= kept })
    await typing.end()
}

@MainActor @Test(arguments: [true, false])
func anAnswerHeldForLongNeverShowsForLaterWords(phrase: Bool) async throws {
    let typing = try await Typing()
    let model = typing.model
    model.longestHeldAnswer = .milliseconds(100)
    model.request.mode = .keyword
    model.request.phrase = phrase
    typing.type("violet")
    try await typing.waitFor { !model.loading }
    typing.type("violet invoice")
    model.marks.viewport = 900
    try await typing.waitFor { model.held == .scrolled }
    try await Task.sleep(for: .milliseconds(200))
    let kept = typing.fixture.start.addingTimeInterval(4 * 3_600)
    _ = try typing.fixture.context.database.deleteRecords(from: .distantPast, to: kept)

    var shown: [SearchItem] = []
    let watch = model.$items.dropFirst().sink { shown += $0 }
    typing.type("violet invoice 5", pause: .seconds(60))
    try await typing.waitFor { !model.loading }

    #expect(!shown.isEmpty)
    #expect(shown.allSatisfy { $0.time >= kept })
    #expect(model.completed?.query == "violet invoice 5")
    watch.cancel()
    await typing.end()
}

@MainActor @Test func theTitlePromisesNothingWhenNothingWasFound() async throws {
    let typing = try await Typing()
    let model = typing.model
    model.request.mode = .keyword
    typing.type("violet")
    try await typing.waitFor { !model.loading }
    typing.type("violet zebra")
    model.marks.viewport = 900
    try await Task.sleep(for: .milliseconds(500))
    #expect(model.loading)
    #expect(model.held == nil)
    #expect(model.listTitle == "Top matches for “violet”")
    model.marks.viewport = 0
    try await typing.waitFor { !model.loading }
    #expect(model.items.isEmpty)
    await typing.end()
}

@MainActor @Test func marksFromBeforeTheLastLetterNeverHoldAList() async throws {
    let typing = try await Typing()
    let model = typing.model
    typing.type("violet", pause: .seconds(60))
    try await typing.waitFor { model.completed?.query == "violet" }
    model.marks.extend(from: 0, to: 1)
    #expect(!model.marks.selection.isEmpty)
    typing.type("violet in", pause: .seconds(60))
    model.marks.cursorMoved()
    try await typing.waitFor { model.completed?.query == "violet in" }
    #expect(model.marks.selection.isEmpty)
    await typing.end()
}
