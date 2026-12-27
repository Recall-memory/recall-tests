import AppKit
import RecallKit
import RecallServer
import RecallStorage

extension AppDelegate {
    func wireAppUpdater() {
        let updater = appUpdater
        updater.verifySigning = { done in
            let bundle = Bundle.main.bundleURL
            Task.detached(priority: .userInitiated) {
                let status = SignedUpdateIdentity.check(bundle: bundle)
                await done(status)
            }
        }
        updater.libraryUnavailable = { [unowned self] in
            controller.state.openFailure != nil && context == nil
        }
        updater.measureLibrary = { [unowned self] cutoff, done in
            guard let database = context?.database else {
                done(nil)
                return
            }
            Task.detached(priority: .userInitiated) {
                let proof = try? UpdateLibraryProof(
                    schema: database.schemaVersion(),
                    history: database.holdsHistory(before: cutoff)
                )
                await done(proof)
            }
        }
        guard updater.isAvailable else {
            if case .unavailable(let reason) = updater.availability {
                logger.log("signed updates off: \(String(describing: reason), privacy: .public)")
            }
            return
        }
        updater.mayStart = { [unowned self] in
            !awayGate.isAway && !controller.state.isAsleep
                && OnboardingRecord.load(from: dataDirectory) != nil
        }
        var quiet = UpdateClientWindow()
        updater.appWait = { [unowned self] in
            let busy =
                localServer?.hasActiveRequests == true || visualSharing.hasActiveRequests
                || remoteAccess.hasActiveRequests
            let settled = quiet.ready(busy: busy, at: .now)
            if let reason = updateRelaunchWait() { return reason }
            if busy { return .held(.clientRequest) }
            guard settled else {
                Task { @MainActor [weak appUpdater] in
                    try? await Task.sleep(for: .milliseconds(400))
                    appUpdater?.tick()
                }
                return .checkingClients
            }
            return nil
        }
        updater.idleSeconds = { ScreenTextSource.secondsSinceLastInput() }
        updater.interacting = {
            NSApp.modalWindow != nil
                || NSApp.windows.contains {
                    $0.isVisible
                        && ($0.styleMask.contains(.titled)
                            || ($0 as? SearchWindow)?.model?.settings != nil)
                }
        }
        updater.freeBytes = {
            let values = try? Bundle.main.bundleURL.deletingLastPathComponent().resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            )
            return values?.volumeAvailableCapacityForImportantUsage
        }
        keepWayBack(for: updater)
        updater.showsOffers = true
        updater.log = { [logger] line in logger.log("\(line, privacy: .public)") }
        updater.tick()
    }

    private func keepWayBack(for updater: AppUpdater) {
        guard ProcessInfo.processInfo.environment[DataDirectory.environmentKey] == nil else {
            return
        }
        let store = UpdateWayBack(dataDirectory: dataDirectory)
        store.clearLeftover()
        if let result = store.result() {
            if result.version == UpdateWayBackKeeper.runningVersion {
                updater.returned(result)
            } else {
                store.forgetResult()
            }
        }
        let keeper = UpdateWayBackKeeper(store: store)
        keeper.changed = { [weak updater] in updater?.tick() }
        updater.wayBack = { [unowned self] in keeper.wait(hadLibrary: context != nil) }
        updater.watchRelaunch = { [logger] in
            do {
                guard let code = keeper.code, store.holds(code) else {
                    throw UpdateWayBack.Failure.unavailable
                }
                try UpdateGuardLaunch.start(command: store.command, code: code)
            } catch {
                logger.error("the update guard did not start")
            }
        }
        updater.endWatch = { try? store.forgetCopy() }
        UpdateWayBackKeeper.endWatchOnQuit(store)
    }

    func updateRelaunchWait() -> UpdateWait? {
        let state = controller.state
        if context != nil, SettingsFileMark.settingsAreLost(in: dataDirectory) {
            return .settingsMissing
        }
        if let wait = UpdateWait.keepingPause(controller.control) { return wait }
        if controller.state.recordChoiceIsUnsaved { return .unsavedRecordChoice }
        if awayGate.isAway || state.isAway || state.isAsleep || meetingNotes.holdsNotes {
            return .locked
        }
        if let wait = meetingNotes.updateWait { return wait }
        return meetings.updateWait(
            callMode: state.control.callMode,
            onCall: UpdateCallCheck().onCall,
            backupRemoval: state.backupRemovalPending,
            libraryOpen: context != nil,
            libraryFailed: state.openFailure != nil && !isStarting,
            workIdle: updateWorkIdle()
        )
    }
}
