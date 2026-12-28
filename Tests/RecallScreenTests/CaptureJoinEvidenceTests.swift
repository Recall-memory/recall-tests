import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private func trialState(localOnly: Bool = true) -> RecordingState {
    var state = RecordingState()
    state.visualTrial = VisualTrial(steadySampling: true, keepUnreadAddressLocally: localOnly)
    return state
}

private func stamped(
    x: Int,
    at seconds: Double,
    localOnly: Bool = false,
    displayID: UInt32 = 1
) -> CheckedFrame {
    var frame = squareFrame(x: x, at: seconds, displayID: displayID)
    frame.filter = FilterInEffect(includedProcessIDs: [42], exceptedWindowIDs: [])
    frame.front = FrameFront(windowID: 9, place: browserPlace, display: joinDisplay)
    if localOnly { frame.visibility = .localOnly(windowIDs: [9]) }
    return CheckedFrame(frame: frame)
}

private func evidenceRig(trial: RecordingState?) async throws -> JoinRig {
    let rig = try JoinRig(source: FakeFrameSource())
    if let trial { await rig.recorder.apply(trial) }
    try await rig.recorder.start()
    return rig
}

extension JoinRig {
    var reader: CoverageReader {
        CoverageReader(database: test.context.database, files: test.context.mediaFiles)
    }

    func coverageFiles() -> [String] {
        test.allFiles().filter { $0.hasPrefix("coverage/") }
    }

    func movies() -> [String] {
        test.allFiles().filter { $0.hasPrefix("media/") }
    }

    func localOnlyTimes() throws -> [Date] {
        try reader.localOnlyFrames(from: .distantPast, to: .distantFuture).map(\.capturedAt)
    }
}

@Test func aDefaultCaptureSavesAsBeforeAndWritesNoCoverageMaterial() async throws {
    let rig = try await evidenceRig(trial: nil)
    for second in 0..<3 {
        await rig.recorder.handle(stamped(x: second * 90, at: Double(second)))
    }
    await rig.recorder.stop()

    let frames = try rig.savedFrames()
    #expect(frames.count == 3)
    #expect(rig.movies().count == 1)
    #expect(rig.coverageFiles().isEmpty)
    for frame in frames {
        #expect(try rig.reader.origin(of: frame) == .unknown(.noRecord))
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unknownProvenance))
    }
}

@Test func aTrialCaptureAttestsEverySavedFrameAndStillWithholdsItFromModels() async throws {
    let rig = try await evidenceRig(trial: trialState(localOnly: false))
    for second in 0..<3 {
        await rig.recorder.handle(stamped(x: second * 90, at: Double(second)))
    }
    await rig.recorder.stop()

    let frames = try rig.savedFrames()
    #expect(frames.count == 3)
    #expect(rig.movies().count == 1)
    #expect(rig.coverageFiles().count == 1)
    var sessions: Set<CaptureSessionID> = []
    for frame in frames {
        guard case .kept(let kept) = try rig.reader.origin(of: frame) else {
            Issue.record("frame at \(frame.capturedAt) has no kept evidence")
            continue
        }
        #expect(kept.restriction == .shareable)
        #expect(kept.capturedAt == frame.capturedAt)
        sessions.insert(kept.session)
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unattributed))
    }
    #expect(sessions.count == 1)
    #expect(await rig.recorder.frameCounts().segmentsSaved == 1)
    #expect(await rig.recorder.problemLine() == nil)
}

@Test func anOpenVideoKeepsTheRulesItWasRecordedUnderWhenTheListChanges() async throws {
    let trial = trialState(localOnly: false)
    let rig = try await evidenceRig(trial: trial)
    let exclusions = rig.test.context.exclusions
    let config = rig.test.context.config
    let before = exclusions.current
    func record(x: Int, at seconds: Double) async {
        var checked = stamped(x: x, at: seconds)
        checked.frame.shareApps = VisibleApps(
            bundleIDs: ["org.example.browser"],
            browserWindows: 1
        )
        await rig.recorder.handle(checked)
    }
    await record(x: 0, at: 0)
    #expect(await rig.recorder.frameCounts().kept == 1)
    exclusions.replace(bundleIDs: before.bundleIDs, hosts: before.hosts + ["clinic.example"])
    await rig.recorder.apply(trial)
    let after = exclusions.current
    await record(x: 100, at: 4)
    exclusions.replace(bundleIDs: before.bundleIDs, hosts: before.hosts)
    await rig.recorder.stop()

    let proofs = try rig.savedFrames().map { frame -> ShareProof in
        guard case .allowed(let proof) = try rig.reader.shareVerdict(for: frame) else {
            throw WaitRanOut()
        }
        return proof
    }
    for (list, expected) in [(before, [true, true]), (after, [false, true])] {
        let rules = PictureRules(list, config: config)
        let found = proofs.map {
            rules.leftOutEverything(
                beside: $0.apps.bundleIDs,
                browserWindows: $0.apps.browserWindows,
                by: $0.rules
            )
        }
        #expect(found == expected)
    }
}

