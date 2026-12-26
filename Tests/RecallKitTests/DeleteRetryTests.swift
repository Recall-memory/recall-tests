import Foundation
import RecallCore
import RecallScreen
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallStorage

private let now = DeleteRig.now
private let clicked = ContinuousClock.now

private func period(minutes: Int = 15) -> DeletionPeriod {
    DeletionPeriod(minutes: minutes, now: now, instant: clicked)
}

extension DeleteRig {
    fileprivate func failing(_ work: () throws -> Void) throws {
        try database.database.execute(
            """
            CREATE TEMP TRIGGER stop_delete BEFORE DELETE ON pins
            BEGIN SELECT RAISE(ABORT, 'fixture abort'); END
            """
        )
        #expect(throws: StorageError.self) { try work() }
        try database.database.execute("DROP TRIGGER stop_delete")
    }

    fileprivate func failFirstTry(_ period: DeletionPeriod) throws {
        try database.pins.insert(Pin(time: Self.now - 30, app: "Notes", title: "Fixture"))
        try failing { try appDeleter.delete(period) }
        pipeline.forgetLastSaved()
    }

    @discardableResult
    fileprivate func retry(_ period: DeletionPeriod, after seconds: Double) throws
        -> DeletionReport
    {
        try appDeleter.retry(period, now: Self.now + seconds, instant: clicked + .seconds(seconds))
    }
}

private func rigWithPages() throws -> DeleteRig {
    let rig = try DeleteRig()
    try rig.show("walnut recipe", title: "Recipe", at: -3_000)
    try rig.show("harbour map", title: "Map", at: -1_000)
    try rig.pause(at: -950)
    try rig.show("walrus diary", at: -800)
    try rig.show("violet garden", title: "Garden", at: -100)
    try rig.pause(at: 0)
    return rig
}

@Test func aRetryCoversThePeriodThatWasConfirmed() throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }
    try rig.failFirstTry(period())
    #expect(
        try rig.texts() == ["walnut recipe", "harbour map", "walrus diary", "violet garden"]
    )
    try rig.show("copper kettle", title: "Kettle", at: 300)
    try rig.database.pins.insert(Pin(time: now + 310, app: "Notes", title: "Kettle"))
    try rig.pause(at: 590)

    let report = try rig.retry(period(), after: 600)

    #expect(report.records.moments == 2)
    #expect(report.records.pins == 1)
    #expect(try rig.texts() == ["walnut recipe", "harbour map", "copper kettle"])
    #expect(try rig.database.pins.newest().map(\.title) == ["Kettle"])
    #expect(report.summary.contains("was kept, except any recordings of Recall’s own windows"))
}

@Test func theFirstTryStillReachesUpToNowAndPastIt() throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }
    try rig.show("copper kettle", title: "Kettle", at: 5)
    try rig.pause(at: 10)
    try rig.show("dated ahead", title: "Later", at: 86_400)

    let report = try rig.appDeleter.delete(period())

    #expect(try rig.texts() == ["walnut recipe", "harbour map"])
    #expect(!report.summary.contains("was kept"))
}

@Test func aSecondFailureKeepsTheSamePeriod() throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }
    try rig.failFirstTry(period())
    try rig.show("copper kettle", title: "Kettle", at: 300)
    try rig.pause(at: 500)
    let before = try rig.texts()
    try rig.failing { try rig.retry(period(), after: 600) }
    #expect(try rig.texts() == before)

    try rig.retry(period(), after: 7_200)

    #expect(try rig.texts() == ["walnut recipe", "harbour map", "copper kettle"])
}

@Test func thePageOnScreenAcrossTheFirstTryIsKeptOnlyFromAfterIt() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("walrus diary", at: -2_000)
    try rig.keepReading(until: now)
    try rig.failFirstTry(period())
    try rig.show("walrus diary", at: 5)
    try rig.show("walrus diary entry", at: 200)

    #expect(try rig.retry(period(), after: 600).records.moments == 1)

    #expect(try rig.texts() == ["walrus diary", "walrus diary entry"])
    let kept = try rig.database.moments.moments(from: .distantPast, to: .distantFuture)
    #expect(kept.allSatisfy { $0.timestamp >= now })
}

