import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import RecallCore
import Testing
import os

@testable import RecallScreen

private let display = CGRect(x: 0, y: 0, width: 640, height: 384)
private let start = ContinuousClock.now
private let recall = "org.example.recall"
private let notes = RunningApp(processID: 50, bundleID: "org.example.notes")
private let tool = RunningApp(processID: 60, bundleID: "org.example.tool")
private let vault = RunningApp(processID: 70, bundleID: "org.example.vault")
private let unread = RunningApp(
    processID: 71,
    bundleID: "org.example.unread",
    insideBundleIDs: nil
)
private let vaultHelper = RunningApp(
    processID: 72,
    bundleID: "com.example.filler",
    insideBundleIDs: [vault.bundleID]
)
private let panelApp = RunningApp(processID: 80, bundleID: "com.apple.notificationcenterui")
private let panelWindow = OnScreenWindow(
    windowID: 15,
    processID: panelApp.processID,
    title: "",
    frame: display,
    layer: 21
)
private let recallApp = RunningApp(processID: 99, bundleID: recall)
private let rules = ExclusionList(
    bundleIDs: ["org.example.vault"],
    hosts: ["blocked.example"],
    privateWindowMarkers: ["Private Browsing"]
)

private func at(_ seconds: Double) -> ContinuousClock.Instant {
    start + .milliseconds(Int(seconds * 1_000))
}

private final class World: @unchecked Sendable {
    private let lock = NSLock()
    private var time = start
    private var reading: AppPresence.Reading?

    init(_ apps: [RunningApp]) { reading = .init(apps: apps) }

    var now: ContinuousClock.Instant { lock.withLock { time } }
    var seen: AppPresence.Reading? { lock.withLock { reading } }
    func set(_ seconds: Double) { lock.withLock { time = at(seconds) } }
    func show(_ reading: AppPresence.Reading) { lock.withLock { self.reading = reading } }
    func run(_ apps: [RunningApp]?, ownWindow: Bool = false) {
        lock.withLock { reading = apps.map { .init(apps: $0, ownWindowShown: ownWindow) } }
    }
}

private func presence(
    _ world: World,
    exclusions: ExclusionList = rules,
    trace: @escaping AppPresence.Trace = { _ in [] },
    stamp: @escaping AppPresence.Stamp = { _ in nil },
    isAlive: @escaping AppPresence.Life = { _ in true },
    parents: @escaping AppPresence.Parents = { _ in [] },
    programs: @escaping AppPresence.Programs = { [:] },
    leftOutPrograms: LeftOutPrograms = LeftOutPrograms(),
    refusesAll: Bool = false
) -> AppPresence {
    AppPresence(
        exclusions: exclusions,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { $0(world.seen) },
        trace: trace,
        stamp: stamp,
        isAlive: isAlive,
        parents: parents,
        programs: programs,
        leftOutPrograms: leftOutPrograms,
        refusesAll: refusesAll,
        now: { world.now }
    )
}

private let notesWindow = ScreenWindow(
    windowID: 11,
    processID: notes.processID,
    title: "Groceries",
    frame: CGRect(x: 100, y: 100, width: 200, height: 150)
)

private func survey(
    _ presence: AppPresence,
    at seconds: Double,
    apps: [RunningApp] = [notes],
    windows: [ScreenWindow] = [notesWindow],
    excepted: Set<UInt32> = [],
    browser: Int32? = nil,
    reads: BrowserWindowReads = BrowserWindowReads(),
    titles: WindowTitleReads = WindowTitleReads()
) {
    let listed = apps.map {
        ScreenApp(
            processID: $0.processID,
            bundleID: $0.bundleID,
            kind: $0.processID == browser ? .browser : .other
        )
    }
    presence.surveyed(
        AppPresence.Survey(
            apps: listed,
            windows: windows,
            exceptedWindowIDs: excepted,
            browserReads: reads,
            titleReads: titles
        ),
        at: at(seconds)
    )
}

private func watch(
    _ presence: AppPresence,
    _ world: World,
    through end: Int,
    during change: (Int) -> Void = { _ in }
) {
    for second in 0...end {
        world.set(Double(second))
        change(second)
        presence.look()
        survey(presence, at: Double(second))
    }
}

@Test func everyRunningAppIsNamedEvenWithoutAWindow() {
    let world = World([notes, tool, recallApp])
    let presence = presence(world)
    watch(presence, world, through: 10)

    let named = presence.bundleIDs(from: at(8), through: at(9))
    #expect(named == [notes.bundleID, tool.bundleID])
}

@Test func anUnreadAppRunningAroundThePictureLeavesItWithoutAnAppList() {
    for (first, last) in [(0, 20), (9, 9), (4, 4), (10, 20)] {
        let world = World([notes])
        let presence = presence(world)
        watch(presence, world, through: 20) { second in
            world.run((first...last).contains(second) ? [notes, unread] : [notes])
        }
        #expect(presence.bundleIDs(from: at(8), through: at(9)) == nil)
    }
}

@Test func anExcludedAppThatOnlyRunsStaysUnnamedAndRefusesNothing() {
    for (first, last) in [(0, 20), (9, 9), (4, 4), (10, 20)] {
        let world = World([notes])
        let presence = presence(world)
        watch(presence, world, through: 20) { second in
            let isRunning = (first...last).contains(second)
            world.run(isRunning ? [notes, vault, vaultHelper] : [notes])
            if second == first { presence.appChanged(vault) }
        }
        #expect(presence.bundleIDs(from: at(8), through: at(9)) == [notes.bundleID])
    }
}

private func vaultWindow(
    of app: RunningApp = vault,
    shown: Bool = true,
    layer: Int = 0,
    height: Double = 300,
    x: Double = 40,
    width: Double = 200
) -> ScreenWindow {
    ScreenWindow(
        windowID: 17,
        processID: app.processID,
        title: "",
        frame: CGRect(x: x, y: 0, width: width, height: height),
        isOnScreen: shown,
        layer: layer
    )
}

@Test(arguments: [vault, vaultHelper])
private func aWindowOfAnExcludedAppRefusesOnlyWhileItIsOnScreen(_ app: RunningApp) {
    let windows: [(ScreenWindow, Bool)] = [
        (vaultWindow(of: app), true),
        (vaultWindow(of: app, height: 20), true),
        (vaultWindow(of: app, layer: 25), true),
        (vaultWindow(of: app, layer: 101, height: 30), true),
        (vaultWindow(of: app, x: 5_000), true),
        (vaultWindow(of: app, shown: false), false),
        (vaultWindow(of: app, layer: 25, height: 48), false),
        (vaultWindow(of: app, layer: 25, height: 49), true),
        (vaultWindow(of: app, layer: 25, height: 37, width: 201), true),
    ]
    for (window, refuses) in windows {
        for second in [3.0, 8, 9] {
            let list = named(app: app) { presence, now in
                survey(
                    presence,
                    at: now,
                    apps: [notes, app],
                    windows: now == second ? [notesWindow, window] : [notesWindow]
                )
            }
            #expect(list == (refuses ? nil : [notes.bundleID]), "\(window) at \(second)")
        }
    }
}

@Test func anExcludedAppMayOpenMoveMinimizeAndQuitWithoutEnteringAPicture() throws {
    let world = World([notes, vault])
    let presence = presence(world)
    var refusals: [Int: ShareRefusal?] = [:]
    for second in 0...40 {
        world.set(Double(second))
        world.run(second < 30 ? [notes, vault] : [notes])
        presence.look()
        let window: ScreenWindow? =
            switch second {
            case 12..<16: vaultWindow()
            case 16..<20: vaultWindow(x: 3_000)
            case 20..<30: vaultWindow(shown: false)
            default: nil
            }
        survey(
            presence,
            at: Double(second),
            apps: second < 30 ? [notes, vault] : [notes],
            windows: [notesWindow] + [window].compactMap { $0 }
        )
        guard second >= 7 else { continue }
        let judged = presence.judged(try picture(at: Double(second)))
        refusals[second] = judged.refusal
        #expect(judged.frame.shareApps?.bundleIDs.contains(vault.bundleID) != true)
    }
    for second in [7, 9, 11, 28, 30, 39] { #expect(refusals[second] == .some(nil), "\(second)") }
    for second in 12...20 { #expect(refusals[second] == .excludedApp, "\(second)") }
}

@Test func aHelperOfAnExcludedAppRefusesEveryPictureWhileItRuns() throws {
    let world = World([notes, vaultHelper])
    let presence = presence(world)
    watch(presence, world, through: 12)
    var frame = try picture(at: 8)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, vaultHelper.processID]
    #expect(presence.judged(frame).refusal == .excludedApp)
}

@Test func aProcessStartedByAnExcludedAppOrNeverLookedUpRefusesToo() throws {
    let child = RunningApp(processID: 74, bundleID: "com.example.child")
    let traces: [(Set<String>?, ShareRefusal)] = [
        ([vault.bundleID], .excludedApp), (nil, .unreadable),
    ]
    for (origins, refusal) in traces {
        let world = World([notes])
        let presence = presence(world) { $0 == child.processID ? origins : [] }
        for second in 0...12 {
            world.set(Double(second))
            presence.look()
            survey(
                presence,
                at: Double(second),
                apps: [notes, child],
                windows: second == 7 ? [notesWindow, vaultWindow(of: child)] : [notesWindow]
            )
        }
        #expect(presence.judged(try picture(at: 8)).refusal == refusal)
        var drawn = try picture(at: 8)
        drawn.seenProcessIDs = [child.processID]
        #expect(presence.judged(drawn).refusal == refusal)
    }
}

@Test func anExcludedBrowserOffScreenRefusesNothing() {
    for shown in [true, false] {
        let list = named(app: vault) { presence, second in
            survey(
                presence,
                at: second,
                apps: [notes, vault],
                windows: [notesWindow, vaultWindow(shown: shown)],
                browser: vault.processID
            )
        }
        #expect(list == (shown ? nil : [notes.bundleID]))
    }
}

@Test func aProcessIsTracedThroughEveryParent() {
    let parents: [Int32: Int32] = [9: 8, 8: 7, 7: 1, 5: 0, 4: 4]
    let names: [Int32: Set<String>] = [9: [], 8: [], 7: [vault.bundleID], 5: [], 4: []]
    func traced(_ process: Int32) -> Set<String>? {
        ProcessOrigin.bundleIDs(
            of: process,
            inside: { names[$0] },
            parent: { parents[$0] ?? 0 }
        )
    }
    #expect(traced(9) == [vault.bundleID])
    #expect(traced(7) == [vault.bundleID])
    #expect(traced(5) == nil && traced(4) == nil && traced(3) == nil)
}

@Test func aProcessOfAnotherUserIsTracedToo() throws {
    #expect(ProcessOrigin.parent(of: getpid()) == getppid())
    #expect(ProcessOrigin.parent(of: -1) == 0)
    #expect(ProcessOrigin.isAlive(getpid()) && ProcessOrigin.isAlive(1))
    #expect(!ProcessOrigin.isAlive(Int32.max))
    let server = try #require(
        (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]])?
            .first { $0[kCGWindowOwnerName as String] as? String == "Window Server" }?[
                kCGWindowOwnerPID as String
            ] as? Int32
    )
    var traced = ProcessOrigin.bundleIDs(of: server)
    for _ in 0..<600 where traced == nil {
        Thread.sleep(forTimeInterval: 0.1)
        traced = ProcessOrigin.bundleIDs(of: server)
    }
    #expect(traced == [])
}

