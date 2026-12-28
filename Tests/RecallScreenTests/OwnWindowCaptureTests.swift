import CoreGraphics
import Foundation
import RecallCore
import ScreenCaptureKit
import Testing

@testable import RecallScreen
@testable import RecallStorage

private let display = CGRect(x: 0, y: 0, width: 1_000, height: 800)
private let place = CGRect(x: 100, y: 100, width: 400, height: 300)
private let me: Int32 = 13

private final class Listed: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [OnScreenWindow] = []
    func set(_ windows: [OnScreenWindow]) { lock.withLock { self.windows = windows } }
    func get() -> [OnScreenWindow] { lock.withLock { windows } }
}

private func plan(_ own: [UInt32: UUID]) -> CaptureFilterPlan {
    CaptureFilterPlan.make(
        apps: [
            ScreenApp(processID: 10, bundleID: "com.apple.Notes"),
            ScreenApp(processID: me, bundleID: OwnApp.bundleID),
        ],
        windows: [
            ScreenWindow(windowID: 1, processID: 10, title: "Notes", frame: place),
            ScreenWindow(windowID: 9, processID: me, title: "Recall Search", frame: place),
            ScreenWindow(windowID: 8, processID: me, title: "Approve", frame: place),
        ],
        exclusions: .defaults,
        ownProcessID: me,
        ownBundleID: OwnApp.bundleID,
        ownWindows: own
    )
}

private let notes = OnScreenWindow(windowID: 1, processID: 10, title: "Notes", frame: place)
private let search = OnScreenWindow(
    windowID: 9,
    processID: me,
    title: "Recall Search",
    frame: place,
    layer: 3
)

private func gate(_ listed: Listed, _ own: OwnWindows, _ plan: CaptureFilterPlan) -> CaptureGate {
    let gate = CaptureGate(
        exclusions: .defaults,
        listWindows: { listed.get() },
        ownWindows: own
    )
    gate.filterApplied(plan, exclusions: .defaults)
    return gate
}

@Test func withNoChosenWindowThePlanIsTheOneRecallAlwaysMade() {
    let before = plan([:])
    #expect(before.includedProcessIDs == [10])
    #expect(before.ownWindows.isEmpty)
    #expect(before.bundleIDs[me] == nil)
    let listed = Listed()
    listed.set([search, notes])
    #expect(gate(listed, OwnWindows(), before).allowsFrame(onDisplayAt: display))
}

@Test func onlyTheChosenWindowEntersThePlanNeverTheApp() {
    let token = UUID()
    let chosen = plan([9: token])
    #expect(chosen.includedProcessIDs == [10])
    #expect(chosen.leftOutProcessIDs == [me])
    #expect(chosen.ownWindows == [9: token])
    #expect(!FilterInEffect(chosen).hides(windowID: 9, processID: me))
    #expect(FilterInEffect(chosen).hides(windowID: 8, processID: me))
}

@Test func theWindowWithTheRecoveryCodeIsNeverRecorded() {
    let token = UUID()
    let own = OwnWindows()
    own.show(9, as: token)
    own.approve(token, isProven: true)
    let search = ScreenWindow(windowID: 9, processID: me, title: "Recall Search", frame: place)
    let beside = CGRect(x: 520, y: 100, width: 400, height: 300)
    for (frame, streamsSearch) in [(beside, true), (place, false)] {
        let code = ScreenWindow(
            windowID: 12,
            processID: me,
            title: "Back Up Everything",
            frame: frame
        )
        for shown in [[code], [code, search]] {
            let plan = CaptureFilterPlan.make(
                apps: [ScreenApp(processID: me, bundleID: OwnApp.bundleID)],
                windows: shown,
                exclusions: .defaults,
                ownProcessID: me,
                ownBundleID: OwnApp.bundleID,
                ownWindows: own.streamed(among: shown, ownProcessID: me)
            )
            #expect(plan.includedProcessIDs.isEmpty)
            #expect(plan.ownWindows[12] == nil)
            #expect((plan.ownWindows[9] != nil) == (streamsSearch && shown.count == 2))
            #expect(FilterInEffect(plan).hides(windowID: 12, processID: me))
        }
    }
    #expect(!own.isApproved(12))
    #expect(own.approved()?.windowID == 9)
    #expect(AccessibilityReader.isRecall(bundleID: OwnApp.bundleID))
}

@Test func addingWidensRemovingTightensAndNewContentNeedsNoUpdate() {
    let token = UUID()
    #expect(plan([9: token]).streamChange(from: plan([:])) == .widens)
    #expect(plan([:]).streamChange(from: plan([9: token])) == .tightens)
    #expect(plan([9: UUID()]).streamChange(from: plan([9: token])) == .none)
    #expect(plan([8: token]).streamChange(from: plan([9: token])) == .tightens)
    #expect(plan([9: token]).streamChange(from: plan([9: token])) == .none)
}

