import Foundation

@MainActor
package final class RunningDeletions {
    package enum Problem: Equatable, Sendable {
        case stillRunning
        case unfinished(UnfinishedDeletion)
        case alreadyTold
    }

    package private(set) var running: Set<UUID> = []
    private var scrubbing: [UUID: @MainActor () -> Bool] = [:]
    private var staying: [UUID: [String]] = [:]
    private var quitTimer: Task<Void, Never>?
    private var quitAnswer: Problem??
    private var quit: CheckedContinuation<Problem?, Never>?

    package private(set) var isQuitWaiting = false
    package var isRunning: Bool { !running.isEmpty }
    package var onlyScrubs: Bool { isRunning && running.allSatisfy { scrubbing[$0]?() == true } }
    package var stays: [String] { Set(staying.values.joined()).sorted() }

    package init() {}

    package func begin(_ period: DeletionPeriod) -> RunningDeletion {
        let id = UUID()
        running.insert(id)
        return RunningDeletion(id: id, period: period, all: self)
    }

    package func holdQuit(
        within limit: QuitLimit = QuitLimit(),
        wait: @escaping @Sendable (QuitLimit) async -> Void = {
            try? await Task.sleep(for: $0.left())
        }
    ) {
        guard isRunning, !isQuitWaiting else { return }
        isQuitWaiting = true
        quitAnswer = nil
        quitTimer = Task { [weak self] in
            await wait(limit)
            guard !Task.isCancelled else { return }
            self?.limitPassed()
        }
    }

    package func problemBeforeQuit() async -> Problem? {
        if let answer = quitAnswer {
            quitAnswer = nil
            return answer
        }
        guard isQuitWaiting, quit == nil else { return isRunning ? .stillRunning : nil }
        return await withCheckedContinuation { quit = $0 }
    }

    package func quitStarted() { answerQuit(.alreadyTold) }

    private func limitPassed() {
        answerQuit(onlyScrubs ? nil : .stillRunning)
    }

    fileprivate func scrubs(_ id: UUID, _ isStillThere: @escaping @MainActor () -> Bool) {
        if running.contains(id) { scrubbing[id] = isStillThere }
    }

    fileprivate func leaves(_ id: UUID, _ stays: [String]) {
        if running.contains(id) { staying[id] = stays }
    }

    fileprivate func ended(_ id: UUID, _ problem: Problem?) {
        guard running.remove(id) != nil else { return }
        scrubbing[id] = nil
        staying[id] = nil
        if problem != nil || running.isEmpty { answerQuit(problem) }
    }

    private func answerQuit(_ problem: Problem?) {
        guard isQuitWaiting else { return }
        isQuitWaiting = false
        quitTimer?.cancel()
        quitTimer = nil
        guard let waiting = quit else {
            quitAnswer = .some(problem)
            return
        }
        quit = nil
        waiting.resume(returning: problem)
    }
}

@MainActor
package struct RunningDeletion {
    fileprivate let id: UUID
    package let period: DeletionPeriod
    fileprivate let all: RunningDeletions

    package func finished() { all.ended(id, nil) }
    package func onlyScrubs(ifStillThere: @escaping @MainActor () -> Bool = { true }) {
        all.scrubs(id, ifStillThere)
    }
    package func leaves(_ stays: [String]) { all.leaves(id, stays) }
    package func willTellProblem() { all.ended(id, .alreadyTold) }
    package func stopped(_ unfinished: UnfinishedDeletion) {
        all.ended(id, .unfinished(unfinished))
    }
}

package struct UnfinishedDeletion: Equatable, Sendable {
    package let period: DeletionPeriod
    package let deletedNothing: Bool
    package let details: String
    package let stays: [String]

    package init(
        _ period: DeletionPeriod,
        deletedNothing: Bool = false,
        details: String,
        stays: [String] = []
    ) {
        self.period = period
        self.deletedNothing = deletedNothing
        self.details = details
        self.stays = stays
    }

    package var message: String {
        ([deletedNothing ? period.nothingDeletedNote : period.unfinishedNote] + stays)
            .joined(separator: "\n\n")
    }
}
