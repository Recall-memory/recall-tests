import CoreGraphics
import Foundation
import RecallCore
import Testing

@testable import RecallScreen

private final class Studio: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [ScreenFrame] = []
    private var asks = 0
    private var x = 10
    private var during: (@Sendable () -> Void)?
    private var blocked = false

    var kept: [ScreenFrame] { lock.withLock { frames } }
    var asked: Int { lock.withLock { asks } }
    var isBlocked: Bool { lock.withLock { blocked } }

    func keep(_ frame: ScreenFrame) { lock.withLock { frames.append(frame) } }
    func block() { lock.withLock { blocked = true } }
    func scroll(to x: Int) { lock.withLock { self.x = x } }
    func whileTaking(_ work: (@Sendable () -> Void)?) { lock.withLock { during = work } }

    func take() -> OwnWindowPicture {
        let (x, work) = lock.withLock {
            asks += 1
            return (self.x, during)
        }
        work?()
        return OwnWindowPicture(pixelBuffer: squareFrame(x: x, at: 0).pixelBuffer, displayID: 7)
    }

    func camera(_ windows: OwnWindows) -> OwnWindowCamera {
        let camera = OwnWindowCamera(
            windows: windows,
            isBlocked: { self.isBlocked },
            take: { _, _ in self.take() },
            deliver: { self.keep($0) }
        )
        windows.onChange { camera.look() }
        return camera
    }
}

private func reached(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}

@Test(.timeLimit(.minutes(5)))
func aCheckedRecallWindowIsPicturedAloneWithNoAppBesideIt() async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = studio.camera(windows)
    defer { camera.stop() }
    let token = UUID()
    windows.show(9, as: token)
    try await Task.sleep(for: .milliseconds(80))
    #expect(studio.asked == 0)
    windows.approve(token, isProven: true)
    try await reached { studio.kept.count == 1 }
    let frame = try #require(studio.kept.first)
    #expect(frame.ownWindow == token && frame.displayID == 7)
    #expect(frame.apps == VisibleApps(bundleIDs: [OwnApp.bundleID], browserWindows: 0))
    #expect(frame.shareApps == frame.apps)
    #expect(frame.filter?.hides(windowID: 9, processID: 1) == false)
    #expect(frame.filter?.hides(windowID: 8, processID: 1) == true)
    #expect(frame.visibility == .eligible)
}

@Test(.timeLimit(.minutes(5)), arguments: ["held", "replaced", "refused", "closed", "away"])
func aPictureIsThrownAwayWhenTheWindowChangesWhileItIsTaken(_ change: String) async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = studio.camera(windows)
    defer { camera.stop() }
    let token = UUID()
    studio.whileTaking {
        switch change {
        case "held":
            windows.hold(token)
            windows.approve(token, isProven: true)
            studio.whileTaking { windows.clear() }
        case "replaced": windows.show(9, as: UUID())
        case "refused": windows.leaveOut(token)
        case "away": studio.block()
        default: windows.clear()
        }
    }
    windows.show(9, as: token)
    windows.approve(token, isProven: true)
    try await reached { studio.asked > 0 }
    try await Task.sleep(for: .milliseconds(700))
    #expect(studio.kept.isEmpty)
}

@Test(.timeLimit(.minutes(5)))
func anUnchangedRecallWindowIsPicturedOnceAndAScrolledOneAgain() async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = studio.camera(windows)
    defer { camera.stop() }
    let token = UUID()
    windows.show(9, as: token)
    windows.approve(token, isProven: true)
    try await reached { studio.kept.count == 1 }
    let asked = studio.asked
    try await reached { studio.asked >= asked + 2 }
    #expect(studio.kept.count == 1)
    studio.scroll(to: 160)
    try await reached { studio.kept.count == 2 }
    #expect(studio.kept.allSatisfy { $0.ownWindow == token })
}

@Test(.timeLimit(.minutes(5)))
func newContentNeverTakesMoreThanTwoPicturesASecond() async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = studio.camera(windows)
    defer { camera.stop() }
    for turn in 1...5 {
        let token = UUID()
        windows.show(9, as: token)
        windows.approve(token, isProven: true)
        try await reached { studio.kept.count == turn }
        #expect(studio.kept.last?.ownWindow == token)
    }
    let kept = studio.kept.map(\.heldAt)
    #expect(zip(kept, kept.dropFirst()).allSatisfy { $1 - $0 >= OwnWindowCamera.spacing })
}

@Test(.timeLimit(.minutes(5)))
func aPictureThatTakesLongIsKeptWhileItsPageStays() async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = OwnWindowCamera(
        windows: windows,
        take: { _, _ in
            let picture = studio.take()
            try? await Task.sleep(for: .seconds(3))
            return picture
        },
        deliver: {
            #expect(ContinuousClock.now - $0.heldAt >= .seconds(3))
            #expect(Date().timeIntervalSince($0.capturedAt) >= 2.9)
            studio.keep($0)
        }
    )
    windows.onChange { camera.look() }
    defer { camera.stop() }
    let token = UUID()
    windows.show(9, as: token)
    windows.approve(token, isProven: true)
    try await reached { studio.kept.count == 1 || studio.asked > 1 }
    #expect(studio.kept.map(\.ownWindow) == [token])
}

