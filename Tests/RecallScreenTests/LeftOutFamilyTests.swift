import CoreGraphics
import CoreVideo
import Foundation
import RecallCore
import Testing

@testable import RecallScreen

private let display = CGRect(x: 0, y: 0, width: 1_000, height: 700)
private let origin = ContinuousClock.now

private func at(_ seconds: Double) -> ContinuousClock.Instant {
    origin + .milliseconds(Int((seconds * 1_000).rounded()))
}

private final class Machine: @unchecked Sendable {
    private let lock = NSLock()
    private var parents: [Int32: Int32] = [:]
    private var starts: [Int32: UInt64] = [:]
    private let background: [ScreenApp]

    init(background: [ScreenApp] = []) {
        self.background = background
    }

    func start(_ processID: Int32, from parent: Int32 = 1, at time: UInt64 = 1) {
        lock.withLock {
            parents[processID] = parent
            starts[processID] = time
        }
    }

    func quit(_ processID: Int32) {
        lock.withLock {
            parents[processID] = nil
            starts[processID] = nil
            for (child, parent) in parents where parent == processID { parents[child] = 1 }
        }
    }

    func hideStart(_ processID: Int32) { lock.withLock { starts[processID] = nil } }

    func isRunning(_ processID: Int32) -> Bool { lock.withLock { parents[processID] != nil } }

    var family: LeftOutFamily {
        LeftOutFamily(
            processes: LeftOutFamily.Processes(
                isGone: { [self] processID in lock.withLock { parents[processID] == nil } },
                ancestors: { [self] processID in
                    lock.withLock {
                        var chain: [Int32] = []
                        var current = processID
                        while let parent = parents[current], parent > 1 {
                            chain.append(parent)
                            current = parent
                        }
                        return chain
                    }
                },
                started: { [self] processID in lock.withLock { starts[processID] } },
                running: { [self] in lock.withLock { Array(parents.keys) } },
                apps: { [self] in
                    lock.withLock { background.filter { parents[$0.processID] != nil } }
                }
            )
        )
    }
}

private func app(_ processID: Int32, _ bundleID: String, kind: AppKind = .other) -> ScreenApp {
    ScreenApp(processID: processID, bundleID: bundleID, name: bundleID, kind: kind)
}

private func survey(_ family: LeftOutFamily) -> CaptureSurvey {
    var list = ExclusionList.defaults
    list.recordsPrivateWindows = false
    list.bundleIDs.formUnion(["com.example.Vault", "com.example.Shell"])
    var survey = CaptureSurvey(exclusions: list, unreadAddress: .saveEveryWindow)
    survey.recordingEvidence = true
    survey.ownProcessID = 9
    survey.family = family
    return survey
}

private func included(
    _ apps: [ScreenApp],
    in survey: CaptureSurvey,
    isGecko: @escaping (ScreenApp) -> Bool? = { _ in false }
) -> Set<Int32> {
    survey.everyWindowPlan(apps: apps, windows: [], isGecko: isGecko).includedProcessIDs
}

private let notes = app(11, "com.example.Notes")
private let vault = app(16, "com.example.Vault")
private let helper = app(17, "com.example.Helper")
private let shell = app(20, "com.example.Shell")

@Test func aHelperStaysOutAfterItsLeftOutAppQuits() {
    let machine = Machine()
    machine.start(11)
    machine.start(16)
    machine.start(17, from: 16)
    let survey = survey(machine.family)

    #expect(included([notes, vault, helper], in: survey) == [11])
    machine.quit(16)
    #expect(included([notes, helper], in: survey) == [11])
    machine.quit(17)
    machine.start(17, at: 2)
    #expect(included([notes, app(17, "com.example.Other")], in: survey) == [11, 17])
}

private func surveyForPictures(
    _ family: LeftOutFamily,
    stamp: @escaping AppPresence.Stamp = { _ in nil }
) -> CaptureSurvey {
    var survey = survey(family)
    survey.stamp = stamp
    survey.isAlive = { _ in true }
    return survey
}

