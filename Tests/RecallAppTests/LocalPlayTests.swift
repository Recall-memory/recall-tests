import CoreGraphics
import CoreVideo
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallApp
@testable import RecallScreen

private let red: UInt32 = 0xFFFF_0000
private let blue: UInt32 = 0xFF00_00FF
private let local = FrameRestriction.localOnly(.addressUnknown)

struct LocalPlayRig {
    let folder: URL
    let context: CaptureContext
    let start = Date(timeIntervalSince1970: 1_900_000_000)
    let session = CaptureSessionID()

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-localplay-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let folder = folder
        let key = DatabaseKey.random()
        context = CaptureContext(
            config: RecallConfig(dataDirectory: folder),
            hardware: .heavy,
            database: try RecallDatabase(
                databaseURL: folder.appendingPathComponent("recall.db"),
                keyStore: InMemoryKeyStore()
            ),
            mediaFiles: LazyMediaFiles {
                try EncryptedFileStore(
                    dataDirectory: folder,
                    key: key,
                    playbackFolder: folder.appendingPathComponent("playback")
                )
            }
        )
    }

    func clean() { try? FileManager.default.removeItem(at: folder) }

    func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func lookup(hidden: ShareFilter = ShareFilter()) -> LocalPlayLookup {
        LocalPlayLookup(context: context, hidden: hidden, live: nil)
    }

    @discardableResult
    func save(
        at offset: TimeInterval,
        display: UInt32 = 1,
        restriction: FrameRestriction = local,
        windows: [UInt32] = [],
        lasting: TimeInterval = 1.5,
        apps: VisibleApps? = nil,
        runs: [CoverageSlot] = [],
        evidence: Bool = true
    ) async throws -> SavedSegment {
        try await Self.save(
            into: context,
            at: at(offset),
            display: display,
            session: session,
            restriction: restriction,
            windows: windows,
            lasting: lasting,
            apps: apps,
            runs: runs,
            evidence: evidence
        )
    }

    @discardableResult
    static func save(
        into context: CaptureContext,
        at began: Date,
        display: UInt32 = 1,
        session: CaptureSessionID = CaptureSessionID(),
        restriction: FrameRestriction = .localOnly(.addressUnknown),
        windows: [UInt32] = [],
        lasting: TimeInterval = 1.5,
        apps: VisibleApps? = nil,
        runs: [CoverageSlot] = [],
        evidence: Bool = true
    ) async throws -> SavedSegment {
        let encoder = try SegmentEncoder(width: 320, height: 192)
        let one = try await encoder.append(try solid(red), at: 0)
        let two = try await encoder.append(try solid(blue), at: 0.75)
        try #require(one && two)
        let movie = try await encoder.finish(at: lasting)
        let frames = [
            KeptFrame(capturedAt: began, offsetMilliseconds: 0),
            KeptFrame(capturedAt: began.addingTimeInterval(0.75), offsetMilliseconds: 750),
        ]
        let segment = ClosedSegment(
            displayID: display,
            startedAt: began,
            endedAt: began.addingTimeInterval(lasting),
            width: 320,
            height: 192,
            movie: movie,
            frames: frames
        )
        let saver = SegmentSaver(database: context.database, mediaFiles: context.mediaFiles)
        guard evidence else { return .shareable(try saver.save(segment), attested: false) }
        let points = SegmentEvidence.kept(
            session: session,
            frames: frames.map {
                SegmentEvidence.Kept(
                    frame: $0,
                    restriction: restriction,
                    affectedWindows: windows,
                    apps: apps
                )
            }
        )
        let slots = (points.slots + runs).sorted { $0.start < $1.start }
        return try saver.save(segment, evidence: SegmentEvidence(session: session, slots: slots))
    }

    func allFiles() -> [String] {
        let walker = FileManager.default.enumerator(atPath: folder.path)
        var paths: [String] = []
        while let path = walker?.nextObject() as? String {
            if walker?.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                paths.append(path)
            }
        }
        return paths.sorted()
    }

    private static func solid(_ bgra: UInt32) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 192, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(frame))
        let count = CVPixelBufferGetBytesPerRow(frame) * CVPixelBufferGetHeight(frame) / 4
        base.initializeMemory(as: UInt32.self, repeating: bgra.littleEndian, count: count)
        return frame
    }
}

