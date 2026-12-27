import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage

struct SavingStop: Equatable, Sendable {
    var since: Date?
    var settingsAreMissing = false

    var title: String {
        since.map { "Recall stopped recording at \(MenuState.time($0))" }
            ?? "Recall is stopping the recording"
    }

    var message: String { "\(title). \(Self.reason) \(advice)" }

    var advice: String {
        settingsAreMissing
            ? "\(Self.settingsFirst) \(Self.reopening) Change nothing else in that folder."
            : Self.advice
    }

    static let settingsFirst =
        "Recall’s settings file is missing too. Put the old config.json back in Recall’s data "
        + "folder first, and don’t make a new one. Without it, Recall won’t record. "
        + "Before you put it back, choose “Settings File Missing…” in the Recall menu."

    static let reason =
        "It can’t save, because part of your history on this disk can’t be read. The last few "
        + "minutes may be missing. While this lasts, Recall also can’t delete old recordings to "
        + "make room."
    static let advice = reopening + " Leave Recall’s data folder as it is."
    private static let reopening =
        "Quit Recall and open it again. It may then record again, sometimes only for a while. If "
        + "this message comes back, you can do that again, but Recall can’t repair this yet. "
        + "Recall didn’t delete your history."

    @MainActor
    func tell(
        closing: String? = nil,
        details: String,
        askedFrom place: AskedWindow.Place = .current,
        isWanted: @escaping @MainActor () -> Bool = { true },
        run: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) async {
        await RunLoopCall.answer {
            guard isWanted() else { return }
            AskedWindow.answering(askedFrom: place, takesKeyboard: false) {
                ProblemAlert.show(
                    title,
                    message: [Self.reason, advice, closing].compactMap { $0 }
                        .joined(separator: "\n\n"),
                    details: details,
                    run: { alert in
                        alert.window.preventsApplicationTerminationWhenModal = false
                        return run(alert)
                    }
                )
            }
        }
    }
}

@MainActor
final class BrokenHistory {
    private weak var database: RecallDatabase?
    private var seen = 0
    private var isLooking = false
    private(set) var needsNotice = false

    @discardableResult
    func look(
        at current: RecallDatabase,
        canNoLongerSave: @escaping @Sendable (RecallDatabase) async -> Bool = {
            await $0.canNoLongerSave()
        },
        stop: @escaping @MainActor () async -> Bool
    ) -> Task<Void, Never>? {
        if database !== current {
            database = current
            seen = 0
            needsNotice = false
        }
        let failed = current.failedSaves
        guard !isLooking, failed > seen else { return nil }
        isLooking = true
        return Task {
            defer { isLooking = false }
            let isBroken = await canNoLongerSave(current)
            guard database === current else { return }
            seen = failed
            guard isBroken, await stop() else { return }
            needsNotice = true
        }
    }

    func noticeShown() { needsNotice = false }
}

extension MenuState {
    var isSavingStopped: Bool {
        savingStopped != nil && openFailure == nil && !quitCleanupPending
    }
}

extension AppDelegate {
    func stopIfNothingCanBeSaved() {
        showSavingStopped()
        if controller.state.isSavingStopped {
            lifecycleCoordinator.enqueue { _ in }
            statusWriter.refreshStartupIfDue(controller.state)
        }
        guard let context, controller.state.savingStopped == nil, lifecycleCoordinator.running
        else { return }
        brokenHistory.look(at: context.database) { [weak self] in
            await self?.stopSaving(to: context.database) ?? false
        }
    }

    private func stopSaving(to database: RecallDatabase) async -> Bool {
        guard !isQuitting, context?.database === database else { return false }
        logger.error("the history can no longer be read or saved: stopping every source")
        let stopped = lifecycleCoordinator.stopSourcesButFollowRequests()
        controller.update {
            $0.savingStopped = SavingStop()
            $0.sourceLines = []
        }
        await stopped?.value
        controller.update {
            $0.savingStopped?.since = Date()
        }
        return true
    }

    private func showSavingStopped() {
        guard canTellThatSavingStopped, let found = controller.state.savingStopped
        else { return }
        let details = context?.database.lastFailedSave ?? ""
        let closing = controller.state.closingLine
        Task {
            await found.tell(closing: closing, details: details) { [weak self] in
                guard let self, canTellThatSavingStopped else { return false }
                brokenHistory.noticeShown()
                return true
            }
        }
    }

    private var canTellThatSavingStopped: Bool {
        brokenHistory.needsNotice && !isQuitting && controller.state.isSavingStopped
            && !awayGate.isAway
            && !controller.state.isAway && !controller.state.isAsleep
    }
}