private func isKeptFromAIApps(_ process: Int32, after survey: CaptureSurvey) throws -> Bool {
    let presence = AppPresence(
        exclusions: survey.exclusions,
        ownProcessID: survey.ownProcessID,
        ownBundleID: "com.example.Recall",
        read: { $0(AppPresence.Reading(apps: [])) },
        parents: { _ in [] },
        programs: { [:] },
        leftOutPrograms: survey.leftOutPrograms,
        now: { origin }
    )
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
    var frame = ScreenFrame(
        pixelBuffer: try #require(buffer),
        capturedAt: Date(timeIntervalSince1970: 1_000),
        displayID: 1
    )
    frame.apps = VisibleApps(bundleIDs: ["com.example.Notes"], browserWindows: 0)
    frame.shareApps = frame.apps
    frame.seenProcessIDs = [process]
    return presence.judged(frame).refusal == .excludedApp
}

@Test func aCheckKeepsWhatTheModeLeftOutFromAIApps() throws {
    let machine = Machine()
    for process in [notes, vault] { machine.start(process.processID) }
    machine.start(helper.processID, from: vault.processID)
    let survey = surveyForPictures(machine.family)

    _ = included([notes, vault, helper], in: survey)
    #expect(try isKeptFromAIApps(helper.processID, after: survey))
    machine.quit(vault.processID)
    _ = included([notes, helper], in: survey)
    #expect(try isKeptFromAIApps(helper.processID, after: survey))
    #expect(try !isKeptFromAIApps(notes.processID, after: survey))
}

@Test func aLeftOutProgramThatEndedIsForgottenAfterAMinuteInTheMode() throws {
    let machine = Machine()
    for process in [notes, vault] { machine.start(process.processID) }
    let clock = Clock()
    var survey = surveyForPictures(machine.family)
    survey.isAlive = { machine.isRunning($0) }
    survey.now = { clock.now }
    _ = included([notes, vault], in: survey)
    clock.now = at(600)
    _ = included([notes, vault], in: survey)
    #expect(try isKeptFromAIApps(vault.processID, after: survey))

    machine.quit(vault.processID)
    _ = included([notes], in: survey)
    clock.now = at(659)
    _ = included([notes], in: survey)
    #expect(try isKeptFromAIApps(vault.processID, after: survey))
    clock.now = at(660)
    _ = included([notes], in: survey)
    #expect(try !isKeptFromAIApps(vault.processID, after: survey))
}

@Test func aQuickLookKeepsWhatTheModeLeftOutFromAIApps() throws {
    let machine = Machine()
    for process in [notes, shell] { machine.start(process.processID) }
    let survey = surveyForPictures(machine.family)
    _ = included([notes, shell], in: survey)

    machine.start(21, from: shell.processID)
    #expect(try !isKeptFromAIApps(21, after: survey))
    survey.rememberStartedPrograms()
    #expect(try isKeptFromAIApps(21, after: survey))
    #expect(try !isKeptFromAIApps(notes.processID, after: survey))
}

@Test(arguments: [true, false])
func anExcludedBrowserBuiltOnFirefoxKeepsItsName(isExcluded: Bool) throws {
    let machine = Machine()
    for process: Int32 in [11, 30] { machine.start(process) }
    machine.start(31, from: 30)
    let family = machine.family
    var survey = surveyForPictures(family)
    survey.exclusions.bundleIDs = isExcluded ? ["com.example.Lizard"] : []
    family.follow(survey.exclusions.effectiveBundleIDs)
    let lizard = app(30, "com.example.Lizard")
    let child = app(31, "com.example.Child")
    #expect(included([notes, lizard, child], in: survey) { $0.processID == 30 } == [11])
    machine.quit(30)
    #expect(try isKeptFromAIApps(31, after: survey) == isExcluded)

    survey.exclusions.bundleIDs = []
    family.follow(survey.exclusions.effectiveBundleIDs)
    #expect(included([notes, child], in: survey) == [11])
    #expect(try !isKeptFromAIApps(31, after: survey))
}

@Test(arguments: [true, false])
func anExcludedBrowserThatEndedBeforeACheckKeepsItsName(isExcluded: Bool) throws {
    let machine = Machine()
    for process: Int32 in [11, 31] { machine.start(process) }
    var survey = surveyForPictures(machine.family)
    survey.exclusions.bundleIDs = isExcluded ? ["com.example.Lizard"] : []
    survey.programID = { _ in .none }
    survey.folderID = { .known($0 == "/lizard" ? "com.example.Lizard" : "com.example.Child") }
    survey.engineAnswer = { path, _ in path == "/lizard" }
    let steps = [
        ProgramTrace.Step(processID: 31, started: 1, path: "/child"),
        ProgramTrace.Step(processID: 30, started: 1, path: "/lizard"),
    ]
    survey.names.follow(ProgramTrace(steps: steps), of: 31)

    #expect(included([notes, app(31, "com.example.Child")], in: survey) == [11])
    #expect(try isKeptFromAIApps(31, after: survey) == isExcluded)
}