@Test func anAppThatQuitStopsCountingForPicturesDrawnLater() throws {
    for wasTraced in [true, false] {
        let world = World([notes])
        let ends = wasTraced ? 10.0 : 0
        let alive: AppPresence.Life = { $0 != tool.processID || world.now < at(ends) }
        let presence = presence(
            world,
            trace: { $0 == tool.processID && !alive($0) ? nil : [] },
            isAlive: alive
        )
        for second in 0...100 {
            world.set(Double(second))
            presence.look()
            survey(
                presence,
                at: Double(second),
                apps: wasTraced && second < 10 ? [notes, tool] : [notes]
            )
            guard second >= (wasTraced ? 10 : 16) else { continue }
            var frame = try picture(at: Double(second) - 1)
            frame.seenProcessIDs = [notes.processID, tool.processID]
            let refusal = presence.judged(frame).refusal
            if second >= 18 || (wasTraced && second >= 12) {
                #expect(refusal != .unreadable, "\(wasTraced) at \(second)")
            }
            if !wasTraced && second == 16 { #expect(refusal == .unreadable) }
        }
    }
}

@Test func aProgramWhoseFileIsGoneKeepsItsNames() throws {
    let programs = KnownPrograms()
    let file = URL(filePath: "/Lab/tool")
    func stamp(_ process: Int32, _ seconds: UInt64, _ name: String) -> ProgramStamp {
        ProgramStamp(processID: process, seconds: seconds, microseconds: 0, name: name)
    }
    func names(_ program: ProgramStamp?, _ file: URL?, _ read: Set<String>?) -> Set<String>? {
        programs.names(of: program, in: file) { _ in read }
    }
    let first = stamp(5, 100, "tool")
    #expect(names(first, nil, []) == nil)
    #expect(names(first, file, nil) == nil)
    #expect(names(first, file, [vault.bundleID]) == [vault.bundleID])
    #expect(names(first, nil, nil) == [vault.bundleID])
    #expect(names(first, file, nil) == nil)
    for other in [stamp(6, 100, "tool"), stamp(5, 101, "tool"), stamp(5, 100, "other")] {
        #expect(names(other, nil, nil) == nil)
    }
    #expect(names(nil, nil, []) == nil && names(nil, file, []) == [])
    #expect(names(first, file, []) == [vault.bundleID])
    #expect(names(first, nil, nil) == [vault.bundleID])
    let own = try #require(ProgramStamp(getpid()))
    #expect(own == ProgramStamp(getpid()) && own.seconds > 0 && !own.name.isEmpty)
}

@Test(arguments: [true, false])
private func aProcessThatEndedNeedsALookUpFromAfterThePicture(isLookedUpAfter: Bool) throws {
    let world = World([notes])
    let isAlive: AppPresence.Life = { $0 != tool.processID || world.now < at(8.5) }
    let presence = presence(world, trace: { isAlive($0) ? [] : nil }, isAlive: isAlive)
    var refusals: [Int: ShareRefusal?] = [:]
    for second in 0...16 {
        world.set(Double(second))
        presence.look()
        let isListed = second <= (isLookedUpAfter ? 8 : 7)
        survey(presence, at: Double(second), apps: isListed ? [notes, tool] : [notes])
        guard second >= 10 else { continue }
        for drawn in [7.5, 9.5] {
            var frame = try picture(at: drawn)
            frame.seenProcessIDs = [notes.processID, tool.processID]
            refusals[drawn == 7.5 ? 0 : second] = presence.judged(frame).refusal
        }
    }
    #expect((refusals[0] == .some(.unreadable)) == !isLookedUpAfter)
}

@Test func aSlowLookUpCountsFromWhenItWasAsked() throws {
    let world = World([notes])
    let presence = presence(
        world,
        trace: { process in
            guard process == tool.processID else { return [] }
            guard world.now < at(9.5) else { return nil }
            if world.now == at(8) { world.set(10) }
            return []
        },
        isAlive: { $0 != tool.processID || world.now < at(9.5) }
    )
    for second in 0...16 {
        world.set(Double(second))
        presence.look()
        survey(presence, at: Double(second), apps: second <= 8 ? [notes, tool] : [notes])
    }
    var frame = try picture(at: 9)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, tool.processID]
    #expect(presence.judged(frame).refusal == .unreadable)
}

@Test func aFailedLookUpCancelsAnOlderOne() throws {
    let world = World([notes])
    let presence = presence(
        world,
        trace: { process in
            process == tool.processID && world.now >= at(8) ? nil : []
        }
    )
    for second in 0...12 {
        world.set(Double(second))
        presence.look()
        survey(presence, at: Double(second), apps: [notes, tool])
    }
    var frame = try picture(at: 9)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, tool.processID]
    #expect(presence.judged(frame).refusal == .unreadable)
}

@Test func aProcessThatEndedButWasNotCollectedIsGone() throws {
    var process: pid_t = 0
    let path = "/usr/bin/true"
    var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
    defer { free(arguments[0]) }
    try #require(posix_spawn(&process, path, nil, nil, &arguments, nil) == 0)
    var ended = siginfo_t()
    #expect(waitid(P_PID, id_t(process), &ended, WEXITED | WNOWAIT) == 0)
    #expect(kill(process, 0) == 0)
    #expect(!ProcessOrigin.isAlive(process))
    #expect(waitpid(process, nil, 0) == process)
}

@Test(arguments: [true, false])
private func aNumberUsedAgainIsLookedUpAgain(isListed: Bool) throws {
    let world = World([notes])
    let presence = presence(
        world,
        trace: { $0 == tool.processID && world.now >= at(10) ? nil : [] },
        isAlive: { $0 != tool.processID || world.now < at(10) || world.now >= at(40) }
    )
    for second in 0...50 {
        world.set(Double(second))
        presence.look()
        let isThere = second < 10 || (isListed && second >= 40)
        survey(presence, at: Double(second), apps: isThere ? [notes, tool] : [notes])
        guard second == 30 || second == 50 else { continue }
        var frame = try picture(at: Double(second) - 1)
        frame.seenProcessIDs = [notes.processID, tool.processID]
        let refusal = presence.judged(frame).refusal
        #expect((refusal == .unreadable) == (second == 50))
    }
}

@Test func aProcessSeenOnlyInThePictureIsTracedBeforeItCounts() throws {
    let brief: Int32 = 75
    let answers: [(Set<String>?, ShareRefusal?)] = [
        ([], nil), ([vault.bundleID], .excludedApp), (nil, .unreadable),
    ]
    for (origins, refusal) in answers {
        let world = World([notes])
        let presence = presence(world) { $0 == brief ? origins : [] }
        watch(presence, world, through: 12)
        var frame = try picture(at: 8)
        #expect(presence.judged(frame).refusal == nil)
        frame.seenProcessIDs = [notes.processID, brief]
        #expect(presence.judged(frame).refusal == refusal)
    }
}

@Test func anAppListReturnsOnceTheUnreadAppHasBeenGoneForAWhile() {
    let world = World([notes])
    let presence = presence(world)
    watch(presence, world, through: 20) { world.run($0 < 3 ? [notes, unread] : [notes]) }

    #expect(presence.bundleIDs(from: at(7), through: at(7)) == nil)
    #expect(presence.bundleIDs(from: at(8), through: at(8)) == [notes.bundleID])
}

@Test func anUnreadAppThatOnlyShowsUpInANoticeStillCounts() {
    let world = World([notes])
    let presence = presence(world)
    watch(presence, world, through: 10) { if $0 == 9 { presence.appChanged(unread) } }
    #expect(presence.bundleIDs(from: at(8), through: at(8)) == nil)

    let unknown = AppPresenceNotice()
    watch(unknown.presence, unknown.world, through: 10) {
        if $0 == 6 { unknown.presence.appChanged(nil) }
    }
    #expect(unknown.presence.bundleIDs(from: at(8), through: at(8)) == nil)
}

private struct AppPresenceNotice {
    let world = World([notes])
    let presence: AppPresence
    init() { presence = RecallScreenTests.presence(world) }
}

@Test func helpersOfAnExcludedAppStayUnnamedToo() {
    let helper = RunningApp(processID: 73, bundleID: "org.example.vault.menu")
    let world = World([notes, helper, vaultHelper])
    let presence = presence(world)
    watch(presence, world, through: 10)
    #expect(presence.bundleIDs(from: at(8), through: at(8)) == [notes.bundleID])
}

@Test func anAppThatQuitJustBeforeThePictureIsStillNamed() {
    let world = World([notes])
    let presence = presence(world)
    watch(presence, world, through: 12) { world.run($0 < 6 ? [notes, tool] : [notes]) }

    #expect(presence.bundleIDs(from: at(9), through: at(9)) == [notes.bundleID, tool.bundleID])
}

