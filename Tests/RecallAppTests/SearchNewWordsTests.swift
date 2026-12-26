import AppKit
import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallServer
import RecallStorage
import RecallTestSupport
import SwiftUI
import Testing

@testable import RecallApp

@MainActor
private final class Stage {
    let fixture: PanelSearchFixture
    let search: PanelSearch
    let model = SearchPanelModel()
    var searches = 0
    var time: TimeInterval = 1_000

    init(nearest texts: [String] = [], hiding filter: ShareFilter? = nil) async throws {
        fixture = try PanelSearchFixture()
        for (index, text) in texts.enumerated() {
            try fixture.screen(Double(index) * 600, text: text)
        }
        let plain = fixture.context
        let database = filter.map { plain.database.hiding($0) } ?? plain.database
        let engine = HashingEmbeddingEngine(modelID: EmbeddingModel.bgeSmallEnglish.id)
        if !texts.isEmpty {
            _ = try await EmbeddingIndexer(
                database: plain.database,
                engine: engine,
                battery: .never
            ).indexAll()
        }
        search = PanelSearch(
            context: CaptureContext(
                config: plain.config,
                hardware: .heavy,
                database: database,
                mediaFiles: plain.mediaFiles
            ),
            search: ServiceSearch(database: database, engine: texts.isEmpty ? nil : engine)
        )
        var state = MenuState()
        state.isDatabaseOpen = true
        model.update(state, search: search)
        model.typingPause = .zero
        model.screenPause = .zero
        model.access = { true }
        model.clock = { [unowned self] in self.time }
    }

    func find(_ words: String) async {
        model.request.query = words
        await model.refresh(model.request, using: search)
    }

    func look(allowed: Bool = true) async {
        await model.findNewWords(using: search) {
            searches += 1
            return allowed
        }
    }

    @discardableResult
    func say(_ text: String) throws -> TranscriptRecord {
        try fixture.context.database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: Date().addingTimeInterval(-3),
                endedAt: Date().addingTimeInterval(-1),
                text: text
            )
        )
    }

    @discardableResult
    func show(_ text: String, app: String = "Browser") throws -> Moment {
        let page = Moment(
            timestamp: Date().addingTimeInterval(-30),
            appName: app,
            bundleID: "test.\(app)",
            windowTitle: "Planning",
            text: text,
            source: .accessibility
        )
        try fixture.context.database.moments.insert(page)
        return page
    }

    var texts: [String] { model.items.map(\.text) }

    func clean() { fixture.clean() }
}

private func waitFor(_ done: @MainActor () -> Bool) async throws {
    while !(await done()) { try await Task.sleep(for: .milliseconds(5)) }
}

private let nearest = ["the garden page", "the permission page", "lunch menu notes"]
private let line = "we moved the zeppelin review"

@MainActor @Test(.timeLimit(.minutes(2)), arguments: [[], nearest])
func anOpenSearchShowsALineSavedAMomentLater(before: [String]) async throws {
    let stage = try await Stage(nearest: before)
    defer { stage.clean() }
    let model = stage.model
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 720, height: 490),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    let host = NSHostingView(
        rootView: SearchPanelView(
            model: model,
            marks: model.marks,
            canAccess: { _ in true },
            dismiss: {}
        )
    )
    window.contentView = host
    defer {
        window.contentView = nil
        window.close()
    }
    model.request.query = "zeppelin"
    try await waitFor {
        host.layoutSubtreeIfNeeded()
        return model.completed == model.request
    }
    #expect(model.items.isEmpty == before.isEmpty)
    #expect(model.onlyNearest == !before.isEmpty)

    try stage.say(line)

    try await waitFor {
        host.layoutSubtreeIfNeeded()
        return stage.texts == [line]
    }
    #expect(!model.onlyNearest)
}

@MainActor @Test func aPageThatGainsTheWordsAppears() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    var page = try stage.show("the open document")
    await stage.find("zeppelin")
    await stage.look()
    #expect(stage.searches == 0)

    page.text = "the open document about a zeppelin"
    page.updatedAt = Date().addingTimeInterval(-1)
    try stage.fixture.context.database.moments.update(page)
    await stage.look()

    #expect(stage.texts == [page.text])
}

