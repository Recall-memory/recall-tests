import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import SwiftUI
import Testing

@testable import RecallApp

private func report(
    _ accessibility: PermissionState,
    _ screenRecording: PermissionState,
    _ microphone: PermissionState
) -> PermissionReport {
    PermissionReport(
        accessibility: accessibility,
        screenRecording: screenRecording,
        microphone: microphone
    )
}

@MainActor
@Test func thereIsOneStepPerPermissionInOrder() {
    let steps = OnboardingStep.steps(for: report(.granted, .denied, .notAsked))
    #expect(steps.map(\.permission) == [.accessibility, .screenRecording, .microphone])
    #expect(steps.map(\.isDone) == [true, false, false])
    #expect(steps.map(\.buttonTitle) == ["Granted", "Allow…", "Allow…"])
}

@Test func theListsAreExplainedWithoutDraggingAndOnlyScreenRecordingMayReopen() {
    let steps = OnboardingStep.steps(
        for: report(.denied, .denied, .denied),
        way: { _ in .list }
    )
    #expect(steps.map { $0.note?.contains("click +") == true } == [true, true, false])
    #expect(steps.map { $0.note?.contains("Quit & Reopen") == true } == [false, true, false])
    #expect(steps.allSatisfy { !$0.why.isEmpty })
}

@Test func theWindowOpensOnFirstLaunchEvenWithEverythingGranted() {
    #expect(OnboardingRecord.shouldShow(record: nil, report: report(.granted, .granted, .granted)))
}

@Test func theWindowStaysAwayForSkippedPermissions() {
    let record = OnboardingRecord(skipped: [.microphone])
    #expect(
        !OnboardingRecord.shouldShow(record: record, report: report(.granted, .granted, .notAsked))
    )
    #expect(
        !OnboardingRecord.shouldShow(record: record, report: report(.granted, .granted, .granted))
    )
}

@Test func theWindowComesBackWhenAPermissionGoesMissing() {
    let record = OnboardingRecord(skipped: [.microphone])
    #expect(
        OnboardingRecord.shouldShow(record: record, report: report(.denied, .granted, .notAsked))
    )
}

@Test(arguments: [PermissionState.denied, .granted], [PermissionState.denied, .granted])
func missingAccessibilityOpensTheWindowUnlessItWasSkipped(
    screenRecording: PermissionState,
    microphone: PermissionState
) {
    let current = report(.denied, screenRecording, microphone)
    let others: [Permission] = [.screenRecording, .microphone]
    #expect(OnboardingRecord.shouldShow(record: nil, report: current))
    #expect(OnboardingRecord.shouldShow(record: OnboardingRecord(skipped: others), report: current))
    let skipped = OnboardingRecord(skipped: others + [.accessibility])
    #expect(!OnboardingRecord.shouldShow(record: skipped, report: current))
}

@Test func theRecordRoundTripsAndIsPrivate() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-onboarding-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }

    #expect(OnboardingRecord.load(from: folder) == nil)
    try OnboardingRecord(skipped: [.screenRecording]).save(in: folder)

    #expect(OnboardingRecord.load(from: folder) == OnboardingRecord(skipped: [.screenRecording]))
    let path = OnboardingRecord.url(in: folder).path
    let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]
    #expect((mode as? NSNumber)?.intValue == 0o600)
}

@MainActor
@Test func allowingAccessShowsTheDragHelperAndOnlyTheMicrophoneIsAsked() async {
    var opened: [URL] = []
    var asked: [Permission] = []
    var guided: [Permission] = []
    var ended = 0
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.denied, .denied, .notAsked) },
        ask: { asked.append($0) },
        openSettings: { opened.append($0) },
        guide: { guided.append($0) },
        endGuide: { ended += 1 }
    )

    await model.allow(.accessibility)
    await model.allow(.screenRecording)
    #expect(guided == [.accessibility, .screenRecording])
    #expect(asked.isEmpty)
    #expect(opened.isEmpty)

    #expect(ended == 0)
    await model.allow(.microphone)
    #expect(ended == 1)
    #expect(asked == [.microphone])
    #expect(guided.count == 2)
    #expect(model.missing == [.accessibility, .screenRecording, .microphone])
}

@MainActor
@Test func theStepsTurnGreenOnRefresh() {
    var current = report(.denied, .denied, .notAsked)
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { current },
        ask: { _ in },
        openSettings: { _ in }
    )
    #expect(model.missing.count == 3)

    current = report(.granted, .denied, .granted)
    model.refresh()
    #expect(model.missing == [.screenRecording])
}

