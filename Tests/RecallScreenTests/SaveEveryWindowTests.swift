import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private let display = CGRect(x: 0, y: 0, width: 1_000, height: 700)
private let place = CGRect(x: 40, y: 30, width: 800, height: 600)
private let origin = ContinuousClock.now
private let everyWindow = VisualTrial(saveEveryWindow: true)

private let notes = ScreenApp(processID: 11, bundleID: "com.example.Notes", name: "Notes")
private let chrome = ScreenApp(processID: 12, bundleID: "com.google.Chrome", name: "Google Chrome")
private let secondChrome = ScreenApp(
    processID: 13,
    bundleID: "com.google.Chrome",
    name: "Google Chrome"
)
private let firefox = ScreenApp(
    processID: 14,
    bundleID: "org.mozilla.firefox",
    name: "Firefox",
    kind: .browser
)
private let vault = ScreenApp(processID: 16, bundleID: "com.example.Vault", name: "Vault")
private let vaultHelper = ScreenApp(
    processID: 17,
    bundleID: "com.example.Helper",
    name: "Helper",
    parentProcessID: 16
)

private func at(_ seconds: Double) -> ContinuousClock.Instant {
    origin + .milliseconds(Int((seconds * 1_000).rounded()))
}

private func exclusions() -> ExclusionList {
    var list = ExclusionList.defaults
    list.recordsPrivateWindows = false
    list.hosts.append("bank.example.com")
    list.bundleIDs.insert("com.example.Vault")
    return list
}

private func window(
    _ id: UInt32,
    _ title: String,
    of app: ScreenApp,
    onScreen: Bool = true
) -> ScreenWindow {
    ScreenWindow(
        windowID: id,
        processID: app.processID,
        title: title,
        frame: place,
        isOnScreen: onScreen
    )
}

private func listed(_ window: ScreenWindow) -> OnScreenWindow {
    OnScreenWindow(
        windowID: window.windowID,
        processID: window.processID,
        title: window.title,
        frame: window.frame
    )
}

private func planned(
    _ apps: [ScreenApp],
    _ windows: [ScreenWindow],
    policy: UnreadAddressPolicy = .saveEveryWindow
) -> CaptureFilterPlan {
    guard policy == .saveEveryWindow else {
        return CaptureFilterPlan.make(
            apps: apps,
            windows: windows,
            exclusions: exclusions(),
            ownProcessID: 1,
            unreadAddress: policy,
            recordingEvidence: true
        )
    }
    var survey = CaptureSurvey(exclusions: exclusions(), unreadAddress: policy)
    survey.recordingEvidence = true
    survey.ownProcessID = 1
    survey.family = LeftOutFamily(
        processes: LeftOutFamily.Processes(
            isGone: { _ in false },
            ancestors: { _ in [] },
            started: { _ in 1 },
            running: { [] },
            apps: { [] }
        )
    )
    return survey.everyWindowPlan(apps: apps, windows: windows) {
        GeckoBrowser.isListed(bundleID: $0.bundleID)
    }
}

private final class Desk: @unchecked Sendable {
    private let lock = NSLock()
    private var shown: [OnScreenWindow] = []
    private var time = origin

    var windows: [OnScreenWindow] {
        get { lock.withLock { shown } }
        set { lock.withLock { shown = newValue } }
    }

    var now: ContinuousClock.Instant {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
}

private func makeFlow(_ desk: Desk, presence: AppPresence? = nil) -> FrameFlow {
    FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: exclusions(),
        ledger: FrameLedger(now: { desk.now }, write: { _ in }),
        presence: presence,
        listWindows: { desk.windows },
        now: { desk.now }
    )
}

private func picture(at seconds: Double) -> ScreenFrame {
    var frame = squareFrame(x: 10, at: seconds)
    frame.heldAt = at(seconds)
    return frame
}