@MainActor @Test func aLineSavedDuringTheSearchIsNotMissed() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    let model = stage.model
    model.request.query = "zeppelin"
    let mark = try await stage.search.savedMark(model.request)
    let page = try await stage.search.page(model.request)
    try stage.say(line)
    model.accept(
        SearchResponse(items: page.items, mode: page.mode, note: page.note),
        for: model.request,
        mark: mark
    )
    #expect(model.items.isEmpty)

    await stage.look()

    #expect(stage.texts == [line])
}

@MainActor @Test func itSearchesAgainOnlyForSomethingNew() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    try stage.say("an older line")
    await stage.find("zeppelin")
    for _ in 0..<3 { await stage.look() }
    #expect(stage.searches == 0)

    try stage.say("another subject")
    for _ in 0..<3 { await stage.look() }
    #expect(stage.searches == 1)
    #expect(stage.model.items.isEmpty)

    try stage.say(line)
    await stage.look()
    #expect(stage.searches == 2)
    #expect(stage.texts == [line])

    try stage.say("the zeppelin again")
    for _ in 0..<3 { await stage.look() }
    #expect(stage.searches == 2)
    #expect(stage.texts == [line])
}

@MainActor @Test func searchesForNewWordsKeepTheirDistance() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    stage.model.screenPause = .seconds(3_600)
    await stage.find("zeppelin")
    try stage.say("another subject")
    await stage.look()
    try stage.say(line)
    for _ in 0..<3 { await stage.look() }
    #expect(stage.searches == 1)
    #expect(stage.model.items.isEmpty)

    stage.model.screenPause = .zero
    await stage.look()
    #expect(stage.searches == 2)
    #expect(stage.texts == [line])
}

@MainActor @Test func hiddenAndDeletedWordsNeverAppear() async throws {
    let stage = try await Stage(hiding: ShareFilter(bundleIDs: ["test.Vault"]))
    defer { stage.clean() }
    await stage.find("zeppelin")

    try stage.show("a hidden zeppelin", app: "Vault")
    await stage.look()
    #expect(stage.searches == 0)

    let said = try stage.say(line)
    _ = try stage.fixture.context.database.transcripts.delete(
        from: said.startedAt.addingTimeInterval(-1),
        to: said.endedAt.addingTimeInterval(1)
    )
    try stage.say("another subject")
    await stage.look()
    #expect(stage.searches == 1)
    #expect(stage.model.items.isEmpty)

    try stage.say(line)
    await stage.look(allowed: false)
    #expect(stage.model.items.isEmpty)
    await stage.look()
    #expect(stage.texts == [line])
}

@MainActor @Test(arguments: ["picked", "marked", "scrolled", "pressed", "opened"], [false, true])
func aListInUseStays(use: String, isDuringTheSearch: Bool) async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("zeppelin")
    let shown = model.items
    #expect(model.onlyNearest)
    try stage.say(line)
    func begin() {
        switch use {
        case "picked": model.move(1)
        case "marked": model.marks.toggle(at: 1)
        case "scrolled": model.marks.viewport = 100
        case "pressed": model.marks.pointerDown(row: 0, modifiers: [])
        default: model.detail = shown.first
        }
    }

    if !isDuringTheSearch { begin() }
    await model.findNewWords(using: stage.search) {
        if isDuringTheSearch { begin() }
        return true
    }

    #expect(model.items == shown)
}

