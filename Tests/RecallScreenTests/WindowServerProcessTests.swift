import CoreGraphics
import Foundation
import RecallCore
import Testing
import os

@testable import RecallScreen

private let serverID: Int32 = 612
private let notesID: Int32 = 50
private let strangerID: Int32 = 70
private let display = CGRect(x: 0, y: 0, width: 640, height: 384)
private let start = ContinuousClock.now
private let systemPath =
    "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"
private let systemOwner = WindowServerProcess.Owner(userID: 88, parentProcessID: 1)

private func at(_ seconds: Int) -> ContinuousClock.Instant { start + .seconds(seconds) }

private func identity(
    path: String? = systemPath,
    owner: WindowServerProcess.Owner? = systemOwner,
    signed: Bool = true
) -> WindowServerProcess {
    WindowServerProcess(
        path: { $0 == serverID ? path : "/Applications/Other.app/Contents/MacOS/WindowServer" },
        owner: { $0 == serverID ? owner : .init(userID: 501, parentProcessID: 1) },
        isSignedByApple: { $0 == serverID && signed }
    )
}

private struct Listed {
    var processID: Int32
    var windowID: UInt32
    var layer: Int
    var title = ""
    var frame = CGRect(x: 100, y: 100, width: 200, height: 150)
    var isOnScreen = true
}

private let notesWindow = Listed(processID: notesID, windowID: 11, layer: 0)
private let menuBar = Listed(
    processID: serverID,
    windowID: 51,
    layer: 24,
    title: "Menubar",
    frame: CGRect(x: 0, y: 0, width: 640, height: 30)
)
private let stranger = Listed(processID: strangerID, windowID: 13, layer: 24, title: "Menubar")

private func plan(
    _ listed: [Listed],
    server: WindowServerProcess,
    serverBundleID: String = "",
    extra: [ScreenApp] = [],
    exclusions: ExclusionList = .defaults,
    sampling: Bool = true
) -> CaptureFilterPlan {
    let survey = CaptureSurvey(
        exclusions: exclusions,
        recordingEvidence: sampling,
        windowServer: server
    )
    let windows = listed.map {
        ScreenWindow(
            windowID: $0.windowID,
            processID: $0.processID,
            title: $0.title,
            frame: $0.frame,
            isOnScreen: $0.isOnScreen,
            layer: $0.layer
        )
    }
    let apps = survey.identified(
        [
            ScreenApp(processID: notesID, bundleID: "org.example.notes"),
            ScreenApp(processID: serverID, bundleID: serverBundleID),
        ] + extra,
        windows: windows
    )
    return CaptureFilterPlan.make(
        apps: apps,
        windows: windows,
        exclusions: exclusions,
        ownProcessID: 99,
        recordingEvidence: sampling
    )
}

private func shared(
    _ listed: [Listed],
    _ plan: CaptureFilterPlan,
    drawnEarlier lag: Duration? = nil
) async -> [VisibleApps?] {
    await pictures(listed, plan, drawnEarlier: lag).map(\.shareApps)
}

private func pictures(
    _ listed: [Listed],
    _ plan: CaptureFilterPlan,
    drawnEarlier lag: Duration? = nil
) async -> [ScreenFrame] {
    let windows = listed.map {
        OnScreenWindow(
            windowID: $0.windowID,
            processID: $0.processID,
            title: $0.title,
            frame: $0.frame,
            layer: $0.layer
        )
    }
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { windows },
        now: { at(5) }
    )
    await flow.started(plan: plan, displays: [1])
    for second in 0..<3 {
        var frame = squareFrame(x: second * 40, at: Double(second))
        frame.heldAt = at(second)
        frame.drawnAt = lag.map { at(second) - $0 }
        _ = flow.arrived(frame, onDisplayAt: display)
    }
    let out = await flow.surveyed(startedAt: at(5), plan: plan, displays: [1]) { _ in true }
    return out.released
}

@Test func picturesWithOnlyNamedAppsAndTheWindowServerKeepTheirAppList() async throws {
    let listed = [notesWindow, menuBar]
    let apps = await shared(listed, plan(listed, server: identity()))

    try #require(apps.count == 3)
    #expect(apps[0] == nil)
    for list in apps.dropFirst() {
        #expect(list?.bundleIDs == ["com.apple.WindowServer", "org.example.notes"])
        #expect(list?.browserWindows == 0)
    }
}

@Test(arguments: [
    identity(path: nil),
    identity(path: "/Applications/WindowServer"),
    identity(path: "/tmp" + systemPath),
    identity(path: systemPath + "/"),
    identity(owner: nil),
    identity(owner: .init(userID: 501, parentProcessID: 1)),
    identity(owner: .init(userID: 88, parentProcessID: 400)),
    identity(signed: false),
])
func anyFailedCheckLeavesTheWindowServerUnknown(server: WindowServerProcess) async {
    #expect(!server.isWindowServer(serverID))
    let listed = [notesWindow, menuBar]
    let apps = await shared(listed, plan(listed, server: server))

    #expect(apps.count == 3)
    #expect(apps.allSatisfy { $0 == nil })
}

