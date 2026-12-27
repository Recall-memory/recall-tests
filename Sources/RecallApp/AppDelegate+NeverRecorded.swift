import AppKit
import RecallCore
import RecallKit

extension AppDelegate {
    func setNeverRecorded(_ entry: ExclusionEntry, on: Bool) {
        guard !awayGate.isAway, !controller.state.isAway, !controller.state.isAsleep else { return }
        let list = context?.exclusions
        let place = AskedWindow.Place.current
        list?.beginChange()
        do {
            let saved = try ConfigFile.setExclusion(
                entry,
                on: on,
                inUse: list?.current,
                dataDirectory: dataDirectory
            )
            list?.replace(bundleIDs: saved.bundleIDs, hosts: saved.hosts)
        } catch {
            list?.endChange()
            logger.error("never recorded: \(String(describing: error), privacy: .private)")
            refreshNeverRecorded()
            ProblemAlert.show(
                "Recall could not save that change",
                message: (error as? ConfigFileError)?.isMissing == true
                    ? NeverRecordedSection.unreadable(
                        isMissing: true,
                        isRunning: list != nil,
                        state: controller.state
                    )
                    : "The list is the same as before. " + ProblemAlert.advice(for: error),
                details: "\(error)"
            )
            return
        }
        refreshNeverRecorded()
        guard let list else { return }
        restartScreen(with: list, askedFrom: place)
    }

    func restartScreen(with list: LiveExclusions, askedFrom place: AskedWindow.Place) {
        let began = ContinuousClock.now
        let restart = lifecycleCoordinator.enqueue { [weak self] sources in
            let restarted = await sources.restartScreen { list.endChange() }
            let gap = ContinuousClock.now - began
            Task { @MainActor in
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        self?.neverRecordedApplied(restarted, after: gap, askedFrom: place)
                    }
                }
            }
        }
        if restart == nil { list.endChange() }
    }

    private func refreshNeverRecorded() {
        guard let settings = searchPanel.model?.settings, settings.section == .neverRecorded
        else { return }
        settings.refresh()
    }

    static func restartProblem(isHeld: Bool) -> String {
        let now =
            isHeld
            ? "Your change counts, but Recall isn’t recording your screen now."
            : "Your change is in use, but a screen recorder isn’t answering. Some of your screen may not be saved right now."
        return now
            + " Unless you pause, it starts again when the recorder answers. If that takes long, quit Recall and open it again. This doesn’t stop sound."
    }

    private func neverRecordedApplied(
        _ restarted: Bool,
        after gap: Duration,
        askedFrom place: AskedWindow.Place
    ) {
        refreshSourceLines()
        guard !restarted else {
            logger.log("never recorded: the new list was in use after \(gap, privacy: .public)")
            return
        }
        logger.error("never recorded: screen recording did not restart")
        AskedWindow.answering(askedFrom: place, takesKeyboard: false) {
            ProblemAlert.show(
                "Screen recording didn’t restart",
                message: Self.restartProblem(
                    isHeld: context?.exclusions.isChanging == true
                ),
                details:
                    "A screen recorder didn’t answer while what Recall leaves out changed.",
                run: { $0.runModal() }
            )
        }
    }
}