@Test func framesWaitUntilTheWindowOnScreenIsApproved() {
    let token = UUID()
    let own = OwnWindows()
    let listed = Listed()
    listed.set([search, notes])
    own.show(9, as: token)
    let gate = gate(listed, own, plan([9: token]))
    #expect(!gate.allowsFrame(onDisplayAt: display))
    own.approve(token, isProven: true)
    #expect(gate.allowsFrame(onDisplayAt: display))
    guard case .allowed(let admitted) = gate.admission(onDisplay: 1, at: display) else {
        Issue.record("The approved window was refused")
        return
    }
    #expect(admitted.ownWindow == token)
    #expect(admitted.bundleIDs[me] == OwnApp.bundleID)
    own.hold(token)
    #expect(!gate.allowsFrame(onDisplayAt: display))
    own.approve(token, isProven: true)
    #expect(gate.allowsFrame(onDisplayAt: display))
    own.show(9, as: UUID())
    #expect(!gate.allowsFrame(onDisplayAt: display))
    own.clear()
    #expect(!gate.allowsFrame(onDisplayAt: display))
}

@Test func aWindowThatJustClosedHoldsFramesBackUntilTheFilterDropsIt() {
    let token = UUID()
    let own = OwnWindows()
    let listed = Listed()
    own.show(9, as: token)
    own.approve(token, isProven: true)
    listed.set([search, notes])
    let gate = gate(listed, own, plan([9: token]))
    #expect(gate.allowsFrame(onDisplayAt: display))
    listed.set([notes])
    #expect(!gate.allowsFrame(onDisplayAt: display))
    gate.filterApplied(plan([:]), exclusions: .defaults)
    #expect(gate.allowsFrame(onDisplayAt: display))
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private let start: ContinuousClock.Instant
    private var instant: ContinuousClock.Instant
    init() {
        start = .now
        instant = start
    }
    var time: ContinuousClock.Instant { lock.withLock { instant } }
    var date: Date {
        lock.withLock { moment((instant - start) / .milliseconds(1) / 1_000) }
    }
    func pass(_ duration: Duration) { lock.withLock { instant += duration } }
}

private let other = CGRect(x: 1_000, y: 0, width: 1_000, height: 800)
private let third = CGRect(x: 0, y: 2_000, width: 1_000, height: 800)

private func mark(_ gate: CaptureGate, _ displayID: UInt32, _ frame: CGRect) -> UUID?? {
    guard case .allowed(let admitted) = gate.admission(onDisplay: displayID, at: frame) else {
        return nil
    }
    return .some(admitted.ownWindow)
}

private struct Desk {
    let token = UUID()
    let own: OwnWindows
    let listed = Listed()
    let clock = Clock()
    let gate: CaptureGate

    init() {
        own = OwnWindows(now: { [clock] in clock.time })
        own.show(9, as: token)
        own.approve(token, isProven: true)
        listed.set([search, notes])
        gate = CaptureGate(
            exclusions: .defaults,
            listWindows: { [listed] in listed.get() },
            ownWindows: own,
            now: { [clock] in clock.time },
            date: { [clock] in clock.date }
        )
        gate.filterApplied(plan([9: token]), exclusions: .defaults)
    }

    func move(to frame: CGRect) {
        var moved = search
        moved.frame = frame
        listed.set([moved, notes])
    }

    func lastSaw(_ displayID: UInt32) -> Date? { own.lastSaw(token, on: displayID) }

    func ending(on displayID: UInt32, lastFrame: TimeInterval) async throws -> Date {
        own.lookUpCopies { _ in [UUID()] }
        var frame = squareFrame(x: 10, at: lastFrame, displayID: displayID)
        frame.ownWindow = token
        let segment = try OpenSegment(startingWith: frame, ownWindows: own)
        try await segment.append(frame)
        return try await segment.finish(at: moment(600)).endedAt
    }
}

@Test func afterAWindowClosesItsVideoEndsWithinTwoSeconds() async throws {
    let desk = Desk()
    let gate = desk.gate
    #expect(mark(gate, 1, display) == .some(desk.token))
    #expect(mark(gate, 2, other) == .some(nil))
    desk.clock.pass(.seconds(60))
    gate.lookForOwnWindow()
    #expect(desk.lastSaw(1) == moment(60))
    #expect(desk.lastSaw(2) == nil)

    desk.clock.pass(.milliseconds(500))
    desk.listed.set([notes])
    #expect(mark(gate, 1, display) == nil)
    gate.filterApplied(plan([:]), exclusions: .defaults)
    desk.clock.pass(.milliseconds(1_490))
    #expect(mark(gate, 1, display) == .some(desk.token))
    #expect(mark(gate, 2, other) == .some(nil))
    #expect(desk.lastSaw(1) == moment(60))
    desk.clock.pass(.milliseconds(20))
    #expect(mark(gate, 1, display) == nil)
    desk.clock.pass(.milliseconds(480))
    #expect(mark(gate, 1, display) == nil)
    desk.clock.pass(.milliseconds(20))
    #expect(mark(gate, 1, display) == .some(nil))
    #expect(try await desk.ending(on: 1, lastFrame: 30) == moment(62))
}

