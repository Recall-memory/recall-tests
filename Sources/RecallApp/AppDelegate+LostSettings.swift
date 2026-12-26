import AppKit
import RecallKit
import RecallStorage

@MainActor
enum LostSettings {
    nonisolated static let title = "Recall’s settings file is missing"
    nonisolated static let message =
        "Recall isn’t recording, because it no longer knows which apps and websites to leave out. "
        + "AI apps get no answers either.\n\n"
        + "Put config.json back in Recall’s data folder, for example from a Time Machine backup. "
        + "Then quit Recall and open it again."

    nonisolated static let confirmTitle = "Start without your old settings?"
    nonisolated static let confirmMessage =
        "Apps and websites you excluded will be recorded, and so will your screen if you turned "
        + "video off in that file. What you hid from AI apps will no longer be hidden. History "
        + "beyond Recall’s usual time and space limits will be deleted right away. If you back up "
        + "to Google Drive, the next backup replaces the one with your old settings.\n\n"
        + "Password apps, banks and similar websites on Recall’s own list are still left out."

    nonisolated static let advice =
        "config.json is missing from Recall’s data folder. Put it back, then try again."

    enum Answer { case notNow, showFolder, startWithout }

    static func ask() -> Answer {
        let names = ["Show Folder", "Not Now", "Start Without It…"]
        switch run(.critical, title, message, names) {
        case .alertFirstButtonReturn: return .showFolder
        case .alertThirdButtonReturn:
            let sure = run(.warning, confirmTitle, confirmMessage, ["Cancel", "Start Without It"])
            return sure == .alertSecondButtonReturn ? .startWithout : .notNow
        default: return .notNow
        }
    }

    private static func run(
        _ style: NSAlert.Style,
        _ title: String,
        _ message: String,
        _ buttons: [String]
    ) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        for name in buttons {
            let button = alert.addButton(withTitle: name)
            if name == "Not Now" { button.keyEquivalent = "\u{1b}" }
            if name == "Start Without It" { button.markDestructive() }
        }
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert.runModal()
    }
}

extension AppDelegate {
    func askAboutLostSettings() {
        guard controller.state.settingsAreLost else { return }
        RunLoopCall.soon { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isQuitting, self.controller.state.settingsAreLost else {
                    return
                }
                self.follow(AskedWindow.asking { LostSettings.ask() })
            }
        }
    }

    private func follow(_ answer: LostSettings.Answer) {
        switch answer {
        case .notNow: return
        case .showFolder: NSWorkspace.shared.open(dataDirectory)
        case .startWithout:
            do {
                try ConfigFile.startWithoutLostSettings(in: dataDirectory)
            } catch {
                logger.error("settings: \(String(describing: error), privacy: .private)")
                ProblemAlert.show(
                    "Recall could not save that change",
                    message: ProblemAlert.advice(for: error),
                    details: "\(error)"
                )
                return
            }
            controller.retryStartup { start() }
        }
    }

    func noteMissingSettings() {
        let isLost = SettingsFileMark.settingsAreLost(in: dataDirectory)
        if !isLost { CallHideRules.shared.settingsAreThere() }
        let isMissing = context != nil && isLost
        guard controller.state.settingsWentMissing != isMissing else { return }
        controller.update { $0.settingsWentMissing = isMissing }
    }

    func keepSettingsMark() {
        do {
            try SettingsFileMark.keep(in: dataDirectory)
            settingsMarkFailed = false
        } catch {
            guard !settingsMarkFailed else { return }
            settingsMarkFailed = true
            logger.error("settings mark: \(String(describing: error), privacy: .private)")
        }
    }
}
