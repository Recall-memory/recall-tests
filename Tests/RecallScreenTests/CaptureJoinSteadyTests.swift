import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private func steadyRecorder(
    _ test: VisualTestFolder,
    source: FakeFrameSource,
    frontWindow: FakeFrontWindow = FakeFrontWindow()
) -> FrameRecorder {
    let started = ContinuousClock.now
    return FrameRecorder(
        context: test.context,
        source: source,
        frontWindow: frontWindow,
        segmentDuration: 300,
        now: { moment(100) },
        makeEncoder: nil,
        ledger: FrameLedger(now: { started }, write: { _ in })
    )
}

private func steadyTrial(browserToo: Bool = false) -> RecordingState {
    var state = RecordingState()
    state.visualTrial = VisualTrial(steadySampling: true, keepUnreadAddressLocally: browserToo)
    return state
}

@Test func steadySamplingKeepsEverySecondOfAStillScreenAndRecordsEachSource() async throws {
    let test = try VisualTestFolder(visualRecord: VisualRecordSettings(maxFramesPerSecond: 0.5))
    let source = FakeFrameSource()
    let frames = steadyRecorder(test, source: source)
    await frames.apply(steadyTrial(browserToo: true))
    try await frames.start()

    let settings = try #require(await source.settings)
    #expect(settings.trial == VisualTrial(steadySampling: true, keepUnreadAddressLocally: true))
    #expect(settings.maxFramesPerSecond == 1)
    for second in 0..<10 {
        var frame = squareFrame(x: 0, at: Double(second))
        if second.isMultiple(of: 2) { frame.origin = .snapshot }
        await source.send(frame)
        try await waitUntil { await frames.frameCounts().kept == second + 1 }
    }

    let counts = await frames.frameCounts()
    #expect(counts.kept == 10)
    #expect(counts.keptUnchanged == 9)
    #expect(counts.keptFromSnapshots == 5)
    #expect(counts.longestKeptGap == 1)
    #expect(await frames.statusLine().hasPrefix("recording, steady 1/s trial, 10 frames kept"))
    await frames.stop()

    let reader = CoverageReader(database: test.context.database, files: test.context.mediaFiles)
    let saved = try test.context.database.video.frames(from: .distantPast, to: .distantFuture)
    #expect(saved.count == 10)
    var sources: [SampleSource] = []
    for frame in saved {
        guard case .kept(let kept) = try reader.origin(of: frame), let source = kept.source else {
            Issue.record("frame at \(frame.capturedAt) has no kept evidence")
            continue
        }
        sources.append(source)
    }
    #expect(sources == (0..<10).map { $0.isMultiple(of: 2) ? .snapshot : .stream })
}

@Test func withoutTheTrialAStillScreenKeepsOneFrame() async throws {
    let test = try VisualTestFolder(visualRecord: VisualRecordSettings(maxFramesPerSecond: 0.5))
    let source = FakeFrameSource()
    let frames = steadyRecorder(test, source: source)
    try await frames.start()

    let settings = try #require(await source.settings)
    #expect(settings.trial == .off)
    #expect(settings.maxFramesPerSecond == 0.5)
    for second in 0..<10 {
        await source.send(squareFrame(x: 0, at: Double(second)))
        try await waitUntil { await frames.frameCounts().seen == second + 1 }
    }
    #expect(!(await frames.statusLine().contains("steady")))
    await frames.stop()

    let counts = await frames.frameCounts()
    #expect(counts.kept == 1)
    #expect(counts.keptUnchanged == 0)
    #expect(counts.longestKeptGap == 0)
}

@Test func steadySamplingStillDropsFramesFromAPrivateWindow() async throws {
    let test = try VisualTestFolder()
    let source = FakeFrameSource()
    let front = FakeFrontWindow()
    let frames = steadyRecorder(test, source: source, frontWindow: front)
    await frames.apply(steadyTrial())
    try await frames.start()

    front.set(.privateWindow)
    for second in 0..<5 {
        var frame = squareFrame(x: 0, at: Double(second))
        frame.origin = .snapshot
        await source.send(frame)
        try await waitUntil { await frames.frameCounts().seen == second + 1 }
    }
    front.set(nil)
    await source.send(squareFrame(x: 0, at: 5))
    try await waitUntil { await frames.frameCounts().kept == 1 }

    let counts = await frames.frameCounts()
    #expect(counts.droppedForPrivacy == 5)
    #expect(counts.kept == 1)
    #expect(counts.keptFromSnapshots == 0)
    await frames.stop()
}