@Test func aDisplayTheWindowWasDraggedAcrossIsMarkedForTwoSecondsAtMost() async throws {
    let desk = Desk()
    let gate = desk.gate
    let farther = CGRect(x: 2_000, y: 0, width: 1_000, height: 800)
    #expect(mark(gate, 1, display) == .some(desk.token))
    #expect(mark(gate, 2, other) == .some(nil))
    desk.clock.pass(.seconds(60))
    gate.lookForOwnWindow()
    desk.clock.pass(.seconds(1))
    desk.move(to: place.offsetBy(dx: 2_000, dy: 0))
    #expect(mark(gate, 3, farther) == .some(desk.token))
    #expect(mark(gate, 4, third) == .some(nil))
    desk.clock.pass(.milliseconds(990))
    for (displayID, frame) in [(UInt32(1), display), (2, other)] {
        #expect(mark(gate, displayID, frame) == .some(desk.token))
        #expect(desk.lastSaw(displayID) == moment(60))
        #expect(gate.owesPicture(on: displayID))
    }
    desk.clock.pass(.milliseconds(20))
    #expect(mark(gate, 1, display) == nil)
    #expect(mark(gate, 2, other) == nil)
    desk.clock.pass(.seconds(1))
    #expect(mark(gate, 1, display) == .some(nil))
    #expect(mark(gate, 2, other) == .some(nil))
    #expect(mark(gate, 3, farther) == .some(desk.token))
    #expect(!gate.owesPicture(on: 4))
    for displayID in [UInt32(1), 2] {
        #expect(try await desk.ending(on: displayID, lastFrame: 30) == moment(62))
    }
}

@Test func aDisplayOffTheWindowsPathIsNeverMarked() {
    let desk = Desk()
    let gate = desk.gate
    let corner = CGRect(x: 1_000, y: 0, width: 1_000, height: 300)
    let target = CGRect(x: 1_000, y: 800, width: 1_000, height: 800)
    #expect(mark(gate, 1, display) == .some(desk.token))
    #expect(mark(gate, 2, corner) == .some(nil))
    desk.clock.pass(.seconds(1))
    let drawn = desk.clock.time
    desk.move(to: place.offsetBy(dx: 1_000, dy: 800))
    desk.clock.pass(.milliseconds(100))
    #expect(mark(gate, 3, target) == .some(desk.token))
    #expect(mark(gate, 1, display) == .some(desk.token))
    #expect(mark(gate, 2, corner) == .some(nil))
    #expect(!gate.owesPicture(on: 2))
    #expect(gate.mayShowOwnWindow(on: 2, at: corner, drawn: drawn))
    #expect(gate.owesPicture(on: 2))
    #expect(!gate.mayShowOwnWindow(on: 4, at: third, drawn: drawn))
    #expect(!gate.owesPicture(on: 4))
    desk.clock.pass(.milliseconds(1))
    #expect(!gate.mayShowOwnWindow(on: 2, at: corner, drawn: desk.clock.time))
}

@Test func aPathCrossesOnlyTheDisplaysItTouches() {
    let window = CGRect(x: 0, y: 0, width: 100, height: 100)
    let screen = CGRect(x: 1_000, y: 0, width: 500, height: 500)
    func crosses(_ x: Double, _ y: Double, from start: CGRect = window) -> Bool {
        WindowPath.crosses(screen, from: start, to: window.offsetBy(dx: x, dy: y))
    }
    #expect(crosses(1_100, 0))
    #expect(crosses(3_000, 0))
    #expect(!crosses(900, 0))
    #expect(crosses(901, 0))
    #expect(!crosses(900, 4_000))
    #expect(!crosses(1_600, 4_000))
    #expect(crosses(3_000, 1_000))
    #expect(!crosses(-500, 0))
    #expect(crosses(0, 0, from: window.offsetBy(dx: 1_100, dy: 0)))
    #expect(!crosses(1_600, 400, from: window.offsetBy(dx: 1_600, dy: 0)))
}

@Test func aStillScreenIsPicturedAgainOnceTheWindowIsGone() async throws {
    let desk = Desk()
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [listed = desk.listed] in listed.get() },
        now: { [clock = desk.clock] in clock.time },
        ownWindows: desk.own
    )
    let open = plan([9: desk.token])
    let closed = plan([:])
    func frame(_ ticket: FillTicket? = nil) -> ScreenFrame {
        let shown = squareFrame(x: 10, at: 0)
        var frame = ScreenFrame(
            pixelBuffer: shown.pixelBuffer,
            capturedAt: desk.clock.date,
            displayID: 1,
            heldAt: desk.clock.time,
            origin: ticket == nil ? .stream : .snapshot
        )
        frame.fillTicket = ticket
        return frame
    }
    func survey(_ plan: CaptureFilterPlan) async -> [ScreenFrame] {
        await flow.surveyed(startedAt: desk.clock.time, plan: plan, displays: [1]) { _ in true }
            .released
    }
    await flow.started(plan: open, displays: [1])
    desk.clock.pass(.seconds(1))
    #expect(!flow.arrived(frame(), onDisplayAt: display))
    #expect(await survey(open).map(\.ownWindow) == [desk.token])
    #expect(flow.gate.owesPicture(on: 1))
    #expect(flow.fillTicket(onDisplay: 1, at: display)?.ownWindow == desk.token)

    desk.listed.set([notes])
    #expect(await survey(closed).isEmpty)
    desk.clock.pass(.milliseconds(2_100))
    let ticket = try #require(flow.fillTicket(onDisplay: 1, at: display))
    #expect(ticket.ownWindow == nil)
    #expect(!flow.arrived(frame(ticket), onDisplayAt: display))
    #expect(flow.gate.owesPicture(on: 1))
    let released = await survey(closed)
    #expect(released.count == 1)
    #expect(released.first?.ownWindow == nil)
    #expect(!flow.gate.owesPicture(on: 1))
}