@Test func anotherUnnamedProcessStillRemovesTheAppListWhateverItCallsItself() async {
    let listed = [notesWindow, menuBar, stranger]
    let unnamed = ScreenApp(processID: strangerID, bundleID: "", name: "WindowServer")
    let apps = await shared(listed, plan(listed, server: identity(), extra: [unnamed]))

    #expect(apps.count == 3)
    #expect(apps.allSatisfy { $0 == nil })
}

@Test func aPictureWithoutProofStillNamesEveryAppRecallKnows() async throws {
    let unnamed = ScreenApp(processID: strangerID, bundleID: "", name: "Tool")
    let withStranger = [notesWindow, menuBar, stranger]
    let strangers = await pictures(
        withStranger,
        plan(withStranger, server: identity(), extra: [unnamed])
    )
    let listed = [notesWindow, menuBar]
    let late = await pictures(
        listed,
        plan(listed, server: identity()),
        drawnEarlier: .milliseconds(1_500)
    )
    for (frames, isComplete) in [(strangers, false), (late, true)] {
        try #require(frames.count == 3)
        #expect(frames.last?.seenApps?.browserWindows == (isComplete ? 0 : 1))
        for frame in frames {
            #expect(frame.shareApps == nil)
            #expect(frame.seenApps?.bundleIDs.contains("org.example.notes") == true)
            #expect(frame.seenApps?.isWellFormed == true)
        }
    }
}

@Test func aWindowWithoutAKnownProcessIsNeverTheWindowServer() {
    let always = WindowServerProcess(
        path: { _ in systemPath },
        owner: { _ in systemOwner },
        isSignedByApple: { _ in true }
    )

    #expect(!always.isWindowServer(ScreenWindow.noOwner))
    #expect(!always.isWindowServer(-1))
}

@Test func twoNamesForTheSameProcessStayUnknown() async {
    let listed = [notesWindow, menuBar]
    let second = ScreenApp(processID: serverID, bundleID: "org.example.other")
    let apps = await shared(listed, plan(listed, server: identity(), extra: [second]))

    #expect(apps.count == 3)
    #expect(apps.allSatisfy { $0 == nil })
}

@Test func namingTheWindowServerChangesNothingThatIsRecorded() {
    var away = menuBar
    away.isOnScreen = false
    let bare = ExclusionList(bundleIDs: ["com.apple"], hosts: [], privateWindowMarkers: [])
    for (listed, exclusions) in [
        ([notesWindow, menuBar], ExclusionList.defaults), ([notesWindow, menuBar], bare),
        ([notesWindow, away], .defaults),
    ] {
        for sampling in [true, false] {
            let before = plan(
                listed,
                server: identity(signed: false),
                exclusions: exclusions,
                sampling: sampling
            )
            let after = plan(
                listed,
                server: identity(),
                exclusions: exclusions,
                sampling: sampling
            )
            #expect(after.streamProcessIDs == before.streamProcessIDs)
            #expect(after.includedProcessIDs == before.includedProcessIDs)
            #expect(after.exceptedWindowIDs == before.exceptedWindowIDs)
            #expect(after.leftOutProcessIDs == before.leftOutProcessIDs)
            #expect(after.browserProcessIDs == before.browserProcessIDs)
            #expect(after.videoDoubts == before.videoDoubts)
            #expect(after.unnamedBackgroundProcesses == before.unnamedBackgroundProcesses)
            if !sampling || exclusions == bare { #expect(after == before) }
        }
    }
}

@Test func theRealChecksRefuseOtherProcesses() {
    let server = WindowServerProcess()

    #expect(!server.isWindowServer(ProcessInfo.processInfo.processIdentifier))
    #expect(!server.isWindowServer(1))
    #expect(!server.isSignedByApple(ProcessInfo.processInfo.processIdentifier))
    #expect(!server.isWindowServer(Int32.max))
}

@Test func theRealChecksRecogniseTheRunningWindowServer() throws {
    var processIDs = [Int32](repeating: 0, count: 16_384)
    let size = Int32(processIDs.count * MemoryLayout<Int32>.size)
    let count = proc_listallpids(&processIDs, size)
    try #require(count > 0)
    let server = WindowServerProcess()
    let running = processIDs.prefix(Int(count)).filter {
        server.path($0).map(WindowServerProcess.paths.contains) == true
    }

    try #require(!running.isEmpty)
    #expect(running.allSatisfy(server.isWindowServer))
}

private func server(
    remembering signature: CheckedSignature,
    longest: Duration = .milliseconds(20),
    check: @escaping @Sendable (Int32) -> Bool
) -> WindowServerProcess {
    WindowServerProcess(
        path: { _ in systemPath },
        owner: { _ in systemOwner },
        isSignedByApple: WindowServerProcess.timed(
            TimedReads(longest: longest),
            by: signature,
            check
        )
    )
}

@Test(.timeLimit(.minutes(1)))
func aSignatureCheckWithoutAnAnswerLeavesTheWindowServerUnknownUntilItComes() async {
    let release = DispatchSemaphore(value: 0)
    let checks = OSAllocatedUnfairLock(initialState: 0)
    let checked = server(remembering: CheckedSignature()) { _ in
        checks.withLock { $0 += 1 }
        release.wait()
        return true
    }
    #expect(!checked.isWindowServer(serverID))
    #expect(!checked.isWindowServer(serverID))
    #expect(checks.withLock { $0 } <= 1)
    release.signal()
    while !checked.isWindowServer(serverID) { await Task.yield() }
    #expect(checks.withLock { $0 } == 1)
}

@Test(.timeLimit(.minutes(1)))
func theLastGoodAnswerCountsWhileTheNextOneIsMissing() {
    let time = OSAllocatedUnfairLock(initialState: 0)
    let signature = CheckedSignature(now: { at(time.withLock { $0 }) })
    #expect(
        server(remembering: signature, longest: .seconds(50)) { _ in true }
            .isWindowServer(serverID)
    )
    time.withLock { $0 = 400 }
    let release = DispatchSemaphore(value: 0)
    defer {
        release.signal()
        release.signal()
    }
    let stuck = server(remembering: signature) { _ in
        release.wait()
        return false
    }
    #expect(stuck.isWindowServer(serverID))
    #expect(!stuck.isWindowServer(strangerID))
    #expect(!signature.holds(for: serverID) { _ in false })
    #expect(!stuck.isWindowServer(serverID))
}