private func picture(_ view: LocalPlayView) throws -> LocalPicture {
    guard case .local(let picture) = view else {
        Issue.record("expected a local picture, got \(view)")
        throw LocalPlayChanged()
    }
    return picture
}

private func redness(of image: CGImage) throws -> (red: Int, blue: Int) {
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = try #require(
        CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    context.draw(image, in: CGRect(x: -160, y: -96, width: image.width, height: image.height))
    return (Int(pixel[0]), Int(pixel[2]))
}

@Test func aLocalOnlyFrameShowsAtItsExactTimeWithNoTextRow() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let saved = try await rig.save(at: 10)
    guard case .localOnly = saved else {
        Issue.record("expected a local-only save")
        return
    }
    #expect(try rig.context.database.video.frames(from: rig.at(0), to: rig.at(20)).isEmpty)
    #expect(
        try rig.context.database.moments.moments(from: rig.at(0), to: rig.at(20), limit: 5).isEmpty
    )
    let lookup = rig.lookup()

    let first = try picture(try lookup.view(at: rig.at(10), displayID: 1))
    #expect(first.capturedAt == rig.at(10))
    #expect(first.confirmed)
    let shown = try redness(of: try await lookup.image(of: first))
    #expect(shown.red > 200 && shown.blue < 60)

    let second = try picture(try lookup.view(at: rig.at(10.75), displayID: 1))
    #expect(second.capturedAt == rig.at(10.75))
    let later = try redness(of: try await lookup.image(of: second))
    #expect(later.blue > 200 && later.red < 60)

    #expect(!rig.allFiles().contains { $0.hasSuffix(".mp4") || $0.hasSuffix(".mov") })
}

@Test func aLocalPictureHoldsBrieflyOnlyWhileNothingElseIsKnown() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10)
    let lookup = rig.lookup()

    let held = try picture(try lookup.view(at: rig.at(10.4), displayID: 1))
    #expect(held.capturedAt == rig.at(10))
    #expect(!held.confirmed)
    #expect(held.until == rig.at(10.75))
    #expect(held.age(at: rig.at(10.4)) == rig.at(10.4).timeIntervalSince(rig.at(10)))

    let tail = try picture(try lookup.view(at: rig.at(11.4), displayID: 1))
    #expect(tail.capturedAt == rig.at(10.75))
    #expect(tail.until == rig.at(11.5))
    #expect(try lookup.view(at: rig.at(11.6), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(try lookup.view(at: rig.at(9.9), displayID: 1) == .withheld(.unknown(.noRecord)))
}

@Test func aConfirmedRepeatCarriesThePictureWithItsRealAge() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let repeated = CoverageSlot(
        start: rig.at(10.001),
        end: rig.at(10.75),
        state: .unchanged(since: rig.at(10)),
        restriction: local
    )
    try await rig.save(at: 10, runs: [repeated])

    let shown = try picture(try rig.lookup().view(at: rig.at(10.6), displayID: 1))
    #expect(shown.capturedAt == rig.at(10))
    #expect(shown.confirmed)
    #expect(shown.until == rig.at(10.75))
}

@Test func aPauseInsideTheHoldWithholdsThePictureWithItsReason() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let paused = CoverageSlot(start: rig.at(10.2), end: rig.at(10.5), state: .blocked(.paused))
    try await rig.save(at: 10, runs: [paused])
    let lookup = rig.lookup()

    #expect(try lookup.view(at: rig.at(10.3), displayID: 1) == .withheld(.blocked(.paused)))
    #expect(try lookup.view(at: rig.at(10.6), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(LocalPlayStatus.blocked(.paused).message == "Recording was paused.")
    #expect(try picture(try lookup.view(at: rig.at(10.1), displayID: 1)).capturedAt == rig.at(10))
}

@Test func aReasonInsideTheHoldIsNotCarriedPastIt() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let paused = CoverageSlot(start: rig.at(10.8), end: rig.at(11.4), state: .blocked(.paused))
    try await rig.save(at: 10, runs: [paused])
    let lookup = rig.lookup()

    #expect(try lookup.view(at: rig.at(11), displayID: 1) == .withheld(.blocked(.paused)))
    #expect(try lookup.view(at: rig.at(11.45), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(try lookup.view(at: rig.at(12), displayID: 1) == .withheld(.unknown(.noRecord)))
}