@Test(arguments: [false, true])
func aPageSeenAgainOnlyAfterThePeriodStays(forgotten: Bool) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("walrus diary", at: -2_000)
    try rig.pause(at: -1_200)
    if forgotten { rig.pipeline.forgetLastSaved() }
    try rig.show("walrus diary", at: 300)
    try rig.pause(at: 500)
    let before = try rig.texts()

    let report = try rig.retry(period(), after: 600)

    #expect(report.records.moments == 0)
    #expect(try rig.texts() == before)
}

@Test func whatWasInFrontAfterThePeriodSaysNothingAboutIt() {
    let pages = FrontPages()
    let page = UUID()
    pages.saw(page, at: now - 2_000)
    pages.stoppedLooking(at: now - 1_900)
    pages.saw(page, at: now + 100)

    #expect(!pages.saw(page, since: now - 900, before: now))
    #expect(pages.saw(page, since: now - 900, before: .distantFuture))
    #expect(pages.lastSight(of: page, before: now) == now - 2_000)
    #expect(pages.lastSight(of: page, before: .distantFuture) == now + 100)
    pages.saw(page, at: now + 110)
    #expect(pages.lastSight(of: page, before: now + 105) == now + 105)
}

@Test(arguments: [(600.0, -600.0), (600, 598), (0, -1)])
func aClockSetBackStopsTheRetry(passed: Double, clock: Double) throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }
    let before = try rig.texts()

    #expect(throws: ClockSetBack()) {
        try rig.appDeleter.retry(
            period(),
            now: now + clock,
            instant: clicked + .seconds(passed)
        )
    }

    #expect(try rig.texts() == before)
}

@Test(arguments: [600.0, 599.8, 90_000])
func aClockThatKeptTimeOrMovedAheadAllowsTheRetry(clock: Double) throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }

    let report = try rig.appDeleter.retry(
        period(),
        now: now + clock,
        instant: clicked + .seconds(600)
    )

    #expect(report.records.moments == 2)
}

@Test func somethingDatedAheadStaysAfterARetryUntilAFreshDelete() throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }
    try rig.show("dated ahead", title: "Later", at: 86_400)
    try rig.failFirstTry(period())

    let report = try rig.retry(period(), after: 600)
    #expect(try rig.texts() == ["walnut recipe", "harbour map", "dated ahead"])
    #expect(report.summary.contains("Everything dated after"))

    try rig.appDeleter.deleteLast(minutes: 5, now: now + 600)
    #expect(try rig.texts() == ["walnut recipe", "harbour map"])
}

@Test func aRetryAlsoRemovesNewerRecordingsOfRecallsOwnWindows() throws {
    let rig = try rigWithPages()
    defer { rig.cleanUp() }
    try rig.failFirstTry(period())
    try rig.show("copper kettle", title: "Kettle", at: 300)
    try rig.pause(at: 350)
    try rig.database.moments.insert(
        Moment(
            timestamp: now + 400,
            appName: "Recall",
            bundleID: OwnApp.bundleID,
            windowTitle: "Search",
            text: "walrus diary",
            source: .accessibility
        )
    )

    try rig.retry(period(), after: 600)

    #expect(try rig.texts() == ["walnut recipe", "harbour map", "copper kettle"])
}

@Test(arguments: [false, true])
func whatARetryDeletedStaysGoneAfterARestore(backedUpLater: Bool) async throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("walnut recipe", title: "Recipe", at: -3_000)
    try rig.show("walrus diary", at: -2_000)
    try rig.show("violet garden", title: "Garden", at: -100)
    try rig.pause(at: 0)
    try await rig.backUp(at: 0)
    try rig.failFirstTry(period())
    #expect(try !rig.database.hasDeletionsWaitingForBackup())
    #expect(try rig.database.finishPendingPurge())
    try rig.show("copper kettle", title: "Kettle", at: 300)
    try rig.pause(at: 350)
    try rig.database.moments.insert(
        Moment(
            timestamp: now + 400,
            appName: "Recall",
            bundleID: OwnApp.bundleID,
            windowTitle: "Search",
            text: "walrus diary",
            source: .accessibility
        )
    )
    if backedUpLater { try await rig.backUp(at: 500) }

    let report = try rig.retry(period(), after: 600)

    #expect(report.records.moments == 3)
    #expect(try rig.database.hasDeletionsWaitingForBackup())
    #expect(try rig.texts() == ["walnut recipe", "copper kettle"])
    let (result, new) = try await rig.restored()
    #expect(result.deletionsReplayed == 1)
    let left = try new.moments.moments(from: .distantPast, to: .distantFuture).map(\.text)
    #expect(left == (backedUpLater ? ["walnut recipe", "copper kettle"] : ["walnut recipe"]))
    if backedUpLater { try rig.expectSameHistory(in: new) }
}

