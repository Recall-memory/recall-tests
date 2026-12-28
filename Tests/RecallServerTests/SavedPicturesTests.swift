import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing
import os

@testable import RecallServer

private struct Hide: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let settings: String
    let page: ExcludedPage

    static let all =
        ExcludedPage.all.map {
            Hide(testDescription: "excluded \($0.testDescription)", settings: $0.settings, page: $0)
        } + [
            Hide(
                testDescription: "hidden app",
                settings: #"{"claudeHiddenBundleIDs":["com.example.Vault"]}"#,
                page: ExcludedPage.all[0]
            ),
            Hide(
                testDescription: "hidden site",
                settings: #"{"claudeHiddenHosts":["clinic.example"]}"#,
                page: ExcludedPage.all[1]
            ),
        ]
}

extension VisualFixture {
    fileprivate func saved(opened: (@Sendable () -> Void)? = nil) throws -> SavedPictures {
        try SavedPictures(
            database: database,
            dataDirectory: folder,
            files: Self.media(folder, mediaKey, opened: opened)
        )
    }

    fileprivate func place(of frame: FrameRecord?) -> Int? {
        frame.flatMap { frame in frames.firstIndex { $0.id == frame.id } }
    }
}

@Test func withoutRulesASavedPictureComesByTimeAndByMoment() async throws {
    let fixture = try await VisualFixture.make { [VisualFixture.moment(at: $0 - 1, until: $0 + 9)] }
    defer { fixture.remove() }
    let pictures = try fixture.saved()
    let first = try #require(try pictures.near(fixture.start, displayID: nil))
    #expect(fixture.place(of: first) == 0)
    #expect(try await pictures.png(of: first) != nil)
    #expect(try pictures.near(fixture.start, displayID: 77) == nil)
    let row = try #require(first.momentRowID)
    #expect(fixture.place(of: try pictures.of(.row(row), displayID: nil)) == 0)
    let page = try #require(
        try fixture.database.moments.moments(from: .distantPast, to: .distantFuture).first
    )
    #expect(fixture.place(of: try pictures.of(.id(page.id), displayID: nil)) == 0)
    #expect(try pictures.of(.id(page.id), displayID: 77) == nil)
    #expect(try pictures.of(.id(UUID()), displayID: nil) == nil)
}

@Test(arguments: Hide.all)
private func aRuleKeepsASavedPictureIn(_ rule: Hide) async throws {
    let fixture = try await VisualFixture.make { [rule.page.moment(at: $0 - 1, until: $0 + 9)] }
    defer { fixture.remove() }
    try fixture.configure(#"{"recordPrivateWindows":true}"#)
    let before = try fixture.saved()
    let shown = try #require(try before.near(fixture.start, displayID: nil))
    let row = try #require(shown.momentRowID)
    let page = try #require(
        try fixture.database.moments.moments(from: .distantPast, to: .distantFuture).first
    )

    try fixture.configure(rule.settings)
    #expect(try await before.png(of: shown) == nil)
    let pictures = try fixture.saved()
    #expect(try pictures.near(fixture.start, displayID: nil) == nil)
    #expect(try pictures.beyond(fixture.start + 3_600, displayID: nil) == nil)
    #expect(try pictures.of(.row(row), displayID: nil) == nil)
    #expect(try pictures.of(.id(page.id), displayID: nil) == nil)
}

