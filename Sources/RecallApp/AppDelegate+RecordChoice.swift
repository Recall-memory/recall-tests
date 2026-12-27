import AppKit
import RecallCore
import RecallKit

extension AppController {
    func saveEveryWindow() throws {
        let directory = control.dataDirectory
        let before = RecordChoiceFile.read(in: directory)
        if before == .privateWindowsLeftOut {
            try ConfigFile.leavePrivateWindowsOut(in: directory)
        }
        try RecordChoiceFile.save(.everyWindow, in: directory)
        do {
            try perform(.saveEveryWindow(true))
        } catch {
            RecordChoiceFile.putBack(before, in: directory)
            throw error
        }
        update {
            $0.recordChoice = .everyWindow
            $0.recordChoiceIsUnsaved = false
        }
    }

    func leavePrivateWindowsOut() throws {
        let directory = control.dataDirectory
        let noted = Result { try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory) }
        let settings = Result { try ConfigFile.leavePrivateWindowsOut(in: directory) }
        if (try? perform(.saveEveryWindow(false))) == nil {
            controlChanged(control.currentOrPaused())
            onSave()
        }
        let isSaved = (try? noted.get()) != nil
        update {
            $0.recordChoice = .privateWindowsLeftOut
            $0.recordChoiceIsUnsaved = !isSaved
            if $0.recordsPrivateWindows != nil { $0.recordsPrivateWindows = false }
        }
        try noted.get()
        try settings.get()
    }

    static func waitToSaveAgain(_ attempt: Int) async {
        let seconds = attempt == 0 ? 1 : attempt == 1 ? 5 : 30
        try? await Task.sleep(for: .seconds(seconds))
    }

    func keepSavingRecordChoice(
        wait: @escaping @MainActor (Int) async -> Void = AppController.waitToSaveAgain
    ) {
        recordChoiceRetry?.cancel()
        recordChoiceRetry = Task { @MainActor [weak self] in
            var attempt = 0
            while !Task.isCancelled, self?.state.recordChoiceIsUnsaved == true {
                await wait(attempt)
                attempt += 1
                guard !Task.isCancelled, let self, state.recordChoiceIsUnsaved else { return }
                try? leavePrivateWindowsOut()
            }
        }
    }

    func forgetUnusedRecordChoice() {
        let directory = control.dataDirectory
        guard RecordChoiceFile.read(in: directory) == .everyWindow, let saved = try? control.read(),
            !saved.visualTrial.saveEveryWindow
        else { return }
        RecordChoiceFile.putBack(nil, in: directory)
        update { $0.recordChoice = nil }
    }

    func sawRecordChoice() {
        guard state.recordsPrivateWindows != nil, state.recordChoice == nil else { return }
        try? RecordChoiceFile.save(.notChosen, in: control.dataDirectory)
        update { $0.recordChoice = .notChosen }
    }
}

extension AppDelegate {
    static let olderSettingStays =
        "Recall leaves private windows out from now on. But it couldn’t turn off an older setting for them in config.json, so an older version of Recall could record them. Check that the file isn’t locked and has no mistake in it. Then quit and reopen Recall, and it tries again."

    static let choiceNotKept =
        "Recall leaves private windows out from now on, but couldn’t save that. Make sure there’s free space and the data folder can be changed. Recall keeps trying. Until Choice Not Saved is gone from the Recall menu, don’t quit Recall."

    func record(_ choice: RecordChoice) {
        guard !awayGate.isAway, !controller.state.isAway, !controller.state.isAsleep else { return }
        do {
            switch choice {
            case .everyWindow: try controller.saveEveryWindow()
            case .privateWindowsLeftOut: try leavePrivateWindowsOut()
            case .notChosen: return
            }
            logger.log("what to record: \(choice.rawValue, privacy: .public)")
        } catch {
            logger.error("what to record: \(String(describing: error), privacy: .private)")
            let details = "\(error)"
            let message =
                choice == .everyWindow
                ? "Your choice is the same as before. " + ProblemAlert.advice(for: error)
                : controller.state.recordChoiceIsUnsaved
                    ? Self.choiceNotKept : Self.olderSettingStays
            if controller.state.recordChoiceIsUnsaved { controller.keepSavingRecordChoice() }
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    ProblemAlert.show(
                        DeleteDialogs.controlProblemTitle,
                        message: message,
                        details: details
                    )
                }
            }
        }
    }

    private func leavePrivateWindowsOut() throws {
        guard let list = context?.exclusions,
            list.current.recordsPrivateWindows || controller.state.savesEveryWindow
        else {
            return try controller.leavePrivateWindowsOut()
        }
        let place = AskedWindow.Place.current
        list.beginChange()
        if list.current.recordsPrivateWindows { list.leavePrivateWindowsOut() }
        let saved = Result { try controller.leavePrivateWindowsOut() }
        restartScreen(with: list, askedFrom: place)
        try saved.get()
    }
}
