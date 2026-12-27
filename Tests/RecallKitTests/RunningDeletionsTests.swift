import Foundation
import RecallCore
import RecallProcessTestSupport
import RecallTestSupport
import Testing
import os

@testable import RecallKit
@testable import RecallStorage

@MainActor
private final class Limit {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var waits = 0

    func wait() async {
        waits += 1
        await withCheckedContinuation { waiting.append($0) }
    }

    func pass() {
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func passFirst() { waiting.removeFirst().resume() }
}

@MainActor
private final class QuitAsk {
    private(set) var answer: RunningDeletions.Problem??
    private var task: Task<Void, Never>?

    init(_ deletions: RunningDeletions, limit: Limit) {
        deletions.holdQuit { _ in await limit.wait() }
        task = Task { answer = .some(await deletions.problemBeforeQuit()) }
    }

    func finish() async -> RunningDeletions.Problem? {
        await task?.value
        return answer ?? .stillRunning
    }
}

@MainActor
struct RunningDeletionsTests {
    private let deletions = RunningDeletions()
    private let limit = Limit()
    private let period = DeletionPeriod(minutes: 5)
    private var unfinished: UnfinishedDeletion { UnfinishedDeletion(period, details: "test") }

    private func quit() async throws -> QuitAsk {
        let ask = QuitAsk(deletions, limit: limit)
        try await waitUntil { deletions.isQuitWaiting }
        return ask
    }

    @Test func aQuitWithoutADeleteDoesNotWait() async {
        deletions.holdQuit { _ in await limit.wait() }
        #expect(!deletions.isQuitWaiting)
        #expect(await deletions.problemBeforeQuit() == nil)
        #expect(limit.waits == 0)
    }

    @Test func everyWaitOfOneQuitSharesItsTwentySeconds() {
        let start = ContinuousClock.now
        let quit = QuitLimit(from: start)
        #expect(quit.left(now: start) == .seconds(20))
        #expect(quit.left(now: start + .seconds(14)) == .seconds(6))
        #expect(quit.left(atMost: .seconds(6), now: start + .seconds(5)) == .seconds(6))
        #expect(quit.left(atMost: .seconds(6), now: start + .seconds(17)) == .seconds(3))
        #expect(quit.left(now: start + .seconds(21)) == .zero)
    }

    @Test(arguments: [false, true])
    func aQuitWhoseTimeIsUsedUpWaitsNoLongerForTheDelete(onlyScrubs: Bool) async {
        let deletion = deletions.begin(period)
        if onlyScrubs { deletion.onlyScrubs() }
        deletions.holdQuit(within: QuitLimit(from: .now - .seconds(60)))
        #expect(await deletions.problemBeforeQuit() == (onlyScrubs ? nil : .stillRunning))
        #expect(deletions.isRunning)
        deletion.finished()
    }

    @Test func aQuitWaitsFromTheMomentTheDeleteWasConfirmed() async throws {
        let deletion = deletions.begin(period)
        #expect(deletions.isRunning)
        let ask = try await quit()
        for _ in 0..<100 { await Task.yield() }
        #expect(ask.answer == nil)
        deletion.finished()
        #expect(await ask.finish() == nil)
        #expect(!deletions.isRunning)
        limit.pass()
    }

    @Test func aQuitWaitsForEveryDelete() async throws {
        let first = deletions.begin(period)
        let second = deletions.begin(period)
        let ask = try await quit()
        first.finished()
        for _ in 0..<100 { await Task.yield() }
        #expect(ask.answer == nil)
        second.finished()
        #expect(await ask.finish() == nil)
        limit.pass()
    }

    @Test func aDeleteThatStopsKeepsRecallOpenAndNamesItsTime() async throws {
        let deletion = deletions.begin(period)
        let ask = try await quit()
        deletion.stopped(unfinished)
        #expect(await ask.finish() == .unfinished(unfinished))
        limit.pass()
    }

    @Test func aDeleteThatShowsItsOwnProblemKeepsRecallOpenOnce() async throws {
        let deletion = deletions.begin(period)
        let ask = try await quit()
        deletion.willTellProblem()
        deletion.stopped(unfinished)
        #expect(await ask.finish() == .alreadyTold)
        limit.pass()
    }

    @Test func aDeleteThatStopsCountsEvenIfAnotherOneFinished() async throws {
        let failing = deletions.begin(period)
        let other = deletions.begin(period)
        let ask = try await quit()
        other.finished()
        failing.stopped(unfinished)
        #expect(await ask.finish() == .unfinished(unfinished))
        limit.pass()
    }

    @Test func aProblemInTheSameMomentAsTheQuitIsKept() async {
        let deletion = deletions.begin(period)
        deletions.holdQuit { _ in await limit.wait() }
        #expect(deletions.isQuitWaiting)
        deletion.willTellProblem()
        #expect(await deletions.problemBeforeQuit() == .alreadyTold)

        let next = deletions.begin(period)
        deletions.holdQuit { _ in await limit.wait() }
        next.finished()
        #expect(await deletions.problemBeforeQuit() == nil)
        limit.pass()
    }