@Test func noSingleWindowIsLeftOutWhenEveryWindowIsSaved() {
    let windows = [
        window(1, "Recipes - Google Chrome (Incognito)", of: chrome),
        window(2, "Statement", of: chrome),
        window(3, "", of: chrome, onScreen: false),
        window(4, "Private Browsing", of: notes),
    ]
    let plan = planned([notes, chrome], windows)
    let today = planned([notes, chrome], windows, policy: .leaveOut)

    #expect(plan.exceptedWindowIDs.isEmpty)
    #expect(plan.streamProcessIDs == [notes.processID, chrome.processID])
    #expect(plan.titleCheckedProcessIDs.isEmpty)
    #expect(plan.videoDoubts.isEmpty)
    #expect(today.exceptedWindowIDs.isSuperset(of: [1, 2, 3]))
}

@Test func leftOutAppsStayOutOfTheFilterWhenEveryWindowIsSaved() {
    let own = ScreenApp(processID: 1, bundleID: "io.example.recorder")
    let apps = [own, notes, firefox, vault, vaultHelper]
    let plan = planned(
        apps,
        [window(5, "Passwords", of: vault), window(6, "Start", of: firefox)]
    )

    #expect(plan.includedProcessIDs == [notes.processID])
    #expect(plan.streamProcessIDs == [notes.processID])
    #expect(
        plan.leftOutProcessIDs == [
            1, firefox.processID, vault.processID, vaultHelper.processID,
        ]
    )
    #expect(plan.videoDoubts == [.unreadWindow(app: "Firefox")])
}

@Test func everyPictureIsMarkedWhenEveryWindowIsSaved() {
    let desk = Desk()
    let known = window(1, "Docs", of: chrome)
    let plan = planned([notes, chrome], [known])
    let gate = CaptureGate(
        exclusions: exclusions(),
        listWindows: { desk.windows },
        now: { desk.now }
    )
    gate.filterApplied(plan, exclusions: exclusions())

    for title in ["Docs", "Another page", "Recipes (Incognito)", ""] {
        desk.windows = [
            listed(window(1, title, of: chrome)), listed(window(9, title, of: notes)),
        ]
        guard case .allowed(let admitted) = gate.admission(onDisplay: 1, at: display) else {
            Issue.record("A picture with the title \(title) was refused")
            continue
        }
        #expect(admitted.visibility.isLocalOnly)
        #expect(
            gate.ticket(onDisplay: 1, at: display, requestedAt: desk.now)?.visibility.isLocalOnly
                == true
        )
    }
    desk.windows = []
    guard case .allowed(let empty) = gate.admission(onDisplay: 1, at: display) else {
        Issue.record("A picture without windows was refused")
        return
    }
    #expect(empty.visibility.isLocalOnly)
}

private func lossesWhileBrowsersComeAndGo(
    policy: UnreadAddressPolicy,
    checksApps: Bool = false
) async -> (released: Int, received: Int, unmarked: Int, frames: [ScreenFrame]) {
    let desk = Desk()
    let presence = AppPresence(
        exclusions: exclusions(),
        ownProcessID: 1,
        ownBundleID: "com.example.Recall",
        read: { $0(AppPresence.Reading(apps: [])) },
        parents: { _ in [] },
        programs: { [:] },
        now: { desk.now }
    )
    let base = [window(1, "List", of: notes)]
    desk.windows = base.map(listed)
    let flow = makeFlow(desk, presence: checksApps ? presence : nil)
    await flow.started(plan: planned([notes], base, policy: policy), displays: [1])
    var released: [ScreenFrame] = []
    var received = 0
    for second in 0..<60 {
        let time = Double(second)
        desk.now = at(time)
        if second % 10 == 3 { flow.windowAppeared(at: at(time)) }
        received += 1
        _ = flow.arrived(picture(at: time), onDisplayAt: display)
        guard second.isMultiple(of: 2) else { continue }
        let isRunning = (3...7).contains(second % 10)
        let hidden = window(UInt32(100 + second / 10), "", of: secondChrome, onScreen: false)
        let next = planned(
            isRunning ? [notes, secondChrome] : [notes],
            isRunning ? base + [hidden] : base,
            policy: policy
        )
        let result = await flow.surveyed(
            startedAt: at(time + 0.1),
            plan: next,
            displays: [1]
        ) { _ in
            for step in [0.4, 1.4, 2.4] {
                desk.now = at(time + step)
            }
            return true
        }
        released += result.released
    }
    desk.now = at(61)
    let last = planned([notes], base, policy: policy)
    released += await flow.surveyed(startedAt: at(61), plan: last, displays: [1]) { _ in true }
        .released
    let unmarked = released.filter { !$0.visibility.isLocalOnly }.count
    return (released.count, received, unmarked, released)
}