private struct PendingSpans: LiveCoverage {
    let start: Date
    let end: Date

    func pendingSpans(from: Date, to: Date, displayID: UInt32) -> [CoverageSpan] {
        [CoverageSpan(start: start, end: end, displayID: displayID, answer: .pending)]
    }
}

@Test func aFrameJustBeforeTheAskedTimeShowsWithItsRealCaptureTime() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 8.75)
    let lookup = rig.lookup()

    let early = try picture(try lookup.view(at: rig.at(9), displayID: 1))
    #expect(early.capturedAt == rig.at(8.75))
    #expect(!early.confirmed)
    #expect(abs(early.age(at: rig.at(9)) - 0.25) < 0.001)
}

@Test func aLiveSaveReadsAsSavingNotAsAGap() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let live = PendingSpans(start: rig.at(20), end: rig.at(25))
    let lookup = LocalPlayLookup(context: rig.context, hidden: ShareFilter(), live: live)

    #expect(try lookup.view(at: rig.at(21), displayID: 1) == .withheld(.saving))
    #expect(LocalPlayStatus.saving.message == "This screen is still being saved.")
    #expect(try lookup.view(at: rig.at(26), displayID: 1) == .withheld(.unknown(.noRecord)))
}

@Test func aRepeatAfterAnotherFrameShowsOnlyItsOwnConfirmedSpan() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let back = CoverageSlot(
        start: rig.at(11),
        end: rig.at(11.4),
        state: .unchanged(since: rig.at(10)),
        restriction: local
    )
    try await rig.save(at: 10, runs: [back])
    let lookup = rig.lookup()

    let shown = try picture(try lookup.view(at: rig.at(11.2), displayID: 1))
    #expect(shown.capturedAt == rig.at(10))
    #expect(shown.confirmed)
    #expect(shown.from == rig.at(11))
    #expect(shown.until == rig.at(11.4))
    #expect(!shown.covers(rig.at(10.9)))
}

@Test func aDeletedLocalFrameIsGoneEvenFromAnOpenPicture() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10)
    let lookup = rig.lookup()
    let shown = try picture(try lookup.view(at: rig.at(10), displayID: 1))
    let before = rig.allFiles().filter { $0.hasPrefix("coverage/") }
    #expect(!before.isEmpty)

    _ = try rig.context.database.deleteRecords(
        from: rig.at(9),
        to: rig.at(12),
        discardPendingIn: try rig.context.mediaFiles.store().folder
    )

    #expect(try lookup.view(at: rig.at(10), displayID: 1) == .withheld(.unknown(.noRecord)))
    await #expect(throws: LocalPlayChanged.self) { try await lookup.image(of: shown) }
    #expect(rig.allFiles().filter { $0.hasPrefix("coverage/") }.isEmpty)
}

@Test func aHiddenAppOrAMissingWitnessWithholdsUnderAHideRule() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, apps: VisibleApps(bundleIDs: ["test.secret"], browserWindows: 0))
    try await rig.save(at: 10, display: 2)
    let hideSecret = ShareFilter(bundleIDs: ["test.secret"])
    let hideOther = ShareFilter(bundleIDs: ["test.other"])

    #expect(
        try rig.lookup(hidden: hideSecret).view(at: rig.at(10), displayID: 1)
            == .withheld(.unknown(.hidden))
    )
    let allowed = try rig.lookup(hidden: hideOther).view(at: rig.at(10), displayID: 1)
    #expect(try picture(allowed).capturedAt == rig.at(10))
    #expect(
        try rig.lookup(hidden: hideOther).view(at: rig.at(10), displayID: 2)
            == .withheld(.unknown(.hidden))
    )
    #expect(try picture(try rig.lookup().view(at: rig.at(10), displayID: 2)).displayID == 2)
}

@Test func twoDisplaysWithPicturesAreNeverGuessed() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, display: 1)
    try await rig.save(at: 10, display: 2)
    let lookup = rig.lookup()

    let displays = try lookup.evidenced(from: rig.at(9), to: rig.at(12), near: [])
    #expect(displays == [1, 2])
    #expect(
        try lookup.view(at: rig.at(10), among: displays, preferring: nil) == .withheld(.ambiguous)
    )
    #expect(Set(try lookup.views(at: rig.at(10), among: displays).keys) == [1, 2])
    let chosen = try picture(try lookup.view(at: rig.at(10), among: displays, preferring: 2))
    #expect(chosen.displayID == 2)
}