private final class AskedDisplay: CapturedDisplay, @unchecked Sendable {
    let displayID: UInt32
    private let lock = NSLock()
    private var asked: [Bool] = []
    init(_ id: UInt32) { displayID = id }
    var pictures: [Bool] { lock.withLock { asked } }
    func start() async throws {}
    func retire() {}
    func stop() async {}
    func rest(_ resting: Bool) async {}
    func update(_ filter: SCContentFilter) async -> Bool { false }
    func takeTicketDenial() -> Bool { false }
    func steadyCounts() -> SteadyCounts? { nil }
    func picture(ownWindow: Bool) { lock.withLock { asked.append(ownWindow) } }
}

@Test func onlyADisplayThatShowedARecallWindowIsAskedForAFreshPicture() async throws {
    let desk = Desk()
    let source = ScreenCaptureFrameSource()
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 2,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [listed = desk.listed] in listed.get() },
        ownWindows: desk.own
    )
    let displays = [AskedDisplay(1), AskedDisplay(2)]
    await source.beginFlow(flow, plan: plan([9: desk.token]), displays: [1, 2])
    for display in displays { try await source.startDisplay(display) }
    _ = flow.gate.admission(onDisplay: 2, at: other)
    await source.periodicRefresh(for: flow, resting: true)
    #expect(displays.map(\.pictures) == [[], []])
    _ = flow.gate.admission(onDisplay: 1, at: display)
    await source.periodicRefresh(for: flow, resting: true)
    #expect(displays.map(\.pictures) == [[false], []])
    flow.gate.filterApplied(plan([:]), exclusions: .defaults)
    await source.periodicRefresh(for: flow, resting: true)
    #expect(displays.map(\.pictures) == [[false, false], [false]])
    await source.stop()
}

@Test func otherDisplaysKeepRecordingWhileTheWindowIsBeingChecked() {
    let token = UUID()
    let own = OwnWindows()
    let listed = Listed()
    own.show(9, as: token)
    own.approve(token, isProven: true)
    listed.set([search, notes])
    let gate = gate(listed, own, plan([9: token]))
    own.hold(token)
    #expect(mark(gate, 1, display) == nil)
    #expect(mark(gate, 2, other) == .some(nil))
}

@Test func anApprovalOrMenuOverTheWindowHoldsFramesBack() {
    let token = UUID()
    let own = OwnWindows()
    let listed = Listed()
    own.show(9, as: token)
    own.approve(token, isProven: true)
    let gate = gate(listed, own, plan([9: token]))
    let approval = OnScreenWindow(windowID: 8, processID: me, title: "Approve", frame: place)
    listed.set([approval, search, notes])
    #expect(!gate.allowsFrame(onDisplayAt: display))
    let covered = [
        ScreenWindow(windowID: 9, processID: me, title: "Recall Search", frame: place),
        ScreenWindow(windowID: 8, processID: me, title: "Approve", frame: place, layer: 101),
    ]
    #expect(own.streamed(among: covered, ownProcessID: me).isEmpty)
    #expect(own.streamed(among: [covered[0]], ownProcessID: me) == [9: token])
}

@Test func aWindowIsNotStreamedBeforeItsFirstApprovalOrAfterAStuckCheck() {
    let clock = Clock()
    let own = OwnWindows(now: { clock.time })
    let window = ScreenWindow(windowID: 9, processID: me, title: "", frame: place)
    let token = UUID()
    own.show(9, as: token)
    #expect(own.streamed(among: [window], ownProcessID: me).isEmpty)
    own.approve(token, isProven: true)
    let next = UUID()
    own.show(9, as: next)
    #expect(own.streamed(among: [window], ownProcessID: me) == [9: next])
    clock.pass(.seconds(5))
    #expect(own.streamed(among: [window], ownProcessID: me).isEmpty)
    #expect(!own.approve(token, isProven: true))
    own.leaveOut(next)
    #expect(own.streamed(among: [window], ownProcessID: me).isEmpty)
}