@Test func theCheckForAIAppsCostsNoPictureWhenEveryWindowIsSaved() async {
    let without = await lossesWhileBrowsersComeAndGo(policy: .saveEveryWindow)
    let with = await lossesWhileBrowsersComeAndGo(policy: .saveEveryWindow, checksApps: true)
    #expect(with.released == with.received && with.unmarked == 0)
    #expect(with.frames.map(\.heldAt) == without.frames.map(\.heldAt))
    #expect(with.frames.map(\.visibility) == without.frames.map(\.visibility))
    #expect(with.frames.map(\.apps) == without.frames.map(\.apps))
    #expect(with.frames.allSatisfy { $0.shareApps == nil })
}

@Test func hiddenBrowsersCostNoPictureWhenEveryWindowIsSaved() async {
    let all = await lossesWhileBrowsersComeAndGo(policy: .saveEveryWindow)
    let some = await lossesWhileBrowsersComeAndGo(policy: .leaveOut)

    #expect(all.received == 60)
    #expect(all.released == 60)
    #expect(all.unmarked == 0)
    #expect(some.released < 60)
}

@Test func theGateStaysOpenDuringASlowFilterUpdateWhenEveryWindowIsSaved() async {
    let desk = Desk()
    let base = [window(1, "List", of: notes)]
    desk.windows = base.map(listed)
    let flow = makeFlow(desk)
    await flow.started(plan: planned([notes], base), displays: [1])
    let arrivals = Arrivals()
    let next = planned(
        [notes, chrome],
        base + [window(2, "Recipes (Incognito)", of: chrome)]
    )
    let first = await flow.surveyed(startedAt: at(0.5), plan: next, displays: [1]) { _ in
        for second in 1...8 {
            desk.now = at(Double(second))
            if second == 4 { flow.windowAppeared(at: at(4)) }
            _ = flow.arrived(picture(at: Double(second)), onDisplayAt: display)
            arrivals.add()
        }
        return true
    }
    #expect(first.released.isEmpty)
    desk.now = at(9)
    let second = await flow.surveyed(startedAt: at(9), plan: next, displays: [1]) { _ in true }

    #expect(arrivals.count == 8)
    #expect(second.released.count == 8)
    #expect(second.released.allSatisfy { $0.visibility.isLocalOnly })
}

private final class Arrivals: @unchecked Sendable {
    private let lock = NSLock()
    private var added = 0
    func add() { lock.withLock { added += 1 } }
    var count: Int { lock.withLock { added } }
}

@Test func anAppThatHasToGoStillClosesTheGateWhenEveryWindowIsSaved() async {
    let desk = Desk()
    let flow = makeFlow(desk)
    let renamed = ScreenApp(processID: 11, bundleID: "com.example.Vault", name: "Vault")
    await flow.started(plan: planned([notes, chrome], []), displays: [1])
    let next = planned([renamed, chrome], [])
    #expect(next.tightens(from: planned([notes, chrome], [])))

    _ = flow.arrived(picture(at: 0), onDisplayAt: display)
    let result = await flow.surveyed(startedAt: at(0.5), plan: next, displays: [1]) { _ in
        #expect(flow.gate.admission(onDisplay: 1, at: display) == .filterChanging)
        #expect(flow.fillTicket(onDisplay: 1, at: display) == nil)
        return false
    }
    #expect(result.released.isEmpty)
    #expect(flow.held.count == 0)
}