@MainActor
@Test(arguments: [
    "picked", "marked", "scrolled", "pressed", "opened", "openedByItself", "timeline",
])
func aListThatWasUsedStaysAfterwards(use: String) async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    if use == "openedByItself" {
        model.request.query = "zeppelin"
        model.open()
    }
    await stage.find("zeppelin")
    let shown = model.items
    #expect(shown.count > 1)
    switch use {
    case "picked": model.move(1)
    case "marked":
        model.marks.toggle(at: 1)
        _ = model.marks.escape()
    case "scrolled":
        model.marks.viewport = 100
        model.marks.viewport = 0
    case "pressed":
        model.marks.pointerDown(row: 0, modifiers: [])
        _ = model.marks.pointerUp(row: 2)
    case "opened":
        model.detail = shown.first
        model.back()
    case "openedByItself":
        #expect(model.detail == shown.first)
        model.back()
    default:
        model.showTimeline(shown)
        model.closeTimeline()
    }
    #expect(model.newWordsWatch == model.request)
    try stage.say(line)

    await stage.look()
    #expect(model.items == shown)
    #expect(stage.searches == 0)

    await stage.find("")
    await stage.find("zeppelin")
    #expect(stage.texts.contains(line))
}

@MainActor @Test(arguments: ["moved", "typedOn", "timeline"])
func anEmptyListKeepsLooking(use: String) async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    let model = stage.model
    try stage.show("a zebra")
    var expected = line
    switch use {
    case "moved":
        model.request.query = "zeppelin"
        model.move(1)
        await stage.find("zeppelin")
    case "typedOn":
        await stage.find("zebra")
        model.move(0)
        await stage.find("zebra zeppelin")
        #expect(model.selection == -1)
        expected = "the zebra and the zeppelin"
    default:
        await stage.find("zeppelin")
        #expect(model.showRecent() != nil)
        model.closeTimeline()
    }
    #expect(model.items.isEmpty)
    try stage.say(expected)

    await stage.look()

    #expect(stage.texts == [expected])
    #expect(model.selection == 0)
}

@MainActor @Test func aMatchAfterTheNearestAreDeletedIsNotCalledNearest() async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("zeppelin")
    #expect(model.onlyNearest)
    try stage.fixture.context.database.moments.delete(from: .distantPast, to: .distantFuture)
    await model.dropGoneRows(using: stage.search)
    #expect(model.items.isEmpty)
    try stage.say(line)

    await stage.look()

    #expect(stage.texts == [line])
    #expect(!model.onlyNearest)
    #expect(model.note == nil)
    #expect(model.newWordsWatch == nil)
}

@MainActor @Test(arguments: [false, true])
func searchesByWordsAndPhrasesLookToo(isPhrase: Bool) async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    stage.model.searchBy = isPhrase ? nil : .keyword
    await stage.find("zeppelin review")
    try stage.say(line)
    await stage.look()
    #expect(stage.texts == [line])
}

@MainActor @Test func filtersDecideWhatCountsAsNew() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    let model = stage.model
    model.request.app = "Editor"
    await stage.find("zeppelin")
    try stage.show("a zeppelin in the browser")
    try stage.say(line)
    await stage.look()
    #expect(stage.searches == 0)
    try stage.show("a zeppelin in the editor", app: "Editor")
    await stage.look()
    #expect(stage.texts == ["a zeppelin in the editor"])

    model.resetFilters()
    model.period = .yesterday
    await model.refresh(model.request, using: stage.search)
    #expect(model.completed == model.request)
    #expect(model.newWordsWatch == nil)
}

@MainActor @Test func returnShowsANewMatchInsteadOfOpening() async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    model.screenPause = .seconds(3_600)
    await stage.find("zeppelin")
    try stage.say("another subject")
    await stage.look()
    try stage.say(line)
    await stage.look()
    #expect(model.onlyNearest)

    model.open()
    #expect(model.openWhenReady != nil)
    #expect(model.showsProgress)
    await model.returnLook?.value

    #expect(stage.texts == [line])
    #expect(model.openWhenReady == nil)
    #expect(!model.showsProgress)
    model.open()
    #expect(model.detail == nil)
    stage.time += 1
    model.open()
    #expect(model.detail?.text == line)
}

@MainActor @Test(arguments: [false, true])
func returnOpensTheNearestWhenNothingIsNew(isPressedAgain: Bool) async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("zeppelin")
    let first = try #require(model.items.first)

    model.open()
    #expect(model.detail == nil)
    if isPressedAgain {
        model.open()
        #expect(model.detail == first)
    }
    await model.returnLook?.value

    #expect(model.detail == first)
    #expect(model.openWhenReady == nil)
}