@Test func aPrivacyFlipSplitsSegmentsAndKeepsLocalOnlyPixelsOutOfRecentFramesAndRows()
    async throws
{
    let rig = try await evidenceRig(trial: trialState())
    await rig.recorder.handle(stamped(x: 0, at: 0))
    #expect(rig.recent.latestPictureTime(for: pictureRequest()) == moment(0))
    await rig.recorder.handle(stamped(x: 90, at: 1, localOnly: true))
    #expect(rig.recent.latestPictureTime(for: pictureRequest()) == nil)
    await rig.recorder.handle(stamped(x: 180, at: 2, localOnly: true))
    #expect(rig.recent.keptCount == 0)
    await rig.recorder.handle(stamped(x: 180, at: 3))
    #expect(rig.recent.latestPictureTime(for: pictureRequest()) == moment(3))
    await rig.recorder.savesFinished()
    #expect(await rig.recorder.statusLine().contains("1 kept on this Mac only"))
    await rig.recorder.stop()

    let counts = await rig.recorder.frameCounts()
    #expect(counts.kept == 4)
    #expect(counts.segmentsSaved == 2)
    #expect(counts.localOnlySegmentsSaved == 1)
    #expect(try rig.savedFrames().map(\.capturedAt) == [moment(0), moment(3)])
    #expect(try rig.savedSegments().count == 3)
    #expect(rig.movies().count == 2)
    #expect(rig.coverageFiles().count == 4)
    #expect(try rig.localOnlyTimes() == [moment(1), moment(2)])
    let local = try rig.reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
    #expect(local.allSatisfy { $0.restriction == .localOnly(.addressUnknown) })
    for frame in try rig.savedFrames() {
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unattributed))
    }
}

@Test func aDeleteAfterAPrivacyFlipLeavesNoLocalOnlyMaterialToReappear() async throws {
    let rig = try await evidenceRig(trial: trialState())
    await rig.recorder.handle(stamped(x: 0, at: 0, localOnly: true))
    await rig.recorder.handle(stamped(x: 90, at: 1, localOnly: true))
    await rig.recorder.handle(stamped(x: 180, at: 2))
    await rig.recorder.savesFinished()
    await rig.recorder.discardBuffered()
    #expect(try rig.localOnlyTimes() == [moment(0), moment(1)])
    _ = try rig.test.context.database.deleteRecords(
        from: moment(0),
        to: moment(100),
        discardPendingIn: MediaFolder(dataDirectory: rig.test.folder)
    )

    #expect(try rig.savedSegments().isEmpty)
    #expect(try rig.localOnlyTimes().isEmpty)
    #expect(rig.coverageFiles().isEmpty)
    #expect(rig.movies().isEmpty)

    await rig.recorder.handle(stamped(x: 270, at: 120))
    await rig.recorder.stop()
    #expect(try rig.savedFrames().map(\.capturedAt) == [moment(120)])
    #expect(try rig.localOnlyTimes().isEmpty)
    #expect(rig.coverageFiles().count == 1)
}

@Test func aLocalOnlyFrameOutsideATrialIsNeverSaved() async throws {
    let rig = try await evidenceRig(trial: nil)
    await rig.recorder.handle(stamped(x: 0, at: 0, localOnly: true))
    #expect(rig.recent.keptCount == 0)
    await rig.recorder.stop()

    let counts = await rig.recorder.frameCounts()
    #expect(counts.kept == 0)
    #expect(counts.droppedForPrivacy == 1)
    #expect(rig.ledger.snapshot.drops[.browserAddressUnavailable] == 1)
    #expect(counts.segmentsSaved == 0)
    #expect(counts.localOnlySegmentsSaved == 0)
    #expect(try rig.savedSegments().isEmpty)
    #expect(rig.mediaFiles().isEmpty)
}

