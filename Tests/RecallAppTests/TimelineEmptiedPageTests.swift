import AppKit
import Foundation
import Observation
import RecallCore
import RecallKit
import RecallServer
import RecallStorage
import Testing
import os

@testable import RecallApp
@testable import RecallAudio

@Test func timelineStillShowsPicturesFromBeforeTheDeletedPeriod() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let context = fixture.context
    let page = try fixture.moment(0, app: "Vaultlike", text: "orchid ledger numbers")
    guard case .screen(let moment) = page.source else { return }
    for second in stride(from: 0.0, through: 120, by: 10) {
        context.database.moments.frontPages.saw(moment.id, at: fixture.start + second)
    }
    try fixture.frameRows([1, 20, 40])
    let window = RecentReplayWindow(start: fixture.start, end: fixture.start + 60)

    let deleted = try context.database.deleteRecords(
        from: fixture.start + 90,
        to: .distantFuture
    )

    #expect(deleted.moments == 1)
    let items = try await RecentReplayWindow.items(in: window, context: context)
    let evidence = try await TimelineEvidence.load(items: items, context: context, window: window)
    #expect(
        evidence.frames.flatMap { $0 }.map { $0.record.capturedAt.timeIntervalSince(fixture.start) }
            == [1, 20, 40]
    )
    #expect(evidence.lines.map(\.title) == ["Vaultlike"])
    #expect(evidence.lines.map(\.text) == [""])
}

@MainActor
private struct EmptiedPageTimeline {
    let fixture: TimelineFixture
    let player: TimelinePlayerModel

    init(replay: Bool) throws {
        fixture = try TimelineFixture()
        let page = try fixture.moment(
            0,
            updated: 60,
            app: "Vaultlike",
            text: "orchid ledger numbers"
        )
        for second in stride(from: 0.0, through: 120, by: 10) {
            guard case .screen(let moment) = page.source else { break }
            fixture.context.database.moments.frontPages.saw(moment.id, at: fixture.start + second)
        }
        try fixture.frameRows([1, 20, 40])
        let now = fixture.start + 200
        player = TimelinePlayerModel(
            makeSound: SilentSounds().make,
            gate: PreviewAudioGate(),
            tick: {
                try await Task.sleep(for: .milliseconds(20))
                return 0.02
            },
            refreshDelay: .seconds(600),
            cleanupDelay: .seconds(600),
            now: { now }
        )
        if replay { player.configureRecent(seconds: 3_600) }
    }

    func load(replay: Bool) async throws {
        let window = RecentReplayWindow(start: fixture.start, end: fixture.start + 60)
        let items =
            replay ? [] : try await RecentReplayWindow.items(in: window, context: fixture.context)
        await player.load(items: items, context: fixture.context)
        player.setReplayCovered(true)
    }

    var besideSpeech: Set<String> {
        Set(
            player.evidence?.spoken.values.flatMap(\.periods).map { period in
                guard case .screen(let moment) = period.item.source else { return "" }
                return moment.text
            } ?? []
        )
    }

    func delete() throws {
        let deleted = try fixture.context.database.deleteRecords(
            from: fixture.start + 90,
            to: .distantFuture
        )
        try #require(deleted.moments == 1)
    }

    var pictures: [TimeInterval]? {
        player.evidence?.frames.flatMap { $0 }
            .map { $0.record.capturedAt.timeIntervalSince(fixture.start) }
    }

