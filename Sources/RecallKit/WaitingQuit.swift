import Foundation

@MainActor
package final class WaitingQuit {
    package struct Steps {
        let quitsAnyway: @MainActor (RunningDeletions.Problem, [String]) async -> Bool
        let soon: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
        let afterMessage: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Bool
        let terminate: @MainActor () -> Void
        let stayedOpen: @MainActor () -> Void

        package init(
            quitsAnyway: @escaping @MainActor (RunningDeletions.Problem, [String]) async -> Bool,
            soon: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void,
            afterMessage: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Bool,
            terminate: @escaping @MainActor () -> Void,
            stayedOpen: @escaping @MainActor () -> Void
        ) {
            self.quitsAnyway = quitsAnyway
            self.soon = soon
            self.afterMessage = afterMessage
            self.terminate = terminate
            self.stayedOpen = stayedOpen
        }
    }

    private let deletions: RunningDeletions
    private var kept: QuitLimit?
    private var wasHeard = false
    private var messageWait: UUID?
    private var isShuttingDown = false

    package private(set) var limit = QuitLimit()
    package private(set) var isWaiting = false
    package private(set) var isTold = false
    package var onlyScrubs: Bool {
        deletions.onlyScrubs && deletions.isQuitWaiting == isWaiting
    }

    package init(for deletions: RunningDeletions) { self.deletions = deletions }

    package func heard() {
        wasHeard = true
        messageWait = nil
        limit = kept ?? QuitLimit()
    }

    package func shutdownStarted() {
        isShuttingDown = true
        messageWait = nil
        kept = nil
        deletions.quitStarted()
    }

    package func shutdownFailed() { isShuttingDown = false }

    package func start(_ steps: Steps) {
        guard !isWaiting else { return }
        kept = limit
        isWaiting = true
        deletions.holdQuit(within: limit)
        Task {
            let problem = await deletions.problemBeforeQuit()
            let stays = deletions.stays
            let accepted = problem == nil ? [] : deletions.running
            isWaiting = false
            if let problem {
                kept = nil
                guard await steps.quitsAnyway(problem, stays) else { return steps.stayedOpen() }
            }
            steps.soon { [weak self] in self?.quit(steps, past: accepted) }
        }
    }

    private func quit(_ steps: Steps, past accepted: Set<UUID>) {
        guard !isShuttingDown else { return }
        isTold =
            deletions.isRunning
            && (deletions.onlyScrubs || deletions.running.isSubset(of: accepted))
        wasHeard = false
        steps.terminate()
        isTold = false
        if !isWaiting { kept = nil }
        guard wasHeard else {
            let wait = UUID()
            messageWait = wait
            let isMessage = steps.afterMessage { [weak self] in
                guard let self, messageWait == wait else { return }
                messageWait = nil
                quit(steps, past: accepted)
            }
            guard !isMessage else { return }
            messageWait = nil
            return steps.stayedOpen()
        }
        if !isWaiting, !isShuttingDown { steps.stayedOpen() }
    }
}