@Test func eachRecallWindowGetsItsOwnVideoAndADeletedOneIsNeverSaved() async throws {
    let own = OwnWindows()
    let token = UUID()
    var shown = squareFrame(x: 10, at: 0)
    shown.ownWindow = token
    let segment = try OpenSegment(startingWith: shown, ownWindows: own)
    #expect(try await segment.append(shown))
    #expect(segment.accepts(shown, maxDuration: 300))
    #expect(!segment.accepts(squareFrame(x: 10, at: 1), maxDuration: 300))
    var next = squareFrame(x: 10, at: 1)
    next.ownWindow = UUID()
    #expect(!segment.accepts(next, maxDuration: 300))
    await #expect(throws: CancellationError.self) { try await segment.finish(at: moment(2)) }

    let copy = UUID()
    own.lookUpCopies { $0 == token ? [copy] : [] }
    let kept = try OpenSegment(startingWith: shown, ownWindows: own)
    #expect(try await kept.append(shown))
    let closed = try await kept.finish(at: moment(2))
    #expect(closed.frames.count == 1)
    #expect(closed.copies == [copy])
    let localOnly = try OpenSegment(startingWith: shown, localOnly: true, ownWindows: own)
    #expect(try await localOnly.append(shown))
    await #expect(throws: CancellationError.self) { try await localOnly.finish(at: moment(2)) }
}

@Test func aFrameWithARecallWindowIsNeverReadAsTheAppBehindIt() async {
    let token = UUID()
    let own = OwnWindows()
    own.show(9, as: token)
    own.approve(token, isProven: true)
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [search, notes] },
        ownWindows: own
    )
    let plan = plan([9: token])
    await flow.started(plan: plan, displays: [1])
    let frame = squareFrame(x: 10, at: 0)
    #expect(!flow.arrived(frame, onDisplayAt: display))
    let released = await flow.surveyed(startedAt: .now, plan: plan, displays: [1]) { _ in true }
        .released
    #expect(released.count == 1)
    #expect(released.first?.ownWindow == token)
    #expect(released.first?.front == nil)
}

@Test func videoOfARecallWindowIsNeverLeftWaitingWithoutItsMark() throws {
    let test = try VisualTestFolder()
    defer { try? FileManager.default.removeItem(at: test.folder) }
    let keys = InMemoryKeyStore()
    let url = test.folder.appendingPathComponent("busy.db")
    let database = try RecallDatabase(databaseURL: url, keyStore: keys)
    let writer = try RecallDatabase(databaseURL: url, keyStore: keys)
    database.database.setBusyTimeout(milliseconds: 0)
    let copy = Moment(
        timestamp: moment(0),
        appName: OwnApp.name,
        bundleID: OwnApp.bundleID,
        windowTitle: "Quick Search",
        text: "shown words",
        source: .accessibility,
        updatedAt: moment(5)
    )
    try database.moments.insert(copy)
    let saver = SegmentSaver(
        database: database,
        mediaFiles: test.context.mediaFiles,
        busyRetry: BusyRetry(attempts: 2) {}
    )
    var closed = ClosedSegment(
        displayID: 1,
        startedAt: moment(0),
        endedAt: moment(5),
        width: 64,
        height: 36,
        movie: Data("movie".utf8),
        frames: [KeptFrame(capturedAt: moment(1), offsetMilliseconds: 0)]
    )
    closed.copies = [copy.id]
    let folder = MediaFolder(dataDirectory: test.folder)
    let before = MediaSweep.files(under: folder.root)
    try writer.database.execute("BEGIN IMMEDIATE")
    var deferred = 0
    #expect(throws: StorageError.self) { try saver.save(closed) { _ in deferred += 1 } }
    #expect(deferred == 0)
    #expect(PendingMediaRows.count(in: folder) == 0)
    #expect(MediaSweep.files(under: folder.root) == before)
    try writer.database.execute("ROLLBACK")

    try saver.save(closed)
    #expect(
        try database.video.frames(from: moment(0), to: moment(9)).map(\.momentRowID)
            == [database.moments.rowID(for: copy.id)]
    )
    _ = try database.deleteRecords(from: moment(1), to: moment(2))
    let kept = MediaSweep.files(under: folder.root)
    #expect(throws: WindowCopyGone.self) { try saver.save(closed) }
    #expect(MediaSweep.files(under: folder.root) == kept)
}

@Test func anApprovedWindowAsksForOnePictureEvenWhenTheScreenIsStill() async throws {
    let token = UUID()
    let own = OwnWindows()
    own.show(9, as: token)
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [search, notes] },
        ownWindows: own
    )
    #expect(!flow.gate.ownWindowNeedsPicture)
    await flow.started(plan: plan([9: token]), displays: [1])
    #expect(!flow.gate.ownWindowNeedsPicture)
    #expect(flow.fillTicket(onDisplay: 1, at: display) == nil)
    own.approve(token, isProven: true)
    #expect(flow.gate.ownWindowNeedsPicture)
    let ticket = try #require(flow.fillTicket(onDisplay: 1, at: display))
    #expect(ticket.ownWindow == token)
    #expect(flow.fillTicket(onDisplay: 2, at: other)?.ownWindow == nil)
    #expect(!flow.arrived(squareFrame(x: 10, at: 0), onDisplayAt: display))
    #expect(!flow.gate.ownWindowNeedsPicture)
    let next = UUID()
    own.show(9, as: next)
    #expect(!flow.gate.ownWindowNeedsPicture)
    own.approve(next, isProven: true)
    #expect(flow.gate.ownWindowNeedsPicture)
    own.clear()
    #expect(!flow.gate.ownWindowNeedsPicture)
}