@MainActor
@Test func theWelcomeWindowSaysWhenTheMenuBarIconIsNotShowing() {
    var shown: Bool? = false
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { Permissions.current() },
        ask: { _ in },
        openSettings: { _ in },
        menuBarItemShown: { shown }
    )

    #expect(model.menuBarIconHidden)
    shown = true
    model.refresh()
    #expect(!model.menuBarIconHidden)
    shown = nil
    model.refresh()
    #expect(!model.menuBarIconHidden)
    #expect(MenuBarHint.welcomeLine.contains("behind « in the menu bar"))
}

@MainActor
@Test func verificationNoMicSkipsRequestsSettingsAndOnboarding() async {
    let permissions = Permission.requestable(omittingMicrophone: true)
    #expect(permissions == [.accessibility, .screenRecording])
    #expect(Permission.requestable(omittingMicrophone: false) == Permission.allCases)
    var asked: [Permission] = []
    var opened: [URL] = []
    var current = report(.granted, .notAsked, .denied)
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        permissions: permissions,
        check: { current },
        ask: { asked.append($0) },
        openSettings: { opened.append($0) }
    )
    #expect(model.steps.map(\.permission) == permissions)
    await model.allow(.microphone)
    #expect(asked.isEmpty)
    #expect(opened.isEmpty)
    var guided: [Permission] = []
    let missing = await PermissionRequester.requestMissing(
        permissions: permissions,
        check: { current },
        ask: { asked.append($0) },
        openSettings: { opened.append($0) },
        guide: { guided.append($0) }
    )
    #expect(asked.isEmpty)
    #expect(opened.isEmpty)
    #expect(guided == [.screenRecording])
    #expect(missing == [.screenRecording])
    current.screenRecording = .granted
    #expect(current.missing == [.microphone])
    model.refresh()
    #expect(model.steps.map(\.permission) == permissions)
    #expect(model.missing.isEmpty)
    let record = OnboardingRecord(skipped: [])
    #expect(!OnboardingRecord.shouldShow(record: record, report: current, permissions: permissions))
}

@MainActor @Test func aFailedLoginSettingSaysWhatHappenedAndStaysOff() {
    let refused = CocoaError(.fileWriteNoPermission)
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService(registerError: refused)),
        permissions: [],
        check: {
            PermissionReport(accessibility: .denied, screenRecording: .denied, microphone: .denied)
        },
        ask: { _ in },
        openSettings: { _ in }
    )
    model.setStartsAtLogin(true)
    #expect(!model.startsAtLogin)
    #expect(
        model.loginItemMessage
            == "Recall couldn’t change this setting. \(refused.localizedDescription)"
    )
}

@MainActor
private func welcome(hiddenIcon: Bool, maxHeight: CGFloat) -> OnboardingView {
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.denied, .denied, .notAsked) },
        menuBarItemShown: { !hiddenIcon }
    )
    model.maxHeight = maxHeight
    return OnboardingView(
        model: model,
        claudeCommand: "claude mcp add recall",
        runConnect: { _ in .added },
        onSkip: {},
        onFinish: {}
    )
}

@MainActor
@Test(arguments: [false, true])
func theWelcomeWindowFitsShortScreensAndStaysNaturalOnTallOnes(hiddenIcon: Bool) {
    func height(_ limit: CGFloat) -> CGFloat {
        NSHostingController(rootView: welcome(hiddenIcon: hiddenIcon, maxHeight: limit))
            .sizeThatFits(in: CGSize(width: 560, height: 10_000)).height
    }
    let natural = height(.infinity)
    #expect(natural > 500)
    #expect(height(2_000) == natural)
    for limit: CGFloat in [420, 560] {
        #expect(height(limit) <= limit)
        #expect(height(limit) > limit - 1)
    }
}

@MainActor
@Test func aGrowingWelcomeWindowStaysOnTheScreen() {
    let visible = NSRect(x: 0, y: 70, width: 1_147, height: 640)
    func moved(_ y: CGFloat, _ height: CGFloat) -> CGFloat {
        OnboardingWindow.origin(
            for: NSRect(x: 200, y: y, width: 560, height: height),
            in: visible
        ).y
    }
    #expect(moved(100, 500) == 100)
    #expect(moved(20, 500) == 70)
    #expect(moved(300, 500) == 210)
    #expect(moved(20, 700) == 70)
}