private func verdict(
    front: ScreenWindow,
    owner: ScreenApp?,
    policy: UnreadAddressPolicy,
    arrived: ScreenWindow? = nil
) -> FrontWindowVerdict {
    FrontWindowJudge.verdict(
        windows: [listed(front)],
        ownProcessID: 1,
        filter: nil,
        exclusions: exclusions(),
        unreadAddress: policy,
        app: { _ in
            owner.map {
                FrontApp(
                    processID: $0.processID,
                    bundleID: $0.bundleID,
                    name: $0.name,
                    isBrowser: $0.isBrowser
                )
            }
        },
        read: { _, window in FrontWindowRead(title: window.title, page: nil) },
        arrived: arrived.map { FrontWindowStamp(listed($0), ordinary: []) }
    )
}

@Test func theFrontWindowOnlyBlocksLeftOutAppsWhenEveryWindowIsSaved() {
    let secret = window(1, "Recipes (Incognito)", of: chrome)
    let open = window(5, "Passwords", of: vault)
    let before = window(2, "List", of: notes)

    #expect(verdict(front: secret, owner: chrome, policy: .saveEveryWindow) == .eligible)
    #expect(
        verdict(front: secret, owner: chrome, policy: .saveEveryWindow, arrived: before)
            == .eligible
    )
    #expect(verdict(front: secret, owner: chrome, policy: .leaveOut).visibility == nil)
    #expect(verdict(front: open, owner: vault, policy: .saveEveryWindow).visibility == nil)
    #expect(verdict(front: open, owner: nil, policy: .saveEveryWindow) == .eligible)
    #expect(verdict(front: open, owner: nil, policy: .leaveOut).visibility == nil)
}

private struct Eligible: FrontWindowCheck {
    func block(for frame: ScreenFrame) -> FrontWindowBlock? { nil }
}

@Test func theLastCheckMarksAPictureThatArrivedWithoutAMark() {
    let plain = picture(at: 0)
    var own = picture(at: 1)
    own.ownWindow = UUID()

    func mark(_ frame: ScreenFrame, _ policy: UnreadAddressPolicy) -> CheckedFrame {
        Eligible().checked(frame, unreadAddress: policy, capturedWhileAway: false)
    }
    #expect(mark(plain, .saveEveryWindow).frame.visibility.isLocalOnly)
    #expect(mark(plain, .saveEveryWindow).blockedBy == nil)
    #expect(mark(own, .saveEveryWindow).frame.visibility == .eligible)
    #expect(mark(plain, .leaveOut).frame.visibility == .eligible)
}

private func recording(_ trial: VisualTrial) -> RecordingState {
    var state = RecordingState()
    state.visualTrial = trial
    return state
}

@Test(arguments: [false, true])
func everyPictureIsStoredOnlyOnThisMacWhenEveryWindowIsSaved(steady: Bool) async throws {
    var trial = everyWindow
    trial.steadySampling = steady
    let shown = window(1, "Recipes (Incognito)", of: chrome)
    let source = FlowFrameSource(plan: planned([chrome], [shown]), windows: [listed(shown)])
    let rig = try JoinRig(source: source)
    await rig.recorder.apply(recording(trial))
    try await rig.recorder.start()
    #expect(await source.settings?.trial.unreadAddress == .saveEveryWindow)
    for second in 0..<3 {
        await source.show(x: second * 90, at: Double(second))
    }
    await source.survey(startedAt: 5)
    try await waitUntil { await rig.recorder.frameCounts().kept == 3 }
    #expect(rig.recent.keptCount == 0)
    await rig.recorder.stop()

    #expect(await rig.recorder.frameCounts().localOnlySegmentsSaved == 1)
    #expect(await rig.recorder.frameCounts().segmentsSaved == 0)
    #expect(try rig.savedFrames().isEmpty)
    #expect(try rig.localOnlyTimes() == [moment(0), moment(1), moment(2)])
    let local = try rig.reader.localOnlyFrames(from: .distantPast, to: .distantFuture)
    #expect(local.count == 3)
    #expect(local.allSatisfy { $0.restriction == .localOnly(.addressUnknown) })
}