    @Test func theWaitEndsAtItsLimitAndALaterQuitWaitsAgain() async throws {
        let deletion = deletions.begin(period)
        let first = try await quit()
        try await waitUntil { limit.waits == 1 }
        limit.pass()
        #expect(await first.finish() == .stillRunning)
        #expect(deletions.isRunning)

        let second = try await quit()
        deletion.finished()
        #expect(await second.finish() == nil)
        limit.pass()
    }

    @Test func atTheLimitAQuitGoesOnIfOnlyTheScrubIsLeft() async throws {
        let deletion = deletions.begin(period)
        let ask = try await quit()
        #expect(!deletions.onlyScrubs)
        deletion.onlyScrubs()
        #expect(deletions.onlyScrubs)
        for _ in 0..<100 { await Task.yield() }
        #expect(ask.answer == nil)
        try await waitUntil { limit.waits == 1 }
        limit.pass()
        #expect(await ask.finish() == nil)
        #expect(deletions.isRunning)
        deletion.finished()
        #expect(!deletions.onlyScrubs)
    }

    @Test func aQuitThatStartsEndsTheOlderWait() async throws {
        let deletion = deletions.begin(period)
        let ask = try await quit()
        deletion.onlyScrubs()
        try await waitUntil { limit.waits == 1 }
        deletions.quitStarted()
        limit.pass()
        #expect(await ask.finish() == .alreadyTold)
        #expect(!deletions.isQuitWaiting)
        #expect(deletions.isRunning)
        deletion.finished()
        #expect(await deletions.problemBeforeQuit() == nil)
    }

    @Test func atTheLimitAQuitStaysIfAnotherDeleteStillRemovesThings() async throws {
        let scrubbing = deletions.begin(period)
        let removing = deletions.begin(period)
        let ask = try await quit()
        scrubbing.onlyScrubs()
        #expect(!deletions.onlyScrubs)
        try await waitUntil { limit.waits == 1 }
        limit.pass()
        #expect(await ask.finish() == .stillRunning)
        scrubbing.finished()
        scrubbing.onlyScrubs()
        #expect(!deletions.onlyScrubs)
        removing.onlyScrubs()
        #expect(deletions.onlyScrubs)
    }

    @Test func whatStaysIsKnownUntilTheDeleteEnds() {
        let first = deletions.begin(period)
        let second = deletions.begin(period)
        #expect(deletions.stays.isEmpty)
        first.leaves(["a copy", "a page"])
        second.leaves(["a copy"])
        #expect(deletions.stays == ["a copy", "a page"])
        #expect(!deletions.onlyScrubs)
        first.willTellProblem()
        #expect(deletions.stays == ["a copy"])
        second.finished()
        second.leaves(["a copy"])
        #expect(deletions.stays.isEmpty)
    }

    @Test func anUnfinishedDeleteSaysWhatStays() {
        var records = DeletedRecords()
        records.backupCannotBeReached = true
        records.mayHaveKeptOpenPage = true
        var report = DeletionReport(records: records)
        report.driveCopiesStay = true
        report.backupStays = BackupLeft.deleteNote
        #expect(report.stays.count == 4)
        #expect(report.stays.allSatisfy { report.summary.contains($0) })
        #expect(DeletionReport(records: DeletedRecords()).stays.isEmpty)
        var notAsked = DeletionReport(records: DeletedRecords())
        notAsked.driveCopiesMayRemain = true
        #expect(notAsked.stays == [DeletionReport.driveNotAskedNote])
        var oldCopy = DeletedRecords()
        oldCopy.backupErrors = ["a copy could not be removed"]
        let oldCopyStays = DeletionReport(records: oldCopy)
        #expect(oldCopyStays.stays.count == 1)
        #expect(oldCopyStays.stays.allSatisfy { oldCopyStays.summary.contains($0) })
        let told = UnfinishedDeletion(period, details: "test", stays: report.stays)
        #expect(told.message.hasPrefix(period.unfinishedNote))
        #expect(report.stays.allSatisfy { told.message.contains($0) })
        #expect(unfinished.message == period.unfinishedNote)
        let nothing = UnfinishedDeletion(period, deletedNothing: true, details: "test")
        #expect(nothing.message == period.nothingDeletedNote)
    }

