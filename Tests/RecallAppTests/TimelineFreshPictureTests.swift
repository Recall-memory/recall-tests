import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

private final class AskedSaves: @unchecked Sendable {
    typealias Ask = (ranges: [ClosedRange<Date>], isWanted: @Sendable () async -> Bool)

    private let lock = NSLock()
    private var asks: [Ask] = []

    var all: [Ask] { lock.withLock { asks } }

    func add(_ ranges: [ClosedRange<Date>], _ isWanted: @escaping @Sendable () async -> Bool) {
        lock.withLock { asks.append((ranges, isWanted)) }
    }

    func reach(_ count: Int) async throws {
        for _ in 0..<3_000 where all.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(all.count >= count)
    }
}

@MainActor
private final class FreshPage {
    let fixture: TimelineFixture
    let panel = SearchPanelModel()
    let frames = TimelineFrameSaves()
    let saves = AskedSaves()
    var records = true

    init() throws {
        fixture = try TimelineFixture()
        let database = fixture.context.database
        panel.timelineOpened = { [self] session in
            let items = session.items
            panel.requestSelectionFrames(
                using: frames,
                ranges: { await TimelineFrameRanges.load($0, database: database) },
                allowed: { self.records },
                save: TimelineFrameRanges.rechecked(items, database: database) { [saves] in
                    saves.add($0, $1)
                }
            )
        }
    }

    func player() -> TimelinePlayerModel {
        let start = fixture.start
        return TimelinePlayerModel(
            refreshDelay: .seconds(60),
            watchWindow: (.seconds(600), .seconds(600)),
            now: { start.addingTimeInterval(120) }
        )
    }

    func clean() {
        panel.closeTimeline()
        panel.timelineOpened = { _ in }
        fixture.clean()
    }
}

@MainActor
@Test func bothWaysToATimelineAroundAResultAskForItsPictures() async throws {
    let page = try FreshPage()
    defer { page.clean() }
    let item = try page.fixture.moment(20, updated: 23)
    var state = MenuState()
    state.isDatabaseOpen = true
    let panel = page.panel
    panel.access = { true }
    panel.update(state, search: page.fixture.panel.search)
    await panel.refresh(panel.request, using: page.fixture.panel.search)
    try #require(panel.items.map(\.source) == [item.source])
    var asked: [[SearchItem.Source]] = []
    panel.timelineOpened = { asked.append($0.items.map(\.source)) }

    panel.openTimeline()
    #expect(asked == [[item.source]])
    panel.closeTimeline()
    panel.open()
    try #require(panel.detail != nil)
    panel.openTimeline()
    #expect(asked == [[item.source], [item.source]])
}

@MainActor
@Test func aFreshPageWaitsForItsPictureThoughALaterPageFollows() async throws {
    let page = try FreshPage()
    defer { page.clean() }
    let chosen = try page.fixture.moment(20, updated: 23)
    _ = try page.fixture.moment(100, updated: 103, app: "Mail", text: "Synthetic later page")
    let player = page.player()
    page.panel.showMoment(chosen, player: player)
    await player.load(items: [chosen], context: page.fixture.context)
    try await page.saves.reach(1)

    #expect(player.frameStage == .saving)
    let ranges = try #require(page.saves.all.first?.ranges)
    #expect(ranges.allSatisfy { $0.upperBound < page.fixture.start.addingTimeInterval(100) })
    #expect(ranges.contains { $0.contains(page.fixture.start.addingTimeInterval(20.5)) })

    _ = try await page.fixture.movie(20.5, first: 0xFFFF_0000, second: 0xFF00_00FF)
    await player.refreshFrames()
    await player.settled()
    #expect(player.frameStage == .shown)
    #expect(player.frame?.record.capturedAt == page.fixture.start.addingTimeInterval(20.5))
}

@MainActor
@Test func nothingIsAskedForOrAwaitedWhileRecallDoesNotRecord() async throws {
    let page = try FreshPage()
    defer { page.clean() }
    let chosen = try page.fixture.moment(20, updated: 23)
    _ = try page.fixture.moment(100, updated: 103, app: "Mail", text: "Synthetic later page")
    page.records = false
    let player = page.player()
    page.panel.showMoment(chosen, player: player)
    await player.load(items: [chosen], context: page.fixture.context)

    #expect(player.frameStage == .missing)
    #expect(page.saves.all.isEmpty)
}

@MainActor
@Test func aPauseOrADeleteBeforeTheSaveEndsTheAsk() async throws {
    let page = try FreshPage()
    defer { page.clean() }
    let chosen = try page.fixture.moment(20, updated: 23)
    page.panel.showMoment(chosen, player: page.player())
    try await page.saves.reach(1)
    let isWanted = try #require(page.saves.all.first?.isWanted)

    #expect(await isWanted())
    page.records = false
    #expect(await !isWanted())
    page.records = true
    #expect(await isWanted())
    _ = try page.fixture.context.database.moments.delete(
        from: page.fixture.start.addingTimeInterval(19),
        to: page.fixture.start.addingTimeInterval(25)
    )
    #expect(await !isWanted())
}

@MainActor
@Test func openingThePageAgainOrClosingItEndsTheEarlierAsk() async throws {
    let page = try FreshPage()
    defer { page.clean() }
    let chosen = try page.fixture.moment(20, updated: 23)
    page.panel.showMoment(chosen, player: page.player())
    try await page.saves.reach(1)
    page.panel.showMoment(chosen, player: page.player())
    try await page.saves.reach(2)

    #expect(await !page.saves.all[0].isWanted())
    #expect(await page.saves.all[1].isWanted())
    page.panel.closeTimeline()
    #expect(await !page.saves.all[1].isWanted())
}