@MainActor
@Test(arguments: [
    NSRect(x: 0, y: 0, width: 1_024, height: 743),
    NSRect(x: 80, y: 0, width: 944, height: 743),
    NSRect(x: 0, y: 0, width: 944, height: 743),
])
func theWelcomeWindowIsNeverCutOffAtTheSide(visible: NSRect) {
    for x: CGFloat in [-200, 200, 511, 900] {
        let frame = NSRect(x: x, y: 40, width: 560, height: 680)
        let origin = OnboardingWindow.origin(for: frame, in: visible)
        #expect(visible.contains(NSRect(origin: origin, size: frame.size)))
        if visible.contains(frame) { #expect(origin == frame.origin) }
    }
}

@MainActor
@Test func theWelcomeWindowHasItsSizeBeforeItIsCentered() throws {
    let window = NSWindow(
        contentRect: .zero,
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: true
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = NSHostingController(
        rootView: welcome(hiddenIcon: false, maxHeight: 600)
    )
    window.setContentSize(.zero)
    OnboardingWindow.center(window)
    #expect(window.contentRect(forFrameRect: window.frame).width == 560)
    #expect(window.frame.height > 400)
    if let screen = window.screen ?? NSScreen.main {
        let middles = [screen.frame.midX, screen.visibleFrame.midX]
        #expect(middles.contains { abs(window.frame.midX - $0) <= 1 })
    }
    #expect(!window.isVisible)
}

@MainActor
@Test(arguments: ["control", "record"])
func startingSaysSoWhenItCannotSaveAndWorksOnRetry(blocked: String) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .denied, .granted) }
    )
    let target = blocked == "control" ? control.fileURL : OnboardingRecord.url(in: directory)
    if blocked == "record" { _ = try control.update { $0.paused = true } }
    try files.createDirectory(at: target, withIntermediateDirectories: true)
    #expect(!model.startRecording(in: directory))
    let expected =
        blocked == "control" ? OnboardingModel.startUnreadable : OnboardingModel.startFailed
    #expect(model.startError == expected)
    if blocked == "record" { #expect(try control.read().paused) }

    try files.removeItem(at: target)
    _ = try control.update { $0.paused = true }
    #expect(model.startRecording(in: directory))
    #expect(model.startError == nil)
    #expect(try !control.read().paused)
    #expect(OnboardingRecord.load(from: directory)?.skipped == [.screenRecording])
}

@MainActor
@Test func theWelcomeLimitLeavesRoomForTheTitleBar() {
    let visible = NSRect(x: 0, y: 70, width: 1_147, height: 640)
    let height = OnboardingWindow.contentHeight(in: visible)
    #expect(height < 640)
    #expect(height > 590)
}

@MainActor
@Test func theWindowStaysInSetupWhenStartingCannotBeSaved() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    try files.createDirectory(at: control.fileURL, withIntermediateDirectories: true)
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    let owner = OnboardingWindow(dataDirectory: directory)
    let window = owner.makeWindow(model: model)
    defer { withExtendedLifetime(owner) {} }
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    setup.rootView.onFinish()
    #expect(window.contentViewController === setup)
    #expect(model.startError == OnboardingModel.startUnreadable)

    try files.removeItem(at: control.fileURL)
    setup.rootView.onFinish()
    #expect(window.contentViewController is NSHostingController<OnboardingDoneView>)
    #expect(try !control.read().paused)
    #expect(!window.isVisible)
}

@MainActor
@Test(arguments: ["Done", "close button", "finishing"], [nil, 3_600.0])
func aPauseOutlivesTheReopenedWindowHoweverItCloses(way: String, length: Double?) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    var paused = RecordingState(paused: true)
    paused.pausedUntil = length.map { Date(timeIntervalSince1970: 2_000_000_000 + $0) }
    try control.write(paused)
    try OnboardingRecord(skipped: [.microphone]).save(in: directory)
    let owner = OnboardingWindow(dataDirectory: directory)
    let model = owner.makeModel(
        returning: true,
        moved: false,
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .denied) }
    )
    #expect(model.keepsRecording)
    #expect(model.pauseNote?.hasPrefix("Recall is paused.") == true)
    let window = owner.makeWindow(model: model)
    defer { withExtendedLifetime(owner) {} }
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    switch way {
    case "Done": setup.rootView.onSkip()
    case "finishing": setup.rootView.onFinish()
    default: #expect(!owner.windowShouldClose(window))
    }
    #expect(try control.read() == paused)
    #expect(window.contentViewController === setup)
    #expect((owner.window == nil) == (way != "finishing"))
    #expect(!window.isVisible)
    #expect(OnboardingRecord.load(from: directory)?.skipped == [.microphone])
}