@Test func theDisplayWithTheFrontWindowIsShownWhenEveryWindowIsSaved() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, display: 1, windows: [0])
    try await rig.save(at: 10, display: 2, windows: [0, 7])
    try await rig.save(at: 20, display: 1, windows: [0, 7])
    try await rig.save(at: 20, display: 2, windows: [0])
    try await rig.save(at: 30, display: 1, windows: [0])
    try await rig.save(at: 30, display: 2, windows: [0])
    try await rig.save(at: 40, display: 1, windows: [7])
    try await rig.save(at: 40, display: 2, windows: [0, 7])
    let lookup = rig.lookup()
    func view(_ time: TimeInterval, preferring display: UInt32? = nil) throws -> LocalPlayView {
        try lookup.view(at: rig.at(time), among: [1, 2], preferring: display)
    }

    #expect(try picture(try view(10)).displayID == 2)
    #expect(try picture(try view(20)).displayID == 1)
    #expect(try picture(try view(10, preferring: 1)).displayID == 2)
    #expect(try picture(try view(30)).displayID == 1)
    #expect(try picture(try view(40, preferring: 1)).displayID == 1)
    #expect(try view(40) == .withheld(.ambiguous))
}

@Test(arguments: [([0, 7], true), ([7], false)] as [([UInt32], Bool)])
func replayFindsAStillScreenFromBeforeItsWindow(windows: [UInt32], isShown: Bool) async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, display: 1, windows: windows, lasting: 300)
    func shows(_ start: TimeInterval, _ end: TimeInterval) async -> Bool {
        await TimelineLocalScreen.shows(
            in: RecentReplayWindow(start: rig.at(start), end: rig.at(end)),
            context: rig.context
        )
    }

    #expect(await shows(5, 40))
    #expect(await shows(50, 80) == isShown)
    #expect(await !shows(400, 430))
}

@Test func replayAsksForEveryPictureOnlyInTheLastHour() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    func ago(_ from: TimeInterval, _ to: TimeInterval) -> ClosedRange<Date> {
        now.addingTimeInterval(-from)...now.addingTimeInterval(-to)
    }
    func ranges(_ asked: ClosedRange<Date>, found: [ClosedRange<Date>] = [])
        -> [ClosedRange<Date>]
    {
        RecentFrameRanges.withEveryPicture(found, asked: [asked], now: now)
    }

    #expect(ranges(ago(30, 0)) == [ago(30, 0)])
    #expect(ranges(ago(30, -5), found: [ago(60, 20)]) == [ago(60, 0)])
    #expect(ranges(ago(7_200, 10)) == [ago(3_600, 10)])
    #expect(ranges(ago(9_000, 7_200)).isEmpty)
}

@Test func aShortGapBetweenTwoFilesOfOneRecordingIsBridged() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, windows: [0], lasting: 5)
    try await rig.save(at: 17, windows: [0])
    try await rig.save(at: 30, windows: [0])
    try await rig.save(at: 10, display: 2, windows: [7], lasting: 1)
    try await rig.save(at: 11.5, display: 2, windows: [7])
    try await rig.save(at: 10, display: 3, windows: [0], lasting: 5)
    try await LocalPlayRig.save(into: rig.context, at: rig.at(17), display: 3, windows: [0])
    let lookup = rig.lookup()
    let nothing = LocalPlayView.withheld(.unknown(.noRecord))

    let shown = try picture(try lookup.view(at: rig.at(16), displayID: 1))
    #expect(shown.capturedAt == rig.at(10.75))
    #expect(shown.until == rig.at(17))
    #expect(try picture(try lookup.view(at: rig.at(17), displayID: 1)).capturedAt == rig.at(17))
    #expect(try lookup.view(at: rig.at(20), displayID: 1) == nothing)
    #expect(try lookup.view(at: rig.at(11.2), displayID: 2) == nothing)
    #expect(try lookup.view(at: rig.at(16), displayID: 3) == nothing)
}