@Test(arguments: [false, true])
func aNewerVideoOfARecallWindowGoesOnlyIfSomethingWasDeleted(pinned: Bool) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    if pinned { try rig.database.pins.insert(Pin(time: now - 30, app: "Notes", title: "Pinned")) }
    let copy = Moment(
        timestamp: now + 400,
        appName: "Recall",
        bundleID: OwnApp.bundleID,
        windowTitle: "Search",
        text: "Pinned",
        source: .accessibility
    )
    try rig.database.moments.insert(copy)
    let videos: [(Double, [UUID])] = [(300, []), (400, [copy.id])]
    for (offset, copies) in videos {
        _ = try rig.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: "media/video/2027-01-15/\(UUID().uuidString).mp4.enc",
                startedAt: now + offset,
                endedAt: now + offset + 60,
                bytes: 1,
                width: 2,
                height: 2
            ),
            frames: [PendingFrame(capturedAt: now + offset, offsetMilliseconds: 0)],
            showing: copies
        )
    }

    try rig.retry(period(), after: 600)

    let video = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(video.map(\.startedAt) == (pinned ? [now + 300] : [now + 300, now + 400]))
    #expect(try rig.texts() == (pinned ? [] : ["Pinned"]))
}

@Test func soundAndVideoFromAfterThePeriodStay() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    for offset in [-1_000.0, -930, -800, -20, 0, 300] {
        let start = now + offset
        let sound = try rig.database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: "media/audio/2027-01-15/\(UUID().uuidString).m4a.enc",
                startedAt: start,
                endedAt: start + 60,
                bytes: 1
            )
        )
        try rig.database.transcripts.insert(
            TranscriptRecord(
                audioSegmentID: sound.id,
                stream: .mic,
                startedAt: start,
                endedAt: start + 60,
                speaker: "me",
                text: "words"
            )
        )
        _ = try rig.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: "media/video/2027-01-15/\(UUID().uuidString).mp4.enc",
                startedAt: start,
                endedAt: start + 60,
                bytes: 1,
                width: 2,
                height: 2
            ),
            frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)]
        )
    }

    try rig.retry(period(), after: 600)

    let kept = [-1_000.0, 0, 300].map { now + $0 }
    let sound = try rig.database.audioSegments.segments(from: .distantPast, to: .distantFuture)
    let video = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(sound.map(\.startedAt) == kept)
    #expect(video.map(\.startedAt) == kept)
    #expect(try rig.database.transcripts.count() == 3)
}

private enum Waiting: CaseIterable, Sendable {
    case recordedInThePeriod
    case recordedAcrossItsEnd
    case recordedLater
    case unreadable
}

@Test(arguments: Waiting.allCases)
private func aFileWrittenAfterThePeriodGoesByWhenItWasRecorded(_ waiting: Waiting) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    let folder = rig.folder
    let mediaFiles = LazyMediaFiles {
        try EncryptedFileStore(dataDirectory: folder, key: DatabaseKey.random())
    }
    let files = try mediaFiles.store()
    let first: Double =
        switch waiting {
        case .recordedInThePeriod, .unreadable: -30
        case .recordedAcrossItsEnd: -5
        case .recordedLater: 0
        }
    let path = try files.write(
        Data(repeating: 4, count: 4_000),
        kind: .video,
        startedAt: now + first,
        fileExtension: "mp4"
    )
    let url = rig.folder.appendingPathComponent(path)
    let row = VideoSegment(
        displayID: 1,
        file: path,
        startedAt: now + first,
        endedAt: now + first + 20,
        bytes: try EncryptedFileStore.size(of: url),
        width: 320,
        height: 192
    )
    try PendingMediaRows.keep(
        .video(row, frames: [PendingFrame(capturedAt: now + first, offsetMilliseconds: 0)]),
        in: files
    )
    try FileManager.default.setAttributes([.modificationDate: now + 2], ofItemAtPath: url.path)
    let sidecar = rig.folder.appendingPathComponent(PendingMediaRows.sidecarPath(for: path))
    if waiting == .unreadable { try Data([1, 2, 3]).write(to: sidecar) }
    let deleter = RecentDeleter(
        database: rig.database,
        mediaFolder: MediaFolder(dataDirectory: rig.folder),
        mediaFiles: mediaFiles
    )

    let report = try deleter.retry(period(), now: now + 60, instant: clicked + .seconds(60))

    let goes = waiting == .recordedInThePeriod || waiting == .recordedAcrossItsEnd
    #expect(report.filesDeleted == (goes ? 2 : 0))
    #expect(FileManager.default.fileExists(atPath: url.path) == !goes)
    #expect(FileManager.default.fileExists(atPath: sidecar.path) == !goes)
    #expect(report.hasFailures == (waiting == .unreadable))
    guard waiting != .unreadable else { return }
    let recovery = PendingMediaRows.recover(into: rig.database, files: files)
    #expect(recovery.recovered == (goes ? 0 : 1))
    #expect(recovery.errors.isEmpty)
}