@Test func picturesKeepTheirAppListOnceALateAnswerNamesTheWindowServer() {
    let exact = VisibleApps(bundleIDs: ["org.example.notes"], browserWindows: 0)
    let listed = [notesWindow, menuBar]
    let witness = AppWitness()
    witness.streamShows(plan(listed, server: identity(signed: false)), on: [1], since: nil)
    #expect(witness.streamable(displayID: 1, at: at(0), exact: exact) == nil)
    let named = plan(listed, server: identity())
    witness.learn(named)
    witness.streamShows(named, on: [1], since: nil)
    let list = witness.streamable(displayID: 1, at: at(0), exact: exact)
    #expect(list?.bundleIDs == ["com.apple.WindowServer", "org.example.notes"])
}

@Test func aPassedSignatureIsRememberedForAWhileAndAFailedOneNever() {
    let time = OSAllocatedUnfairLock(initialState: 0)
    let signature = CheckedSignature(now: { at(time.withLock { $0 }) })
    var checks = 0
    func holds(_ processID: Int32, _ answer: Bool, second: Int) -> Bool {
        time.withLock { $0 = second }
        return signature.holds(for: processID) { _ in
            checks += 1
            return answer
        }
    }
    #expect(!holds(serverID, false, second: 0))
    #expect(holds(serverID, true, second: 1))
    #expect(checks == 2)
    #expect(holds(serverID, false, second: 300))
    #expect(checks == 2)
    #expect(!holds(strangerID, false, second: 300))
    #expect(checks == 3)
    #expect(!holds(serverID, false, second: 301))
    #expect(!holds(serverID, false, second: 302))
    #expect(checks == 5)
}

@Test func theWindowServerKeepsItsNameWhileItHasNoWindow() {
    var away = menuBar
    away.isOnScreen = false
    let exact = VisibleApps(bundleIDs: ["org.example.notes"], browserWindows: 0)
    let shown = plan([notesWindow, menuBar], server: identity())
    for (later, keepsName) in [
        (plan([notesWindow, away], server: identity()), true),
        (plan([notesWindow, menuBar], server: identity(signed: false)), false),
    ] {
        let witness = AppWitness()
        witness.streamShows(shown, on: [1], since: nil)
        witness.learn(later)
        witness.streamShows(shown, on: [1], since: nil)
        let list = witness.streamable(displayID: 1, at: at(0), exact: exact)
        #expect((list != nil) == keepsName)
    }
}

@Test func aPictureDrawnBeforeTheLastWindowListIsNotShared() async throws {
    let listed = [notesWindow, menuBar]
    let named = plan(listed, server: identity())
    for (lag, isShared) in [(Duration.milliseconds(500), true), (.milliseconds(1_500), false)] {
        let apps = await shared(listed, named, drawnEarlier: lag)
        try #require(apps.count == 3)
        #expect(apps.dropFirst().allSatisfy { ($0 != nil) == isShared })
    }
}
