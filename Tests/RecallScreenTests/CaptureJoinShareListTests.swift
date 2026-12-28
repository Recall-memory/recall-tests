import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private let shareDisplay = CGRect(x: 0, y: 0, width: 640, height: 384)
private let shareStart = ContinuousClock.now

private func shareAt(_ seconds: Double) -> ContinuousClock.Instant {
    shareStart + .milliseconds(Int((seconds * 1_000).rounded()))
}

private final class Scene: @unchecked Sendable {
    private let lock = NSLock()
    private var time = shareStart
    private var windows: [OnScreenWindow]

    init(_ windows: [OnScreenWindow]) { self.windows = windows }

    var now: ContinuousClock.Instant { lock.withLock { time } }
    func set(_ seconds: Double) { lock.withLock { time = shareAt(seconds) } }
    func list() -> [OnScreenWindow] { lock.withLock { windows } }
    func open(_ window: OnScreenWindow) { lock.withLock { windows.append(window) } }
    func close(_ id: UInt32) { lock.withLock { windows.removeAll { $0.windowID == id } } }
}

private struct App {
    var processID: Int32
    var bundleID: String
    var browser = false
    var windowID: UInt32
    var frame: CGRect

    var window: OnScreenWindow {
        OnScreenWindow(
            windowID: windowID,
            processID: processID,
            title: browser ? "Generated page" : "",
            frame: frame
        )
    }
}

private let browserApp = App(
    processID: 42,
    bundleID: "org.example.browser",
    browser: true,
    windowID: 9,
    frame: CGRect(x: 20, y: 20, width: 200, height: 120)
)
private let notesApp = App(
    processID: 50,
    bundleID: "org.example.notes",
    windowID: 11,
    frame: CGRect(x: 300, y: 100, width: 200, height: 150)
)
private let mailApp = App(
    processID: 60,
    bundleID: "org.example.mail",
    windowID: 12,
    frame: CGRect(x: 100, y: 250, width: 150, height: 100)
)
private let drawApp = App(
    processID: 70,
    bundleID: "org.example.draw",
    windowID: 13,
    frame: CGRect(x: 400, y: 20, width: 120, height: 60)
)

private func plan(_ apps: [App], unnamed: Set<Int32> = []) -> CaptureFilterPlan {
    var plan = CaptureFilterPlan(
        includedProcessIDs: Set(apps.map(\.processID)),
        exceptedWindowIDs: []
    )
    for app in apps {
        if !unnamed.contains(app.processID) { plan.bundleIDs[app.processID] = app.bundleID }
        if app.browser {
            plan.browserProcessIDs.insert(app.processID)
            plan.clearedBrowserWindows[app.windowID] = "Generated page"
        }
    }
    return plan
}

private func crowd(_ count: Int) -> [App] {
    (0..<count).map {
        App(
            processID: 100 + Int32($0),
            bundleID: "org.example.app\($0)",
            windowID: 200 + UInt32($0),
            frame: CGRect(x: 2_000, y: 0, width: 100, height: 100)
        )
    }
}

private func flow(_ scene: Scene) -> FrameFlow {
    FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { scene.list() },
        now: { scene.now }
    )
}

private func arrive(_ flow: FrameFlow, at seconds: Double, displayID: UInt32 = 1) {
    var frame = squareFrame(x: Int(seconds) * 40 % 300, at: seconds, displayID: displayID)
    frame.heldAt = shareAt(seconds)
    _ = flow.arrived(frame, onDisplayAt: shareDisplay)
}

private func released(
    _ flow: FrameFlow,
    plan target: CaptureFilterPlan,
    at seconds: Double,
    scene: Scene
) async -> [ScreenFrame] {
    scene.set(seconds)
    return await flow.surveyed(startedAt: shareAt(seconds), plan: target, displays: [1]) { _ in
        true
    }.released
}