@Test(.timeLimit(.minutes(5)), arguments: [true, false])
func aWindowThatIsNotProvenGivesAPictureThatIsNotEither(isProven: Bool) async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = studio.camera(windows)
    defer { camera.stop() }
    let token = UUID()
    windows.show(9, as: token)
    #expect(!windows.isProven(token))
    windows.approve(token, isProven: isProven)
    try await reached { studio.kept.count == 1 }
    let frame = try #require(studio.kept.first)
    #expect(frame.shareApps?.bundleIDs == (isProven ? [OwnApp.bundleID] : nil))
    #expect(frame.seenApps?.bundleIDs == (isProven ? nil : [OwnApp.bundleID]))
    windows.approve(token, isProven: true)
    #expect(windows.isProven(token) == isProven)
    windows.approve(token, isProven: false)
    #expect(!windows.isProven(token) && windows.approved()?.isProven == false)
}

@Test(.timeLimit(.minutes(5)))
func aStoppedCameraKeepsNothing() async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = studio.camera(windows)
    let token = UUID()
    studio.whileTaking { camera.stop() }
    windows.show(9, as: token)
    windows.approve(token, isProven: true)
    try await reached { studio.asked == 1 }
    try await Task.sleep(for: .milliseconds(150))
    windows.show(9, as: UUID())
    #expect(studio.kept.isEmpty)
}

private let place = CGRect(x: 0, y: 0, width: 400, height: 300)

private func plan(leavingOut windows: Set<UInt32> = []) -> CaptureFilterPlan {
    CaptureFilterPlan(includedProcessIDs: [10], exceptedWindowIDs: windows)
}

private func picture(_ x: Int, at time: ContinuousClock.Instant, own: UUID?) -> ScreenFrame {
    var frame = squareFrame(x: x, at: TimeInterval(x))
    frame.heldAt = time
    frame.drawnAt = time
    frame.ownWindow = own
    return frame
}

@Test func hidingSomethingElseKeepsAPictureOfOnlyRecallsWindow() async {
    let flow = FrameFlow(
        maxFramesPerSecond: 10,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [] }
    )
    await flow.started(plan: plan(), displays: [1])
    let start = ContinuousClock.now
    let token = UUID()
    flow.pictured(picture(20, at: start + .milliseconds(20), own: token))
    #expect(!flow.arrived(picture(10, at: start + .milliseconds(10), own: nil), onDisplayAt: place))
    let early = await flow.surveyed(startedAt: start, plan: plan(), displays: [1]) { _ in true }
    #expect(early.released.isEmpty)
    let after = await flow.surveyed(
        startedAt: start + .milliseconds(30),
        plan: plan(leavingOut: [5]),
        displays: [1]
    ) { _ in true }
    #expect(after.released.map(\.ownWindow) == [token])
}

@Test func picturesOfRecallComeOutInTheOrderTheyWereTakenAndNeverAfterAStop() async {
    let flow = FrameFlow(
        maxFramesPerSecond: 10,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [] }
    )
    await flow.started(plan: plan(), displays: [1])
    let start = ContinuousClock.now
    let token = UUID()
    _ = flow.arrived(picture(10, at: start + .milliseconds(10), own: nil), onDisplayAt: place)
    flow.pictured(picture(20, at: start + .milliseconds(20), own: token))
    _ = flow.arrived(picture(30, at: start + .milliseconds(30), own: nil), onDisplayAt: place)
    let released = await flow.surveyed(
        startedAt: start + .milliseconds(40),
        plan: plan(),
        displays: [1]
    ) { _ in true }.released
    #expect(released.map(\.ownWindow) == [nil, token, nil])
    flow.pictured(picture(40, at: start + .milliseconds(50), own: token))
    await flow.stopped()
    #expect(flow.ownPictures.count == 0)
}

@Test func theDisplayGetsItsOwnPictureBackAfterOneOfRecall() async {
    let flow = FrameFlow(
        maxFramesPerSecond: 10,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [] }
    )
    await flow.started(plan: plan(), displays: [1])
    #expect(!flow.gate.owesPicture(on: 1))
    flow.pictured(picture(20, at: .now, own: UUID()))
    _ = await flow.surveyed(startedAt: .now, plan: plan(), displays: [1]) { _ in true }
    #expect(flow.gate.owesPicture(on: 1))
    _ = flow.arrived(picture(30, at: .now, own: nil), onDisplayAt: place)
    let released = await flow.surveyed(startedAt: .now, plan: plan(), displays: [1]) { _ in
        true
    }.released
    #expect(released.count == 1)
    #expect(!flow.gate.owesPicture(on: 1))
}

@Test(.timeLimit(.minutes(5)))
func anUnusedMacDoesNotDrawAnUnchangedWindowAgain() async throws {
    let windows = OwnWindows()
    let studio = Studio()
    let camera = OwnWindowCamera(
        windows: windows,
        isIdle: { true },
        take: { _, _ in studio.take() },
        deliver: { studio.keep($0) }
    )
    windows.onChange { camera.look() }
    defer { camera.stop() }
    let token = UUID()
    windows.show(9, as: token)
    windows.approve(token, isProven: true)
    try await reached { studio.kept.count == 1 }
    try await Task.sleep(for: .milliseconds(1_800))
    #expect(studio.asked == 1)
    let next = UUID()
    windows.show(9, as: next)
    windows.approve(next, isProven: true)
    try await reached { studio.kept.count == 2 }
}

@Test func aConversionThatGetsStuckIsWaitedForOnceAndNeverPilesUp() async throws {
    let conversion = PictureConversion()
    let (began, release) = (AsyncStream<Void>.makeStream(), DispatchSemaphore(value: 0))
    let stuck = Task {
        await conversion.run { () -> Int? in
            began.continuation.yield()
            release.wait()
            return 1
        }
    }
    var started = began.stream.makeAsyncIterator()
    await started.next()
    for _ in 0..<20 { #expect(await conversion.run { 2 } == nil) }
    release.signal()
    #expect(await stuck.value == 1)
    #expect(await conversion.run { 3 } == 3)
}
