import AppKit
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

@MainActor
private final class OpenMessage {
    private(set) var shown = 0
    private(set) var othersWentOn = 0

    func open() {
        shown += 1
        var waiting = 2
        Task { @MainActor in waiting -= 1 }
        DispatchQueue.main.async { waiting -= 1 }
        let end = ContinuousClock.now + .seconds(60)
        while waiting > 0, ContinuousClock.now < end {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if waiting == 0 { othersWentOn += 1 }
    }

    func answer(_ alert: NSAlert) -> NSApplication.ModalResponse {
        open()
        return .alertFirstButtonReturn
    }
}

@MainActor
private func turnRunLoop(times: Int) {
    for _ in 0..<times {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
}

@MainActor
@Suite(.serialized)
struct OpenMessageTests {
    private let period = DeletionPeriod(minutes: 15)
    private let place = AskedWindow.Place(app: .current, windows: [])

    @Test func workGoesOnWhileADeletionResultIsOpen() async {
        let message = OpenMessage()
        let report = DeletionReport(records: DeletedRecords(moments: 3, purged: true))
        await DeleteDialogs.showResult(report, askedFrom: place) { _, _, _ in message.open() }
        #expect(message.shown == 1)
        #expect(message.othersWentOn == 1)
    }

    @Test(arguments: [true, false])
    func workGoesOnWhileAFailedDeletionAsksWhetherToTryAgain(answer: Bool) async {
        let message = OpenMessage()
        let retries = await DeleteDialogs.wantsRetry(
            of: period,
            after: CocoaError(.fileWriteOutOfSpace),
            askedFrom: place
        ) { _, _, _ in
            message.open()
            return answer
        }
        #expect(retries == answer)
        #expect(message.othersWentOn == 1)
    }

    @Test func workGoesOnWhileAnotherDeletionProblemIsOpen() async {
        let message = OpenMessage()
        await DeleteDialogs.showMissedRetry(period, run: message.answer)
        #expect(message.othersWentOn == 1)
        await DeleteDialogs.showUnfinished(
            UnfinishedDeletion(period, details: "\(CocoaError(.fileWriteOutOfSpace))"),
            run: message.answer
        )
        #expect(message.othersWentOn == 2)
        #expect(message.shown == 2)
    }

    @Test func workGoesOnWhileRecallSaysThatNothingIsSaved() async {
        let message = OpenMessage()
        let stop = SavingStop(since: Date(timeIntervalSince1970: 1_800_000_000))
        var texts: [String] = []
        await stop.tell(
            closing: "Still closing: Audio.",
            details: "x",
            askedFrom: place,
            run: { alert in
                texts.append(alert.informativeText)
                #expect(!alert.window.preventsApplicationTerminationWhenModal)
                return message.answer(alert)
            }
        )
        #expect(message.othersWentOn == 1)
        #expect(texts.first?.contains(SavingStop.advice) == true)
        #expect(texts.first?.hasSuffix("Still closing: Audio.") == true)

        await stop.tell(
            details: "x",
            askedFrom: place,
            isWanted: { false },
            run: message.answer
        )
        #expect(message.shown == 1)
    }

    @Test func aMessageOpenedInsideATaskWouldHoldWorkUp() async {
        var ran = false
        Task { @MainActor in ran = true }
        turnRunLoop(times: 5)
        #expect(!ran)
    }
}