@Test func aProgramWithAUsedNumberGetsNoReasonFromTheOneBefore() {
    let machine = Machine()
    machine.start(17)
    let family = machine.family
    _ = family.all(among: [], from: [17: ["com.example.vault"]])
    machine.quit(17)
    machine.start(17, at: 2)
    let step = ProgramTrace.Step(processID: 17, started: 2, path: nil)

    _ = family.learn(
        [ProgramTrace(steps: [step])],
        because: { _ in ["com.example.shell"] },
        following: []
    )
    #expect(family.reasons[17]?.started == 2)
    #expect(family.reasons[17]?.bundleIDs == ["com.example.shell"])
}

@Test(arguments: [(UInt64(1), nil), (nil, UInt64(1))] as [(UInt64?, UInt64?)])
func aMissingStartTimeForgetsNoReason(first: UInt64?, second: UInt64?) {
    let machine = Machine()
    machine.start(17)
    if first == nil { machine.hideStart(17) }
    let family = machine.family
    _ = family.all(among: [], from: [17: ["com.example.vault"]])
    machine.start(17)
    if second == nil { machine.hideStart(17) }
    let step = ProgramTrace.Step(processID: 17, started: second, path: nil)
    _ = family.learn(
        [ProgramTrace(steps: [step])],
        because: { _ in ["com.example.shell"] },
        following: []
    )
    machine.start(17)

    #expect(family.all(among: [], from: [:]) == [17])
    #expect(family.reasons[17]?.bundleIDs == ["com.example.shell", "com.example.vault"])
}

@Test(arguments: [(UInt64(1), true), (2, false)])
func aProcessNumberUsedAgainIsNotTakenForTheLeftOutProgram(
    started: UInt64,
    isKept: Bool
) throws {
    let machine = Machine()
    for process in [notes, vault] { machine.start(process.processID) }
    machine.start(helper.processID, from: vault.processID)
    let survey = surveyForPictures(machine.family) {
        ProgramStamp(processID: $0, seconds: 0, microseconds: started, name: "helper")
    }

    _ = included([notes, vault, helper], in: survey)
    #expect(try isKeptFromAIApps(helper.processID, after: survey) == isKept)
}

@Test func aProgramStartedThroughHiddenProcessesStaysOut() {
    let machine = Machine()
    machine.start(11)
    machine.start(20)
    machine.start(21, from: 20)
    machine.start(22, from: 21)
    machine.start(23, from: 22)
    let survey = survey(machine.family)
    let tool = app(23, "com.example.Tool")

    #expect(included([notes, shell, tool], in: survey) == [11])
    machine.quit(20)
    machine.start(24, from: 22, at: 3)
    #expect(included([notes, tool, app(24, "com.example.Later")], in: survey) == [11])
}

@Test func aHiddenProcessIsRememberedBeforeItStartsAProgramWithAWindow() {
    let machine = Machine()
    machine.start(11)
    machine.start(20)
    machine.start(21, from: 20)
    machine.start(22, from: 21)
    let survey = survey(machine.family)
    #expect(included([notes, shell], in: survey) == [11])

    machine.quit(20)
    machine.quit(21)
    machine.start(23, from: 22)
    #expect(included([notes, app(23, "com.example.Tool")], in: survey) == [11])
}

private func survey(_ family: LeftOutFamily, listing apps: Set<String>) -> CaptureSurvey {
    var survey = survey(family)
    survey.exclusions.bundleIDs = apps
    return survey
}

@Test func aChangedListForgetsOnlyWhatBelongsToTheAppThatWasTakenOff() {
    let machine = Machine()
    machine.start(11)
    machine.start(16)
    machine.start(17, from: 16)
    let family = machine.family
    func shown(_ apps: [ScreenApp], listing list: Set<String>) -> Set<Int32> {
        let survey = survey(family, listing: list)
        family.follow(survey.exclusions.effectiveBundleIDs)
        return included(apps, in: survey)
    }
    let (kept, other) = ("com.example.Vault", "com.example.Other")
    #expect(shown([notes, vault, helper], listing: [kept]) == [11])
    machine.quit(16)

    #expect(shown([notes, helper], listing: [kept, other]) == [11])
    #expect(shown([notes, helper], listing: [kept]) == [11])
    #expect(shown([notes, helper], listing: [other]) == [11, 17])
}

