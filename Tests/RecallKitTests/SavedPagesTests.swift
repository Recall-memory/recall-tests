import Foundation
import RecallCore
import RecallScreen
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallStorage

extension DeleteRig {
    fileprivate func look(
        _ text: String,
        app: String = "Notes",
        at offset: TimeInterval
    ) throws -> CaptureOutcome {
        isReading = false
        return try show(text, title: app, app: app, at: offset)
    }

    fileprivate var savedUntil: TimeInterval? { savedUntil(from: 0) }

    fileprivate func savedUntil(from start: TimeInterval) -> TimeInterval? {
        database.moments.savedPages.end(for: Self.now + start)?.timeIntervalSince(Self.now)
    }

    fileprivate func refuseWrites(_ refuses: Bool) throws {
        try database.database.execute("PRAGMA query_only = \(refuses ? "ON" : "OFF")")
    }
}

@Test func everyLookAtASavedPageMovesTheTimeForward() throws {
    let rig = try DeleteRig()
    #expect(rig.savedUntil == nil)
    _ = try rig.look("a page", at: 0)
    #expect(rig.savedUntil == 0)
    #expect(try rig.look("a page", at: 10) == .unchanged)
    #expect(rig.savedUntil == 10)
    _ = try rig.look("private", app: "Vault", at: 20)
    #expect(rig.savedUntil == 20)

    rig.screen.current = nil
    _ = try rig.pipeline.captureOnce()
    #expect(rig.savedUntil == 20)
    rig.pipeline.stopLooking()
    #expect(rig.savedUntil == nil)
}

@Test func aPageThatCannotBeSavedStopsTheTimeAtTheLookBefore() throws {
    let rig = try DeleteRig()
    _ = try rig.look("a page", at: 0)
    _ = try rig.look("a page", at: 10)
    try rig.refuseWrites(true)
    for offset in [20.0, 30] {
        #expect(throws: StorageError.self) {
            try rig.look("something else entirely", app: "Other", at: offset)
        }
        #expect(rig.savedUntil == 10)
    }
    rig.pipeline.stopLooking()
    #expect(rig.savedUntil == 10)

    try rig.refuseWrites(false)
    _ = try rig.look("something else entirely", app: "Other", at: 40)
    #expect(rig.savedUntil == 10)
    #expect(rig.savedUntil(from: 41) == 40)
}

enum NextLook: CaseIterable, Sendable {
    case pageBefore, excludedApp, recallItself
}

@Test(arguments: NextLook.allCases)
func aLookThatSavesNothingDoesNotHideALostPage(_ next: NextLook) throws {
    let rig = try DeleteRig()
    _ = try rig.look("a page", at: 0)
    try rig.refuseWrites(true)
    #expect(throws: StorageError.self) {
        try rig.look("something else entirely", app: "Other", at: 10)
    }
    switch next {
    case .pageBefore: #expect(try rig.look("a page", at: 20) == .unchanged)
    case .excludedApp: _ = try rig.look("private", app: "Vault", at: 20)
    case .recallItself:
        rig.screen.current = nil
        rig.screen.isRecallInFront = true
        rig.screen.time = DeleteRig.now + 20
        _ = try rig.pipeline.captureOnce()
    }
    #expect(rig.savedUntil == 0)
    #expect(rig.savedUntil(from: 15) == 0)
    #expect(rig.savedUntil(from: 21) == (next == .pageBefore ? 20 : 0))
    rig.pipeline.stopLooking()
    #expect(rig.savedUntil(from: 15) == 0)
    #expect(rig.savedUntil(from: 21) == (next == .pageBefore ? nil : 0))

    try rig.refuseWrites(false)
    rig.screen.isRecallInFront = false
    _ = try rig.look("a page that can be saved", app: "Third", at: 30)
    #expect(rig.savedUntil(from: 31) == 30)
}

@Test func growthLostDuringAnUnsavedStretchMovesItsStartBack() throws {
    let rig = try DeleteRig(shortestUpdateGap: 30)
    let first = "the first line of a long page"
    _ = try rig.look(first, at: 0)
    #expect(try rig.look(first, at: 10) == .unchanged)
    try rig.refuseWrites(true)
    #expect(throws: StorageError.self) {
        try rig.look("something else entirely", app: "Other", at: 12)
    }
    #expect(rig.savedUntil(from: 5) == 10)
    let grown = first + "\nand a second line below it"
    #expect(try rig.look(grown, at: 14) == .held)
    #expect(throws: StorageError.self) { try rig.look(grown, at: 45) }
    #expect(rig.savedUntil(from: 5) == 0)
}

@Test func aPageWhoseRowWasChangedMeanwhileIsNotTakenForSaved() throws {
    let rig = try DeleteRig()
    let first = "the first line of a long page"
    _ = try rig.look(first, at: 0)
    try rig.refuseWrites(true)
    #expect(throws: StorageError.self) {
        try rig.look("something else entirely", app: "Other", at: 10)
    }
    try rig.refuseWrites(false)
    try rig.database.database.execute("UPDATE moments SET updated_at = timestamp + 1")
    let grown = first + "\nand a second line below it"
    #expect(try rig.look(grown, at: 20) == .unchanged)
    #expect(rig.savedUntil(from: 21) == 0)

    _ = try rig.look(grown, at: 30)
    #expect(rig.savedUntil(from: 31) == 30)
}