@Test func aWindowThatComesAndGoesBetweenTwoObservationsIsInTheShareList() async {
    let scene = Scene([browserApp.window, notesApp.window])
    let planned = plan([browserApp, notesApp, mailApp])
    let frames = flow(scene)
    await frames.started(plan: planned, displays: [1])
    arrive(frames, at: 1)
    scene.open(mailApp.window)
    scene.close(mailApp.windowID)
    arrive(frames, at: 2)
    let out = await released(frames, plan: planned, at: 3, scene: scene)

    #expect(out.count == 2)
    #expect(out[0].apps == nil)
    #expect(out[0].shareApps == nil)
    #expect(out[1].apps?.bundleIDs == ["org.example.browser", "org.example.notes"])
    #expect(
        out[1].shareApps
            == VisibleApps(
                bundleIDs: ["org.example.browser", "org.example.mail", "org.example.notes"],
                browserWindows: 1
            )
    )
}

@Test func aCapturableBrowserWithNoListedWindowStillCountsForHiddenSites() async {
    let scene = Scene([notesApp.window])
    let planned = plan([browserApp, notesApp])
    let frames = flow(scene)
    await frames.started(plan: planned, displays: [1])
    arrive(frames, at: 1)
    arrive(frames, at: 2)
    let out = await released(frames, plan: planned, at: 3, scene: scene)

    #expect(out[1].apps == VisibleApps(bundleIDs: ["org.example.notes"], browserWindows: 0))
    #expect(
        out[1].shareApps
            == VisibleApps(
                bundleIDs: ["org.example.browser", "org.example.notes"],
                browserWindows: 1
            )
    )
}

@Test func theShareListIsNilWheneverTheStreamCannotBeNamedInFull() async {
    let scene = Scene([browserApp.window, notesApp.window])

    let unnamed = plan([browserApp, notesApp, mailApp], unnamed: [mailApp.processID])
    let blind = flow(scene)
    await blind.started(plan: unnamed, displays: [1])
    for second in 1...2 { arrive(blind, at: Double(second)) }
    let anonymous = await released(blind, plan: unnamed, at: 3, scene: scene)
    #expect(anonymous[1].apps != nil)
    #expect(anonymous[1].shareApps == nil)

    let many = plan([browserApp, notesApp] + crowd(CoverageLimits.maxVisibleApps - 1))
    let full = flow(scene)
    await full.started(plan: many, displays: [1])
    for second in 1...2 { arrive(full, at: Double(second)) }
    let crowded = await released(full, plan: many, at: 3, scene: scene)
    #expect(crowded[1].apps != nil)
    #expect(crowded[1].shareApps == nil)

    let small = plan([browserApp, notesApp] + crowd(CoverageLimits.maxVisibleApps - 2))
    let fits = flow(scene)
    await fits.started(plan: small, displays: [1])
    for second in 1...2 { arrive(fits, at: Double(second)) }
    let fitted = await released(fits, plan: small, at: 3, scene: scene)
    #expect(fitted[1].shareApps?.bundleIDs.count == CoverageLimits.maxVisibleApps)

    let elsewhere = flow(scene)
    await elsewhere.started(plan: plan([browserApp, notesApp]), displays: [1])
    for second in 1...2 { arrive(elsewhere, at: Double(second), displayID: 2) }
    let pair = plan([browserApp, notesApp])
    let unwatched = await released(elsewhere, plan: pair, at: 3, scene: scene)
    #expect(unwatched.count == 2)
    #expect(unwatched.allSatisfy { $0.displayID == 2 && $0.apps == nil && $0.shareApps == nil })
}

@Test func anAppTheStreamStopsShowingStaysInTheShareListUntilTheStreamHasSettled() async {
    let scene = Scene([browserApp.window, notesApp.window])
    let before = plan([browserApp, notesApp, mailApp])
    let after = plan([browserApp, notesApp, drawApp])
    let frames = flow(scene)
    await frames.started(plan: before, displays: [1])
    _ = await released(frames, plan: after, at: 4, scene: scene)
    for time in [4.5, 5, 6.5, 7] { arrive(frames, at: time) }
    let out = await released(frames, plan: after, at: 8, scene: scene)

    let settling = [
        "org.example.browser", "org.example.draw", "org.example.mail", "org.example.notes",
    ]
    let settled = ["org.example.browser", "org.example.draw", "org.example.notes"]
    #expect(out.count == 4)
    #expect(out[0].shareApps == nil)
    #expect(
        out.dropFirst().allSatisfy {
            $0.apps?.bundleIDs == ["org.example.browser", "org.example.notes"]
        }
    )
    #expect(out[1].shareApps == VisibleApps(bundleIDs: settling, browserWindows: 1))
    #expect(
        out.dropFirst(2).allSatisfy {
            $0.shareApps == VisibleApps(bundleIDs: settled, browserWindows: 1)
        }
    )
}