@Test func aLookWithTheOldListRemembersNothing() {
    let machine = Machine()
    machine.start(11)
    machine.start(16)
    let family = machine.family
    let old = survey(family, listing: ["com.example.Vault"])
    let new = survey(family, listing: [])
    family.follow(old.exclusions.effectiveBundleIDs)
    #expect(included([notes, vault], in: old) == [11])

    family.follow(new.exclusions.effectiveBundleIDs)
    #expect(included([notes, vault], in: old) == [11])
    #expect(included([notes, vault], in: new) == [11, 16])
}

@Test func aLeftOutAppMacOSDoesNotListStillCountsForWhatItStarted() {
    let machine = Machine(background: [vault, notes])
    machine.start(11)
    machine.start(16)
    machine.start(17, from: 16)
    let survey = survey(machine.family)
    #expect(included([notes, helper], in: survey) == [11])
    machine.quit(16)
    #expect(included([notes, helper], in: survey) == [11])
}

@Test func anAppRecallCouldNotReadAtFirstComesBack() {
    let machine = Machine()
    machine.start(11)
    machine.start(30)
    machine.start(31, from: 30)
    let survey = survey(machine.family)
    let slow = app(30, "com.example.Slow")
    let child = app(31, "com.example.Child")
    let all = [notes, slow, child]

    #expect(included(all, in: survey) { $0.processID == 30 ? nil : false } == [11])
    #expect(included(all, in: survey) == [11, 30, 31])
}

@Test func realProcessesHaveTheRightParents() throws {
    let processes = LeftOutFamily.Processes()
    let own = ProcessInfo.processInfo.processIdentifier
    #expect(processes.running().contains(own))
    let process = Process()
    process.executableURL = URL(filePath: "/bin/cat")
    process.standardInput = Pipe()
    process.standardOutput = Pipe()
    try process.run()
    defer {
        process.terminate()
        process.waitUntilExit()
    }
    let child = process.processIdentifier
    #expect(processes.running().contains(child))
    #expect(processes.ancestors(child).first == own)
    #expect(LeftOutFamily().all(among: [], from: [own: ["test"]]).contains(child))
}

@Test func aProcessThatEndedCountsAsGoneBeforeItsStarterCollectsIt() throws {
    let processes = LeftOutFamily.Processes()
    var child: pid_t = 0
    let name = try #require(strdup("/usr/bin/true"))
    defer { free(name) }
    var arguments: [UnsafeMutablePointer<CChar>?] = [name, nil]
    try #require(posix_spawn(&child, "/usr/bin/true", nil, nil, &arguments, nil) == 0)
    defer {
        var status: Int32 = 0
        waitpid(child, &status, 0)
    }
    var info = siginfo_t()
    try #require(waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) == 0)
    #expect(kill(child, 0) == 0)
    #expect(processes.isGone(child))
    #expect(!processes.isGone(ProcessInfo.processInfo.processIdentifier))
    #expect(!processes.isGone(1))
}

@Test func theFrontCheckAndTheSurveyAgreeOnAMailAppBuiltOnFirefox() {
    let mail = app(30, "org.mozilla.thunderbird")
    let browser = app(30, "com.example.Lizard", kind: .browser)
    #expect(CaptureSurvey.isGecko(app(30, "org.mozilla.firefox")) == true)
    #expect(CaptureSurvey.isGecko(mail, engine: true) == false)
    #expect(CaptureSurvey.isGecko(browser, engine: true) == true)
    #expect(CaptureSurvey.isGecko(browser, engine: nil) == nil)
    let late = app(30, "com.example.Lizard")
    #expect(CaptureSurvey.isGecko(late, engine: true) == true)
    #expect(CaptureSurvey.isGecko(late, engine: false) == false)
    let named = BrowserDetection(neverBrowserBundleIDs: ["com.example.lizard"])
    #expect(CaptureSurvey.isGecko(late, engine: true, detection: named) == false)

    for (app, blocks) in [(mail, false), (browser, true), (late, true)] {
        let front = AccessibilityFrontWindowCheck.front(
            app,
            name: nil,
            isGecko: CaptureSurvey.isGecko(app, engine: true)
        )
        #expect(front.mayBeGecko == blocks)
    }
}