@MainActor
@Test func theReopenedWindowKnowsWhetherSetupIsDoneAndRecallIsPaused() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let owner = OnboardingWindow(dataDirectory: directory)
    let control = RecordingControl(dataDirectory: directory)
    func model(returning: Bool = true) -> OnboardingModel {
        owner.makeModel(
            returning: returning,
            moved: false,
            loginItem: LoginItem(service: FakeLoginItemService()),
            check: { report(.granted, .granted, .granted) }
        )
    }
    try control.write(RecordingState(paused: true))
    #expect(!model().keepsRecording && model().pauseNote == nil)
    try OnboardingRecord(skipped: []).save(in: directory)
    #expect(model().keepsRecording && model().pauseNote != nil)
    #expect(!model(returning: false).keepsRecording)
    try control.write(RecordingState(paused: false))
    #expect(model().keepsRecording && model().pauseNote == nil)
    try Data("damaged".utf8).write(to: control.fileURL)
    #expect(model().keepsRecording && model().pauseNote != nil)
}

@MainActor
@Test func theReopenedWindowStartsRecordingForSomeoneWhoNeverRecorded() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    try control.write(RecordingState(paused: true))
    try OnboardingRecord(skipped: [.microphone]).save(in: directory)
    var state = MenuState()
    state.control = try control.read()
    let owner = OnboardingWindow(dataDirectory: directory)
    owner.isSetupUnfinished = { state.isSetupUnfinished }
    let model = owner.makeModel(
        returning: true,
        moved: false,
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .denied) }
    )
    var time = ContinuousClock.now
    model.now = { time }
    #expect(model.keepsRecording && model.pauseNote != nil)
    state.isDatabaseOpen = true
    state.hasEverSaved = true
    model.refresh()
    #expect(model.keepsRecording && model.pauseNote != nil)
    state.hasEverSaved = false
    model.refresh()
    #expect(model.keepsRecording && model.pauseNote != nil)
    state.learnEarlierHistory(false)
    model.refresh()
    #expect(!model.keepsRecording && model.pauseNote == nil)
    let window = owner.makeWindow(model: model)
    defer { withExtendedLifetime(owner) {} }
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    #expect(model.hasJustChanged)
    setup.rootView.onFinish()
    #expect(window.contentViewController === setup)
    #expect(try control.read().paused)
    model.refresh()
    #expect(model.hasJustChanged)
    setup.rootView.onFinish()
    #expect(try control.read().paused)
    time += .seconds(1)
    model.refresh()
    #expect(!model.hasJustChanged)

    state.pausedUntil = Date(timeIntervalSince1970: 2_000_000_000)
    setup.rootView.onFinish()
    #expect(window.contentViewController === setup)
    #expect(try control.read().paused)
    #expect(model.keepsRecording)

    time += .seconds(1)
    model.refresh()
    state.pausedUntil = nil
    setup.rootView.onFinish()
    #expect(!model.keepsRecording)
    #expect(window.contentViewController === setup)
    #expect(try control.read().paused)

    time += .seconds(1)
    setup.rootView.onFinish()
    #expect(window.contentViewController is NSHostingController<OnboardingDoneView>)
    #expect(try !control.read().paused)
    #expect(!window.isVisible)
}

@MainActor
@Test func finishingSetupLaterNeverEndsAPauseChosenSince() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    try control.write(RecordingState(paused: true))
    var isUnfinished = true
    let owner = OnboardingWindow(dataDirectory: directory)
    owner.isSetupUnfinished = { isUnfinished }
    let model = owner.makeModel(
        returning: false,
        moved: false,
        asked: true,
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    let window = owner.makeWindow(model: model)
    defer { withExtendedLifetime(owner) { window.close() } }
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    #expect(!model.keepsRecording && model.pauseNote == nil)

    isUnfinished = false
    let end = Date(timeIntervalSince1970: 2_000_000_000)
    try control.write(RecordingState(paused: true, pausedUntil: end))
    setup.rootView.onFinish()

    #expect(model.keepsRecording && model.pauseNote != nil)
    #expect(window.contentViewController === setup)
    #expect(try control.read().pausedUntil == end)
}

@MainActor
@Test func onlyAFinishedSetupThatIsPausedSaysSo() {
    var paused = true
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) },
        endGuide: {},
        isPaused: { paused }
    )
    #expect(!model.keepsRecording && model.pauseNote == nil)
    model.isReturning = true
    #expect(!model.keepsRecording && model.pauseNote == nil)
    model.wasSetUp = true
    #expect(model.keepsRecording && model.pauseNote != nil)
    paused = false
    model.refresh()
    #expect(model.keepsRecording && model.pauseNote == nil)
    model.isReturning = false
    #expect(!model.keepsRecording)
}