@Test func theRetryNotesNameThePeriodAndWhatElseGoes() {
    let period = period()
    let notes = [
        period.retryNote, period.clockNote, period.missedNote, period.unfinishedNote,
        period.nothingDeletedNote,
    ]
    for note in notes {
        #expect(note.contains(DeletionPeriod.text(now - 900)))
        #expect(note.contains(DeletionPeriod.text(now)))
    }
    #expect(period.retryNote.contains("recordings of Recall’s own windows go up to now"))
    #expect(period.retryNote.contains("If you close it, Recall forgets that time"))
}

@Test(
    arguments: [
        (5, 0, nil), (5, 22, nil), (5, 23, 25), (5, 48, 50), (60, 2, nil), (60, 23, 25),
        (1_440, 0, 25), (1_440, 8, 33), (1_440, 48, 73), (1_440, 143, 168),
        (1_440, 143.5, 168),
    ] as [(Int, Double, Int?)]
)
func theWayBackIsTheMenuOrACommandThatStillReaches(
    minutes: Int,
    hoursLater: Double,
    hours: Int?
) throws {
    let period = period(minutes: minutes)
    let later = now + hoursLater * 3_600
    for note in [
        period.retryNote(now: later, instant: clicked),
        period.laterNote(now: later, instant: clicked),
    ] {
        #expect(note.contains("choose a period in Delete Recent") == (hours == nil))
        #expect(note.contains("--last") == (hours != nil))
        guard let hours else { continue }
        #expect(note.contains("delete --last \(hours)h --yes"))
        let reached = try #require(RecentDuration.minutes(from: "\(hours)h"))
        let until = period.start + Double(reached) * 60
        #expect(until > later)
        #expect(note.contains("until \(DeletionPeriod.text(until))."))
    }
}

@Test func nothingIsPromisedForATimeThatCannotBeReached() {
    let note = period(minutes: 1_440).laterNote(now: now + 7 * 86_400, instant: clicked)
    #expect(note.contains("can’t delete that far back any more"))
    #expect(!note.contains("--last"))
    #expect(!note.contains("Delete Recent"))
}

@Test func aClockThatIsWrongGetsNoCommand() {
    for minutes in RecentDuration.menuChoices {
        let period = period(minutes: minutes)
        let setBack = period.laterNote(now: now - 3 * 86_400, instant: clicked)
        for note in [period.clockNote, setBack] {
            #expect(note.contains("Set this Mac’s clock right first."))
            #expect(!note.contains("--last"))
        }
    }
}

@Test func theCommandNamesItsAppAndItsHistory() {
    func command(_ app: String, _ folder: String) -> String {
        DeletionPeriod.command(
            hours: 25,
            app: URL(fileURLWithPath: app),
            folder: URL(fileURLWithPath: folder),
            home: URL(fileURLWithPath: "/Users/some one")
        )
    }
    let standard = "/Users/some one/Library/Application Support/Recall"
    #expect(
        command("/Applications/Recall.app", standard)
            == "/Applications/Recall.app/Contents/MacOS/recall delete --last 25h --yes "
            + "--data-dir ~/'Library/Application Support/Recall'"
    )
    #expect(
        command("/Users/some one/Applications/Recall.app", "/tmp/it's here")
            == "~/Applications/Recall.app/Contents/MacOS/recall delete --last 25h --yes "
            + #"--data-dir '/tmp/it'\''s here'"#
    )
    #expect(command("/tmp/tests", "/tmp/a").hasPrefix("recall delete "))
}
