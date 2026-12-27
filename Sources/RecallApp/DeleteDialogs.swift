import AppKit
import Carbon.HIToolbox
import RecallKit

@MainActor
final class OpenProblems {
    static let inApp = OpenProblems()

    var count = 0
}

@MainActor
enum DeleteDialogs {
    private(set) static weak var question: NSWindow?
    private(set) static var asksToQuitAnyway = false

    private static func asking<Answer: Sendable>(
        _ problems: OpenProblems,
        _ question: @escaping @MainActor () -> Answer
    ) async -> Answer {
        problems.count += 1
        defer { problems.count -= 1 }
        return await RunLoopCall.answer(question)
    }

    private static func telling(
        _ problems: OpenProblems = .inApp,
        _ message: @escaping @MainActor () -> Void
    ) async {
        problems.count += 1
        await RunLoopCall.answer {
            problems.count -= 1
            message()
        }
    }

    private static func lettingQuit(
        _ run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse
    ) -> @MainActor (NSAlert) -> NSApplication.ModalResponse {
        { alert in
            alert.window.preventsApplicationTerminationWhenModal = false
            return run(alert)
        }
    }

    static func confirm(
        minutes: Int,
        isCurrent: () -> Bool,
        hasRecallWindows: Bool = false,
        ask: (@MainActor (Int) -> NSApplication.ModalResponse)? = nil,
        becameUnavailable: () -> Void = {}
    ) -> Bool {
        guard isCurrent() else { return false }
        let answer =
            ask?(minutes)
            ?? AskedWindow.asking {
                let alert = confirmationAlert(minutes: minutes, hasRecallWindows: hasRecallWindows)
                question = alert.window
                defer { question = nil }
                return show(alert)
            }
        guard answer == .alertSecondButtonReturn else { return false }
        guard isCurrent() else {
            becameUnavailable()
            return false
        }
        return true
    }

    static func confirmationAlert(minutes: Int, hasRecallWindows: Bool = false) -> NSAlert {
        let span =
            switch minutes {
            case 60: "hour"
            case RecentDuration.minutesPerDay: "24 hours"
            default: RecentDuration.phrase(minutes: minutes)
            }
        let recallWindows =
            hasRecallWindows
            ? "\n\nRecordings of Recall’s own windows made since the oldest thing deleted go too, "
                + "with everything else in those videos."
            : ""
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the last \(span)?"
        alert.informativeText =
            "Recall deletes the screen text, pins, transcripts, audio and video it saved "
            + "in the last \(span). A recording that only partly falls in that time is deleted "
            + "whole.\n\nIf a page was already open when that time began, its saved text, title, "
            + "address and pins go too, with very similar pages from just before. Of a long chat "
            + "or Terminal window, older parts can go too, even if they were saved long before. "
            + "If Recall can’t tell whether a page was open, it keeps it and says so.\n\nOlder "
            + "pages can still show some of the same text, and older pictures in your Timeline "
            + "can still show the page. \(olderPagesAdvice(minutes: minutes))"
            + "\(recallWindows)\n\n\(RecentDeleter.olderCopiesNote) This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        alert.window.preventsApplicationTerminationWhenModal = false
        let delete = alert.addButton(withTitle: "Delete")
        delete.markDestructive()
        return alert
    }

    private static func olderPagesAdvice(minutes: Int) -> String {
        guard minutes >= RecentDuration.minutesPerDay else {
            return "To delete those too, choose a longer time. It also deletes everything newer."
        }
        return "To delete those too, use the recall delete command, which reaches back up to "
            + "7 days. It also deletes everything newer. How to run it: see “The recall command "
            + "in a downloaded copy” in Recall’s README."
    }

    static func showResult(
        _ report: DeletionReport,
        askedFrom place: AskedWindow.Place,
        didNotQuit: Bool = false,
        answering: @escaping @MainActor (AskedWindow.Place, Bool, () -> Void) -> Void = {
            AskedWindow.answering(askedFrom: $0, takesKeyboard: $1, $2)
        }
    ) async {
        let opened: @MainActor @Sendable () -> Void = {
            answering(place, report.isClean) { showResult(report, didNotQuit: didNotQuit) }
        }
        if report.isComplete {
            await RunLoopCall.answer(opened)
        } else {
            await telling(.inApp, opened)
        }
    }

    static func wantsRetry(
        of period: DeletionPeriod,
        after error: any Error,
        askedFrom place: AskedWindow.Place,
        didNotQuit: Bool = false,
        problems: OpenProblems = .inApp,
        answering: @escaping @MainActor (AskedWindow.Place, Bool, () -> Bool) -> Bool = {
            AskedWindow.answering(askedFrom: $0, takesKeyboard: $1, $2)
        }
    ) async -> Bool {
        await asking(problems) {
            answering(place, false) {
                wantsRetry(of: period, after: error, didNotQuit: didNotQuit)
            }
        }
    }