@Test func theStepsNameTheFolderRecallIsIn() {
    func notes(_ path: String) -> [String] {
        OnboardingStep.steps(
            for: report(.denied, .denied, .denied),
            bundle: URL(fileURLWithPath: path),
            way: { _ in .list }
        ).compactMap(\.note)
    }
    for (path, folder) in [
        ("/Applications/Recall.app", "Applications"),
        (NSHomeDirectory() + "/Applications/Recall.app", "~/Applications"),
        ("/private/var/folders/a/b/T/AppTranslocation/C/d/Recall.app", "Applications"),
    ] {
        let found = notes(path)
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0.contains("choose Recall in \(folder).") }, "\(found)")
    }
}

@MainActor
@Test(arguments: [false, true])
func finishingSetupReplacesTheReopenedWindowThatCannotStart(moved: Bool) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    try control.write(RecordingState(paused: true))
    try OnboardingRecord(skipped: []).save(in: directory)
    let owner = OnboardingWindow(dataDirectory: directory)
    let model = owner.makeModel(
        returning: !moved,
        moved: moved,
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    #expect(model.keepsRecording == !moved)
    _ = owner.makeWindow(model: model)
    owner.closeLastPage()
    #expect(owner.window == nil)
    #expect(try control.read().paused)
}

@MainActor
@Test func finishingSetupLaterStartsAgainFromTheFirstPage() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    try RecordingControl(dataDirectory: directory).write(RecordingState(paused: true))
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    let owner = OnboardingWindow(dataDirectory: directory)
    let window = owner.makeWindow(model: model)
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    owner.closeLastPage()
    #expect(owner.window === window)

    setup.rootView.onFinish()
    #expect(window.contentViewController is NSHostingController<OnboardingDoneView>)
    owner.closeLastPage()
    #expect(owner.window == nil)
}

@MainActor
@Test func finishingSetupLaterComesForwardAsAnAskedForWindow() throws {
    _ = NSApplication.shared
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    try RecordingControl(dataDirectory: directory).write(RecordingState(paused: true))
    let owner = OnboardingWindow(dataDirectory: directory)
    var presented: [NSWindow] = []
    owner.present = { presented.append($0) }
    var isUnfinished = true
    let end = Date(timeIntervalSince1970: 2_000_000_000)
    owner.isSetupUnfinished = { isUnfinished }
    let model = owner.makeModel(
        returning: false,
        moved: false,
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    let window = owner.makeWindow(model: model)
    defer { withExtendedLifetime(owner) { window.close() } }
    owner.showSetup()
    #expect(presented == [window])
    owner.show()
    #expect(presented == [window])

    isUnfinished = false
    let control = RecordingControl(dataDirectory: directory)
    try control.write(RecordingState(paused: true, pausedUntil: end))
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    setup.rootView.onFinish()
    #expect(window.contentViewController === setup)
    #expect(model.keepsRecording)
    #expect(try control.read().pausedUntil == end)
}

@MainActor
@Test func theWindowSaysSoWhenAnotherChangeRefusesTheStart() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    try control.write(RecordingState(paused: true))
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    let owner = OnboardingWindow(dataDirectory: directory)
    let window = owner.makeWindow(model: model)
    defer { withExtendedLifetime(owner) {} }
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)

    try ProcessLock.withControlLock(in: directory, timeout: 1) {
        setup.rootView.onFinish()
    }
    #expect(window.contentViewController === setup)
    #expect(model.startError == OnboardingModel.startRefused)
    #expect(try control.read().paused)

    setup.rootView.onFinish()
    #expect(window.contentViewController is NSHostingController<OnboardingDoneView>)
    #expect(try !control.read().paused)
}

@MainActor
@Test func closingSetupAgainLeavesAResumedRecordingAlone() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString)")
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    let owner = OnboardingWindow(dataDirectory: directory)
    func close() {
        let model = OnboardingModel(
            loginItem: LoginItem(service: FakeLoginItemService()),
            check: { report(.granted, .granted, .granted) }
        )
        _ = owner.windowShouldClose(owner.makeWindow(model: model))
    }
    owner.firstPauseSaved = false
    close()
    #expect(owner.window == nil)
    #expect(try control.read().paused)
    try control.write(RecordingState(paused: false))
    close()
    #expect(owner.window == nil)
    #expect(try !control.read().paused)
}

@MainActor
@Test func setupComesBackOnceForEachPermissionAskedForThere() async {
    var current = report(.denied, .denied, .notAsked)
    var returned = 0
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { current },
        ask: { _ in current = report(.granted, .denied, .granted) },
        openSettings: { _ in Issue.record("Nothing was refused") },
        guide: { _ in },
        endGuide: {}
    )
    model.surelyReadsEveryApp = { true }
    model.answered = { returned += 1 }

    current = report(.granted, .denied, .notAsked)
    model.refresh()
    #expect(returned == 0)
    current = report(.denied, .denied, .notAsked)
    model.refresh()

    await model.allow(.accessibility)
    model.refresh()
    #expect(returned == 0)
    current = report(.granted, .denied, .notAsked)
    model.refresh()
    #expect(returned == 1)
    current = report(.denied, .denied, .notAsked)
    model.refresh()
    current = report(.granted, .denied, .notAsked)
    model.refresh()
    #expect(returned == 1)

    await model.allow(.microphone)
    #expect(returned == 2)
    model.refresh()
    #expect(returned == 2)
}