@Test func aStillScreenStaysShownWhenEveryWindowIsSaved() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, display: 1, windows: [0, 7], lasting: 300)
    try await rig.save(at: 10, display: 2, windows: [7], lasting: 300)
    let lookup = rig.lookup()

    for time in [10.8, 13, 60, 309] {
        let shown = try picture(try lookup.view(at: rig.at(time), displayID: 1))
        #expect(shown.capturedAt == rig.at(10.75))
        #expect(shown.covers(rig.at(time)))
    }
    #expect(try lookup.view(at: rig.at(311), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(try lookup.view(at: rig.at(60), displayID: 2) == .withheld(.unknown(.noRecord)))
}

@Test func shareableAndDefaultCapturesStayWithTheExistingPlayer() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10, restriction: .shareable)
    try await rig.save(at: 20, evidence: false)
    let lookup = rig.lookup()

    let shareable = LocalPlayView.shareable(capturedAt: rig.at(10), displayID: 1)
    #expect(try lookup.view(at: rig.at(10), displayID: 1) == shareable)
    #expect(try lookup.view(at: rig.at(20), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(try lookup.evidenced(from: rig.at(19), to: rig.at(22), near: [1]).isEmpty)
    let screen = LocalPlayScreen()
    for second in [10.0, 20.0] {
        let shown = try await screen.show(
            at: rig.at(second),
            among: [1],
            preferring: 1,
            context: rig.context,
            hidden: { ShareFilter() },
            preview: true
        )
        #expect(shown == nil)
    }
}

@Test func aSwappedLocalMovieIsNeverDecoded() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    guard case .localOnly(let movie) = try await rig.save(at: 10) else {
        Issue.record("expected a local-only save")
        return
    }
    let shown = try picture(try rig.lookup().view(at: rig.at(10), displayID: 1))
    let store = try CoverageReader(database: rig.context.database, files: rig.context.mediaFiles)
        .movieStore()
    let url = try store.folder.url(for: movie.file)
    var sealed = try Data(contentsOf: url)
    sealed[sealed.count - 1] ^= 1
    try sealed.write(to: url)

    await #expect(throws: SealedReadError.digestMismatch) {
        try await rig.lookup().image(of: shown)
    }
}

private func lastAttempt(_ view: LocalPlayView) -> (reason: BlockReason, age: TimeInterval)? {
    guard case .withheld(.lastAttempt(let reason, let age)) = view else { return nil }
    return (reason, age)
}

@Test func aRefusedAttemptIsShownAsTheLastAttemptWithItsAgeNeverAsTheInstant() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let refused = CoverageSlot(start: rig.at(11), end: rig.at(11.001), state: .blocked(.blockedApp))
    try await rig.save(at: 10, runs: [refused])
    let lookup = rig.lookup()

    #expect(try lookup.view(at: rig.at(11.0005), displayID: 1) == .withheld(.blocked(.blockedApp)))
    let near = try #require(lastAttempt(try lookup.view(at: rig.at(11.2), displayID: 1)))
    #expect(near.reason == .blockedApp)
    #expect(abs(near.age - 0.2) < 0.001)
    let later = try #require(lastAttempt(try lookup.view(at: rig.at(12.5), displayID: 1)))
    #expect(abs(later.age - 1.5) < 0.001)
    #expect(try lookup.view(at: rig.at(13.2), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(
        try picture(try lookup.view(at: rig.at(10.9), displayID: 1)).capturedAt == rig.at(10.75)
    )

    #expect(
        LocalPlayStatus.lastAttempt(.blockedApp, age: 0.2).message
            == "There is no capture record for this time. On one display, the latest recorded "
            + "attempt, less than a second earlier, was not kept because a blocked app was on "
            + "screen."
    )
    #expect(
        LocalPlayStatus.lastAttempt(.addressUnavailable, age: 1.5).message
            == "There is no capture record for this time. On one display, the latest recorded "
            + "attempt, 1 s earlier, was not kept because a page address could not be read."
    )
}

@Test func aPauseKeptInMemoryExplainsOnlyItsOwnSpan() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    try await rig.save(at: 10)
    let coverage = CaptureCoverage()
    coverage.stopped(.paused, at: rig.at(20))
    coverage.stopped(nil, at: rig.at(25))
    let lookup = LocalPlayLookup(context: rig.context, hidden: ShareFilter(), live: coverage)

    #expect(try lookup.view(at: rig.at(22), displayID: 1) == .withheld(.blocked(.paused)))
    #expect(try lookup.view(at: rig.at(19), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(try lookup.view(at: rig.at(26), displayID: 1) == .withheld(.unknown(.noRecord)))
    #expect(try picture(try lookup.view(at: rig.at(10.4), displayID: 1)).capturedAt == rig.at(10))
    coverage.forgetStops()
    #expect(try lookup.view(at: rig.at(22), displayID: 1) == .withheld(.unknown(.noRecord)))
}