    func clean() {
        player.stop()
        fixture.clean()
    }
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aTimelineWithAnEmptiedPageStaysAsItIs(replay: Bool) async throws {
    let open = try EmptiedPageTimeline(replay: replay)
    defer { open.clean() }
    try open.delete()
    try await open.load(replay: replay)
    try #require(open.pictures == [1, 20, 40])
    let changed = OSAllocatedUnfairLock(initialState: false)
    withObservationTracking {
        _ = open.player.evidence
    } onChange: {
        changed.withLock { $0 = true }
    }

    for _ in 0..<3 { await open.player.removeGone() }

    #expect(!changed.withLock { $0 })
    #expect(open.pictures == [1, 20, 40])
    #expect(open.player.evidence?.lines.map(\.title) == ["Vaultlike"])
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [true, false])
func anOpenTimelineKeepsOnlyThePicturesOfAPageThatIsEmptied(replay: Bool) async throws {
    let open = try EmptiedPageTimeline(replay: replay)
    defer { open.clean() }
    try await open.load(replay: replay)
    try #require(open.player.evidence?.lines.contains { $0.text.contains("orchid") } == true)

    try open.delete()
    for _ in 0..<3 { await open.player.removeGone() }

    #expect(open.pictures == [1, 20, 40])
    #expect(open.player.evidence?.lines.contains { $0.text.contains("orchid") } == false)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func aPageBesideSpeechLosesItsTextWhenItIsEmptied() async throws {
    let open = try EmptiedPageTimeline(replay: false)
    defer { open.clean() }
    let speech = try open.fixture.speech(30, length: 5)
    await open.player.load(items: [speech], context: open.fixture.context)
    try #require(open.besideSpeech == ["orchid ledger numbers"])

    try open.delete()
    await open.player.removeGone()

    #expect(open.besideSpeech == [""])
    #expect(open.player.evidence?.lines.map(\.text) == ["Synthetic speech"])
}

@Test func anEmptiedPageCountsAsGoneInAnOldList() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let context = fixture.context
    let page = try fixture.moment(0, app: "Vaultlike", text: "orchid ledger numbers")
    guard case .screen(let moment) = page.source else { return }
    for second in stride(from: 0.0, through: 120, by: 10) {
        context.database.moments.frontPages.saw(moment.id, at: fixture.start + second)
    }
    try fixture.frameRows([1])
    #expect(TimelineEvidence.isSaved(page.source, database: context.database))

    try context.database.deleteRecords(from: fixture.start + 90, to: .distantFuture)

    #expect(!TimelineEvidence.isSaved(page.source, database: context.database))
    let left = try #require(
        try TimelineEvidence.stored(page.source, database: context.database)
    )
    #expect(TimelineEvidence.isSaved(left, database: context.database))
}

@MainActor @Test func anOldRowOfAnEmptiedPageNoLongerOpens() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let context = fixture.context
    let page = try fixture.moment(0, app: "Vaultlike", text: "orchid ledger numbers")
    guard case .screen(let moment) = page.source else { return }
    for second in stride(from: 0.0, through: 120, by: 10) {
        context.database.moments.frontPages.saw(moment.id, at: fixture.start + second)
    }
    try fixture.frameRows([1])
    let before = try await MomentDetailSnapshot.load(item: page, context: context)
    #expect(before.frames.count == 1)

    try context.database.deleteRecords(from: fixture.start + 90, to: .distantFuture)

    let player = MomentDetailModel()
    defer { player.stop() }
    await player.load(item: page, context: context)
    #expect(player.message == "This moment is no longer available.")
    #expect(player.snapshot == nil)
}

@Test func quickSearchShowsNoPictureOfAnEmptiedPage() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let database = fixture.context.database
    let page = try fixture.moment(18, updated: 30, app: "Vaultlike", text: "orchid ledger")
    guard case .screen(let moment) = page.source else { return }
    for second in stride(from: 18.0, through: 120, by: 6) {
        database.moments.frontPages.saw(moment.id, at: fixture.start + second)
    }
    try await fixture.movie(20.5, first: 0xFFFF_0000, second: 0xFF00_00FF)
    let line = try fixture.speech(21, length: 3)
    let reader = SearchPictureReader(context: fixture.context)
    #expect(await reader.picture(for: page) != nil)
    #expect(await reader.picture(for: line) != nil)
    let search = PanelSearch(
        context: fixture.context,
        search: ServiceSearch(database: database, engine: nil)
    )
    let request = SearchRequest(query: "")
    #expect(try await search.stillShown([page], with: [page], for: request).shown.count == 1)

    let deleted = try database.deleteRecords(from: fixture.start + 90, to: .distantFuture)

    #expect(deleted.moments == 1)
    #expect(try database.video.frameCount() > 0)
    #expect(await reader.picture(for: page) == nil)
    #expect(await reader.picture(for: line) == nil)
    let checked = try await search.stillShown([page], with: [page], for: request)
    #expect(checked.shown.isEmpty && checked.rows.isEmpty)
}

@MainActor @Test func theQuestionSaysWhatGoesAndWhatStays() {
    let text = DeleteDialogs.confirmationAlert(minutes: 60).informativeText

    #expect(text.contains("already open when that time began"))
    #expect(text.contains("text, title, address and pins go too"))
    #expect(text.contains("older pictures in your Timeline can still show the page"))
    #expect(text.hasSuffix(" This cannot be undone."))
    #expect(!text.contains("own windows"))
    let more = DeleteDialogs.confirmationAlert(minutes: 60, hasRecallWindows: true).informativeText
    #expect(more.contains("Recordings of Recall’s own windows made since the oldest thing deleted"))
    #expect(more.hasSuffix(" This cannot be undone."))
}