@MainActor
@Test func setupStaysBackWhileOnlySomeAppsAreAllowed() async {
    func access(_ state: PermissionState, someApps: Bool) -> PermissionReport {
        PermissionReport(
            accessibility: state,
            screenRecording: .denied,
            microphone: .notAsked,
            readsOnlyChosenApps: someApps
        )
    }
    var current = access(.denied, someApps: false)
    var returned = 0
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { current },
        ask: { _ in },
        openSettings: { _ in },
        guide: { _ in },
        endGuide: {}
    )
    var isSure = true
    model.surelyReadsEveryApp = { isSure }
    model.answered = { returned += 1 }

    await model.allow(.accessibility)
    current = access(.granted, someApps: true)
    model.refresh()
    #expect(returned == 0)
    current = access(.denied, someApps: false)
    model.refresh()
    current = access(.granted, someApps: false)
    isSure = false
    model.refresh()
    #expect(returned == 0)
    isSure = true
    model.refresh()
    #expect(returned == 1)

    current = access(.granted, someApps: true)
    model.refresh()
    await model.allow(.accessibility)
    model.refresh()
    #expect(returned == 1)
    current = access(.granted, someApps: false)
    model.refresh()
    #expect(returned == 2)
}

@MainActor
@Test func aNoToTheMicrophoneBringsSetupBackButOpeningSettingsDoesNot() async {
    var current = report(.granted, .denied, .notAsked)
    var returned = 0
    var opened = 0
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { current },
        ask: { _ in current = report(.granted, .denied, .denied) },
        openSettings: { _ in opened += 1 },
        endGuide: {}
    )
    model.answered = { returned += 1 }

    await model.allow(.microphone)
    #expect(returned == 1 && opened == 0)

    await model.allow(.microphone)
    #expect(returned == 1 && opened == 1)
    current = report(.granted, .denied, .granted)
    model.refresh()
    #expect(returned == 2)
}

@MainActor
@Test func setupStaysBackWhenSomeoneWentToAnotherApp() {
    for front in [
        nil, "test.recall", "com.apple.finder", "com.apple.systempreferences",
        "com.apple.UserNotificationCenter",
    ] {
        #expect(OnboardingWindow.mayComeBack(over: front, own: "test.recall"))
    }
    for front in ["com.apple.Safari", "com.apple.TextEdit"] {
        #expect(!OnboardingWindow.mayComeBack(over: front, own: "test.recall"))
    }
}

@MainActor
private struct ReturnRig {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-setup-returns-\(UUID().uuidString)")
    let owner: OnboardingWindow
    let window: NSWindow
    let model: OnboardingModel

    init() {
        owner = OnboardingWindow(dataDirectory: directory)
        model = owner.makeModel(
            returning: false,
            moved: false,
            loginItem: LoginItem(service: FakeLoginItemService()),
            check: { report(.denied, .denied, .notAsked) }
        )
        window = owner.makeWindow(model: model)
        owner.isOpen = { _ in true }
        owner.keyWindow = { nil }
        owner.hasQuestion = { false }
        owner.hasStartQuestion = { false }
        owner.frontApp = { "com.apple.finder" }
        owner.pause = { _ in }
    }