@Test func anAppThatHasQuitIsNeitherShownNorLeftOut() {
    let machine = Machine()
    machine.start(11)
    let survey = survey(machine.family)
    let gone = app(12, "com.google.Chrome", kind: .browser)
    let plan = survey.everyWindowPlan(apps: [notes, gone], windows: []) { _ in true }

    #expect(!plan.leftOutProcessIDs.contains(12))
    #expect(!plan.includedProcessIDs.contains(12))
    #expect(
        CaptureSurvey(exclusions: .defaults).everyWindowPlan(
            apps: [app(.max - 7, "com.google.Chrome", kind: .browser)],
            windows: []
        )
        .leftOutProcessIDs.isEmpty
    )
}

@Test(arguments: [
    "com.apple.SecurityAgent", "com.apple.SecurityAgentHelper.arm64",
    "com.apple.LocalAuthentication.UIAgent", "com.apple.LocalAuthenticationRemoteService",
    "com.apple.appkit.xpc.openAndSavePanelService", "com.apple.AutoFillPanelService",
    "com.apple.NetAuthAgent", "com.apple.authorizationhost", "com.apple.wifi.WiFiAgent",
    "com.apple.frameworks.diskimages.diuiagent", "com.apple.UserNotificationCenter",
    "com.apple.AuthKitUI.AKAuthorizationRemoteViewService",
])
func passwordAndFileDialogsStayOut(bundleID: String) {
    let machine = Machine()
    machine.start(11)
    machine.start(40)
    let survey = survey(machine.family)

    #expect(included([notes, app(40, bundleID)], in: survey) == [11])
    #expect(!LeftOutFamily.isSystemDialog(bundleID: "com.apple.finder"))
    #expect(!LeftOutFamily.isSystemDialog(bundleID: "x" + bundleID))
    #expect(!LeftOutFamily.isSystemDialog(bundleID: "com.apple.SecurityAgentx"))
}

@Test func anAppThatMayBeBuiltOnFirefoxStaysOutEvenIfItIsNotSeenAsABrowser() {
    let machine = Machine()
    machine.start(11)
    machine.start(30)
    let survey = survey(machine.family)
    let lizard = app(30, "com.example.Lizard")

    #expect(included([notes, lizard], in: survey) { $0.processID == 30 } == [11])
    #expect(!CaptureSurvey.mayBeGecko(app(ProcessInfo.processInfo.processIdentifier, "a.test")))
    #expect(CaptureSurvey.mayBeGecko(app(30, "org.mozilla.firefox")))
}

private func makeFlow(_ time: @escaping @Sendable () -> ContinuousClock.Instant) -> FrameFlow {
    FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(now: time, write: { _ in }),
        listWindows: { [] },
        now: time,
        longestHold: HeldFrames.longestHoldForEveryWindow
    )
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = origin

    var now: ContinuousClock.Instant {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
}

private func picture(at seconds: Double) -> ScreenFrame {
    var frame = squareFrame(x: 10, at: seconds)
    frame.heldAt = at(seconds)
    return frame
}

@Test func aLeftOutAppWithAProcessNumberFromTheOldFilterClosesTheGate() async {
    let machine = Machine()
    machine.start(11)
    machine.start(12)
    let survey = survey(machine.family)
    let clock = Clock()
    let flow = makeFlow { clock.now }
    let other = app(12, "com.example.Other")
    let first = survey.everyWindowPlan(apps: [notes, other], windows: []) { _ in false }
    await flow.started(plan: first, displays: [1])

    machine.quit(12)
    let without = survey.everyWindowPlan(apps: [notes], windows: []) { _ in false }
    let applied = Applied()
    _ = await flow.surveyed(startedAt: at(1), plan: without, displays: [1]) { _ in
        applied.add()
        return true
    }
    #expect(applied.count == 0)

    machine.start(12, at: 2)
    let reused = survey.everyWindowPlan(
        apps: [notes, app(12, "com.example.Vault")],
        windows: []
    ) { _ in false }
    clock.now = at(2)
    _ = flow.arrived(picture(at: 2), onDisplayAt: display)
    let result = await flow.surveyed(startedAt: at(3), plan: reused, displays: [1]) { _ in
        applied.add()
        #expect(flow.gate.admission(onDisplay: 1, at: display) == .filterChanging)
        return true
    }
    #expect(applied.count == 1)
    #expect(result.released.isEmpty)
    #expect(flow.held.count == 0)
}

