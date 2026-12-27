import RecallProcessTestSupport
import Testing

@testable import RecallKit

@MainActor
private final class QuitRig {
    let deletions = RunningDeletions()
    let period = DeletionPeriod(minutes: 5)
    private(set) lazy var quit = WaitingQuit(for: deletions)
    var quitsAnyway = false
    var isBlocked = false
    var isMessage = true
    var shutsDown = true
    var asked: [RunningDeletions.Problem] = []
    var told: [Bool] = []
    var limits: [QuitLimit] = []
    var stayedOpen = 0
    var closed: (@MainActor @Sendable () -> Void)?
    var later: [@MainActor @Sendable () -> Void] = []
    var holdsLater = false

    func start() {
        quit.heard()
        limits.append(quit.limit)
        quit.start(
            WaitingQuit.Steps(
                quitsAnyway: { problem, _ in
                    self.asked.append(problem)
                    return self.quitsAnyway
                },
                soon: { if self.holdsLater { self.later.append($0) } else { $0() } },
                afterMessage: {
                    guard self.isMessage else { return false }
                    self.closed = $0
                    return true
                },
                terminate: { self.terminate() },
                stayedOpen: { self.stayedOpen += 1 }
            )
        )
    }

    var hasMessage: Bool { closed != nil }

    func closeMessage() { closed?() }

    func goOn() { later.removeFirst()() }

    private func terminate() {
        told.append(quit.isTold)
        guard !isBlocked else { return }
        quit.heard()
        if shutsDown { quit.shutdownStarted() }
    }
}

@MainActor
struct WaitingQuitTests {
    private let rig = QuitRig()

    @Test func recallQuitsOnceTheDeleteIsDone() async throws {
        let deletion = rig.deletions.begin(rig.period)
        rig.start()
        #expect(rig.quit.isWaiting && rig.told.isEmpty)
        deletion.finished()
        try await waitUntil("the quit") { !rig.told.isEmpty }
        #expect(rig.told == [false])
        #expect(!rig.quit.isWaiting && rig.asked.isEmpty && rig.stayedOpen == 0)
    }

    @Test func aQuitAskedForAgainKeepsTheTimeOfTheFirst() async throws {
        let deletion = rig.deletions.begin(rig.period)
        rig.start()
        rig.start()
        #expect(rig.limits[0] == rig.limits[1])
        deletion.stopped(UnfinishedDeletion(rig.period, details: "test"))
        try await waitUntil("the message") { rig.stayedOpen == 1 }
        #expect(rig.asked.count == 1 && rig.told.isEmpty)
        let next = rig.deletions.begin(rig.period)
        rig.start()
        #expect(rig.limits[2] != rig.limits[0])
        next.finished()
        try await waitUntil("the quit") { rig.told.count == 1 }
    }

    @Test func quitAnywayGoesPastTheDelete() async throws {
        rig.quitsAnyway = true
        let failing = rig.deletions.begin(rig.period)
        let running = rig.deletions.begin(rig.period)
        rig.start()
        failing.stopped(UnfinishedDeletion(rig.period, details: "test"))
        try await waitUntil("the quit") { !rig.told.isEmpty }
        #expect(rig.told == [true] && !rig.quit.isTold)
        running.finished()
    }

    @Test func aMessageThatBlocksTheQuitOnlyDelaysIt() async throws {
        rig.isBlocked = true
        let deletion = rig.deletions.begin(rig.period)
        rig.start()
        deletion.finished()
        try await waitUntil("the message") { rig.hasMessage }
        #expect(rig.told.count == 1 && rig.stayedOpen == 0)
        rig.isBlocked = false
        rig.closeMessage()
        #expect(rig.told.count == 2)
        rig.closeMessage()
        #expect(rig.told.count == 2)
    }

    @Test func quitAnywayBehindAMessageIsNoAnswerForANewerDelete() async throws {
        rig.quitsAnyway = true
        rig.isBlocked = true
        let failing = rig.deletions.begin(rig.period)
        let running = rig.deletions.begin(rig.period)
        rig.start()
        failing.stopped(UnfinishedDeletion(rig.period, details: "test"))
        try await waitUntil("the message") { rig.hasMessage }
        let newer = rig.deletions.begin(rig.period)
        rig.isBlocked = false
        rig.closeMessage()
        #expect(rig.told == [true, false])
        running.finished()
        newer.finished()
    }

    @Test func aQuitBlockedByAnythingElseIsOver() async throws {
        rig.isBlocked = true
        rig.isMessage = false
        let deletion = rig.deletions.begin(rig.period)
        rig.start()
        deletion.finished()
        try await waitUntil("the end") { rig.stayedOpen == 1 }
        #expect(rig.told.count == 1 && !rig.hasMessage)
    }

    @Test func anotherQuitReplacesTheOneBehindAMessage() async throws {
        rig.isBlocked = true
        let deletion = rig.deletions.begin(rig.period)
        rig.start()
        deletion.finished()
        try await waitUntil("the message") { rig.hasMessage }
        rig.quit.heard()
        rig.closeMessage()
        #expect(rig.told.count == 1)
    }

    @Test func aShutdownThatIsCalledOffLeavesNoUsedUpTime() async throws {
        rig.holdsLater = true
        let deletion = rig.deletions.begin(rig.period)
        rig.start()
        deletion.finished()
        try await waitUntil("the quit") { !rig.later.isEmpty }
        rig.quit.shutdownStarted()
        rig.goOn()
        #expect(rig.told.isEmpty)
        rig.quit.shutdownFailed()
        rig.quit.heard()
        #expect(rig.quit.limit != rig.limits[0])
    }

    @Test func aReplacedHistoryIsMoreThanAScrub() {
        var isThere = true
        let deletion = rig.deletions.begin(rig.period)
        deletion.onlyScrubs { isThere }
        #expect(rig.deletions.onlyScrubs)
        isThere = false
        #expect(!rig.deletions.onlyScrubs)
        deletion.finished()
    }
}