@Test func aReusedProcessIDNamesEveryAppItBelongedToInTheShareList() async {
    let scene = Scene([browserApp.window, notesApp.window])
    var reused = mailApp
    reused.bundleID = "org.example.chat"
    let first = plan([browserApp, notesApp, mailApp])
    let second = plan([browserApp, notesApp, reused])
    let frames = flow(scene)
    await frames.started(plan: first, displays: [1])
    _ = await released(frames, plan: second, at: 1, scene: scene)
    for time in [2.0, 3] { arrive(frames, at: time) }
    let out = await released(frames, plan: second, at: 4, scene: scene)

    let named = [
        "org.example.browser", "org.example.chat", "org.example.mail", "org.example.notes",
    ]
    #expect(out.count == 2)
    #expect(out[1].apps?.bundleIDs == ["org.example.browser", "org.example.notes"])
    #expect(out[1].shareApps == VisibleApps(bundleIDs: named, browserWindows: 1))
}

@Test func withThePilotOffNoListIsKeptAndEveryImageIsRefused() async throws {
    let rig = try JoinRig(source: FakeFrameSource())
    try await rig.recorder.start()
    for second in 0..<2 {
        var frame = squareFrame(x: second * 70, at: Double(second))
        frame.filter = FilterInEffect(includedProcessIDs: [42, 60], exceptedWindowIDs: [])
        frame.front = FrameFront(windowID: 9, place: browserPlace, display: joinDisplay)
        frame.apps = VisibleApps(bundleIDs: ["org.example.browser"], browserWindows: 1)
        frame.shareApps = VisibleApps(
            bundleIDs: ["org.example.browser", "org.example.mail"],
            browserWindows: 1
        )
        await rig.recorder.handle(CheckedFrame(frame: frame))
    }
    await rig.recorder.stop()

    let frames = try rig.savedFrames()
    #expect(frames.map(\.capturedAt) == [moment(0), moment(1)])
    #expect(rig.coverageFiles().isEmpty)
    #expect(try rig.reader.localOnlyFrames(from: .distantPast, to: .distantFuture).isEmpty)
    for frame in frames {
        #expect(try rig.reader.shareVerdict(for: frame) == .refused(.unknownProvenance))
    }
}

func showEditorMoment(in database: RecallDatabase) throws {
    try database.moments.insert(
        Moment(
            timestamp: moment(0),
            appName: "Editor",
            bundleID: "org.example.editor",
            windowTitle: "Draft",
            text: "draft",
            source: .accessibility
        )
    )
}

private func shareVerdicts(
    listed: [App],
    planned: CaptureFilterPlan,
    hiding filters: [ShareFilter?],
    linkedToAMoment: Bool = true
) async throws -> [[ShareVerdict]] {
    let source = FlowFrameSource(plan: planned, windows: listed.map(\.window))
    let rig = try JoinRig(source: source)
    if linkedToAMoment { try showEditorMoment(in: rig.test.context.database) }
    var trial = RecordingState()
    trial.visualTrial = VisualTrial(steadySampling: true)
    await rig.recorder.apply(trial)
    try await rig.recorder.start()
    for second in 0..<3 {
        await source.show(x: second * 90, at: Double(second))
    }
    await source.survey(startedAt: 5)
    try await waitUntil { await rig.recorder.frameCounts().kept == 3 }
    await rig.recorder.stop()

    let database = rig.test.context.database
    let frames = try rig.savedFrames()
    #expect(frames.count == 3)
    return try filters.map { filter in
        let reader = CoverageReader(
            database: filter.map { database.hiding($0) } ?? database,
            files: rig.test.context.mediaFiles
        )
        return try frames.map { try reader.shareVerdict(for: $0) }
    }
}