    @Test func onlyTheScrubIsLeftWhenTheDeleteSaysSo() throws {
        let rig = try DeleteRig()
        defer { rig.cleanUp() }
        try rig.leave("Diary page", from: -120, through: -60)
        try rig.pause(at: -50)
        let database = rig.database
        let name = "recall.db-backup-20270113-080000"
        let copy = rig.folder.appendingPathComponent(name)
        try Data("old copy".utf8).write(to: copy)
        let staging = rig.folder.appendingPathComponent("backup-staging/left")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var told: [DeletionReport] = []
        let report = try rig.appDeleter.delete(
            DeletionPeriod(minutes: 5, now: DeleteRig.now)
        ) {
            told.append($0)
            #expect((try? database.moments.count()) == 0)
            #expect(database.hasPendingPurge)
            #expect(!FileManager.default.fileExists(atPath: copy.path))
            #expect(!FileManager.default.fileExists(atPath: staging.path))
            #expect((try? database.hasPendingBackupRemoval()) == false)
        }
        #expect(told.count == 1)
        #expect(told.first?.isComplete == true)
        #expect(told.first?.records.backups == [name])
        #expect(told.first?.records.moments == report.records.moments)
        #expect(report.records.moments > 0)
        #expect(!database.hasPendingPurge)
    }

    @Test func anOldCopyThatStaysIsKnownBeforeTheScrub() throws {
        let rig = try DeleteRig()
        defer { rig.cleanUp() }
        let folder = rig.folder
        let target = folder.appendingPathComponent("keep")
        try Data([9]).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("recall.db-backup-20270113-080000"),
            withDestinationURL: target
        )
        var told: [DeletionReport] = []
        try rig.appDeleter.delete(DeletionPeriod(minutes: 5, now: DeleteRig.now)) {
            told.append($0)
        }
        #expect(told.map(\.isComplete) == [false])
    }

    @Test func aLimitThatPassesLateDoesNotAnswerTheNextQuit() async throws {
        let first = deletions.begin(period)
        let quitOne = try await quit()
        try await waitUntil { limit.waits == 1 }
        first.finished()
        #expect(await quitOne.finish() == nil)

        let second = deletions.begin(period)
        let quitTwo = try await quit()
        try await waitUntil { limit.waits == 2 }
        limit.passFirst()
        for _ in 0..<100 { await Task.yield() }
        #expect(quitTwo.answer == nil)
        second.finished()
        limit.pass()
        #expect(await quitTwo.finish() == nil)
    }

    @Test func aRetryIsWaitedForLikeTheFirstTry() async throws {
        deletions.begin(period).willTellProblem()
        #expect(!deletions.isRunning)
        let retry = deletions.begin(period)
        let ask = try await quit()
        for _ in 0..<100 { await Task.yield() }
        #expect(ask.answer == nil)
        retry.finished()
        #expect(await ask.finish() == nil)
        limit.pass()
    }

    @Test func nothingChosenIsLeftWhenTheQuitGoesOn() async throws {
        let rig = try DeleteRig()
        defer { rig.cleanUp() }
        try rig.leave("Diary page", from: -120, through: -60)
        try rig.pause(at: -50)
        #expect(try !rig.texts().isEmpty)
        rig.database.database.setBusyTimeout(milliseconds: 120_000)
        let holder = try rig.secondConnection()
        try holder.database.execute("BEGIN IMMEDIATE")

        let deletion = deletions.begin(period)
        let ask = try await quit()
        let deleter = rig.appDeleter
        let work = Task.detached { try deleter.deleteLast(minutes: 5, now: DeleteRig.now) }
        for _ in 0..<10 { await Task.yield() }
        #expect(ask.answer == nil)
        #expect(try holder.moments.count() > 0)

        try holder.database.execute("COMMIT")
        let report = try await work.value
        #expect(report.isComplete)
        deletion.finished()
        #expect(await ask.finish() == nil)
        let next = try rig.secondConnection()
        #expect(try next.moments.count() == 0)
        limit.pass()
    }

    @Test func aReportWithFilesOrAnOpenPageLeftIsNotComplete() {
        #expect(DeletionReport(records: DeletedRecords()).isComplete)
        var kept = DeletedRecords()
        kept.mayHaveKeptOpenPage = true
        #expect(!DeletionReport(records: kept).isComplete)
        var files = DeletionReport(records: DeletedRecords())
        files.fileErrors = ["media/audio/1: could not be removed"]
        #expect(!files.isComplete)
        var copies = DeletedRecords()
        copies.backupErrors = ["a copy could not be removed"]
        #expect(!DeletionReport(records: copies).isComplete)
    }

    @Test func aReportWithCopiesThatStayOnGoogleDriveIsNotComplete() {
        var recordings = DeletionReport(records: DeletedRecords())
        recordings.driveCopiesStay = true
        #expect(!recordings.isComplete)
        var backup = DeletionReport(records: DeletedRecords())
        backup.backupStays = BackupLeft.deleteNote
        #expect(!backup.isComplete)
        var unreachable = DeletedRecords()
        unreachable.backupCannotBeReached = true
        #expect(!DeletionReport(records: unreachable).isComplete)
        var pending = DeletedRecords()
        pending.backupRemovalPending = true
        #expect(DeletionReport(records: pending).isComplete)
    }
}
