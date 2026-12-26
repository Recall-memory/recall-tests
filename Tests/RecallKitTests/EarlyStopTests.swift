import Foundation
import RecallCore
import RecallScreen
import RecallStorage
import Testing
import os

@testable import RecallKit

private final class HandClock: Sendable {
    private let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

    var now: ContinuousClock.Instant { time.withLock { $0 } }

    func pass(_ duration: Duration) { time.withLock { $0 += duration } }
}

private struct Rig {
    let clock = HandClock()
    let locked = OSAllocatedUnfairLock(initialState: false)
    let early: EarlyStop

    init() {
        let (clock, locked) = (clock, locked)
        early = EarlyStop(now: { clock.now }) { locked.withLock { $0 } }
    }

    func moment(after duration: Duration = .seconds(1)) -> ContinuousClock.Instant {
        clock.pass(duration)
        return clock.now
    }
}

@Test func soundIsJudgedByWhenItWasHeard() {
    let rig = Rig()
    let before = rig.moment()
    rig.locked.withLock { $0 = true }
    _ = rig.moment()
    #expect(rig.early.isClosed)
    let during = rig.moment()
    rig.locked.withLock { $0 = false }
    _ = rig.moment()
    #expect(!rig.early.isClosed)
    let after = rig.moment()
    #expect(!rig.early.refuses(before))
    #expect(rig.early.refuses(during))
    #expect(!rig.early.refuses(after))
}

@Test func soundNeverWaitsForMacOSAndASlowAnswerStillCounts() async throws {
    let clock = HandClock()
    let answer = DispatchSemaphore(value: 0)
    let early = EarlyStop(now: { clock.now }) {
        answer.wait()
        clock.pass(.seconds(5))
        return true
    }
    #expect(!early.refuses(clock.now))
    #expect(!early.refuses(clock.now))
    answer.signal()
    try await waitFor { early.refuses(clock.now) }
    answer.signal()
}

@Test func soundAsksWhenItArrives() async throws {
    let clock = HandClock()
    let locked = OSAllocatedUnfairLock(initialState: false)
    let early = EarlyStop(now: { clock.now }) { locked.withLock { $0 } }
    let gate = AwayGate(early: early)
    #expect(!early.isClosed)
    locked.withLock { $0 = true }
    clock.pass(.seconds(1))
    let heard = clock.now
    #expect(!gate.audioCheck())
    try await waitFor { early.isLockNoted }
    clock.pass(.seconds(10))
    #expect(early.refuses(heard))
}

@Test func aSlowUnlockedAnswerDoesNotEndTheLockEarly() {
    let clock = HandClock()
    let questions = OSAllocatedUnfairLock(initialState: 0)
    let early = EarlyStop(now: { clock.now }) {
        let question = questions.withLock {
            $0 += 1
            return $0
        }
        guard question > 1 else { return true }
        clock.pass(.seconds(5))
        return false
    }
    #expect(early.isClosed)
    let during = clock.now + .seconds(1)
    #expect(!early.isClosed)
    #expect(early.refuses(during))
}

@Test func aLateAnswerDoesNotUndoAnUnlock() {
    let clock = HandClock()
    let box = OSAllocatedUnfairLock<EarlyStop?>(initialState: nil)
    let early = EarlyStop(now: { clock.now }) {
        clock.pass(.seconds(1))
        box.withLock { $0 }?.unlocked()
        clock.pass(.seconds(1))
        return true
    }
    box.withLock { $0 = early }
    #expect(!early.isClosed)
}

@Test func aMissingAnswerDoesNotEndTheLock() {
    let answer = OSAllocatedUnfairLock<Bool?>(initialState: true)
    let early = EarlyStop { answer.withLock { $0 } }
    #expect(early.isClosed)
    answer.withLock { $0 = nil }
    #expect(early.isClosed)
    #expect(early.refuses(.now))
    answer.withLock { $0 = false }
    #expect(!early.isClosed)
}

@Test func wakingLetsRecordingGoOnWithoutTheApp() {
    let rig = Rig()
    rig.early.sleepBegan()
    let asleep = rig.moment()
    #expect(rig.early.isClosed)
    #expect(rig.early.refuses(asleep))
    _ = rig.moment()
    rig.early.sleepEnded()
    #expect(!rig.early.isClosed)
    #expect(rig.early.refuses(asleep))
    #expect(!rig.early.refuses(rig.moment()))
}

@MainActor
@Test func anOlderWakeDoesNotOpenANewerSleep() async throws {
    let rig = Rig()
    let gate = AwayGate(early: rig.early)
    rig.early.sleepBegan()
    rig.early.sleepEnded()
    rig.early.sleepBegan()
    gate.setSleeping(true)
    gate.setSleeping(false)
    #expect(rig.early.isClosed)
    #expect(rig.early.refuses(rig.moment()))
}

@Test func anUnlockTheAppHandlesLetsSoundGoOnAtOnce() {
    let rig = Rig()
    let gate = AwayGate(early: rig.early)
    rig.locked.withLock { $0 = true }
    #expect(rig.early.isClosed)
    gate.set(.screenLocked, active: true)
    let during = rig.moment()
    rig.locked.withLock { $0 = false }
    _ = rig.moment()
    gate.set(.screenLocked, active: false)
    #expect(rig.early.refuses(during))
    #expect(!rig.early.refuses(rig.moment()))
}

@Test func anEarlyStopLeavesTheChecksOfACallAlone() {
    let rig = Rig()
    let gate = AwayGate(early: rig.early)
    let epoch = gate.audioEpoch
    rig.early.sleepBegan()
    rig.locked.withLock { $0 = true }
    #expect(rig.early.isClosed)
    #expect(gate.audioEpoch == epoch)
    #expect(!gate.stopsAudio)
}

private struct LockedDuringTheRead: ScreenSnapshotProvider {
    let early: EarlyStop

    func snapshot() throws -> ScreenSnapshot? {
        early.sleepBegan()
        return makeSnapshot("harbour", title: "After")
    }
}

@Test func aReadThatSleepInterruptsIsNotSaved() async throws {
    let rig = Rig()
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-early-stop-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let early = rig.early
    let source = ScreenTextSource(
        pipeline: CapturePipeline(
            provider: LockedDuringTheRead(early: early),
            store: store,
            exclusions: .defaults
        ),
        interval: 3600,
        isTrusted: { true },
        isAway: { early.isClosed }
    )
    _ = await source.tick()
    #expect(try store.count() == 0)
}

@Test func aSessionWithoutTheLockKeyIsUnlockedAndNoSessionIsUnknown() {
    #expect(EarlyStop.isLocked(in: ["CGSSessionScreenIsLocked": true]) == .some(true))
    #expect(EarlyStop.isLocked(in: ["kCGSSessionOnConsoleKey": true]) == .some(false))
    #expect(EarlyStop.isLocked(in: nil) == .none)
}
