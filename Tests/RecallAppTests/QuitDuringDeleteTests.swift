import AppKit
import Carbon.HIToolbox
import RecallStorage
import Testing

@testable import RecallApp
@testable import RecallKit

@MainActor
struct QuitDuringDeleteTests {
    private final class Shown {
        var titles: [String] = []
        var texts: [String] = []
        var open = 0
        var letsQuit = false
    }

    private let period = DeletionPeriod(minutes: 15)

    private func quits(
        after problem: RunningDeletions.Problem,
        stays: [String] = [],
        answer: NSApplication.ModalResponse
    ) async -> (quits: Bool, shown: Shown) {
        let shown = Shown()
        let problems = OpenProblems()
        let quits = await DeleteDialogs.quitsAnyway(
            after: problem,
            stays: stays,
            problems: problems
        ) { alert in
            shown.titles.append(alert.messageText)
            shown.texts.append(alert.informativeText)
            shown.open = problems.count
            shown.letsQuit = !alert.window.preventsApplicationTerminationWhenModal
            return answer
        }
        #expect(problems.count == 0)
        return (quits, shown)
    }

    @Test func onlyQuitAnywayQuitsBeforeTheDeleteIsDone() async {
        let stays = await quits(after: .stillRunning, answer: .alertFirstButtonReturn)
        #expect(!stays.quits)
        #expect(stays.shown.titles == ["Recall didn’t quit yet"])
        let leaves = await quits(after: .stillRunning, answer: .alertSecondButtonReturn)
        #expect(leaves.quits)
        let buttons = DeleteDialogs.stillDeletingAlert().buttons.map(\.title)
        #expect(buttons == ["Stay Open", "Quit Anyway"])
        let warned = await quits(
            after: .stillRunning,
            stays: ["A copy stays."],
            answer: .alertFirstButtonReturn
        )
        #expect(warned.shown.texts.first?.hasSuffix("\n\nA copy stays.") == true)
    }

    @Test func anUnfinishedDeleteNamesItsTimeAndKeepsRecallOpen() async {
        for (nothing, title, text) in [
            (true, "Recall didn’t delete anything", "deleted nothing"),
            (false, "Recall may not have deleted everything", "may still be there"),
        ] {
            let unfinished = UnfinishedDeletion(period, deletedNothing: nothing, details: "test")
            let result = await quits(
                after: .unfinished(unfinished),
                answer: .alertFirstButtonReturn
            )
            #expect(!result.quits)
            #expect(result.shown.titles == [title])
            #expect(result.shown.texts.first?.contains(text) == true)
            #expect(result.shown.texts.first?.contains("Recall didn’t quit.") == true)
            #expect(result.shown.open == 0)
            #expect(result.shown.letsQuit)
        }
    }

    @Test func aProblemTheDeleteShowsItselfIsNotShownTwice() async {
        let result = await quits(after: .alreadyTold, answer: .alertSecondButtonReturn)
        #expect(!result.quits)
        #expect(result.shown.titles.isEmpty)
    }

    @Test func onlyALogoutRestartOrShutdownIsTakenForOne() {
        func quit(reason: OSType?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            if let reason {
                event.setAttribute(
                    NSAppleEventDescriptor(typeCode: reason),
                    forKeyword: AEKeyword(kAEQuitReason)
                )
            }
            return event
        }
        for reason in [kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown] {
            #expect(DeleteDialogs.isLogoutOrShutdown(quit(reason: OSType(reason))))
        }
        #expect(!DeleteDialogs.isLogoutOrShutdown(quit(reason: OSType(kAEQuitAll))))
        #expect(!DeleteDialogs.isLogoutOrShutdown(quit(reason: nil)))
        #expect(!DeleteDialogs.isLogoutOrShutdown(nil))
    }

    @Test func onlyTryAgainHoldsUpAQuitWhileItIsOpen() async {
        var open = 0
        let problems = OpenProblems()
        let retries = await DeleteDialogs.wantsRetry(
            of: period,
            after: CocoaError(.fileWriteOutOfSpace),
            askedFrom: AskedWindow.Place(app: nil, windows: []),
            problems: problems,
            answering: { _, _, _ in
                open = problems.count
                return false
            }
        )
        #expect(!retries)
        #expect(open == 1)
        #expect(problems.count == 0)
    }

    @Test func aDeleteThatLeavesSomethingSaysThatRecallDidNotQuit() async {
        var kept = DeletedRecords(purged: true)
        kept.mayHaveKeptOpenPage = true
        var failed = DeletionReport(records: DeletedRecords(purged: true))
        failed.fileErrors = ["a file: locked"]
        for report in [DeletionReport(records: kept), failed] {
            for didNotQuit in [false, true] {
                var texts: [String] = []
                DeleteDialogs.showResult(report, didNotQuit: didNotQuit) { alert in
                    texts.append(alert.informativeText)
                    return .alertFirstButtonReturn
                }
                #expect(texts.count == 1)
                #expect(texts.first?.contains("Recall didn’t quit.") == didNotQuit)
            }
        }
        var missed: [String] = []
        await DeleteDialogs.showMissedRetry(period, didNotQuit: true) { alert in
            missed.append(alert.informativeText)
            return .alertFirstButtonReturn
        }
        for didNotQuit in [false, true] {
            var asked: [String] = []
            _ = DeleteDialogs.wantsRetry(
                of: period,
                after: CocoaError(.fileWriteOutOfSpace),
                didNotQuit: didNotQuit
            ) { alert in
                asked.append(alert.informativeText)
                return .alertFirstButtonReturn
            }
            #expect(asked.first?.contains("Recall didn’t quit.") == didNotQuit)
        }
        #expect(missed.first?.contains("Recall didn’t quit.") == true)
    }

    @Test func quitAnywayPromisesNothingAboutWhatIsLeft() {
        let text = DeleteDialogs.stillDeletingAlert().informativeText
        #expect(!text.contains("everything you chose"))
        #expect(text.contains("some or all of what you wanted to delete may still be there"))
        #expect(text.contains("reaches back to before the start of what you chose"))
        #expect(
            text.contains("so the same choice isn’t enough, and it also deletes everything newer")
        )
        #expect(text.contains("“Delete recent history” in Recall’s README"))
        #expect(text.contains("The safe choice is Stay Open"))
    }

    @Test func aConfirmedDeleteThatCannotStartIsReported() {
        for (answer, expected) in [
            (NSApplication.ModalResponse.alertSecondButtonReturn, 1), (.alertFirstButtonReturn, 0),
        ] {
            var isCurrent = true
            var reports = 0
            let confirmed = DeleteDialogs.confirm(
                minutes: 5,
                isCurrent: { isCurrent },
                ask: { _ in
                    isCurrent = false
                    return answer
                },
                becameUnavailable: { reports += 1 }
            )
            #expect(!confirmed)
            #expect(reports == expected)
        }
    }
}