@Test func manyForgottenStretchesNeverPushOutTheOpenOne() {
    let pages = SavedPages()
    let now = DeleteRig.now
    pages.looked(at: now, onSavedPage: true)
    pages.lost()
    for second in 1...300 {
        pages.held(since: now + Double(second))
        pages.forgotHeld(at: now + Double(second))
    }
    pages.looked(at: now + 400, onSavedPage: false)
    #expect(pages.end(for: now + 399) == now)
    pages.looked(at: now + 500, onSavedPage: true)
    #expect(pages.end(for: now + 501) == now + 500)
}

@Test func aFailedLookRightAfterAStopCutsOnlyFromTheStop() throws {
    let rig = try DeleteRig()
    _ = try rig.look("a page", at: 0)
    rig.screen.current?.capturedAt = DeleteRig.now + 100
    rig.pipeline.stopLooking()
    try rig.refuseWrites(true)
    #expect(throws: StorageError.self) {
        try rig.look("something else entirely", app: "Other", at: 102)
    }
    #expect(rig.savedUntil(from: 90) == 100)
}

@Test func growthThatIsForgottenCutsOnlyWhatWasThenRecorded() throws {
    let rig = try DeleteRig(shortestUpdateGap: 30)
    let first = "the first line of a long page"
    _ = try rig.look(first, at: 0)
    #expect(try rig.look(first + "\nand a second line below it", at: 20) == .held)
    rig.pipeline.forgetLastSaved()
    _ = try rig.look("private", app: "Vault", at: 3_600)
    #expect(rig.savedUntil(from: 10) == 0)
    #expect(rig.savedUntil(from: 3_590) == 3_600)
    rig.pipeline.stopLooking()
    #expect(rig.savedUntil(from: 3_590) == nil)
}

@Test func whatIsRecordedBeforeTheFirstLookIsNotTakenForSaved() throws {
    let rig = try DeleteRig()
    rig.screen.time = DeleteRig.now + 5
    rig.pipeline.startLooking()
    #expect(rig.savedUntil == 5)
    rig.screen.time = DeleteRig.now + 7
    rig.pipeline.startLooking()
    #expect(rig.savedUntil == 5)
    _ = try rig.look("a page", at: 10)
    #expect(rig.savedUntil == 10)
}

@Test func aFirstPageThatCannotBeSavedLeavesNothing() throws {
    let rig = try DeleteRig()
    try rig.refuseWrites(true)
    #expect(throws: StorageError.self) { try rig.look("a page", at: 0) }
    #expect(rig.database.moments.savedPages.end(for: DeleteRig.now) == .distantPast)
}

@Test func aPageThatGrewCountsOnlyAsFarAsItWasSaved() throws {
    let rig = try DeleteRig(shortestUpdateGap: 30)
    let first = "the first line of a long page"
    _ = try rig.look(first, at: 0)
    #expect(try rig.look(first, at: 10) == .unchanged)
    #expect(rig.savedUntil == 10)
    let grown = first + "\nand a second line below it"
    #expect(try rig.look(grown, at: 20) == .held)
    #expect(rig.savedUntil == 0)

    try rig.refuseWrites(true)
    #expect(throws: StorageError.self) { try rig.look(grown, at: 40) }
    #expect(rig.savedUntil == 0)

    try rig.refuseWrites(false)
    _ = try rig.look(grown, at: 50)
    #expect(rig.savedUntil == 0)
    #expect(rig.savedUntil(from: 51) == 50)
}

@Test func nothingIsCutWhileScreenTextIsOffAndEverythingWasSaved() throws {
    let rig = try DeleteRig(shortestUpdateGap: 30)
    let first = "the first line of a long page"
    _ = try rig.look(first, at: 0)
    #expect(try rig.look(first + "\nand a second line below it", at: 20) == .held)
    #expect(rig.savedUntil == 0)

    try rig.pipeline.finishHeld()
    rig.pipeline.stopLooking()

    #expect(rig.savedUntil == nil)
}

private final class SteppingScreen: ScreenSnapshotProvider {
    private var steps: [ScreenSnapshot]
    var isRecallInFront: Bool { false }

    init(_ steps: [ScreenSnapshot]) { self.steps = steps }

    func snapshot() -> ScreenSnapshot? { steps.isEmpty ? nil : steps.removeFirst() }
}

@Test func growthThatAPauseSavesLeavesNothingUnsaved() async throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    let now = DeleteRig.now
    let first = "the first line of a long page"
    let steps = [(first, 0.0), (first + "\nand a second line below it", 20)].map { text, offset in
        ScreenSnapshot(
            appName: "Notes",
            bundleID: "test.Notes",
            windowTitle: "Diary",
            url: nil,
            text: text,
            capturedAt: now + offset
        )
    }
    let pipeline = CapturePipeline(
        provider: SteppingScreen(steps),
        store: database.moments,
        exclusions: ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: []),
        shortestUpdateGap: 30,
        clock: { now + 25 }
    )
    let source = ScreenTextSource(pipeline: pipeline, interval: 2, isTrusted: { true })
    await source.tick()
    await source.tick()
    #expect(database.moments.savedPages.end(for: now) == now)

    await source.apply(RecordingState(paused: true))

    #expect(database.moments.savedPages.end(for: now) == nil)
    let saved = try database.moments.moments(from: .distantPast, to: .distantFuture)
    #expect(saved.map(\.text) == [first + "\nand a second line below it"])
}