@Test func aFrameDrawnBeforeTheApprovalIsDroppedHoweverLateItArrives() async {
    let token = UUID()
    let own = OwnWindows()
    own.show(9, as: token)
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [search, notes] },
        ownWindows: own
    )
    let plan = plan([9: token])
    await flow.started(plan: plan, displays: [1])
    let before = ContinuousClock.now
    own.approve(token, isProven: true)
    var late = squareFrame(x: 10, at: 0)
    late.drawnAt = before
    #expect(!flow.arrived(late, onDisplayAt: display))
    #expect(flow.gate.ownWindowNeedsPicture)
    var fresh = squareFrame(x: 20, at: 1)
    fresh.drawnAt = .now
    #expect(!flow.arrived(fresh, onDisplayAt: display))
    let released = await flow.surveyed(startedAt: .now, plan: plan, displays: [1]) { _ in true }
        .released
    #expect(released.map(\.capturedAt) == [fresh.capturedAt])
}

@Test func aDroppedPictureIsAskedForAgain() async throws {
    let token = UUID()
    let own = OwnWindows()
    own.show(9, as: token)
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [search, notes] },
        ownWindows: own
    )
    await flow.started(plan: plan([9: token]), displays: [1])
    own.approve(token, isProven: true)
    _ = await flow.surveyed(startedAt: .now, plan: plan([:]), displays: [1]) { _ in true }
    _ = await flow.surveyed(startedAt: .now, plan: plan([9: token]), displays: [1]) { _ in true }
    #expect(flow.gate.ownWindowNeedsPicture)
    #expect(!flow.arrived(squareFrame(x: 10, at: 0), onDisplayAt: display))
    #expect(flow.gate.ownWindowNeedsPicture)
}

@Test func aStillScreenNeverStretchesTheLastPictureOfARecallWindow() async throws {
    let own = OwnWindows()
    let token = UUID()
    own.lookUpCopies { _ in [UUID()] }
    var shown = squareFrame(x: 10, at: 0)
    shown.ownWindow = token
    let segment = try OpenSegment(startingWith: shown, ownWindows: own)
    #expect(try await segment.append(shown))
    let closed = try await segment.finish(at: moment(240))
    #expect(closed.endedAt <= moment(2))
}

@Test func theSameScreenWithoutTheRecallWindowGetsItsOwnPicture() async throws {
    let test = try VisualTestFolder()
    let source = FakeFrameSource()
    let frames = FrameRecorder(
        context: test.context,
        source: source,
        frontWindow: FakeFrontWindow(),
        segmentDuration: 300,
        now: { moment(100) }
    )
    try await frames.start()
    var shown = squareFrame(x: 10, at: 0)
    shown.ownWindow = UUID()
    await source.send(shown)
    try await waitUntil { await frames.frameCounts().seen == 1 }
    await source.send(squareFrame(x: 10, at: 3))
    try await waitUntil { await frames.frameCounts().seen == 2 }
    await source.send(squareFrame(x: 10, at: 6))
    try await waitUntil { await frames.frameCounts().seen == 3 }
    await frames.stop()
    let saved = try test.context.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(saved.map(\.startedAt) == [moment(3)])
    #expect(saved.map(\.endedAt) == [moment(100)])
}

private struct TwoDisplays {
    let desk = Desk()
    let flow: FrameFlow

    init() async {
        flow = FrameFlow(
            maxFramesPerSecond: 1,
            displays: 2,
            exclusions: .defaults,
            ledger: FrameLedger(),
            listWindows: { [listed = desk.listed] in listed.get() },
            now: { [clock = desk.clock] in clock.time },
            ownWindows: desk.own
        )
        await flow.started(plan: plan([9: desk.token]), displays: [1, 2])
        desk.clock.pass(.seconds(1))
        _ = flow.gate.admission(onDisplay: 1, at: display)
        desk.clock.pass(.milliseconds(300))
    }

    func kept(drawn: ContinuousClock.Instant, showing token: UUID) async -> [UUID?] {
        let shown = squareFrame(x: 10, at: 0)
        var frame = ScreenFrame(
            pixelBuffer: shown.pixelBuffer,
            capturedAt: desk.clock.date,
            displayID: 1,
            heldAt: desk.clock.time
        )
        frame.drawnAt = drawn
        _ = flow.arrived(frame, onDisplayAt: display)
        desk.clock.pass(.milliseconds(100))
        return await flow.surveyed(
            startedAt: desk.clock.time,
            plan: plan([9: token]),
            displays: [1, 2]
        ) { _ in true }.released.map(\.ownWindow)
    }
}