@Test func anUnknownListOfRunningAppsMeansNoAppList() {
    for failing in [2, 6, 9] {
        let world = World([notes])
        let presence = presence(world)
        watch(presence, world, through: 10) { world.run($0 == failing ? nil : [notes]) }
        #expect(presence.bundleIDs(from: at(7), through: at(8)) == nil)
    }
    let empty = World([])
    let blind = presence(empty)
    watch(blind, empty, through: 10)
    #expect(blind.bundleIDs(from: at(7), through: at(8)) == nil)
}

@Test func aPictureNeedsAnswersFromBeforeAndAfterIt() {
    let world = World([notes])
    let presence = presence(world)
    #expect(presence.bundleIDs(from: at(0), through: at(0)) == nil)
    watch(presence, world, through: 10)

    #expect(presence.bundleIDs(from: at(4), through: at(4)) == nil)
    #expect(presence.bundleIDs(from: at(5), through: at(5)) != nil)
    #expect(presence.bundleIDs(from: at(10), through: at(10)) != nil)
    #expect(presence.bundleIDs(from: at(10), through: at(10.5)) == nil)
}

@Test func aLongSilenceMeansNoAppList() {
    let world = World([notes])
    let presence = presence(world)
    for second in [0.0, 1, 9, 10] {
        world.set(second)
        presence.look()
        survey(presence, at: second)
    }
    #expect(presence.bundleIDs(from: at(9), through: at(9)) == nil)
}

private let web = RunningApp(processID: 42, bundleID: "org.example.web")

private func webWindow(_ title: String = "Plain page", shown: Bool = false) -> ScreenWindow {
    ScreenWindow(
        windowID: 12,
        processID: web.processID,
        title: title,
        frame: CGRect(x: 0, y: 0, width: 400, height: 300),
        isOnScreen: shown
    )
}

private func page(_ address: String?, titles: [String]?) -> BrowserWindowReads {
    var reads = BrowserWindowReads()
    reads.addresses[12] = address
    reads.accessibilityTitles[12] = titles
    if address == nil { reads.unreadable.insert(12) }
    return reads
}

private func named(
    exclusions: ExclusionList = rules,
    app: RunningApp = web,
    during survey: (AppPresence, Double) -> Void
) -> Set<String>? {
    let world = World([notes, app])
    let presence = presence(world, exclusions: exclusions)
    for second in 0...10 {
        world.set(Double(second))
        presence.look()
        survey(presence, Double(second))
    }
    return presence.bundleIDs(from: at(8), through: at(8))
}

@Test func aBrowserWindowOnAnAllowedPageKeepsTheAppListOnScreenOrNot() {
    for shown in [true, false] {
        let list = named { presence, second in
            survey(
                presence,
                at: second,
                apps: [notes, web],
                windows: [notesWindow, webWindow(shown: shown)],
                excepted: shown ? [] : [12],
                browser: web.processID,
                reads: page("https://allowed.example/", titles: ["Plain page - Web"])
            )
        }
        #expect(list == [notes.bundleID, web.bundleID])
    }
}

private func namedWithExtraWindow(
    _ title: String = "Window",
    size: CGSize,
    shown: Bool,
    change: (inout BrowserWindowReads) -> Void = { $0.unreadable.insert(14) }
) -> Set<String>? {
    var extra = webWindow(title, shown: shown)
    extra.windowID = 14
    extra.frame = CGRect(origin: .zero, size: size)
    var main = webWindow(shown: true)
    main.frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
    var reads = page("https://allowed.example/", titles: ["Plain page - Web"])
    change(&reads)
    return named { presence, second in
        survey(
            presence,
            at: second,
            apps: [notes, web],
            windows: [notesWindow, main, extra],
            excepted: [14],
            browser: web.processID,
            reads: reads
        )
    }
}

private let tiny = CGSize(width: 66, height: 20)
private let strip = CGSize(width: 1_200, height: 190)

@Test func extraBrowserWindowsAreJudged() {
    for shown in [true, false] {
        #expect(namedWithExtraWindow(size: tiny, shown: shown) != nil)
        #expect(namedWithExtraWindow(size: strip, shown: shown) == nil)
        #expect(namedWithExtraWindow("Private Browsing", size: tiny, shown: shown) == nil)
    }
}

@Test func aKnownUnsafePageCountsWhateverTheWindowsShape() {
    let changes: [(inout BrowserWindowReads) -> Void] = [
        { $0.addresses[14] = "https://blocked.example/" },
        { $0.internalPages.insert(14) },
        { $0.sourceViews[14] = "https://allowed.example/" },
    ]
    for size in [tiny, strip] {
        for shown in [true, false] {
            for change in changes {
                let list = namedWithExtraWindow(size: size, shown: shown) {
                    change(&$0)
                    $0.accessibilityTitles[14] = ["Window - Web"]
                }
                #expect(list == nil)
            }
        }
    }
}

@Test func aPrivateBlockedInternalOrUnreadBrowserWindowMeansNoAppList() {
    var recorded = rules
    recorded.recordsPrivateWindows = true
    var ownPage = page(nil, titles: ["Plain page - Web"])
    ownPage.unreadable = []
    ownPage.internalPages = [12]
    var source = page(nil, titles: ["Plain page - Web"])
    source.unreadable = []
    source.sourceViews[12] = "https://allowed.example/"
    let unsafe = [
        ownPage,
        source,
        page("https://allowed.example/", titles: ["Plain page - Web (Private Browsing)"]),
        page("https://blocked.example/", titles: ["Plain page - Web"]),
        page("https://allowed.example/", titles: nil),
        page(nil, titles: ["Plain page - Web"]),
        BrowserWindowReads(unreadable: [12], trusted: false),
    ]
    for exclusions in [rules, recorded] {
        for reads in unsafe {
            for shown in [true, false] {
                let list = named(exclusions: exclusions) { presence, second in
                    survey(
                        presence,
                        at: second,
                        apps: [notes, web],
                        windows: [notesWindow, webWindow(shown: shown)],
                        browser: web.processID,
                        reads: reads
                    )
                }
                #expect(list == nil)
            }
        }
    }
}

@Test func aBrowserThatIsAlwaysPrivateMeansNoAppList() {
    var recorded = rules
    recorded.recordsPrivateWindows = true
    let onion = RunningApp(processID: web.processID, bundleID: "org.torproject.torbrowser")
    let list = named(exclusions: recorded, app: onion) { presence, second in
        survey(
            presence,
            at: second,
            apps: [notes, onion],
            windows: [notesWindow, webWindow()],
            browser: web.processID,
            reads: page("https://allowed.example/", titles: ["Plain page"])
        )
    }
    #expect(list == nil)
}

@Test func aWindowSeenAsPrivateStaysUnsafeUntilItCloses() {
    var titles = WindowTitleReads()
    titles.titles[12] = ["Plain page (Private Browsing)"]
    func list(closing: Double) -> Set<String>? {
        named { presence, second in
            survey(
                presence,
                at: second,
                apps: [notes, web],
                windows: second < closing
                    ? [notesWindow, webWindow(shown: second < 2)] : [notesWindow],
                titles: second < 2 ? titles : WindowTitleReads()
            )
        }
    }
    #expect(list(closing: 20) == nil)
    #expect(list(closing: 5) == nil)
    #expect(list(closing: 3) == [notes.bundleID, web.bundleID])
}

@Test func aWindowLeftOutOfTheVideoMeansNoAppList() {
    let list = named { presence, second in
        survey(
            presence,
            at: second,
            apps: [notes, web],
            windows: [notesWindow, webWindow(shown: true)],
            excepted: second == 5 ? [12] : []
        )
    }
    #expect(list == nil)
}

@Test func anExcludedAppOrAnotherRecallInTheListingMeansNoAppList() {
    let otherRecall = RunningApp(processID: web.processID, bundleID: recall)
    let excluded = RunningApp(processID: web.processID, bundleID: vault.bundleID)
    for app in [otherRecall, excluded] {
        let list = named { presence, second in
            survey(
                presence,
                at: second,
                apps: second == 5 ? [notes, app] : [notes],
                windows: second == 5 ? [notesWindow, webWindow(shown: true)] : [notesWindow]
            )
        }
        #expect(list == nil)
    }
}

@Test func failedOrMissingSurveysMeanNoAppList() {
    let failed = named { presence, second in
        if second == 6 {
            presence.surveyFailed(at: at(second))
        } else {
            survey(presence, at: second)
        }
    }
    #expect(failed == nil)
    let missing = named { presence, second in
        if second < 2 || second > 8 { survey(presence, at: second) }
    }
    #expect(missing == nil)
}

@Test func newsAboutOneAppNeverStandsInForTheWholeList() {
    let world = World([notes])
    let answers = Answers()
    let late = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { answers.hold($0) },
        parents: { _ in [] },
        programs: { [:] },
        now: { world.now }
    )
    for second in 0...8 {
        world.set(Double(second))
        late.look()
        if second < 8 { answers.give(.init(apps: [notes])) }
        survey(late, at: Double(second))
    }
    late.appChanged(tool)
    #expect(late.bundleIDs(from: at(8), through: at(8)) == nil)
    answers.give(.init(apps: [notes]))
    #expect(late.bundleIDs(from: at(8), through: at(8)) == [notes.bundleID, tool.bundleID])
}

private func lateAnswer(
    _ reading: AppPresence.Reading?,
    at arrival: Double = 10,
    noticeAt notice: Double? = nil
) -> AppPresence {
    let world = World([notes])
    let answers = Answers()
    let presence = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { answers.hold($0) },
        parents: { _ in [] },
        programs: { [:] },
        now: { world.now }
    )
    for second in 0...8 {
        world.set(Double(second))
        presence.look()
        if second < 8 { answers.give(.init(apps: [notes])) }
        survey(presence, at: Double(second))
    }
    let first = answers.take()
    if let notice {
        world.set(notice)
        presence.appChanged(tool)
    }
    world.set(arrival)
    for done in first { done(reading) }
    survey(presence, at: arrival)
    return presence
}

@Test func anAnswerCoversOnlyPicturesFromBeforeItWasAskedFor() {
    for notice in [nil, 8.1] {
        let presence = lateAnswer(.init(apps: [notes]), at: 8.2, noticeAt: notice)
        #expect(presence.bundleIDs(from: at(8), through: at(8)) != nil)
        #expect(presence.bundleIDs(from: at(8.1), through: at(8.1)) == nil)
    }
}