private func allowed(_ verdict: ShareVerdict) -> Bool {
    if case .allowed = verdict { return true }
    return false
}

@Test func aHiddenAppTheStreamCouldShowRefusesTheImageAndKnownGoodControlsPass() async throws {
    let verdicts = try await shareVerdicts(
        listed: [browserApp, notesApp],
        planned: plan([browserApp, notesApp, mailApp]),
        hiding: [
            nil,
            ShareFilter(bundleIDs: ["org.example.other"]),
            ShareFilter(bundleIDs: ["org.example.mail"]),
            ShareFilter(hosts: ["example.org"]),
        ]
    )
    let open = verdicts[0]
    let unrelated = verdicts[1]
    let hiddenMail = verdicts[2]
    let hiddenSite = verdicts[3]

    #expect(open[0] == .refused(.unattributed))
    #expect(open.dropFirst().allSatisfy(allowed))
    if case .allowed(let proof) = open[2] {
        let named = ["org.example.browser", "org.example.mail", "org.example.notes"]
        #expect(proof.apps.bundleIDs == named)
    }
    #expect(unrelated.dropFirst().allSatisfy(allowed))
    #expect(hiddenMail.dropFirst().allSatisfy { $0 == .refused(.hidden) })
    #expect(hiddenSite.dropFirst().allSatisfy { $0 == .refused(.hidden) })

    let unlinked = try await shareVerdicts(
        listed: [browserApp, notesApp],
        planned: plan([browserApp, notesApp, mailApp]),
        hiding: [ShareFilter(bundleIDs: ["org.example.other"])],
        linkedToAMoment: false
    )
    #expect(unlinked[0] == Array(repeating: .refused(.hidden), count: 3))
}

@Test func aStreamTooLargeToNameRefusesTheImageButKeepsTheFrameForPlayback() async throws {
    let verdicts = try await shareVerdicts(
        listed: [browserApp, notesApp],
        planned: plan([browserApp, notesApp] + crowd(CoverageLimits.maxVisibleApps - 1)),
        hiding: [nil]
    )
    #expect(verdicts[0] == Array(repeating: .refused(.unattributed), count: 3))
}

@Test func aLocalOnlyFrameKeepsItsExactListSoAHiddenBackgroundAppNeverHidesItLocally()
    async throws
{
    let rig = try JoinRig(source: FakeFrameSource())
    try showEditorMoment(in: rig.test.context.database)
    var trial = RecordingState()
    trial.visualTrial = VisualTrial(steadySampling: true)
    await rig.recorder.apply(trial)
    try await rig.recorder.start()
    let exact = VisibleApps(bundleIDs: ["org.example.browser"], browserWindows: 1)
    let shared = VisibleApps(
        bundleIDs: ["org.example.browser", "org.example.mail"],
        browserWindows: 1
    )
    for (second, localOnly) in [(0, true), (1, true), (2, false), (3, false)] {
        var frame = squareFrame(x: second * 70, at: Double(second))
        frame.filter = FilterInEffect(includedProcessIDs: [42, 60], exceptedWindowIDs: [])
        frame.front = FrameFront(windowID: 9, place: browserPlace, display: joinDisplay)
        if localOnly { frame.visibility = .localOnly(windowIDs: [9]) }
        frame.apps = exact
        frame.shareApps = shared
        await rig.recorder.handle(CheckedFrame(frame: frame))
    }
    await rig.recorder.stop()

    let database = rig.test.context.database
    let files = rig.test.context.mediaFiles
    let hidingMail = CoverageReader(
        database: database.hiding(ShareFilter(bundleIDs: ["org.example.mail"])),
        files: files
    )
    let local = try hidingMail.localOnlyFrames(from: .distantPast, to: .distantFuture)
    #expect(local.map(\.capturedAt) == [moment(0), moment(1)])
    #expect(local.allSatisfy { $0.apps == exact })
    let rows = try rig.savedFrames()
    #expect(rows.map(\.capturedAt) == [moment(2), moment(3)])
    let hidden = try rows.map { try hidingMail.shareVerdict(for: $0) }
    #expect(hidden == [.refused(.hidden), .refused(.hidden)])
    let open = CoverageReader(database: database, files: files)
    #expect(try rows.map { try open.shareVerdict(for: $0) }.allSatisfy(allowed))
    let unrelated = CoverageReader(
        database: database.hiding(ShareFilter(bundleIDs: ["org.example.other"])),
        files: files
    )
    #expect(try rows.map { try unrelated.shareVerdict(for: $0) }.allSatisfy(allowed))
}

