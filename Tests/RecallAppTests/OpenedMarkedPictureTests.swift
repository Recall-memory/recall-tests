import AppKit
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallApp
@testable import RecallAudio
@testable import RecallKit

private func hideFromAIApps(in context: CaptureContext) throws {
    let rules = """
        {"claudeHiddenBundleIDs": ["test.secret"], "claudeHiddenHosts": ["example.com"]}
        """
    try Data(rules.utf8).write(to: ConfigFile.url(in: context.dataDirectory))
}

private let secret = VisibleApps(bundleIDs: ["test.browser", "test.secret"], browserWindows: 1)

@MainActor
private func recordsOpened(_ item: SearchItem, player: MomentDetailModel) -> Bool {
    let model = SearchPanelModel()
    model.detail = item
    model.detailPlayer = player
    return OwnWindowScene.view(of: model, windowID: 9) != nil
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [[], [7], [0, 7]] as [[UInt32]])
func anOpenedResultShowsAPictureThatStaysOnThisMac(windows: [UInt32]) async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let context = fixture.context
    try hideFromAIApps(in: context)
    let item = try fixture.moment(10)
    try await LocalPlayRig.save(
        into: context,
        at: fixture.start.addingTimeInterval(10),
        windows: windows,
        lasting: 300,
        apps: windows.isEmpty ? nil : secret
    )
    let model = MomentDetailModel()
    var waits = 0

    await model.load(
        item: item,
        context: context,
        now: fixture.start.addingTimeInterval(20),
        wait: { _ in waits += 1 }
    )

    let saved = fixture.start.addingTimeInterval(10.75)
    #expect(waits == 0)
    #expect(model.frame == nil)
    #expect(model.localPicture?.capturedAt == saved)
    #expect(try TimelineFixture.color(of: model.image).blueComponent > 0.8)
    #expect(model.frameAccessibilityLabel != nil)
    #expect(!recordsOpened(item, player: model))
    await model.recheck(item: item, context: context)
    #expect(model.localPicture?.capturedAt == saved)

    _ = try RecentDeleter(
        database: context.database,
        mediaFolder: MediaFolder(dataDirectory: context.dataDirectory)
    )
    .delete(
        from: fixture.start.addingTimeInterval(200),
        to: fixture.start.addingTimeInterval(201)
    )
    await model.recheck(item: item, context: context)
    #expect(model.canShowDetails)
    #expect(model.localPicture == nil)
    #expect(model.image == nil)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func anOpenedResultWithoutAPictureStillSaysSo() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let item = try fixture.moment(10)
    try await LocalPlayRig.save(
        into: fixture.context,
        at: fixture.start.addingTimeInterval(60),
        windows: [0]
    )
    let model = MomentDetailModel()

    await model.load(
        item: item,
        context: fixture.context,
        now: fixture.start.addingTimeInterval(3_600)
    )
    #expect(model.localPicture == nil)
    #expect(model.image == nil)
    #expect(model.previewMessage == "No saved preview for this moment.")
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
func theTimelineShowsMarkedPicturesOfTwoDisplaysWhateverAIAppsMayNotSee(hides: Bool)
    async throws
{
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let context = fixture.context
    if hides { try hideFromAIApps(in: context) }
    let item = try fixture.moment(10, updated: 14)
    for (display, windows) in [(UInt32(1), [0]), (2, [0, 7])] as [(UInt32, [UInt32])] {
        try await LocalPlayRig.save(
            into: context,
            at: fixture.start.addingTimeInterval(10),
            display: display,
            windows: windows,
            lasting: 300,
            apps: secret
        )
    }
    let player = TimelinePlayerModel(
        gate: PreviewAudioGate(),
        cleanupDelay: .seconds(60),
        now: { fixture.start.addingTimeInterval(7_200) }
    )
    defer { player.stop() }
    await player.load(items: [item], context: context)
    await player.settled()

    #expect(player.localPicture?.displayID == 2)
    #expect(player.image != nil)
    let model = SearchPanelModel()
    model.timeline = TimelineSession(items: [item], canAccess: { true }, player: player)
    #expect(OwnWindowScene.view(of: model, windowID: 9) == nil)
}

@Test func theRulesForMeetingNotesStillReadTheHideList() async throws {
    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    try hideFromAIApps(in: fixture.context)
    let rules = try TimelineLocalScreen.hidden(in: fixture.context)
    #expect(rules.bundleIDs == ["test.secret"])
    #expect(rules.hosts == ["example.com"])
}