    func returns(_ change: (OnboardingWindow) -> Void = { _ in }) async -> Int {
        var count = 0
        owner.putOnTop = { [window] in
            #expect($0 === window)
            count += 1
        }
        change(owner)
        await owner.comeBack().value
        return count
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
@Test func setupGoesOnTopAgainAndStaysThereWhenFinderComesLate() async {
    let rig = ReturnRig()
    defer { rig.clean() }
    #expect(await rig.returns() == 3)
    #expect(await rig.returns { $0.frontApp = { "com.apple.Safari" } } == 0)
    var fronts = ["test.passing", "com.apple.finder", "com.apple.finder"]
    #expect(await rig.returns { $0.frontApp = { fronts.removeFirst() } } == 2)
    #expect(await rig.returns { $0.isOpen = { _ in false } } == 0)
}

@MainActor
@Test func setupNeverCoversSettingsSomeoneJustOpenedOrAnotherRecallWindow() async {
    let rig = ReturnRig()
    defer { rig.clean() }
    var fronts = ["com.apple.finder", "com.apple.systempreferences", "com.apple.finder"]
    #expect(await rig.returns { $0.frontApp = { fronts.removeFirst() } } == 1)
    let settings = NSWindow()
    settings.isReleasedWhenClosed = false
    #expect(
        await rig.returns {
            $0.frontApp = { nil }
            $0.keyWindow = { settings }
        } == 0
    )
    let guide = PermissionGuidePanel()
    #expect(await rig.returns { $0.keyWindow = { guide } } == 3)
}

@MainActor
@Test func setupWaitsForAnOpenQuestionAndStopsWhenAllowIsPressedAgain() async {
    let rig = ReturnRig()
    defer { rig.clean() }
    var questions = 2
    var askedWhileOpen = 0
    let count = await rig.returns {
        $0.hasQuestion = {
            questions -= 1
            return questions >= 0
        }
        $0.pause = { _ in if questions >= 0 { askedWhileOpen += 1 } }
    }
    #expect(count == 3 && askedWhileOpen == 2)

    let stopped = await rig.returns { owner in
        owner.hasQuestion = { false }
        owner.pause = { _ in rig.model.leaves() }
    }
    #expect(stopped == 1)
}

@MainActor
@Test(arguments: [true, false])
func setupStaysBehindAQuestionThatOpensWhileItReturns(settingsAreOpen: Bool) async {
    let rig = ReturnRig()
    defer { rig.clean() }
    var asked = [false, false, true]
    let ask: @MainActor () -> Bool = { asked.count > 1 ? asked.removeFirst() : asked[0] }
    let count = await rig.returns {
        if settingsAreOpen { $0.hasQuestion = ask } else { $0.hasStartQuestion = ask }
    }
    #expect(count == 1)

    asked = [true, true, false]
    #expect(await rig.returns() == 3)
}

@MainActor
@Test func aPermissionThatArrivesReachesTheWindow() async throws {
    let rig = ReturnRig()
    defer { rig.clean() }
    var count = 0
    rig.owner.putOnTop = { _ in count += 1 }
    rig.model.answered()
    let returning = try #require(rig.owner.returning)
    await returning.value
    #expect(count == 3)
}

@MainActor
@Test func aQuestionThatStaysOpenKeepsSetupBack() async {
    let rig = ReturnRig()
    defer { rig.clean() }
    #expect(await rig.returns { $0.hasQuestion = { true } } == 0)
}

@Test func setupIsNotAQuestionFromMacOS() {
    func questions(own: pid_t) -> Int {
        PermissionGuideDesktop.read(
            windows: [
                .init(
                    owner: "Recall",
                    process: 7,
                    layer: 0,
                    frame: CGRect(x: 0, y: 0, width: 560, height: 600)
                ),
                .init(
                    owner: "System Settings",
                    process: 9,
                    layer: 0,
                    frame: CGRect(x: 0, y: 0, width: 700, height: 700)
                ),
            ],
            settingsProcess: 9,
            frontmost: 7,
            own: own
        ).questions.count
    }
    #expect(questions(own: 7) == 1)
    #expect(questions(own: PermissionGuideDesktop.nobody) == 0)
}

@MainActor
@Test func screenRecordingLeavesTheReopenQuestionInFront() async {
    var current = report(.granted, .denied, .granted)
    let model = OnboardingModel(
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { current },
        guide: { _ in },
        endGuide: {}
    )
    model.answered = { Issue.record("macOS may be asking to quit and reopen") }
    await model.allow(.screenRecording)
    current = report(.granted, .granted, .granted)
    model.refresh()
    #expect(model.missing.isEmpty)
}

@MainActor
private func lastPageReturns(
    questions: [Bool],
    whileWaiting: @escaping (OnboardingWindow, OnboardingModel) -> Void = { _, _ in },
    change: (OnboardingWindow) -> Void = { _ in }
) async throws -> (tops: Int, waits: Int) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-last-page-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try RecordingControl(dataDirectory: directory).write(RecordingState(paused: true))
    let owner = OnboardingWindow(dataDirectory: directory)
    let model = owner.makeModel(
        returning: false,
        moved: false,
        loginItem: LoginItem(service: FakeLoginItemService()),
        check: { report(.granted, .granted, .granted) }
    )
    let window = owner.makeWindow(model: model)
    var left = questions
    var tops = 0
    var waits = 0
    owner.isOpen = { _ in true }
    owner.keyWindow = { nil }
    owner.frontApp = { "com.apple.finder" }
    owner.hasStartQuestion = { left.count > 1 ? left.removeFirst() : left[0] }
    owner.putOnTop = {
        #expect($0 === window)
        tops += 1
    }
    owner.pause = { [weak owner] in
        guard $0 == .milliseconds(250) else { return }
        waits += 1
        if let owner { whileWaiting(owner, model) }
    }
    change(owner)
    let setup = try #require(window.contentViewController as? NSHostingController<OnboardingView>)
    setup.rootView.onFinish()
    #expect(window.contentViewController is NSHostingController<OnboardingDoneView>)
    await owner.returning?.value
    withExtendedLifetime(owner) {}
    return (tops, waits)
}