@Test func onlyAShareableSegmentIsMarkedAsNamingTheWholeCaptureFilter() async throws {
    let exact = VisibleApps(bundleIDs: ["org.example.browser"], browserWindows: 1)
    let shared = VisibleApps(
        bundleIDs: ["org.example.browser", "org.example.mail"],
        browserWindows: 1
    )
    var named = squareFrame(x: 0, at: 0)
    named.apps = exact
    named.shareApps = shared
    named.seenApps = exact
    var unproven = squareFrame(x: 90, at: 1)
    unproven.apps = exact
    unproven.seenApps = shared

    var evidence: [Bool: SegmentEvidence] = [:]
    for localOnly in [false, true] {
        let segment = try OpenSegment(
            startingWith: named,
            localOnly: localOnly,
            session: CaptureSessionID()
        )
        #expect(try await segment.append(named))
        #expect(try await segment.append(unproven))
        evidence[localOnly] = segment.evidence()
        segment.cancel()
    }
    #expect(evidence[false]?.attribution == .captureFilter)
    #expect(evidence[false]?.slots.map(\.apps) == [shared, nil])
    #expect(evidence[false]?.slots.map(\.seenApps) == [nil, shared])
    #expect(evidence[true]?.attribution == .windowListings)
    #expect(evidence[true]?.slots.map(\.apps) == [exact, exact])
    #expect(evidence[true]?.slots.map(\.seenApps) == [nil, nil])

    let withoutTrial = try OpenSegment(startingWith: named)
    #expect(try await withoutTrial.append(named))
    #expect(withoutTrial.evidence() == nil)
    withoutTrial.cancel()
}

@Test func aListingOnlyPageFromAnEarlierBuildIsNeverSharedButStaysReadable() async throws {
    let rig = try JoinRig(source: FakeFrameSource())
    var trial = RecordingState()
    trial.visualTrial = VisualTrial(steadySampling: true)
    await rig.recorder.apply(trial)
    try await rig.recorder.start()
    let apps = VisibleApps(bundleIDs: ["org.example.browser"], browserWindows: 1)
    for second in 0..<2 {
        var frame = squareFrame(x: second * 70, at: Double(second))
        frame.filter = FilterInEffect(includedProcessIDs: [42], exceptedWindowIDs: [])
        frame.front = FrameFront(windowID: 9, place: browserPlace, display: joinDisplay)
        frame.apps = apps
        frame.shareApps = apps
        await rig.recorder.handle(CheckedFrame(frame: frame))
    }
    await rig.recorder.stop()

    let kept = [50.0, 51].map {
        KeptFrame(capturedAt: moment($0), offsetMilliseconds: Int(($0 - 50) * 1_000))
    }
    let earlier = SegmentEvidence.kept(
        session: CaptureSessionID(),
        frames: kept.map { SegmentEvidence.Kept(frame: $0, apps: apps) }
    )
    #expect(earlier.attribution == .windowListings)
    let context = rig.test.context
    let saved = try SegmentSaver(database: context.database, mediaFiles: context.mediaFiles)
        .save(
            ClosedSegment(
                displayID: 1,
                startedAt: moment(50),
                endedAt: moment(60),
                width: 64,
                height: 36,
                movie: Data(repeating: 7, count: 64),
                frames: kept
            ),
            evidence: earlier
        )
    guard case .shareable(_, attested: true) = saved else {
        Issue.record("expected an attested shareable segment, got \(saved)")
        return
    }

    let reader = CoverageReader(database: context.database, files: context.mediaFiles)
    let frames = try rig.savedFrames()
    #expect(frames.map(\.capturedAt) == [0.0, 1, 50, 51].map(moment))
    let verdicts = try frames.map { try reader.shareVerdict(for: $0) }
    #expect(verdicts.prefix(2).allSatisfy(allowed))
    #expect(Array(verdicts.dropFirst(2)) == [.refused(.unattributed), .refused(.unattributed)])
    for frame in frames.dropFirst(2) {
        guard case .kept(let evidence) = try reader.origin(of: frame) else {
            Issue.record("the listing-only frame at \(frame.capturedAt) must still read as kept")
            continue
        }
        #expect(evidence.apps == apps)
    }
}