@Test(arguments: [false, true], [false, true])
func anUncheckedPageIsNeverKeptUnderAnEarlierApproval(moves: Bool, isHeld: Bool) async {
    let both = await TwoDisplays()
    let desk = both.desk
    desk.own.hold(desk.token)
    let next = isHeld ? desk.token : UUID()
    if !isHeld { desk.own.show(9, as: next) }
    desk.clock.pass(.milliseconds(300))
    let drawn = desk.clock.time
    desk.clock.pass(.milliseconds(50))
    if moves { desk.move(to: place.offsetBy(dx: 1_000, dy: 0)) }
    #expect(await both.kept(drawn: drawn, showing: next).isEmpty)
    desk.own.approve(next, isProven: true)
    #expect(await both.kept(drawn: drawn, showing: next).isEmpty)
}

@Test(arguments: [500, 2_500, 9_000])
func aLateFrameOfARecallWindowIsMarkedOrDropped(late: Int) async {
    let both = await TwoDisplays()
    let desk = both.desk
    let drawn = desk.clock.time
    desk.clock.pass(.milliseconds(100))
    desk.move(to: place.offsetBy(dx: 1_000, dy: 0))
    both.flow.gate.lookForOwnWindow()
    desk.clock.pass(.milliseconds(late))
    let kept = await both.kept(drawn: drawn, showing: desk.token)
    #expect(kept == (late < 2_000 ? [desk.token] : []))
    let after = await both.kept(drawn: desk.clock.time, showing: desk.token)
    #expect(after == (late < 1_500 ? [desk.token] : [nil]))
}

@Test func anApprovalCoversOnlyWhatWasDrawnWhileItLasted() {
    let clock = Clock()
    let own = OwnWindows(now: { clock.time })
    let token = UUID()
    own.show(9, as: token)
    let early = clock.time
    clock.pass(.seconds(1))
    own.approve(token, isProven: true)
    let during = clock.time
    clock.pass(.seconds(1))
    #expect(!own.wasApproved(token, at: early))
    #expect(own.wasApproved(token, at: during, untilNow: true))
    own.hold(token)
    let held = clock.time
    clock.pass(.seconds(1))
    #expect(own.wasApproved(token, at: during))
    #expect(!own.wasApproved(token, at: during, untilNow: true))
    #expect(!own.wasApproved(token, at: held))
    own.approve(token, isProven: true)
    #expect(!own.wasApproved(token, at: held))
    #expect(own.wasApproved(token, at: clock.time, untilNow: true))
    #expect(!own.wasApproved(token, at: during, untilNow: true))
    clock.pass(.seconds(1))
    own.clear()
    #expect(!own.wasApproved(token, at: clock.time))
    #expect(!own.wasApproved(UUID(), at: during))
}

@Test func aFrameWithNoDrawnTimeNeedsAnApprovalThatStillHolds() async {
    for isHeld in [false, true] {
        let both = await TwoDisplays()
        let desk = both.desk
        desk.clock.pass(.seconds(10))
        both.flow.gate.lookForOwnWindow()
        if isHeld { desk.own.hold(desk.token) }
        desk.move(to: place.offsetBy(dx: 1_000, dy: 0))
        var frame = ScreenFrame(
            pixelBuffer: squareFrame(x: 10, at: 0).pixelBuffer,
            capturedAt: desk.clock.date,
            displayID: 1,
            heldAt: desk.clock.time
        )
        frame.drawnAt = desk.clock.time - .seconds(5)
        frame.hasDrawnTime = false
        _ = both.flow.arrived(frame, onDisplayAt: display)
        let kept = await both.flow.surveyed(
            startedAt: desk.clock.time,
            plan: plan([9: desk.token]),
            displays: [1, 2]
        ) { _ in true }.released
        #expect(kept.map(\.ownWindow) == (isHeld ? [] : [desk.token]))
    }
}

private struct Rechecks {
    let desk = Desk()
    let flow: FrameFlow
    let updates = Updates()

    final class Updates: @unchecked Sendable {
        private let lock = NSLock()
        private var made = 0
        var count: Int { lock.withLock { made } }
        func add() { lock.withLock { made += 1 } }
    }

    init() async {
        flow = FrameFlow(
            maxFramesPerSecond: 10,
            displays: 1,
            exclusions: .defaults,
            ledger: FrameLedger(),
            listWindows: { [listed = desk.listed] in listed.get() },
            now: { [clock = desk.clock] in clock.time },
            ownWindows: desk.own
        )
        await flow.started(plan: plan([9: desk.token]), displays: [1])
    }

    func drawn(_ x: Int, ticket: FillTicket? = nil, hasDrawnTime: Bool = true) -> ScreenFrame {
        var frame = ScreenFrame(
            pixelBuffer: squareFrame(x: x, at: 0).pixelBuffer,
            capturedAt: moment(TimeInterval(x)),
            displayID: 1,
            heldAt: desk.clock.time,
            origin: ticket == nil ? .stream : .snapshot
        )
        frame.fillTicket = ticket
        frame.drawnAt = desk.clock.time
        frame.hasDrawnTime = hasDrawnTime
        desk.clock.pass(.milliseconds(20))
        return frame
    }