@Test func aSlowAnswerIsUnknownEvenWhenItLooksSafe() {
    for arrival in [8.3, 9, 10] {
        let presence = lateAnswer(.init(apps: [notes]), at: arrival)
        for time in [6.0, 7, 8, 9] {
            #expect(presence.bundleIDs(from: at(time), through: at(time)) == nil)
        }
    }
}

@Test func aLateUnsafeOrFailedAnswerRemovesEarlierAppLists() {
    for reading in [AppPresence.Reading(apps: [notes, unread]), nil] {
        let presence = lateAnswer(reading)
        #expect(presence.bundleIDs(from: at(7), through: at(7)) == nil)
        #expect(presence.bundleIDs(from: at(8), through: at(8)) == nil)
    }
}

@Test func aLateUnsafeAnswerAlsoCountsWhenItArrives() {
    let world = World([notes])
    let answers = Answers()
    let presence = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { answers.hold($0) },
        parents: { _ in [] },
        programs: { [:] },
        now: { world.now }
    )
    for second in 0...20 where !(10...12).contains(second) {
        world.set(Double(second))
        presence.look()
        survey(presence, at: Double(second))
        if second == 8 { continue }
        if second == 9 {
            let waiting = answers.take()
            world.set(12)
            for done in waiting { done(.init(apps: [notes, unread])) }
            survey(presence, at: 12)
            continue
        }
        answers.give(.init(apps: [notes]))
    }
    #expect(presence.bundleIDs(from: at(16), through: at(16)) == nil)
    #expect(presence.bundleIDs(from: at(18), through: at(18)) == [notes.bundleID])
}

private func stalled(
    unsafe: AppPresence.Reading,
    from began: Double,
    until ended: Double
) -> AppPresence {
    let world = World([notes])
    let answers = Answers()
    let presence = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { answers.hold($0) },
        parents: { _ in [] },
        programs: { [:] },
        now: { world.now }
    )
    for second in 0...30 {
        let time = Double(second)
        world.set(time)
        presence.look()
        survey(presence, at: time)
        guard time <= began || time >= ended else { continue }
        for done in answers.take() { done(time <= began ? unsafe : .init(apps: [notes])) }
    }
    return presence
}

@Test func answersThatAllArriveTogetherCannotVouchForTheTimeBeforeThem() {
    let readings = [
        AppPresence.Reading(apps: [notes, recallApp], ownWindowShown: true),
        AppPresence.Reading(apps: [notes, unread]),
    ]
    for reading in readings {
        for ended in [12.0, 14, 18] {
            let presence = stalled(unsafe: reading, from: 10, until: ended)
            for time in stride(from: 10.0, through: ended + 4.5, by: 0.5) {
                #expect(presence.bundleIDs(from: at(time), through: at(time)) == nil)
            }
            let later = at(ended + 5)
            #expect(presence.bundleIDs(from: later, through: later) == [notes.bundleID])
        }
    }
}

private func answeredLate(by delay: Double) -> [Double: Bool] {
    let world = World([notes])
    let answers = Answers()
    let presence = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { answers.hold($0) },
        parents: { _ in [] },
        programs: { [:] },
        now: { world.now }
    )
    var known: [Double: Bool] = [:]
    for second in 0...40 {
        let time = Double(second)
        world.set(time)
        presence.look()
        survey(presence, at: time)
        world.set(time + delay)
        let isUnsafe = (10...12).contains(second) || second >= 30
        answers.give(.init(apps: isUnsafe ? [notes, unread] : [notes]))
        known[time] = presence.bundleIDs(from: at(time), through: at(time)) != nil
        known[time + 0.2] = presence.bundleIDs(from: at(time + 0.2), through: at(time + 0.2)) != nil
    }
    return known
}

@Test func answersInARowCountOnlyForTheTimeTheyProve() {
    let prompt = answeredLate(by: 0.2)
    let slow = answeredLate(by: 0.3)
    for second in 0...40 {
        let time = Double(second)
        #expect(prompt[time] == ((6...9).contains(second) || (19...29).contains(second)))
        #expect(prompt[time + 0.2] == false)
        #expect(slow[time] == false)
    }
}

@Test func timeWithoutProofIsUnknownHoweverSafeTheAnswersAroundItAre() {
    for losses in [[10], [10, 11], [10, 14]] {
        let world = World([notes])
        let presence = presence(world)
        watch(presence, world, through: 30) { if losses.contains($0) { presence.lostTrack() } }
        let last = Double(losses.last ?? 0)
        for time in stride(from: 5.0, to: last + 5, by: 0.5) {
            #expect(presence.bundleIDs(from: at(time), through: at(time)) == nil)
        }
        #expect(presence.bundleIDs(from: at(last + 5), through: at(last + 5)) == [notes.bundleID])
    }
}

@Test func aLongTurnOfTheMainThreadIsAStall() {
    let limit = 0.1
    #expect(MainThreadTurns.longestTurn == .milliseconds(100))
    var turns = MainThreadTurns(from: at(0))
    #expect(turns.reached(.beforeTimers, at: at(limit)) == nil)
    #expect(turns.reached(.beforeTimers, at: at(1)) != nil)
    #expect(turns.reached(.beforeWaiting, at: at(1.1)) == nil)
    #expect(turns.reached(.afterWaiting, at: at(60)) == nil)
    #expect(turns.reached(.beforeTimers, at: at(60.1)) == nil)
    #expect(turns.reached(.beforeWaiting, at: at(60.5)) != nil)
    var started = MainThreadTurns(from: at(0))
    #expect(started.reached(.beforeTimers, at: at(3)) != nil)
}

@Test func sleepWakeAndUserSwitchingLoseTheProof() {
    #expect(
        Set(AppPresenceWatch.interruptions) == [
            NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
    )
    for name in AppPresenceWatch.interruptions + AppPresenceWatch.changes {
        let world = World([notes])
        let presence = presence(world)
        let center = NotificationCenter()
        let watching = AppPresenceWatch(presence, center: center, runLoop: CFRunLoopGetCurrent())
        watch(presence, world, through: 20) { second in
            if second == 10 { center.post(name: name, object: nil) }
        }
        #expect(presence.bundleIDs(from: at(10), through: at(10)) == nil)
        #expect(presence.bundleIDs(from: at(14), through: at(14)) == nil)
        #expect(presence.bundleIDs(from: at(16), through: at(16)) != nil)
        watching.stop()
    }
}

@Test func watchingStartsWithoutProofAndEndsWhenStopped() {
    let world = World([notes])
    let presence = presence(world)
    let center = NotificationCenter()
    var watching: AppPresenceWatch?
    watch(presence, world, through: 20) { second in
        if second == 6 {
            watching = AppPresenceWatch(presence, center: center, runLoop: CFRunLoopGetCurrent())
        }
        if second == 12 {
            watching?.stop()
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
    }
    #expect(presence.bundleIDs(from: at(8), through: at(8)) == nil)
    #expect(presence.bundleIDs(from: at(13), through: at(13)) != nil)
}

private enum Work: CaseIterable { case block, timer, lateObserver, earlyObserver }

private func longestStall(during work: Work) async -> Duration? {
    await withCheckedContinuation { finished in
        let thread = Thread {
            let loop: CFRunLoop = CFRunLoopGetCurrent()
            let stalls = Stalls()
            let watching = MainThreadWatch(on: loop) { stalls.add($0) }
            let soon = CFAbsoluteTimeGetCurrent() + 0.05
            var hasWorked = false
            let slow = {
                guard !hasWorked else { return }
                hasWorked = true
                Thread.sleep(forTimeInterval: 0.6)
            }
            let keepAlive = CFRunLoopTimerCreateWithHandler(nil, soon, 0.05, 0, 0) { _ in
                if work == .timer { slow() }
            }
            CFRunLoopAddTimer(loop, keepAlive, .commonModes)
            switch work {
            case .block:
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { slow() }
            case .timer:
                break
            case .lateObserver, .earlyObserver:
                let observer = CFRunLoopObserverCreateWithHandler(
                    nil,
                    CFRunLoopActivity.beforeWaiting.rawValue,
                    true,
                    work == .lateObserver ? 2_000_000 : -2_000_000
                ) { _, _ in slow() }
                CFRunLoopAddObserver(loop, observer, .commonModes)
            }
            CFRunLoopRunInMode(.defaultMode, 1.5, false)
            watching.stop()
            finished.resume(returning: stalls.longest)
        }
        thread.start()
    }
}

private final class Stalls: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Duration] = []
    var longest: Duration? { lock.withLock { all.max() } }
    func add(_ stall: Duration) { lock.withLock { all.append(stall) } }
}

@Test func everyKindOfWorkOnTheThreadIsTimed() async throws {
    for work in Work.allCases {
        let longest = try #require(await longestStall(during: work), "\(work)")
        #expect(longest >= .milliseconds(600), "\(work)")
    }
}

@Test func aHelperCountsAsTheAppItIsInside() {
    let bundles = EnclosingBundles(
        identify: { app in
            ["Vault.app": vault.bundleID, "Tool.app": tool.bundleID][app.lastPathComponent]
        },
        reads: TimedReads(longest: .seconds(60))
    )
    func inside(_ path: String) -> Set<String>? {
        bundles.bundleIDs(of: URL(filePath: path), process: 73)
    }
    #expect(inside("/Lab/Vault.app/Contents/Resources/helper") == [vault.bundleID])
    #expect(
        inside("/Lab/Vault.app/Contents/Tool.app/Contents/MacOS/x") == [
            vault.bundleID, tool.bundleID,
        ]
    )
    #expect(inside("/Lab/helper") == [])
    #expect(inside("/Lab/Vault.app/Contents/Gone.app/Contents/MacOS/x") == nil)
    #expect(bundles.bundleIDs(of: nil, process: 73) == nil)

    func namedWithHelper(inside bundleID: String?) -> Set<String>? {
        let helper = RunningApp(processID: 73, bundleID: "", insideBundleIDs: bundleID.map { [$0] })
        let world = World([notes, helper])
        let presence = presence(world)
        watch(presence, world, through: 10)
        return presence.bundleIDs(from: at(8), through: at(8))
    }
    #expect(namedWithHelper(inside: vault.bundleID) == [notes.bundleID])
    #expect(namedWithHelper(inside: nil) == nil)
    #expect(namedWithHelper(inside: tool.bundleID) == [notes.bundleID, tool.bundleID])
}