extension FrameRecorder {
    fileprivate func isEvidenced(on displayID: UInt32) -> Bool? {
        openSegments[displayID].map { $0.session != nil }
    }
}

@Test(arguments: [false, true])
func picturesOfRecallsOwnWindowsGainNoEvidenceFromSavingEveryWindow(steady: Bool) async throws {
    var trial = everyWindow
    trial.steadySampling = steady
    let source = FakeFrameSource()
    let rig = try JoinRig(source: source)
    await rig.recorder.apply(recording(trial))
    try await rig.recorder.start()
    await source.send(picture(at: 0))
    try await waitUntil { await rig.recorder.frameCounts().kept == 1 }
    #expect(await rig.recorder.isEvidenced(on: 1) == true)

    var own = squareFrame(x: 180, at: 2)
    own.ownWindow = UUID()
    await source.send(own)
    try await waitUntil { await rig.recorder.frameCounts().kept == 2 }
    #expect(await rig.recorder.isEvidenced(on: 1) == steady)
    await rig.recorder.stop()

    #expect(try rig.localOnlyTimes() == [moment(0)])
}

@Test func onlyTheDisplayWithTheFrontWindowNamesIt() async {
    let right = CGRect(x: 1_000, y: 0, width: 1_000, height: 700)
    let desk = Desk()
    let flow = makeFlow(desk)
    let base = window(1, "List", of: notes)
    await flow.started(plan: planned([notes], [base]), displays: [1, 2])

    func names(_ front: CGRect?) async -> [UInt32: Set<UInt32>] {
        desk.windows =
            front.map {
                [
                    OnScreenWindow(
                        windowID: 1,
                        processID: notes.processID,
                        title: "List",
                        frame: $0
                    )
                ]
            } ?? []
        for _ in 0..<2 {
            for (displayID, place) in [(UInt32(1), display), (2, right)] {
                var frame = squareFrame(x: 10, at: 0, displayID: displayID)
                frame.heldAt = desk.now
                _ = flow.arrived(frame, onDisplayAt: place)
            }
        }
        let started = desk.now
        let result = await flow.surveyed(
            startedAt: started,
            plan: planned([notes], [base]),
            displays: [1, 2]
        ) { _ in true }
        desk.now = started + .seconds(1)
        var found: [UInt32: Set<UInt32>] = [:]
        for frame in result.released {
            guard case .localOnly(let windows) = frame.visibility else { continue }
            found[frame.displayID] = windows
        }
        return found
    }

    #expect(await names(CGRect(x: 1_100, y: 50, width: 500, height: 400)) == [1: [0], 2: [0, 1]])
    #expect(await names(CGRect(x: 100, y: 50, width: 500, height: 400)) == [1: [0, 1], 2: [0]])
    #expect(await names(nil) == [1: [0], 2: [0]])
}

@Test func turningItOffAppliesTodaysRulesToTheNextPicture() async throws {
    let shown = window(1, "Recipes (Incognito)", of: chrome)
    let source = FlowFrameSource(plan: planned([chrome], [shown]), windows: [listed(shown)])
    let rig = try JoinRig(source: source)
    await rig.recorder.apply(recording(everyWindow))
    try await rig.recorder.start()
    await source.show(x: 0, at: 0)
    await source.survey(startedAt: 1)
    try await waitUntil { await rig.recorder.frameCounts().kept == 1 }

    await rig.recorder.apply(recording(.off))
    #expect(await source.startCount == 2)
    #expect(await source.settings?.trial.unreadAddress == .leaveOut)
    await source.show(x: 180, at: 3)
    await source.survey(startedAt: 5)
    try await waitUntil { await rig.recorder.frameCounts().seen == 2 }
    await rig.recorder.stop()

    #expect(await rig.recorder.frameCounts().kept == 1)
    #expect(try rig.savedFrames().isEmpty)
    #expect(try rig.localOnlyTimes() == [moment(0)])
}