@Test func anEarlySaveKeepsEachSegmentsRestriction() async throws {
    let rig = try await evidenceRig(trial: trialState())
    await rig.recorder.handle(stamped(x: 0, at: 0, localOnly: true, displayID: 1))
    await rig.recorder.handle(stamped(x: 0, at: 0, displayID: 2))
    let save = await rig.recorder.saveBuffered(capturedIn: [moment(0)...moment(1)])
    await save?.value

    #expect(try rig.savedFrames().map(\.displayID) == [2])
    let local = try rig.reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
    #expect(local.map(\.displayID) == [1])
    #expect(await rig.recorder.frameCounts().localOnlySegmentsSaved == 1)
    await rig.recorder.stop()
}

private final class SaveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private let release = DispatchSemaphore(value: 0)

    var hasEntered: Bool { lock.withLock { entered } }

    func pass() {
        lock.withLock { entered = true }
        release.wait()
    }

    func open() {
        release.signal()
    }
}

private func gatedRecorder(
    _ test: VisualTestFolder,
    gate: SaveGate,
    coverage: CaptureCoverage? = nil
) -> FrameRecorder {
    let folder = test.folder
    let key = test.key
    let context = CaptureContext(
        config: test.context.config,
        hardware: .heavy,
        database: test.context.database,
        mediaFiles: LazyMediaFiles {
            gate.pass()
            return try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    )
    return FrameRecorder(
        context: context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { moment(100) },
        makeEncoder: makeHEVCEncoder,
        recentFrames: RecentFrames(),
        liveCoverage: coverage
    )
}

@Test func recentFramesRefuseALocalOnlyFrameAndForgetTheDisplay() {
    let frames = RecentFrames()
    frames.keep(stamped(x: 0, at: 1).frame)
    #expect(frames.latestPictureTime(for: pictureRequest()) == moment(1))
    frames.keep(stamped(x: 90, at: 2, localOnly: true).frame)
    #expect(frames.latestPictureTime(for: pictureRequest()) == nil)
    #expect(frames.keptCount == 0)
}

@Test func aDeleteThatLandsWhileTrialSavesAreWritingLeavesNothingBehind() async throws {
    let test = try VisualTestFolder()
    let gate = SaveGate()
    let recorder = gatedRecorder(test, gate: gate)
    await recorder.apply(trialState())
    try await recorder.start()

    await recorder.handle(stamped(x: 0, at: 0, localOnly: true))
    await recorder.handle(stamped(x: 90, at: 1, localOnly: true))
    await recorder.handle(stamped(x: 180, at: 2))
    try await waitUntil { gate.hasEntered }
    await recorder.handle(stamped(x: 270, at: 3, localOnly: true))

    let discard = Task { await recorder.discardBuffered() }
    try await waitUntil { await recorder.discardCount > 0 }
    _ = try test.context.database.deleteRecords(
        from: moment(0),
        to: moment(100),
        discardPendingIn: MediaFolder(dataDirectory: test.folder)
    )
    gate.open()
    await discard.value

    let video = test.context.database.video
    #expect(try video.segments(from: .distantPast, to: .distantFuture).isEmpty)
    #expect(try video.frames(from: .distantPast, to: .distantFuture).isEmpty)
    #expect(test.allFiles().allSatisfy { $0.hasPrefix("recall.db") })
    let counts = await recorder.frameCounts()
    #expect(counts.segmentsSaved == 0)
    #expect(counts.localOnlySegmentsSaved == 0)

    await recorder.handle(stamped(x: 0, at: 120))
    await recorder.stop()
    let kept = try video.frames(from: .distantPast, to: .distantFuture).map(\.capturedAt)
    #expect(kept == [moment(120)])
}

@Test func turningTheBrowserTrialOffSavesOpenLocalOnlyFramesAsLocalOnly() async throws {
    let rig = try await evidenceRig(trial: trialState())
    await rig.recorder.handle(stamped(x: 0, at: 0, localOnly: true))
    await rig.recorder.handle(stamped(x: 90, at: 1, localOnly: true))
    #expect(rig.recent.keptCount == 0)

    await rig.recorder.apply(trialState(localOnly: false))
    #expect(rig.recent.keptCount == 0)
    #expect(try rig.localOnlyTimes() == [moment(0), moment(1)])
    #expect(try rig.savedFrames().isEmpty)

    await rig.recorder.handle(stamped(x: 180, at: 5))
    #expect(rig.recent.latestPictureTime(for: pictureRequest()) == moment(5))
    await rig.recorder.stop()
    #expect(try rig.savedFrames().map(\.capturedAt) == [moment(5)])
    #expect(try rig.localOnlyTimes() == [moment(0), moment(1)])
}

@Test func aPauseKeepsTrialSegmentsThatHadAlreadyFinished() async throws {
    let test = try VisualTestFolder()
    let gate = SaveGate()
    let recorder = gatedRecorder(test, gate: gate)
    await recorder.apply(trialState())
    try await recorder.start()

    await recorder.handle(stamped(x: 0, at: 0, localOnly: true))
    await recorder.handle(stamped(x: 90, at: 1, localOnly: true))
    await recorder.handle(stamped(x: 180, at: 2))
    try await waitUntil { gate.hasEntered }
    var paused = trialState()
    paused.paused = true
    await recorder.apply(paused)
    gate.open()
    await recorder.savesFinished()

    let reader = CoverageReader(database: test.context.database, files: test.context.mediaFiles)
    let local = try reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
    #expect(local.map(\.capturedAt) == [moment(0), moment(1)])
    #expect(await recorder.frameCounts().localOnlySegmentsSaved == 1)
    #expect(await recorder.problemLine() == nil)
    let video = test.context.database.video
    #expect(try video.frames(from: .distantPast, to: .distantFuture).isEmpty)
}

@Test func trialSegmentsArePendingUntilTheirSaveLandsAndDefaultOnesNever() async throws {
    let test = try VisualTestFolder()
    let gate = SaveGate()
    let coverage = CaptureCoverage()
    let recorder = gatedRecorder(test, gate: gate, coverage: coverage)
    await recorder.apply(trialState())
    try await recorder.start()
    func pending(_ displayID: UInt32 = 1) -> [CoverageSpan] {
        coverage.pendingSpans(from: .distantPast, to: .distantFuture, displayID: displayID)
    }

    await recorder.handle(stamped(x: 0, at: 0, localOnly: true))
    await recorder.handle(stamped(x: 90, at: 1, localOnly: true))
    #expect(pending().map(\.start) == [moment(0)])
    await recorder.handle(stamped(x: 180, at: 2))
    try await waitUntil { gate.hasEntered }
    #expect(pending().map(\.start) == [moment(0), moment(2)])
    #expect(pending().allSatisfy { $0.answer == .pending && $0.session != nil })
    #expect(pending(2).isEmpty)

    gate.open()
    await recorder.savesFinished()
    #expect(pending().map(\.start) == [moment(2)])
    let reader = CoverageReader(
        database: test.context.database,
        files: test.context.mediaFiles,
        live: coverage
    )
    let spans = try reader.coverage(from: moment(0), to: moment(3), displayID: 1)
    #expect(spans.contains { $0.answer == .pending })
    await recorder.stop()
    #expect(pending().isEmpty)

    let plain = try VisualTestFolder()
    let quiet = CaptureCoverage()
    let defaultRecorder = FrameRecorder(
        context: plain.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { moment(100) },
        makeEncoder: makeHEVCEncoder,
        liveCoverage: quiet
    )
    try await defaultRecorder.start()
    await defaultRecorder.handle(stamped(x: 0, at: 0))
    #expect(quiet.pendingSpans(from: .distantPast, to: .distantFuture, displayID: 1).isEmpty)
    await defaultRecorder.stop()
}

@Test func aSegmentReleasedBeforeItsLastAppendNeverHoldsItsSpanAgain() async throws {
    let coverage = CaptureCoverage()
    func pending() -> [CoverageSpan] {
        coverage.pendingSpans(from: .distantPast, to: .distantFuture, displayID: 1)
    }
    let segment = try OpenSegment(
        startingWith: squareFrame(x: 0, at: 0),
        session: CaptureSessionID(),
        coverage: coverage
    )
    #expect(try await segment.append(squareFrame(x: 0, at: 0)))
    #expect(pending().map(\.start) == [moment(0)])
    segment.releasePending()
    #expect(pending().isEmpty)
    #expect(try await segment.append(squareFrame(x: 90, at: 1)))
    #expect(pending().isEmpty)
    #expect(segment.frames.count == 2)
    segment.cancel()
    #expect(pending().isEmpty)
}