private final class Applied: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    private var frames: [Date] = []

    func add() { lock.withLock { made += 1 } }
    func add(_ more: [ScreenFrame]) { lock.withLock { frames += more.map(\.capturedAt) } }
    var count: Int { lock.withLock { made } }
    var times: [Date] { lock.withLock { frames } }
}

@Test func filterUpdatesOfNineteenSecondsOneAfterAnotherCostNoPicture() async {
    let machine = Machine()
    machine.start(11)
    let survey = survey(machine.family)
    let clock = Clock()
    let flow = makeFlow { clock.now }
    let base = survey.everyWindowPlan(apps: [notes], windows: []) { _ in false }
    await flow.started(plan: base, displays: [1])
    let released = Applied()
    var second = 0

    for round in 0..<4 {
        let processID = Int32(100 + round)
        machine.start(processID)
        let next = survey.everyWindowPlan(
            apps: [notes, app(processID, "com.example.Browser")],
            windows: []
        ) { _ in false }
        let from = second
        let result = await flow.surveyed(
            startedAt: at(Double(from) - 0.5),
            plan: next,
            displays: [1],
            early: { released.add($0) }
        ) { _ in
            for step in 0..<19 {
                clock.now = at(Double(from + step))
                _ = flow.arrived(picture(at: Double(from + step)), onDisplayAt: display)
            }
            return true
        }
        released.add(result.released)
        second += 19
        machine.quit(processID)
    }
    clock.now = at(Double(second))
    let last = await flow.surveyed(startedAt: clock.now, plan: base, displays: [1]) { _ in true }
    released.add(last.released)

    #expect(second == 76)
    #expect(released.times == (0..<76).map { moment(Double($0)) })
}

@Test func picturesAreNotReleasedEarlyWhileAnAppHasToGoOrAnUpdateFailed() async {
    let machine = Machine()
    machine.start(11)
    machine.start(12)
    let survey = survey(machine.family)
    let clock = Clock()
    let flow = makeFlow { clock.now }
    let both = survey.everyWindowPlan(
        apps: [notes, app(12, "com.example.Other")],
        windows: []
    ) { _ in false }
    await flow.started(plan: both, displays: [1])
    _ = flow.arrived(picture(at: 0), onDisplayAt: display)
    let released = Applied()
    clock.now = at(1)
    let leaves = survey.everyWindowPlan(
        apps: [notes, app(12, "com.example.Vault")],
        windows: []
    ) { _ in false }
    for time in [1.0, 2] {
        let result = await flow.surveyed(
            startedAt: at(time),
            plan: leaves,
            displays: [1],
            early: { released.add($0) }
        ) { _ in false }
        #expect(result.released.isEmpty)
    }
    #expect(released.times.isEmpty)
}

@Test func todaysRulesNeverReleaseBeforeTheUpdate() async {
    let clock = Clock()
    let flow = makeFlow { clock.now }
    await flow.started(
        plan: CaptureFilterPlan(includedProcessIDs: [11], exceptedWindowIDs: []),
        displays: [1]
    )
    _ = flow.arrived(picture(at: 0), onDisplayAt: display)
    clock.now = at(1)
    let released = Applied()
    let result = await flow.surveyed(
        startedAt: at(1),
        plan: CaptureFilterPlan(includedProcessIDs: [11, 12], exceptedWindowIDs: []),
        displays: [1],
        early: { released.add($0) }
    ) { _ in true }

    #expect(released.times.isEmpty)
    #expect(result.released.count == 1)
}

@Test func theFrontWindowOfABrowserBuiltOnFirefoxStillBlocks() {
    func verdict(mayBeGecko: Bool) -> FrontWindowVerdict {
        FrontWindowJudge.verdict(
            windows: [
                OnScreenWindow(windowID: 7, processID: 30, title: "Garden", frame: display)
            ],
            ownProcessID: 1,
            filter: nil,
            exclusions: .defaults,
            unreadAddress: .saveEveryWindow,
            app: { _ in
                FrontApp(
                    processID: 30,
                    bundleID: "com.example.Lizard",
                    name: "Lizard",
                    isBrowser: true,
                    mayBeGecko: mayBeGecko
                )
            },
            read: { _, _ in nil }
        )
    }
    #expect(verdict(mayBeGecko: true).visibility == nil)
    #expect(verdict(mayBeGecko: false) == .eligible)
}