@Test func aSlowSurveyCannotVouchForTheTimeBeforeItFinished() {
    let world = World([notes])
    let presence = presence(world)
    for second in 0...30 {
        world.set(Double(second))
        presence.look()
        if (11...14).contains(second) { continue }
        survey(
            presence,
            at: second == 15 ? 10.5 : Double(second),
            excepted: second <= 10 ? [11] : []
        )
    }
    for time in [11.0, 14, 16, 19.5] {
        #expect(presence.bundleIDs(from: at(time), through: at(time)) == nil)
    }
    #expect(presence.bundleIDs(from: at(20), through: at(20)) == [notes.bundleID])
}

@Test func aSlowSurveyCoversOnlyPicturesFromBeforeItStarted() {
    for excepted in [Set<UInt32>(), [11]] {
        let world = World([notes])
        let presence = presence(world)
        for second in 0...20 {
            world.set(Double(second))
            presence.look()
            if (9...11).contains(second) { continue }
            survey(
                presence,
                at: second == 12 ? 8.5 : Double(second),
                excepted: second == 12 ? excepted : []
            )
            if second == 12 {
                #expect(presence.bundleIDs(from: at(9), through: at(9)) == nil)
                #expect(
                    (presence.bundleIDs(from: at(8.5), through: at(8.5)) != nil)
                        == excepted.isEmpty
                )
            }
        }
        #expect((presence.bundleIDs(from: at(16), through: at(16)) != nil) == excepted.isEmpty)
        #expect(presence.bundleIDs(from: at(18), through: at(18)) != nil)
    }
}

private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable (AppPresence.Reading?) -> Void] = []
    func hold(_ done: @escaping @Sendable (AppPresence.Reading?) -> Void) {
        lock.withLock { waiting.append(done) }
    }
    func take() -> [@Sendable (AppPresence.Reading?) -> Void] {
        lock.withLock {
            defer { waiting = [] }
            return waiting
        }
    }
    func give(_ reading: AppPresence.Reading) {
        for done in take() { done(reading) }
    }
}

@Test func aSurveyReportsWhatItSawToTheRunningAppHistory() {
    let world = World([notes])
    let presence = presence(world)
    var checked = CaptureSurvey(
        exclusions: rules,
        recordingEvidence: true,
        ownProcessID: recallApp.processID,
        processBundleID: recall
    )
    checked.presence = presence
    let excluded = ScreenApp(processID: vault.processID, bundleID: vault.bundleID)
    for second in 0...20 {
        world.set(Double(second))
        presence.look()
        _ = checked.plan(
            apps: second == 12 ? [excluded] : [],
            windows: second == 12 ? [vaultWindow()] : [],
            listedAt: at(Double(second))
        )
    }
    #expect(presence.bundleIDs(from: at(11), through: at(11)) == nil)
    #expect(presence.bundleIDs(from: at(18), through: at(18)) == [notes.bundleID])
}

@Test func recallItselfIsAllowedOnlyWhileNoneOfItsWindowsIsShown() {
    let world = World([notes, recallApp])
    let presence = presence(world)
    watch(presence, world, through: 20) {
        world.run([notes, recallApp], ownWindow: $0 == 12)
    }
    #expect(presence.bundleIDs(from: at(8), through: at(8)) == nil)

    let quiet = World([notes, recallApp])
    let calm = RecallScreenTests.presence(quiet)
    watch(calm, quiet, through: 20)
    #expect(calm.bundleIDs(from: at(8), through: at(8)) == [notes.bundleID])
}

private func shared(
    _ world: World,
    panelAt panel: Set<Int> = [],
    during change: (Int) -> Void = { _ in }
) async -> [VisibleApps?] {
    await pictures(world, panelAt: panel, during: change).map(\.shareApps)
}

private func pictures(
    _ world: World,
    panelAt panel: Set<Int> = [],
    during change: (Int) -> Void = { _ in }
) async -> [ScreenFrame] {
    let guarded = presence(world)
    let listed = OnScreenWindow(
        windowID: notesWindow.windowID,
        processID: notes.processID,
        title: notesWindow.title,
        frame: notesWindow.frame
    )
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: rules,
        ledger: FrameLedger(),
        presence: guarded,
        listWindows: {
            let isShown = panel.contains { at(Double($0)) == world.now }
            return isShown ? [panelWindow, listed] : [listed]
        },
        now: { world.now }
    )
    let plan = CaptureFilterPlan.make(
        apps: [
            ScreenApp(processID: notes.processID, bundleID: notes.bundleID),
            ScreenApp(processID: panelApp.processID, bundleID: panelApp.bundleID),
        ],
        windows: [notesWindow],
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        recordingEvidence: true
    )
    world.set(0)
    guarded.look()
    survey(guarded, at: 0)
    await flow.started(plan: plan, displays: [1])
    var out: [ScreenFrame] = []
    for second in 1...14 {
        world.set(Double(second))
        change(second)
        var frame = squareFrame(x: second * 20, at: Double(second))
        frame.heldAt = at(Double(second))
        _ = flow.arrived(frame, onDisplayAt: display)
        survey(guarded, at: Double(second))
        out += await flow.surveyed(startedAt: at(Double(second)), plan: plan, displays: [1]) { _ in
            true
        }.released
    }
    return out
}

@Test func aSystemPanelOnScreenMeansNoAppListEvenBetweenSurveys() async throws {
    let lists = await shared(World([notes, panelApp]), panelAt: [7])

    try #require(lists.count == 14)
    #expect(lists[5] != nil)
    #expect(lists[6] == nil && lists[7] == nil)
    #expect(lists[8] != nil)
}

@Test func aSystemPanelCountsOnlyWhileItIsOnScreen() {
    let frames = [
        CGRect(x: 0, y: 0, width: 1_200, height: 800), CGRect(x: 8, y: 47, width: 180, height: 180),
    ]
    for (bundleID, layer) in [
        ("com.apple.notificationcenterui", 21), ("com.apple.notificationcenterui", -2_147_483_601),
        ("com.apple.UserNotificationCenter", 8), ("com.apple.chrono.WidgetRenderer-Activities", 25),
        ("com.apple.PIPAgent", 3),
    ] {
        for (frame, shown) in [(frames[0], true), (frames[1], true), (frames[0], false)] {
            let app = RunningApp(processID: panelApp.processID, bundleID: bundleID)
            let list = named(app: app) { presence, second in
                let window = ScreenWindow(
                    windowID: 15,
                    processID: app.processID,
                    title: "",
                    frame: frame,
                    isOnScreen: shown || second < 2,
                    layer: layer
                )
                survey(presence, at: second, apps: [notes, app], windows: [notesWindow, window])
            }
            #expect((list == nil) == shown)
        }
    }
}

@Test func savedPicturesNameWindowlessAppsSoLaterRulesCanFindThem() async throws {
    let lists = await shared(World([notes, tool, recallApp]))

    try #require(lists.count == 14)
    #expect(lists.prefix(4).allSatisfy { $0 == nil })
    for list in lists.dropFirst(4) {
        #expect(list?.bundleIDs == [panelApp.bundleID, notes.bundleID, tool.bundleID])
    }
}

@Test func savedPicturesLoseTheirAppListWhileAnUnreadAppRuns() async throws {
    let world = World([notes])
    let lists = await shared(world) { world.run($0 == 7 ? [notes, unread] : [notes]) }

    try #require(lists.count == 14)
    #expect(lists[4] != nil && lists[5] != nil)
    #expect(lists[6...11].allSatisfy { $0 == nil })
    #expect(lists[12] != nil)
}