@Test func aLastAttemptOnOneDisplayNeverExplainsAnotherAndAPictureStillWins() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let refused = CoverageSlot(
        start: rig.at(11),
        end: rig.at(11.001),
        state: .blocked(.privateWindow)
    )
    try await rig.save(at: 10, display: 1, runs: [refused])
    try await rig.save(at: 10, display: 2)
    let lookup = rig.lookup()

    let views = try lookup.views(at: rig.at(11.3), among: [1, 2])
    #expect(lastAttempt(try #require(views[1]))?.reason == .privateWindow)
    #expect(try picture(try #require(views[2])).displayID == 2)
    #expect(
        try picture(try lookup.view(at: rig.at(11.3), among: [1, 2], preferring: nil)).displayID
            == 2
    )
    #expect(
        try picture(try lookup.view(at: rig.at(11.3), among: [1, 2], preferring: 1)).displayID == 2
    )
    #expect(
        lastAttempt(try lookup.view(at: rig.at(12.6), among: [1, 2], preferring: nil))?.reason
            == .privateWindow
    )

    #expect(try lookup.view(at: rig.at(13.6), displayID: 2) == .withheld(.unknown(.noRecord)))
    #expect(
        try lookup.view(at: rig.at(13.6), among: [1, 2], preferring: nil)
            == .withheld(.unknown(.noRecord))
    )
}

@Test func twoDisplaysRefusedForTheSameReasonShowTheYoungestAttempt() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let first = CoverageSlot(
        start: rig.at(11),
        end: rig.at(11.001),
        state: .blocked(.privateWindow)
    )
    let second = CoverageSlot(
        start: rig.at(11.1),
        end: rig.at(11.101),
        state: .blocked(.privateWindow)
    )
    try await rig.save(at: 10, display: 1, runs: [first])
    try await rig.save(at: 10, display: 2, runs: [second])
    let lookup = rig.lookup()

    let chosen = try #require(
        lastAttempt(try lookup.view(at: rig.at(12), among: [1, 2], preferring: nil))
    )
    #expect(chosen.reason == .privateWindow)
    #expect(abs(chosen.age - 0.9) < 0.001)
}

@Test func aKeptFrameWithoutAPageAfterTheAttemptEndsIt() async throws {
    let rig = try LocalPlayRig()
    defer { rig.clean() }
    let refused = CoverageSlot(
        start: rig.at(11),
        end: rig.at(11.001),
        state: .blocked(.blockedSite)
    )
    try await rig.save(at: 10, runs: [refused])
    try await rig.save(at: 11.6, restriction: .shareable, evidence: false)
    let lookup = rig.lookup()

    #expect(lastAttempt(try lookup.view(at: rig.at(11.55), displayID: 1))?.reason == .blockedSite)
    #expect(try lookup.view(at: rig.at(11.8), displayID: 1) == .withheld(.unknown(.noRecord)))
}

@Test func aSkipNoteOnlyFillsWhatWouldOtherwiseReadAsNoRecord() {
    let nothing = LocalPlayView.withheld(.unknown(.noRecord))
    let refused = LocalPlayView.withheld(.lastAttempt(.privateWindow, age: 0.4))
    let older = LocalPlayView.withheld(.lastAttempt(.blockedApp, age: 1.2))
    let deleted = LocalPlayView.withheld(.unknown(.deleted))

    #expect(LocalPlayLookup.choose([1: refused, 2: nothing], preferring: 2) == refused)
    #expect(LocalPlayLookup.choose([1: refused, 2: deleted], preferring: nil) == deleted)
    #expect(LocalPlayLookup.choose([1: refused, 2: deleted], preferring: 1) == deleted)
    #expect(LocalPlayLookup.choose([1: older, 2: refused], preferring: 1) == refused)
    #expect(LocalPlayLookup.choose([1: nothing, 2: nothing], preferring: nil) == nothing)
}