    static func showResult(
        _ report: DeletionReport,
        didNotQuit: Bool = false,
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) {
        guard !report.hasFailures else {
            return showProblem(report, didNotQuit: didNotQuit, run: run)
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Deletion result"
        alert.window.preventsApplicationTerminationWhenModal = false
        alert.informativeText = message(report.summary, didNotQuit: didNotQuit)
        alert.addButton(withTitle: "OK")
        _ = run(alert)
    }

    private static func message(_ text: String, didNotQuit: Bool) -> String {
        didNotQuit
            ? text
                + "\n\nRecall didn’t quit. Close this first, then quit again if you still want to."
            : text
    }

    static func showControlProblem(_ error: any Error) {
        ProblemAlert.show(
            controlProblemTitle,
            message: controlProblemMessage(error),
            details: "\(error)"
        )
    }

    static let controlProblemTitle = "Recall could not save that change"

    static func controlProblemMessage(_ error: any Error) -> String {
        ProblemAlert.advice(for: error)
            + " The Recall menu shows whether Recall is recording."
    }

    static func showProblem(
        _ report: DeletionReport,
        didNotQuit: Bool = false,
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) {
        ProblemAlert.show(
            problemTitle,
            message: message(problemMessage(report), didNotQuit: didNotQuit),
            details: report.errorDetails.joined(separator: "\n"),
            run: lettingQuit(run)
        )
    }

    static func wantsRetry(
        of period: DeletionPeriod,
        after error: any Error,
        didNotQuit: Bool = false,
        pasteboard: NSPasteboard = .general,
        run: @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) -> Bool {
        let message = message(retryMessage(period, after: error), didNotQuit: didNotQuit)
        while true {
            switch run(retryAlert(message)) {
            case .alertSecondButtonReturn:
                ProblemAlert.copy(
                    problemTitle,
                    message: message,
                    details: "\(error)",
                    to: pasteboard
                )
            case .alertThirdButtonReturn:
                return true
            default:
                return false
            }
        }
    }

    static func retryAlert(_ message: String) -> NSAlert {
        let alert = ProblemAlert.make(problemTitle, message: message)
        alert.addButton(withTitle: "Try Again").markDestructive()
        return alert
    }

    static func retryMessage(_ period: DeletionPeriod, after error: any Error) -> String {
        "Some recordings may remain. \(ProblemAlert.advice(for: error))\n\n\(period.retryNote)"
    }

    static func showClockProblem(
        _ period: DeletionPeriod,
        _ error: ClockSetBack,
        askedFrom place: AskedWindow.Place,
        didNotQuit: Bool = false,
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) async {
        await telling {
            AskedWindow.answering(askedFrom: place, takesKeyboard: false) {
                ProblemAlert.show(
                    problemTitle,
                    message: message(period.clockNote, didNotQuit: didNotQuit),
                    details: "\(error)",
                    run: lettingQuit(run)
                )
            }
        }
    }

    static func showMissedRetry(
        _ period: DeletionPeriod,
        didNotQuit: Bool = false,
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) async {
        await telling {
            ProblemAlert.show(
                problemTitle,
                message: message(period.missedNote, didNotQuit: didNotQuit),
                details: "the history was not available",
                run: lettingQuit(run)
            )
        }
    }

    static func quitsAnyway(
        after problem: RunningDeletions.Problem,
        stays: [String] = [],
        problems: OpenProblems = .inApp,
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) async -> Bool {
        switch problem {
        case .alreadyTold:
            return false
        case .unfinished(let unfinished):
            await showUnfinished(unfinished, didNotQuit: true, problems: problems, run: run)
            return false
        case .stillRunning:
            asksToQuitAnyway = true
            defer { asksToQuitAnyway = false }
            return await RunLoopCall.answer {
                run(stillDeletingAlert(stays: stays)) == .alertSecondButtonReturn
            }
        }
    }

    static func showUnfinished(
        _ unfinished: UnfinishedDeletion,
        didNotQuit: Bool = false,
        problems: OpenProblems = .inApp,
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = show
    ) async {
        await telling(problems) {
            ProblemAlert.show(
                unfinished.deletedNothing ? nothingDeletedTitle : unclearTitle,
                message: message(unfinished.message, didNotQuit: didNotQuit),
                details: unfinished.details,
                run: lettingQuit(run)
            )
        }
    }

    static func isLogoutOrShutdown(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
            event.eventID == AEEventID(kAEQuitApplication)
        else { return false }
        let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        return [
            kAELogOut, kAEReallyLogOut, kAERestart, kAEShowRestartDialog, kAEShutDown,
            kAEShowShutdownDialog,
        ]
        .contains { reason?.typeCodeValue == OSType($0) || reason?.enumCodeValue == OSType($0) }
    }

    static func stillDeletingAlert(stays: [String] = []) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Recall didn’t quit yet"
        let text =
            "Recall was still deleting, so it stayed open. The safe choice is Stay Open: let it finish, "
            + "then quit again. If you choose Quit Anyway, some or all of what you wanted to delete may "
            + "still be there. Then open Recall and delete again, even if it already looks gone. Choose "
            + "a time that reaches back to before the start of what you chose. It counts back from now, "
            + "so the same choice isn’t enough, and it also deletes everything newer. If the menu doesn’t "
            + "reach that far, see “Delete recent history” in Recall’s README."
        alert.informativeText = ([text] + stays).joined(separator: "\n\n")
        alert.addButton(withTitle: "Stay Open")
        alert.addButton(withTitle: "Quit Anyway").markDestructive()
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    static let problemTitle = "Recall could not delete everything"
    static let nothingDeletedTitle = "Recall didn’t delete anything"
    static let unclearTitle = "Recall may not have deleted everything"

    static func problemMessage(_ report: DeletionReport) -> String {
        var message = report.plainSummary
        if report.fileErrors.count > (report.driveCopiesMayRemain ? 1 : 0) {
            message +=
                " Some files could not be removed. Copy Details lists them. Recall usually tries "
                + "again by itself. But if this history was restored from a backup, or began after an "
                + "older one went missing, some recordings can stay, encrypted, for a long time. See "
                + "“Delete recent history” in Recall’s README for how to remove those."
        }
        if report.driveCopiesMayRemain {
            message += " " + DeletionReport.driveNotAskedNote
        }
        return message
    }

    @discardableResult
    static func show(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        return alert.runModal()
    }
}