@Test func aRefusedPictureKeepsTheAppsSeenInItWithoutTheReason() async throws {
    let world = World([notes])
    let frames = await pictures(world) { world.run($0 == 7 ? [notes, vault, unread] : [notes]) }

    try #require(frames.count == 14)
    for frame in frames[6...11] {
        #expect(frame.shareApps == nil)
        #expect(frame.seenApps?.bundleIDs.contains(notes.bundleID) == true)
        #expect(frame.seenApps?.bundleIDs.contains(vault.bundleID) == false)
    }
    for frame in frames where frame.shareApps != nil { #expect(frame.seenApps == nil) }

    let withPanel = await pictures(World([notes, panelApp]), panelAt: [7])
    try #require(withPanel.count == 14)
    #expect(withPanel[6].shareApps == nil)
    #expect(withPanel[6].seenApps?.bundleIDs.contains(notes.bundleID) == true)
}

@Test func aRefusedPictureNamesTheAppAHelperInItIsInside() throws {
    let suite = "com.example.suite"
    let helper = RunningApp(
        processID: 61,
        bundleID: "org.example.helper",
        insideBundleIDs: [suite]
    )
    let world = World([notes, helper, recallApp])
    let presence = presence(world)
    watch(presence, world, through: 5)
    var frame = try picture(at: 4)
    frame.seenProcessIDs = [helper.processID, notes.processID, recallApp.processID]
    let judged = presence.judged(frame)
    #expect(judged.refusal != nil && judged.frame.shareApps == nil)
    #expect(judged.frame.seenApps?.bundleIDs == [suite, helper.bundleID, notes.bundleID])
}

@Test func anAppInAWindowIsNeverCutFromAFullList() throws {
    let presence = presence(World([notes]))
    let background = (0..<CoverageLimits.maxVisibleApps).map { "com.example.app\($0)" }
    var frame = try picture(at: 4)
    frame.shareApps = nil
    frame.seenApps = VisibleApps.fitting(
        first: ["us.example.visible"],
        then: Set(background),
        browserWindows: 0
    )
    frame.seenInWindows = ["us.example.visible"]
    let helper = RunningApp(
        processID: 61,
        bundleID: "org.example.helper",
        insideBundleIDs: ["com.example.suite"]
    )
    presence.appChanged(helper)
    frame.seenProcessIDs = [helper.processID]
    let seen = try #require(presence.judged(frame).frame.seenApps)
    #expect(seen.isWellFormed && seen.bundleIDs.count == CoverageLimits.maxVisibleApps)
    #expect(seen.bundleIDs.contains("us.example.visible"))
    #expect(seen.bundleIDs.contains("com.example.suite"))
}

@Test func anAppThatCannotBeReadIsNotReadAgainAtEveryLook() throws {
    let clock = World([])
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let bundles = EnclosingBundles(
        identify: { _ in
            let count = reads.withLock {
                $0 += 1
                return $0
            }
            return count <= 2 ? nil : vault.bundleID
        },
        now: { clock.now },
        reads: TimedReads(longest: .seconds(60))
    )
    let program = URL(fileURLWithPath: "/tmp/Vault.app/Contents/MacOS/Vault")
    clock.set(0)
    #expect(bundles.bundleIDs(of: program, process: 1) == nil)
    for (second, count) in [(1.0, 1), (3, 2), (32, 2)] {
        clock.set(second)
        #expect(bundles.bundleIDs(of: program, process: 1) == nil)
        #expect(reads.withLock { $0 } == count)
    }
    clock.set(34)
    #expect(bundles.bundleIDs(of: program, process: 1) == [vault.bundleID])
}

@Test func manySlowAppsHoldNoCheckUpAndAreAllLookedUpInTime() throws {
    let time = OSAllocatedUnfairLock(initialState: start)
    let traced = OSAllocatedUnfairLock(initialState: [Int32]())
    let presence = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { $0(.init(apps: [notes])) },
        trace: { process in
            let isNew = traced.withLock { seen in
                defer { seen.append(process) }
                return !seen.contains(process)
            }
            if isNew { time.withLock { $0 += .milliseconds(100) } }
            return []
        },
        parents: { _ in [] },
        programs: { [:] },
        now: { time.withLock { $0 } }
    )
    let processes = (0..<40).map { Int32(1_000 + $0) } + [notes.processID]
    let apps = processes.map { ScreenApp(processID: $0, bundleID: "org.example.app\($0)") }
    func survey() -> Duration {
        let began = time.withLock { $0 }
        presence.surveyed(
            AppPresence.Survey(
                apps: apps,
                windows: [notesWindow],
                exceptedWindowIDs: [],
                browserReads: BrowserWindowReads(),
                titleReads: WindowTitleReads()
            ),
            at: began
        )
        return time.withLock { $0 } - began
    }
    #expect(survey() <= AppPresence.longestLookup + .milliseconds(100))
    #expect(traced.withLock { $0.first } == notes.processID)
    #expect(traced.withLock { Set($0).count } < 5)
    for _ in 0..<40 { #expect(survey() <= AppPresence.longestLookup + .milliseconds(100)) }
    #expect(traced.withLock { Set($0) } == Set(processes))
}

@Test func aLookUpOlderThanAMinuteNoLongerCounts() throws {
    let world = World([notes])
    let second = OSAllocatedUnfairLock(initialState: 0.0)
    let presence = presence(world) { process in
        let now = second.withLock { $0 }
        guard process != vaultHelper.processID else { return now > 0 ? [vault.bundleID] : [] }
        if now > 0 { world.set(now + 0.3) }
        return []
    }
    for step in 0...59 {
        second.withLock { $0 = Double(step) }
        world.set(Double(step))
        presence.look()
        survey(presence, at: Double(step), apps: [notes, vaultHelper])
    }
    var frame = try picture(at: 57)
    frame.seenProcessIDs = [vaultHelper.processID]
    #expect(presence.judged(frame).refusal == nil)
    world.set(60.5)
    presence.look()
    #expect(presence.judged(frame).refusal == .excludedApp)
}

@Test(arguments: [false, true])
func aCleanLookUpCountsOnlyForTheProgramItWasMadeFor(_ changes: Bool) throws {
    let world = World([notes])
    let second = OSAllocatedUnfairLock(initialState: 0.0)
    let isChanged: @Sendable () -> Bool = { changes && second.withLock { $0 } >= 10 }
    let presence = presence(
        world,
        trace: { process in
            guard process != tool.processID else { return isChanged() ? [vault.bundleID] : [] }
            let now = second.withLock { $0 }
            if now > 0 { world.set(now + 0.3) }
            return []
        },
        stamp: { process in
            let name = process == tool.processID && isChanged() ? "helper" : "tool"
            return ProgramStamp(processID: process, seconds: 1, microseconds: 0, name: name)
        }
    )
    for step in 0...20 {
        second.withLock { $0 = Double(step) }
        world.set(Double(step))
        presence.look()
        survey(presence, at: Double(step), apps: [notes, tool])
    }
    var frame = try picture(at: 17)
    frame.seenProcessIDs = [tool.processID]
    #expect(presence.judged(frame).refusal == (changes ? .excludedApp : nil))
}

private let child: Int32 = 74

private func surveyed(
    _ presence: AppPresence,
    at seconds: Double,
    childOf parent: Int32?,
    isVaultOpen: Bool = false
) {
    var apps = [ScreenApp(processID: notes.processID, bundleID: notes.bundleID, kind: .other)]
    if isVaultOpen {
        apps.append(
            ScreenApp(processID: vault.processID, bundleID: vault.bundleID, kind: .other)
        )
    }
    if let parent {
        apps.append(
            ScreenApp(
                processID: child,
                bundleID: "com.example.child",
                parentProcessID: parent,
                kind: .other
            )
        )
    }
    presence.surveyed(
        AppPresence.Survey(
            apps: apps,
            windows: [notesWindow],
            exceptedWindowIDs: [],
            browserReads: BrowserWindowReads(),
            titleReads: WindowTitleReads()
        ),
        at: at(seconds)
    )
}

private func started(_ seconds: UInt64) -> ProgramStamp {
    ProgramStamp(processID: child, seconds: seconds, microseconds: 0, name: "tool")
}

@Test(arguments: [true, false], [true, false])
func aProgramOfALeftOutAppBelongsToItForAsLongAsItRuns(
    _ isListedChild: Bool,
    _ isUsedAgain: Bool
) throws {
    let world = World([notes])
    let presence = presence(
        world,
        trace: { $0 == child && !isListedChild && world.now < at(10) ? [vault.bundleID] : [] },
        stamp: { process in
            guard process == child else { return nil }
            return started(isUsedAgain && world.now >= at(20) ? 2 : 1)
        }
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        let isVaultOpen = second < 10
        surveyed(
            presence,
            at: Double(second),
            childOf: isListedChild && isVaultOpen ? vault.processID : 1,
            isVaultOpen: isVaultOpen
        )
        guard [12, 25, 130].contains(second) else { continue }
        var frame = try picture(at: Double(second) - 2)
        #expect(presence.judged(frame).refusal == nil, "\(second)")
        frame.seenProcessIDs = [notes.processID, child]
        let isRefused = second < 130 || !isUsedAgain
        #expect(presence.judged(frame).refusal == (isRefused ? .excludedApp : nil), "\(second)")
    }
}

@Test func aProgramOfALeftOutAppIsStillKnownAfterRecordingStartsAgain() throws {
    let nothing = ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: [])
    let cases: [(ExclusionList, ShareRefusal?)] = [(rules, .excludedApp), (nothing, nil)]
    for (exclusions, refusal) in cases {
        let world = World([notes])
        let programs = LeftOutPrograms()
        let before = presence(world, stamp: { _ in started(1) }, leftOutPrograms: programs)
        surveyed(before, at: 0, childOf: vault.processID, isVaultOpen: true)
        let after = presence(
            world,
            exclusions: exclusions,
            stamp: { _ in started(1) },
            leftOutPrograms: programs
        )
        for second in 100...112 {
            world.set(Double(second))
            after.look()
            surveyed(after, at: Double(second), childOf: 1)
        }
        var frame = try picture(at: 109)
        #expect(after.judged(frame).refusal == nil)
        frame.seenProcessIDs = [notes.processID, child]
        #expect(after.judged(frame).refusal == refusal)
    }
}

@Test(arguments: [true, false])
func whatAProgramOfALeftOutAppStartsBelongsToItToo(_ isSameProgram: Bool) throws {
    let world = World([notes])
    let programs = LeftOutPrograms()
    let starter: Int32 = 73
    programs.add([
        starter: LeftOutPrograms.Found(program: started(1), bundleIDs: [vault.bundleID])
    ])
    let presence = presence(
        world,
        stamp: { started($0 == starter && !isSameProgram ? 2 : 1) },
        isAlive: { $0 != starter || world.now < at(6) },
        parents: { $0 == child && world.now < at(6) ? [starter] : [] },
        leftOutPrograms: programs
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        surveyed(presence, at: Double(second), childOf: 1)
    }
    var frame = try picture(at: 128)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, child]
    #expect(presence.judged(frame).refusal == (isSameProgram ? .excludedApp : nil))
}

@Test func aFailedLookupAndAMissingStartTimeForgetNoParent() throws {
    let world = World([notes])
    let programs = LeftOutPrograms()
    let starter: Int32 = 73
    programs.add([starter: LeftOutPrograms.Found(program: nil, bundleIDs: [vault.bundleID])])
    let presence = presence(
        world,
        trace: { $0 == child && world.now < at(6) ? nil : [] },
        isAlive: { $0 != starter || world.now < at(6) },
        parents: { $0 == child && world.now < at(6) ? [starter] : [] },
        leftOutPrograms: programs
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        surveyed(presence, at: Double(second), childOf: 1)
    }
    var frame = try picture(at: 128)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, child]
    #expect(presence.judged(frame).refusal == .excludedApp)
}

@Test func aParentThatEndsDuringTheLookupStillCounts() throws {
    let world = World([notes])
    let programs = LeftOutPrograms()
    let starter: Int32 = 73
    programs.add([starter: LeftOutPrograms.Found(program: nil, bundleIDs: [vault.bundleID])])
    let hasEnded = OSAllocatedUnfairLock(initialState: false)
    let presence = presence(
        world,
        trace: { process in
            if process == child { hasEnded.withLock { $0 = true } }
            return []
        },
        isAlive: { $0 != starter || !hasEnded.withLock { $0 } },
        parents: { $0 == child && !hasEnded.withLock { $0 } ? [starter] : [] },
        leftOutPrograms: programs
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        surveyed(presence, at: Double(second), childOf: 1)
    }
    var frame = try picture(at: 128)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, child]
    #expect(presence.judged(frame).refusal == .excludedApp)
}