private func sampledPlan(
    identities: [String],
    windowShown: Bool,
    sampling: Bool = true
) -> CaptureFilterPlan {
    let helpers = identities.map { ScreenApp(processID: mailApp.processID, bundleID: $0) }
    return CaptureFilterPlan.make(
        apps: [ScreenApp(processID: notesApp.processID, bundleID: notesApp.bundleID)] + helpers,
        windows: [
            ScreenWindow(
                windowID: notesApp.windowID,
                processID: notesApp.processID,
                title: notesApp.window.title,
                frame: notesApp.frame
            ),
            ScreenWindow(
                windowID: mailApp.windowID,
                processID: mailApp.processID,
                title: mailApp.window.title,
                frame: mailApp.frame,
                isOnScreen: windowShown
            ),
        ],
        exclusions: .defaults,
        ownProcessID: 99,
        recordingEvidence: sampling
    )
}

@Test func anonymousBackgroundProcessesAreRemovedOnlyFromSampledCapture() async throws {
    let plain = sampledPlan(identities: [""], windowShown: false, sampling: false)
    #expect(plain.streamProcessIDs == [notesApp.processID, mailApp.processID])
    for ids in [
        [""], [" "], [String(repeating: "x", count: 256)],
        ["org.example.mail", "org.example.other"],
    ] {
        let sampled = sampledPlan(identities: ids, windowShown: false)
        #expect(sampled.streamProcessIDs == [notesApp.processID])
        #expect(sampled.includedProcessIDs.contains(mailApp.processID))
        #expect(sampled.streamChange(from: plain) == .refreshesEvidence)
        let active = sampledPlan(identities: ids, windowShown: true)
        #expect(active.streamProcessIDs == plain.streamProcessIDs)
        let scene = Scene([notesApp.window])
        let frames = flow(scene)
        await frames.started(plan: sampled, displays: [1])
        arrive(frames, at: 0)
        arrive(frames, at: 1)
        scene.open(mailApp.window)
        arrive(frames, at: 2)
        scene.close(mailApp.windowID)
        arrive(frames, at: 3)
        arrive(frames, at: 4)
        let out = await released(frames, plan: sampled, at: 5, scene: scene)
        try #require(out.count == 4)
        #expect(frames.ledger.snapshot.drops[.unjudgedWindow] == 1)
        #expect(out[0].shareApps == nil)
        #expect(out[1].shareApps?.bundleIDs == [notesApp.bundleID])
        #expect(out[2].shareApps == nil)
        #expect(out[3].shareApps?.bundleIDs == [notesApp.bundleID])
        scene.open(mailApp.window)
        _ = await released(frames, plan: active, at: 6, scene: scene)
        arrive(frames, at: 7)
        arrive(frames, at: 8)
        let anonymous = await released(frames, plan: active, at: 9, scene: scene)
        #expect(anonymous.count == 2)
        #expect(anonymous.allSatisfy { $0.shareApps == nil })
        scene.close(mailApp.windowID)
        arrive(frames, at: 9.5)
        let pending = await released(frames, plan: sampled, at: 10, scene: scene)
        #expect(pending.count == 1 && pending.first?.shareApps == nil)
        for time in [10.5, 11.5, 12, 13] { arrive(frames, at: time) }
        let clear = await released(frames, plan: sampled, at: 14, scene: scene)
        try #require(clear.count == 4)
        #expect(clear.prefix(2).allSatisfy { $0.shareApps == nil })
        #expect(clear.suffix(2).allSatisfy { $0.shareApps?.bundleIDs == [notesApp.bundleID] })
    }
}