@Test func theNextPictureComesWhenTheNearestIsHidden() async throws {
    let fixture = try await VisualFixture.make {
        [
            ExcludedPage.all[0].moment(at: $0 - 60),
            VisualFixture.moment(at: $0 + 5, until: $0 + 9),
        ]
    }
    defer { fixture.remove() }
    try fixture.configure("{}")
    #expect(fixture.place(of: try fixture.saved().near(fixture.start, displayID: nil)) == 0)
    try fixture.configure(#"{"claudeHiddenBundleIDs":["com.example.Vault"]}"#)
    let next = try #require(try fixture.saved().near(fixture.start, displayID: nil))
    #expect(next.capturedAt >= fixture.start + 5)
    let far = try #require(try fixture.saved().beyond(fixture.start - 3_600, displayID: nil))
    #expect(far.id == next.id)
}

@Test(
    arguments: [
        #"{"excludedBundleIDs":["com.example.Vault"]}"#,
        #"{"claudeHiddenBundleIDs":["com.example.Vault"]}"#,
    ]
)
func aRuleSetWhileASavedPictureIsReadStillCounts(settings: String) async throws {
    let fixture = try await VisualFixture.make {
        [ExcludedPage.all[0].moment(at: $0 - 1, until: $0 + 9)]
    }
    defer { fixture.remove() }
    try fixture.configure("{}")
    let folder = fixture.folder
    let shown = try #require(try fixture.saved().near(fixture.start, displayID: nil))
    let pictures = try fixture.saved(
        opened: { try? VisualFixture.configure(settings, in: folder) }
    )
    #expect(try await pictures.png(of: shown) == nil)
}

@Test func settingsThatAreDamagedOrLostGiveNoSavedPicture() async throws {
    let fixture = try await VisualFixture.make { [VisualFixture.moment(at: $0 - 1, until: $0 + 9)] }
    defer { fixture.remove() }
    try fixture.configure("{}")
    let pictures = try fixture.saved()
    let shown = try #require(try pictures.near(fixture.start, displayID: nil))
    try fixture.configure("{")
    #expect(throws: APIError.self) { try fixture.saved() }
    await #expect(throws: APIError.self) { try await pictures.png(of: shown) }
    try fixture.configure("{}")
    #expect(try await fixture.saved().png(of: shown) != nil)
    try FileManager.default.removeItem(
        at: fixture.folder.appendingPathComponent(UserSettings.fileName)
    )
    #expect(throws: APIError.self) { try fixture.saved() }
    await #expect(throws: APIError.self) { try await pictures.png(of: shown) }
}

@Test func thePictureNamedIsTheNearestThatPassesHoweverManyAreKeptBack() async throws {
    let fixture = try await VisualFixture.make { [VisualFixture.moment(at: $0 - 1, until: $0 + 9)] }
    defer { fixture.remove() }
    try fixture.configure(#"{"excludedBundleIDs":["com.example.Vault"]}"#)
    let segment = try #require(
        try fixture.database.video.segment(id: fixture.frames[0].videoSegmentID)
    )
    func attest(_ keptBack: ClosedRange<Int>) throws {
        let slots = fixture.frames.enumerated().map { place, frame in
            CoverageSlot(
                start: frame.capturedAt,
                end: frame.capturedAt + 0.001,
                state: .fresh(offsetMilliseconds: frame.offsetMilliseconds, source: .stream),
                apps: VisibleApps(
                    bundleIDs: keptBack.contains(place)
                        ? [VisualFixture.bundleID, "com.example.Vault"].sorted()
                        : [VisualFixture.bundleID],
                    browserWindows: 0
                )
            )
        }
        try CoverageWriter(
            database: fixture.database,
            files: VisualFixture.media(fixture.folder, fixture.mediaKey)
        ).attest(
            segment,
            evidence: SegmentEvidence(
                session: CaptureSessionID(),
                slots: slots,
                attribution: .captureFilter,
                rules: VisualFixture.standard
            )
        )
    }
    try attest(0...2)
    let pictures = try fixture.saved()
    for away in [-60.0, -7_200, -80_000] {
        let time = fixture.start + away
        #expect(fixture.place(of: try pictures.beyond(time, displayID: nil)) == 3, "\(away)")
    }
    #expect(fixture.place(of: try pictures.near(fixture.start - 60, displayID: nil)) == 3)
    #expect(try pictures.beyond(fixture.start - 90_000, displayID: nil) == nil)
    #expect(try pictures.beyond(fixture.start - 60, displayID: 77) == nil)
}

@Test func aKeyThatCannotBeReadIsNamedAndAskedForOnce() async throws {
    enum KeyProblem: Error { case refused }
    let fixture = try await VisualFixture.make { [VisualFixture.moment(at: $0 - 1, until: $0 + 9)] }
    defer { fixture.remove() }
    let asked = OSAllocatedUnfairLock(initialState: 0)
    let pictures = try SavedPictures(
        database: fixture.database,
        dataDirectory: fixture.folder,
        files: LazyMediaFiles {
            asked.withLock { $0 += 1 }
            throw KeyProblem.refused
        }
    )
    #expect(throws: KeyProblem.self) { try pictures.near(fixture.start, displayID: nil) }
    #expect(asked.withLock { $0 } == 1)
    #expect(throws: KeyProblem.self) { try pictures.beyond(fixture.start, displayID: nil) }
    #expect(asked.withLock { $0 } == 2)
}

@Test func aPictureThatCannotBeReadIsAnErrorUntilARuleKeepsItIn() async throws {
    let fixture = try await VisualFixture.make {
        [ExcludedPage.all[0].moment(at: $0 - 1, until: $0 + 9)]
    }
    defer { fixture.remove() }
    try fixture.configure("{}")
    let shown = try #require(try fixture.saved().near(fixture.start, displayID: nil))
    let segment = try #require(try fixture.database.video.segment(id: shown.videoSegmentID))
    try FileManager.default.removeItem(at: fixture.folder.appendingPathComponent(segment.file))
    await #expect(throws: (any Error).self) { try await fixture.saved().png(of: shown) }
    let folder = fixture.folder
    let pictures = try fixture.saved(
        opened: {
            try? VisualFixture.configure(
                #"{"excludedBundleIDs":["com.example.Vault"]}"#,
                in: folder
            )
        }
    )
    #expect(try await pictures.png(of: shown) == nil)
}

@Test(arguments: ExcludedPage.all.suffix(2))
func theSavedChoiceToLeavePrivateWindowsOutKeepsASavedPictureIn(_ page: ExcludedPage) async throws {
    let fixture = try await VisualFixture.make { [page.moment(at: $0 - 1, until: $0 + 9)] }
    defer { fixture.remove() }
    try fixture.configure(#"{"recordPrivateWindows":true}"#)
    let pictures = try fixture.saved()
    let shown = try #require(try pictures.near(fixture.start, displayID: nil))
    #expect(try await pictures.png(of: shown) != nil)
    try Data(#"{"choice":"privateWindowsLeftOut"}"#.utf8).write(
        to: RecordChoiceFile.url(in: fixture.folder)
    )
    #expect(try await pictures.png(of: shown) == nil)
    #expect(try fixture.saved().near(fixture.start, displayID: nil) == nil)
}