@Test func aProgramFoundInOneRoundMarksWhatItStartedInTheSameRound() throws {
    let world = World([notes])
    let starter: Int32 = 73
    let presence = presence(
        world,
        trace: { $0 == starter ? [vault.bundleID] : [] },
        isAlive: { $0 != starter || world.now < at(1) },
        parents: { $0 == child && world.now < at(1) ? [starter] : [] }
    )
    let starterWindow = ScreenWindow(
        windowID: 12,
        processID: starter,
        title: "Notes",
        frame: CGRect(x: 100, y: 100, width: 200, height: 150)
    )
    let tools = [starter, child].map {
        RunningApp(processID: $0, bundleID: "com.example.tool\($0)")
    }
    survey(presence, at: 0, apps: [notes] + tools, windows: [notesWindow, starterWindow])
    for second in 1...130 {
        world.set(Double(second))
        presence.look()
        surveyed(presence, at: Double(second), childOf: 1)
    }
    var frame = try picture(at: 128)
    #expect(presence.judged(frame).refusal == nil)
    frame.seenProcessIDs = [notes.processID, child]
    #expect(presence.judged(frame).refusal == .excludedApp)
}

private let session: Int32 = 75

private func afterASession(
    parent: @escaping @Sendable (ContinuousClock.Instant) -> Int32 = { $0 < at(10) ? 73 : 1 },
    listed: @escaping @Sendable (ContinuousClock.Instant) -> [Int32: Int32]? = { time in
        if time < at(10) { return [73: vault.processID, session: 73] }
        if time < at(20) { return [session: 1] }
        return [session: 1, child: session]
    }
) -> AppPresence {
    let world = World([notes])
    let presence = presence(
        world,
        stamp: { ProgramStamp(processID: $0, seconds: 1, microseconds: 0, name: "tool") },
        isAlive: { ![73, vault.processID].contains($0) || world.now < at(10) },
        parents: { process in
            switch process {
            case session: parent(world.now) > 1 ? [parent(world.now)] : []
            case child: world.now >= at(20) && world.now < at(30) ? [session] : []
            default: []
            }
        },
        programs: { listed(world.now) }
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        surveyed(presence, at: Double(second), childOf: 1, isVaultOpen: second < 10)
    }
    return presence
}

private func refusal(
    from presence: AppPresence,
    at seconds: Double,
    seeing process: Int32
) throws -> ShareRefusal? {
    var frame = try picture(at: seconds)
    frame.seenProcessIDs = [notes.processID, process]
    return presence.judged(frame).refusal
}

@Test func aProgramWithoutAWindowIsRememberedBeforeItStartsOneWithAWindow() throws {
    let presence = afterASession()
    #expect(try refusal(from: presence, at: 128, seeing: child) == .excludedApp)
    #expect(try refusal(from: presence, at: 128, seeing: notes.processID) == nil)
}

@Test func aShellWithoutAStartTimePassesOnWhatItBelongsTo() throws {
    let world = World([notes])
    let shell: Int32 = 73
    let presence = presence(
        world,
        stamp: { process in
            guard process != shell else { return nil }
            return ProgramStamp(processID: process, seconds: 1, microseconds: 0, name: "tool")
        },
        isAlive: { process in
            if process == vault.processID { return world.now < at(10) }
            return process != shell || world.now < at(30)
        },
        parents: { process in
            let time = world.now
            if process == shell, time < at(10) { return [vault.processID] }
            if process == session, time >= at(20), time < at(30) { return [shell] }
            if process == child, time >= at(40), time < at(50) { return [session] }
            return []
        },
        programs: {
            let time = world.now
            if time < at(10) { return [shell: vault.processID] }
            if time < at(20) { return [shell: 1] }
            if time < at(30) { return [shell: 1, session: shell] }
            return [session: 1, child: session]
        }
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        surveyed(presence, at: Double(second), childOf: 1, isVaultOpen: second < 10)
    }
    #expect(try refusal(from: presence, at: 128, seeing: child) == .excludedApp)
    #expect(try refusal(from: presence, at: 128, seeing: notes.processID) == nil)
}

@Test func manyLooksInARowReadTheProgramsOnce() {
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let world = World([notes])
    let programs = LeftOutPrograms()
    programs.add([session: LeftOutPrograms.Found(program: nil, bundleIDs: [vault.bundleID])])
    let presence = presence(
        world,
        programs: {
            reads.withLock { $0 += 1 }
            return [:]
        },
        leftOutPrograms: programs
    )
    for _ in 0..<20 { presence.look() }
    #expect(reads.withLock { $0 } == 1)
    world.set(2)
    presence.look()
    #expect(reads.withLock { $0 } == 2)
}

@Test func aProgramIsAlsoRememberedBetweenTwoListsOfWindows() throws {
    let world = World([notes])
    let presence = presence(
        world,
        stamp: { ProgramStamp(processID: $0, seconds: 1, microseconds: 0, name: "tool") },
        isAlive: { $0 != vault.processID || world.now < at(50) },
        parents: { process in
            let time = world.now
            if process == session, time >= at(20), time < at(40) { return [vault.processID] }
            if process == child, time >= at(100), time < at(110) { return [session] }
            return []
        },
        programs: {
            let time = world.now
            if time < at(20) { return [:] }
            if time < at(40) { return [session: vault.processID] }
            if time < at(100) { return [session: 1] }
            return [session: 1, child: session]
        }
    )
    for second in 0...130 {
        world.set(Double(second))
        presence.look()
        guard second == 0 || second == 60 || second >= 90 else { continue }
        surveyed(presence, at: Double(second), childOf: 1, isVaultOpen: second == 0)
    }
    #expect(try refusal(from: presence, at: 128, seeing: child) == .excludedApp)
    #expect(try refusal(from: presence, at: 128, seeing: notes.processID) == nil)
}

@Test func aProgramWhoseParentEndsDuringTheLookIsRemembered() throws {
    let presence = afterASession(parent: { _ in 1 })
    #expect(try refusal(from: presence, at: 128, seeing: child) == .excludedApp)
}

@Test func aNumberUsedAgainUnderAnotherParentIsNotRemembered() throws {
    let presence = afterASession(parent: { _ in tool.processID })
    #expect(try refusal(from: presence, at: 128, seeing: child) == nil)
}

@Test func picturesNeedAListOfRunningProgramsWhileALeftOutAppIsKnown() throws {
    for isRead in [true, false] {
        let world = World([notes])
        let programs = LeftOutPrograms()
        programs.add([session: LeftOutPrograms.Found(program: nil, bundleIDs: [vault.bundleID])])
        let presence = presence(
            world,
            programs: { isRead ? [:] : nil },
            leftOutPrograms: programs
        )
        for second in 0...30 {
            world.set(Double(second))
            presence.look()
            surveyed(presence, at: Double(second), childOf: 1)
        }
        let refused = try refusal(from: presence, at: 28, seeing: notes.processID)
        #expect(refused == (isRead ? nil : .unreadable))
    }
}

@Test func theListOfProgramsIsReadOnlyWhileALeftOutAppIsKnown() {
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let world = World([notes])
    let presence = presence(
        world,
        programs: {
            reads.withLock { $0 += 1 }
            return [:]
        }
    )
    surveyed(presence, at: 0, childOf: 1)
    #expect(reads.withLock { $0 } == 0)
    surveyed(presence, at: 1, childOf: 1, isVaultOpen: true)
    #expect(reads.withLock { $0 } == 1)
}

@Test func everyRunningProgramIsListedWithItsParent() throws {
    let programs = try #require(ProcessOrigin.running())
    #expect(programs[getpid()] == getppid())
    let owners = programs.keys.compactMap { process -> uid_t? in
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(process, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info.pbsi_uid
    }
    #expect(owners.contains { $0 != getuid() })
}

@Test func theParentsOfAProcessAreFound() {
    let found = ProcessOrigin.parents(of: getpid())
    #expect(getppid() == 1 ? found.isEmpty : found.first == getppid())
    #expect(!found.contains(getpid()) && !found.contains(1))
}

@Test func everyRecordingSharesWhatItKnowsAboutLeftOutApps() async throws {
    for _ in 0..<2 {
        let survey = await ScreenCaptureFrameSource().captureSurvey()
        #expect(survey.leftOutPrograms === LeftOutPrograms.shared)
    }
    let survey = CaptureSurvey(exclusions: rules)
    var frame = try picture(at: 9)
    frame.seenProcessIDs = [survey.ownProcessID]
    #expect(survey.newPresence().judged(frame).refusal != .excludedApp)
    survey.leftOutPrograms.add([
        survey.ownProcessID: LeftOutPrograms.Found(program: nil, bundleIDs: [vault.bundleID])
    ])
    #expect(survey.newPresence().judged(frame).refusal == .excludedApp)
}

@Test func anEndedProgramOfALeftOutAppCountsForOneMoreMinute() {
    let programs = LeftOutPrograms()
    let isVault: (String) -> Bool = { $0 == vault.bundleID }
    programs.add([child: LeftOutPrograms.Found(program: nil, bundleIDs: [vault.bundleID])])
    func check(_ seconds: Double, isAlive: Bool) -> Bool {
        programs.forgetEnded(at: { at(seconds) }, isAlive: { _ in isAlive }, stamp: { _ in nil })
        return programs.belongs(child, to: isVault)
    }
    #expect(check(500, isAlive: true))
    #expect(check(900, isAlive: false))
    #expect(check(959, isAlive: false))
    #expect(!check(960, isAlive: false))
    #expect(!programs.belongs(child) { _ in true })
}

@Test func anAppFileThatNeverAnswersHoldsNobodyUp() {
    let isStuck = OSAllocatedUnfairLock(initialState: true)
    let release = DispatchSemaphore(value: 0)
    let bundles = EnclosingBundles(
        identify: { app in
            if app.lastPathComponent == "Far.app", isStuck.withLock({ $0 }) { release.wait() }
            return vault.bundleID
        }
    )
    let far = URL(fileURLWithPath: "/tmp/Far.app/Contents/MacOS/Far")
    let near = URL(fileURLWithPath: "/tmp/Near.app/Contents/MacOS/Near")
    var answer: Set<String>?
    while answer == nil { answer = bundles.bundleIDs(of: near, process: 1) }
    #expect(answer == [vault.bundleID])
    #expect(bundles.bundleIDs(of: far, process: 2) == nil)
    #expect(bundles.bundleIDs(of: far, process: 2) == nil)
    #expect(bundles.bundleIDs(of: near, process: 3) == nil)
    #expect(bundles.bundleIDs(of: near, process: 1) == [vault.bundleID])

    isStuck.withLock { $0 = false }
    release.signal()
    answer = nil
    while answer == nil { answer = bundles.bundleIDs(of: far, process: 2) }
    #expect(answer == [vault.bundleID])
}

@Test func anAppIsReadFromItsOwnFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    func make(_ name: String, _ info: [String: String]?) throws -> URL {
        let app = folder.appending(path: name)
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        if let info {
            try (info as NSDictionary).write(to: contents.appending(path: "Info.plist"))
        }
        return app
    }
    let named = try make("Named.app", ["CFBundleIdentifier": vault.bundleID])
    #expect(EnclosingBundles.identifier(of: named) == vault.bundleID)
    #expect(EnclosingBundles.identifier(of: try make("Plain.app", ["Key": "Value"])) == "")
    #expect(EnclosingBundles.identifier(of: try make("Broken.app", nil)) == nil)
    #expect(EnclosingBundles.identifier(of: folder.appending(path: "Gone.app")) == nil)

    let bundles = EnclosingBundles(reads: TimedReads(longest: .seconds(60)))
    let helper = named.appending(path: "Contents/helper")
    #expect(bundles.bundleIDs(of: helper, process: 1) == [vault.bundleID])
    try FileManager.default.removeItem(at: named)
    #expect(bundles.bundleIDs(of: helper, process: 1) == [vault.bundleID])
    #expect(bundles.bundleIDs(of: helper, process: 2) == nil)
}