@Test func namedBackgroundProcessesRemainInTheSampledScreenFilter() {
    let plan = sampledPlan(identities: [mailApp.bundleID], windowShown: false)
    #expect(plan.streamProcessIDs == [notesApp.processID, mailApp.processID])
    #expect(plan.unnamedBackgroundProcesses.isEmpty)
}

@Test func aFailedUpdateCannotCertifyAnUnnamedProcessAsGone() async {
    let visible = sampledPlan(identities: [""], windowShown: true)
    let hidden = sampledPlan(identities: [""], windowShown: false)
    let scene = Scene([notesApp.window])
    let frames = flow(scene)
    await frames.started(plan: visible, displays: [1])
    arrive(frames, at: 1)
    arrive(frames, at: 2)
    scene.set(3)
    let refused = await frames.surveyed(startedAt: shareAt(3), plan: hidden, displays: [1]) { _ in
        false
    }
    #expect(refused.retryIn != nil)
    #expect(refused.released.count == 2)
    #expect(refused.released.allSatisfy { $0.shareApps == nil })
    arrive(frames, at: 4)
    #expect(frames.held.count == 1)
    let retried = await released(frames, plan: hidden, at: 5, scene: scene)
    #expect(retried.count == 1 && retried.first?.shareApps == nil)
    arrive(frames, at: 7)
    arrive(frames, at: 8)
    let resumed = await released(frames, plan: hidden, at: 9, scene: scene)
    #expect(resumed.last?.shareApps?.bundleIDs == [notesApp.bundleID])
}

@Test(arguments: [false, true])
func aFailedAdditionIsRemovedOnEachDisplayEvenIfThePlanReverts(brieflyNamed: Bool) async throws {
    let visible = sampledPlan(
        identities: [brieflyNamed ? mailApp.bundleID : ""],
        windowShown: !brieflyNamed
    )
    let hidden = sampledPlan(identities: [""], windowShown: false)
    let scene = Scene([notesApp.window])
    let frames = flow(scene)
    await frames.started(plan: hidden, displays: [1, 2])
    scene.set(1)
    let added = await frames.surveyed(startedAt: shareAt(1), plan: visible, displays: [1, 2]) {
        $0 == 1
    }
    #expect(added.retryIn != nil)
    for id: UInt32 in [1, 2] {
        arrive(frames, at: 1.5, displayID: id)
        arrive(frames, at: 2, displayID: id)
    }
    scene.set(3)
    let removed = await frames.surveyed(startedAt: shareAt(3), plan: hidden, displays: [1, 2]) {
        $0 == 1
    }
    #expect(removed.retryIn != nil)
    try #require(removed.released.count == 4)
    for id: UInt32 in [1, 2] {
        let frames = removed.released.filter { $0.displayID == id }
        #expect(frames.first?.shareApps == nil)
        if brieflyNamed {
            #expect(frames.last?.shareApps?.bundleIDs == [mailApp.bundleID, notesApp.bundleID])
        } else {
            #expect(frames.last?.shareApps == nil)
        }
    }
    for id: UInt32 in [1, 2] {
        for time in [4, 4.5, 5.5] { arrive(frames, at: time, displayID: id) }
    }
    scene.set(6)
    let retried = await frames.surveyed(startedAt: shareAt(6), plan: hidden, displays: [1, 2]) {
        id in
        #expect(id == 2)
        return true
    }
    try #require(retried.released.count == 6)
    #expect(
        retried.released.filter { $0.displayID == 1 }.last?.shareApps?.bundleIDs == [
            notesApp.bundleID
        ]
    )
    #expect(retried.released.filter { $0.displayID == 2 }.allSatisfy { $0.shareApps == nil })
    for time in [7, 7.5, 8.5] { arrive(frames, at: time, displayID: 2) }
    scene.set(9)
    let recovered = await frames.surveyed(startedAt: shareAt(9), plan: hidden, displays: [1, 2]) {
        _ in false
    }
    try #require(recovered.released.count == 3)
    #expect(recovered.released.prefix(2).allSatisfy { $0.shareApps == nil })
    #expect(recovered.released.last?.shareApps?.bundleIDs == [notesApp.bundleID])
}