@MainActor @Test(arguments: ["closed", "locked", "typed"])
func aReturnThatIsNoLongerWantedOpensNothing(why: String) async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("zeppelin")
    let shown = model.items
    try stage.say(line)
    model.open()
    let look = try #require(model.returnLook)
    switch why {
    case "closed": model.stopSearching()
    case "locked": model.access = { false }
    default: model.request.query = "zebra"
    }

    await look.value
    #expect(model.detail == nil)
    #expect(model.items == shown)
    #expect(model.openWhenReady == nil)
    guard why == "typed" else { return }

    await stage.find("zebra")
    #expect(model.onlyNearest)
    model.open()
    #expect(model.detail == nil)
    await model.returnLook?.value
    #expect(model.detail != nil)
}

@MainActor @Test func returnOnAnEmptyListShowsANewMatch() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    let model = stage.model
    await stage.find("zeppelin")
    model.open()
    await model.returnLook?.value
    #expect(model.openWhenReady == nil)
    #expect(model.detail == nil)

    try stage.say(line)
    model.open()
    await model.returnLook?.value
    #expect(stage.texts == [line])
    #expect(model.detail == nil)
}

@MainActor @Test func returnOpensAtOnceWhereNothingLooks() async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("garden")
    model.open()
    #expect(model.detail != nil)
    model.back()

    await stage.find("zeppelin")
    model.move(1)
    let chosen = model.items[model.selection]
    model.open()
    #expect(model.detail == chosen)
}

@MainActor @Test(arguments: ["picked", "marked", "scrolled", "typed", "deleted"])
func aWaitingReturnEndsWhenTheListIsUsed(use: String) async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("zeppelin")
    model.openWhenReady = .init(request: model.request, timeline: false)
    switch use {
    case "picked": model.move(1)
    case "marked": model.marks.toggle(at: 1)
    case "scrolled": model.marks.viewport = 100
    case "typed": model.request.query = "zeppelins"
    default:
        try stage.fixture.context.database.moments.delete(from: .distantPast, to: .distantFuture)
        await model.dropGoneRows(using: stage.search)
    }
    #expect(model.openWhenReady == nil)
}

@MainActor @Test func aSearchLeftAloneChecksLessOften() async throws {
    let stage = try await Stage()
    defer { stage.clean() }
    let model = stage.model
    model.quietAfter = .zero
    model.quietPause = .seconds(3_600)
    await stage.find("zeppelin")
    await stage.look()
    try stage.say(line)
    for _ in 0..<3 { await stage.look() }
    #expect(stage.searches == 0)
    #expect(model.items.isEmpty)

    model.quietAfter = .seconds(3_600)
    await stage.look()
    #expect(stage.texts == [line])
}

@MainActor @Test func theListsOwnScrollingIsNotUse() async throws {
    let stage = try await Stage(
        nearest: [
            "garden roses need water", "garden gate paint colour", "garden party guests arrive",
            "garden shed tools sorted", "garden pond fish food", "garden wall bricks ordered",
        ]
    )
    defer { stage.clean() }
    let model = stage.model
    await stage.find("garden")
    let list = ListView(model)
    defer { list.close() }
    list.wheel(to: 80)
    #expect(model.marks.viewport == 80)

    await stage.find("zeppelin")
    #expect(model.onlyNearest)
    list.draw()
    #expect(list.offset == 0)
    try stage.say(line)
    await stage.look()

    #expect(stage.texts == [line])
}

@MainActor @Test func otherListsDoNotLookForNewWords() async throws {
    let stage = try await Stage(nearest: nearest)
    defer { stage.clean() }
    let model = stage.model
    await stage.find("")
    #expect(model.newWordsWatch == nil)
    await stage.find("garden")
    #expect(!model.onlyNearest)
    #expect(model.newWordsWatch == nil)
    await stage.find("zeppelin")
    #expect(model.newWordsWatch == model.request)
    model.request.mode = .meaning
    #expect(model.newWordsWatch == nil)
    await model.refresh(model.request, using: stage.search)
    #expect(model.completed == model.request)
    #expect(model.newWordsWatch == nil)
}