    func arrive(_ frames: [ScreenFrame]) {
        for var frame in frames {
            frame.heldAt = desk.clock.time
            _ = flow.arrived(frame, onDisplayAt: display)
        }
        desk.clock.pass(.milliseconds(20))
    }

    func survey(_ own: [UInt32: UUID]) async -> [Date] {
        await flow.surveyed(startedAt: desk.clock.time, plan: plan(own), displays: [1]) {
            [updates] _ in
            updates.add()
            return true
        }.released.map(\.capturedAt)
    }
}

@Test(arguments: [true, false])
func aRefusedPageIsNeverKeptWhenTheFilterStaysTheSame(surveysBetween: Bool) async {
    let run = await Rechecks()
    let desk = run.desk
    var kept: [Date] = []

    let allowed = run.drawn(1)
    let asked = run.flow.fillTicket(onDisplay: 1, at: display)
    #expect(asked?.ownWindow == desk.token)
    run.arrive([allowed])

    let refused = UUID()
    desk.own.show(9, as: refused)
    #expect(run.flow.fillTicket(onDisplay: 1, at: display) == nil)
    let unchecked = run.drawn(2)
    run.arrive([unchecked, run.drawn(3, ticket: asked)])
    if surveysBetween { kept += await run.survey([9: refused]) }
    let secret = run.drawn(4)
    desk.own.leaveOut(refused)
    let secretAfter = run.drawn(5)
    run.arrive([secret, secretAfter])
    #expect(run.flow.fillTicket(onDisplay: 1, at: display) == nil)

    let next = UUID()
    desk.own.show(9, as: next)
    let early = run.drawn(6)
    desk.own.approve(next, isProven: true)
    kept += await run.survey([9: next])
    run.arrive([
        unchecked, secret, secretAfter, early, run.drawn(7, ticket: asked),
    ])
    let checked = run.drawn(8)
    run.arrive([checked])
    kept += await run.survey([9: next])

    #expect(kept == [allowed.capturedAt, checked.capturedAt])
    #expect(run.updates.count == 0)
}

@Test func aPageRefusedForGoodLeavesTheFilterAndIsNeverKept() async {
    let run = await Rechecks()
    let desk = run.desk
    let refused = UUID()
    desk.own.show(9, as: refused)
    #expect(await run.survey([9: refused]).isEmpty)
    #expect(run.updates.count == 0)
    desk.own.leaveOut(refused)
    run.arrive([run.drawn(1), run.drawn(2, hasDrawnTime: false)])
    #expect(await run.survey([:]).isEmpty)
    #expect(run.updates.count == 1)
    run.arrive([run.drawn(3)])
    #expect(await run.survey([:]).isEmpty)
    #expect(run.updates.count == 1)
}

@Test func anUncheckedRecallWindowHasItsOwnReasonInTheLog() async {
    let run = await Rechecks()
    run.desk.own.hold(run.desk.token)
    run.arrive([run.drawn(1)])
    #expect(run.flow.ledger.snapshot.drops == [.ownWindowUnchecked: 1])
    run.flow.gate.filterChanging()
    run.arrive([run.drawn(2)])
    #expect(
        run.flow.ledger.snapshot.drops == [.ownWindowUnchecked: 1, .filterChanging: 1]
    )
}

@Test func aScreenshotAskedForBeforeAHoldIsDroppedThoughTheSamePageIsApprovedAgain() async throws {
    let run = await Rechecks()
    let ticket = try #require(run.flow.fillTicket(onDisplay: 1, at: display))
    #expect(ticket.ownWindow == run.desk.token)
    run.desk.clock.pass(.milliseconds(20))
    run.desk.own.hold(run.desk.token)
    run.desk.clock.pass(.milliseconds(20))
    run.desk.own.approve(run.desk.token, isProven: true)
    run.desk.clock.pass(.milliseconds(20))
    var late = run.drawn(1, ticket: ticket)
    late.drawnAt = nil
    run.arrive([late])
    #expect(run.flow.ledger.snapshot.drops == [.ownWindowUnchecked: 1])
    let fresh = try #require(run.flow.fillTicket(onDisplay: 1, at: display))
    var kept = run.drawn(2, ticket: fresh)
    kept.drawnAt = nil
    run.arrive([kept])
    #expect(await run.survey([9: run.desk.token]) == [kept.capturedAt])
}

@Test func aRefusedFrameMakesTheSamePageAskForItsPictureAgain() async {
    let run = await Rechecks()
    let desk = run.desk
    #expect(run.flow.gate.ownWindowNeedsPicture)
    run.arrive([run.drawn(1)])
    #expect(!run.flow.gate.ownWindowNeedsPicture)
    desk.own.hold(desk.token)
    desk.own.approve(desk.token, isProven: true)
    #expect(!run.flow.gate.ownWindowNeedsPicture)
    desk.own.hold(desk.token)
    run.arrive([run.drawn(2)])
    desk.own.approve(desk.token, isProven: true)
    #expect(run.flow.gate.ownWindowNeedsPicture)
}