@Test func aPreviouslyOmittedHelperCanAcquireAVerifiedIdentity() async throws {
    let hidden = sampledPlan(identities: [""], windowShown: false)
    let named = sampledPlan(identities: [mailApp.bundleID], windowShown: false)
    let scene = Scene([notesApp.window])
    let frames = flow(scene)
    await frames.started(plan: hidden, displays: [1])
    _ = await released(frames, plan: named, at: 1, scene: scene)
    arrive(frames, at: 4)
    arrive(frames, at: 5)
    let result = await released(frames, plan: named, at: 6, scene: scene)
    try #require(result.count == 2)
    #expect(result[1].shareApps?.bundleIDs == [mailApp.bundleID, notesApp.bundleID])
}

@Test(arguments: [true, false])
func restoringAnExclusionWaitsForEveryUncertainDisplayAndThenSettles(firstApplied: Bool)
    async throws
{
    let scene = Scene([notesApp.window])
    let frames = flow(scene)
    let wider = sampledPlan(identities: [mailApp.bundleID], windowShown: false)
    var protected = wider
    protected.exceptedWindowIDs.insert(mailApp.windowID)
    await frames.started(plan: protected, displays: [1, 2])
    scene.set(1)
    let wide = await frames.surveyed(startedAt: shareAt(1), plan: wider, displays: [1, 2]) {
        firstApplied && $0 == 1
    }
    #expect(wide.retryIn != nil)
    arrive(frames, at: 1.5)
    arrive(frames, at: 1.5, displayID: 2)
    scene.set(2)
    let restoring = await frames.surveyed(startedAt: shareAt(2), plan: protected, displays: [1, 2])
    {
        #expect(!frames.gate.allowsFrame(onDisplayAt: shareDisplay))
        return $0 == 1
    }
    #expect(restoring.retryIn != nil && restoring.released.isEmpty)
    #expect(!frames.gate.allowsFrame(onDisplayAt: shareDisplay))
    arrive(frames, at: 2.5)
    scene.set(4)
    let restored = await frames.surveyed(startedAt: shareAt(4), plan: protected, displays: [1, 2]) {
        id in
        #expect(id == 2)
        #expect(!frames.gate.allowsFrame(onDisplayAt: shareDisplay))
        return true
    }
    #expect(restored.retryIn == nil && restored.released.isEmpty)
    #expect(frames.gate.allowsFrame(onDisplayAt: shareDisplay))
    arrive(frames, at: 4.5)
    arrive(frames, at: 5.5, displayID: 2)
    #expect(frames.held.count == 0)
    arrive(frames, at: 6)
    arrive(frames, at: 6, displayID: 2)
    let safe = await released(frames, plan: protected, at: 7, scene: scene)
    #expect(safe.count == 2)
    #expect(safe.allSatisfy { $0.heldAt == shareAt(6) })
}

@Test(arguments: [false, true])
func anUnconfirmedFilterRemembersEveryPotentialExposure(localOnly: Bool) async {
    let scene = Scene([notesApp.window])
    let frames = flow(scene)
    let first = sampledPlan(identities: [mailApp.bundleID], windowShown: false)
    var showing = first
    showing.includedProcessIDs.insert(drawApp.processID)
    showing.bundleIDs[drawApp.processID] = drawApp.bundleID
    var restricted = first
    if localOnly {
        restricted.localOnlyBrowserWindows[mailApp.windowID] = "Test"
    } else {
        restricted.leftOutProcessIDs.insert(drawApp.processID)
    }
    await frames.started(plan: first, displays: [1])
    for second in [1.0, 2] {
        scene.set(second)
        let change = await frames.surveyed(
            startedAt: shareAt(second),
            plan: second == 1 ? showing : first,
            displays: [1]
        ) { _ in false }
        #expect(change.retryIn != nil)
    }
    scene.set(4)
    let change = await frames.surveyed(startedAt: shareAt(4), plan: restricted, displays: [1]) {
        _ in
        #expect(!frames.gate.allowsFrame(onDisplayAt: shareDisplay))
        return true
    }
    #expect(change.filterChanged && change.retryIn == nil)
    #expect(change.released.isEmpty)
}