@MainActor
@Test func theLastPageComesBackOnceTheStartQuestionIsAnswered() async throws {
    let answered = try await lastPageReturns(questions: [false, false, true, true, true, false])
    #expect(answered.tops == 3 && answered.waits == 122)
    let twice = try await lastPageReturns(
        questions: [true, false, false, false, false, false, true, true, false]
    )
    #expect(twice.tops == 6 && twice.waits == 121)
}

@MainActor
@Test func theLastPageStaysBehindAQuestionThatOpensWhileItReturns() async throws {
    let result = try await lastPageReturns(
        questions: [true, false, false, true, true, true, false]
    )
    #expect(result.tops == 4 && result.waits == 121)
    let open = try await lastPageReturns(questions: [true, false, false, true])
    #expect(open.tops == 1)
}

@MainActor
@Test func aLateMicrophoneAnswerLeavesTheLastPageItsReturn() async throws {
    let result = try await lastPageReturns(
        questions: [true, true, false],
        whileWaiting: { _, model in
            model.answered()
            model.leaves()
        }
    )
    #expect(result.tops == 3)
}

@MainActor
@Test func setupOpenedAgainEndsTheWaitOfTheLastPage() async throws {
    let result = try await lastPageReturns(
        questions: [true, true, false],
        whileWaiting: { owner, _ in
            owner.closeLastPage()
            _ = owner.makeWindow(
                model: owner.makeModel(
                    returning: false,
                    moved: false,
                    loginItem: LoginItem(service: FakeLoginItemService()),
                    check: { report(.denied, .denied, .notAsked) }
                )
            )
        }
    )
    #expect(result.tops == 0 && result.waits == 1)
}

@MainActor
@Test(arguments: [(false, 120), (true, 2400)])
func theLastPageStaysWhereItIsWithoutAnAnswer(isAsking: Bool, limit: Int) async throws {
    let result = try await lastPageReturns(questions: [isAsking])
    #expect(result.tops == 0 && result.waits == limit)
}

@MainActor
@Test func theLastPageNeverCoversSettingsOrAnotherApp() async throws {
    let settings = "com.apple.systempreferences"
    let finder = "com.apple.finder"
    let question = "com.apple.UserNotificationCenter"
    for (fronts, expected) in [
        ([settings, settings, settings], 0),
        ([question, settings, finder], 1),
        ([question, finder, settings], 2),
        (["com.apple.Safari", "com.apple.Safari", "com.apple.Safari"], 0),
    ] {
        var left = fronts
        let result = try await lastPageReturns(
            questions: [true, false],
            change: { $0.frontApp = { left.removeFirst() } }
        )
        #expect(result.tops == expected, "\(fronts)")
    }
    let search = NSWindow()
    search.isReleasedWhenClosed = false
    let behind = try await lastPageReturns(
        questions: [true, false],
        change: { $0.keyWindow = { search } }
    )
    #expect(behind.tops == 0)
}

@MainActor
@Test func aClosedLastPageStaysClosed() async throws {
    let closed = try await lastPageReturns(
        questions: [true, true, false],
        whileWaiting: { owner, _ in owner.closeLastPage() }
    )
    #expect(closed.tops == 0 && closed.waits == 1)
    let early = try await lastPageReturns(
        questions: [false],
        whileWaiting: { owner, _ in owner.closeLastPage() }
    )
    #expect(early.tops == 0 && early.waits == 1)
}

@MainActor
@Test func onlyMacOSsOwnQuestionCountsAsTheStartQuestion() {
    PermissionGuideDesktop.forgetNames()
    defer { PermissionGuideDesktop.forgetNames() }
    func asks(_ owners: String...) -> Bool {
        PermissionGuideDesktop.hasStartQuestion(
            in: owners.enumerated().map { index, owner in
                [kCGWindowOwnerPID: pid_t(-10 - index), kCGWindowOwnerName: owner]
            }
        )
    }
    #expect(asks("Recall", "UserNotificationCenter", "Finder"))
    PermissionGuideDesktop.forgetNames()
    #expect(!asks("Recall", "Notification Center", "Finder"))
    #expect(!asks())
}