private func picture(at seconds: Double) throws -> ScreenFrame {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
    var frame = ScreenFrame(
        pixelBuffer: try #require(buffer),
        capturedAt: Date(timeIntervalSince1970: 1_000),
        displayID: 1,
        heldAt: at(seconds)
    )
    let apps = VisibleApps(bundleIDs: [notes.bundleID], browserWindows: 0)
    frame.apps = apps
    frame.shareApps = apps
    return frame
}

@Test func aLatePictureNeedsProofFromWhenItWasDrawn() throws {
    let world = World([notes])
    let presence = presence(world)
    watch(presence, world, through: 30) { second in
        world.run(second == 10 ? [notes, unread] : [notes])
    }
    var frame = try picture(at: 20)
    #expect(presence.judged(frame).refusal == nil)
    frame.drawnAt = at(12)
    #expect(presence.judged(frame).refusal == .unreadable)
}

@Test func aPictureOfTheModeForEveryWindowIsRefusedEvenWithProof() throws {
    let world = World([notes])
    let presence = presence(world)
    watch(presence, world, through: 20)
    var frame = try picture(at: 10)
    #expect(presence.judged(frame).refusal == nil)
    frame.visibility = .localOnly(windowIDs: [7])
    #expect(presence.judged(frame).refusal == nil)
    frame.visibility = .localOnly(windowIDs: [0, 7])
    let judged = presence.judged(frame)
    #expect(judged.refusal == .everyWindow)
    #expect(judged.frame.shareApps == nil && judged.frame.seenApps == frame.shareApps)
}

@Test func theModeForEveryWindowRefusesAPictureThatLostItsMark() throws {
    for policy in [UnreadAddressPolicy.leaveOut, .keepLocalOnly, .saveEveryWindow] {
        let made = CaptureSurvey(exclusions: rules, unreadAddress: policy).newPresence()
        let refusal = try made.judged(picture(at: 10)).refusal
        #expect((refusal == .everyWindow) == (policy == .saveEveryWindow))
    }
    let world = World([notes])
    let presence = presence(world, refusesAll: true)
    watch(presence, world, through: 20)
    #expect(try presence.judged(picture(at: 10)).refusal == .everyWindow)
}

@Test func theModeForEveryWindowDoesNoWorkForAIApps() throws {
    let work = OSAllocatedUnfairLock(initialState: [String]())
    let note: @Sendable (String) -> Void = { kind in work.withLock { $0.append(kind) } }
    let made = AppPresence(
        exclusions: rules,
        ownProcessID: recallApp.processID,
        ownBundleID: recall,
        read: { done in
            note("running apps")
            done(.init(apps: [notes]))
        },
        trace: { _ in
            note("trace")
            return []
        },
        isAlive: { _ in
            note("alive")
            return true
        },
        parents: { _ in
            note("parents")
            return []
        },
        programs: {
            note("programs")
            return [:]
        },
        refusesAll: true
    )
    let server = ScreenApp(processID: 4_000_000, bundleID: "")
    let menuBar = ScreenWindow(
        windowID: 12,
        processID: server.processID,
        title: "Menubar",
        frame: CGRect(x: 0, y: 0, width: 640, height: 24)
    )
    var survey = CaptureSurvey(
        exclusions: rules,
        unreadAddress: .saveEveryWindow,
        recordingEvidence: true
    )
    survey.ownProcessID = recallApp.processID
    survey.presence = made
    survey.windowServer = WindowServerProcess(
        path: { _ in
            note("window server")
            return nil
        },
        owner: { _ in nil },
        isSignedByApple: { _ in false }
    )
    made.look()
    made.appChanged(vault)
    made.appChanged(nil)
    made.lostTrack()
    let plan = survey.plan(
        apps: [ScreenApp(processID: notes.processID, bundleID: notes.bundleID), server],
        windows: [notesWindow, menuBar],
        listedAt: .now
    )
    #expect(plan.savesEveryWindow)
    #expect(try made.judged(picture(at: 10)).refusal == .everyWindow)
    #expect(work.withLock { $0 }.isEmpty)
}

private func sharing(
    showing token: UUID?,
    during reading: AppPresence.Reading,
    at seconds: ClosedRange<Int>
) throws -> ShareRefusal? {
    let world = World([notes])
    let presence = presence(world)
    watch(presence, world, through: 20) { second in
        world.show(seconds.contains(second) ? reading : .init(apps: [notes]))
    }
    var frame = try picture(at: 10)
    frame.ownWindow = token
    let judged = presence.judged(frame)
    #expect((judged.frame.shareApps == nil) == (judged.refusal != nil))
    #expect(judged.frame.seenApps == (judged.refusal == nil ? nil : frame.shareApps))
    return judged.refusal
}

@Test func anApprovedRecallWindowCountsUnlessThePictureIsMarkedWithIt() throws {
    typealias Window = AppPresence.OwnWindow
    let approved = Window(isNormal: true, isApproved: true)
    func read(_ windows: Window...) -> AppPresence.Reading {
        AppPresence.reading([notes], own: windows)
    }
    for seconds in [0...20, 8...8, 12...12] {
        #expect(try sharing(showing: UUID(), during: read(approved), at: seconds) == nil)
        #expect(try sharing(showing: nil, during: read(approved), at: seconds) == .recallWindow)
        for other in [
            Window(isNormal: true), Window(isMinimized: true),
            Window(isMinimized: true, isApproved: true),
        ] {
            let reading = read(approved, other)
            #expect(try sharing(showing: UUID(), during: reading, at: seconds) == .recallWindow)
        }
    }
    #expect(read(Window(), Window(isApproved: true)) == .init(apps: [notes]))
}

@Test func everyRefusedPictureHasAReason() throws {
    let cases: [(AppPresence.Reading, ShareRefusal)] = [
        (.init(apps: [RunningApp(processID: 73, bundleID: "", insideBundleIDs: nil)]), .unreadable),
        (.init(apps: []), .unreadable),
        (.init(apps: [notes], ownWindowShown: true), .recallWindow),
    ]
    for (reading, refusal) in cases {
        #expect(try sharing(showing: nil, during: reading, at: 10...10) == refusal)
    }
    var tally = ShareTally()
    #expect(tally.line == nil)
    #expect(tally.total == nil)
    for refusal in [nil, nil, .lateAnswer, .excludedApp, .excludedApp] as [ShareRefusal?] {
        tally.count(refusal)
    }
    #expect(
        tally.line
            == "app check: 2 pictures passed, 3 refused (2 excluded app or something it started, 1 late answer)"
    )
}

@Test func manyShortTurnsInARowAreAStall() {
    var turns = MainThreadTurns(from: at(0))
    _ = turns.reached(.beforeWaiting, at: at(0))
    _ = turns.reached(.afterWaiting, at: at(1))
    #expect(turns.reached(.beforeTimers, at: at(1.06)) == nil)
    #expect(turns.reached(.beforeTimers, at: at(1.12)) != nil)
    #expect(turns.reached(.beforeTimers, at: at(1.18)) == nil)
    #expect(turns.reached(.beforeWaiting, at: at(1.24)) != nil)
    #expect(turns.reached(.afterWaiting, at: at(9)) == nil)
}

@Test func aRestMustBeRealToEndABusyStretch() {
    for (rest, isStall) in [(0.0, true), (0.003, true), (0.007, false)] {
        var turns = MainThreadTurns(from: at(0))
        var time = 0.0
        var stalls = 0
        for _ in 0..<6 {
            time += 0.045
            if turns.reached(.beforeTimers, at: at(time)) != nil { stalls += 1 }
            if turns.reached(.beforeWaiting, at: at(time)) != nil { stalls += 1 }
            time += rest
            if turns.reached(.afterWaiting, at: at(time)) != nil { stalls += 1 }
        }
        #expect((stalls > 0) == isStall)
    }
}

@Test func aStallSeenByTheWatcherLosesTheProof() {
    let world = World([notes])
    let presence = presence(world)
    let loop: CFRunLoop = CFRunLoopGetCurrent()
    let watching = AppPresenceWatch(presence, center: NotificationCenter(), runLoop: loop)
    watch(presence, world, through: 20) { second in
        guard second == 10 else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
            Thread.sleep(forTimeInterval: 0.3)
        }
        CFRunLoopRunInMode(.defaultMode, 0.01, false)
    }
    watching.stop()
    #expect(presence.bundleIDs(from: at(14), through: at(14)) == nil)
    #expect(presence.bundleIDs(from: at(16), through: at(16)) != nil)
}
