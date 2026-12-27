import AppKit
import RecallCore
import RecallKit
import RecallStorage

struct BrowserAudioPrompt {
    let saved: ConfigFile.BrowserAudio
    let loaded: ExclusionList?
    let control: RecordingState?
    var leavesPrivateWindowsOut = false

    var action: String? {
        if saved.enabled { return loaded == nil ? "Save Off" : "Turn Off on Next Launch" }
        return loaded != nil && saved.privateWindows ? "Allow on Next Launch" : nil
    }

    var details: String {
        func settings(audio: Bool, privateWindows: Bool) -> String {
            "opt-in \(audio ? "on" : "off"), private windows \(privateWindows ? "on" : "off")"
        }
        let current =
            loaded.map {
                settings(
                    audio: $0.recordsUnverifiedBrowserAudio,
                    privateWindows: $0.recordsPrivateWindows
                )
            } ?? "settings unavailable"
        let next = settings(audio: saved.enabled, privateWindows: saved.privateWindows)
        let call =
            control.map {
                "Call mode is \($0.callMode ? "on" : "off")."
                    + ($0.paused ? " Recording is paused." : "")
            } ?? "Call mode status is unavailable."
        var lines = [
            "This requires private-window recording and Call mode. If you opt in, Recall may record system audio from an excluded site when it can’t verify the page in an on-screen browser window. Known exclusions and password protections still apply.",
            "This session • \(current)\nSaved in config.json • \(next)\n\(call)",
        ]
        if !saved.privateWindows && !saved.enabled {
            lines.append(
                leavesPrivateWindowsOut
                    ? "You chose to leave private windows out in Settings → Recording, so this isn’t available."
                    : "To opt in, first enable recordPrivateWindows in config.json. This also allows private windows to be recorded."
            )
        }
        if loaded == nil {
            lines.append(
                "Opting in requires a successful startup. Retry and the next launch both read the saved settings."
            )
        } else {
            lines.append(
                "Quit and reopen Recall to apply changes. Saving leaves this session unchanged."
            )
        }
        if loaded?.recordsUnverifiedBrowserAudio == true && control?.callMode == true {
            lines.append("To stop system audio now, turn off Call mode.")
        }
        return lines.joined(separator: "\n\n")
    }
}

extension AppDelegate {
    func showBrowserAudioSettings() {
        AskedWindow.asking { askAboutBrowserAudio() }
    }

    private func askAboutBrowserAudio() {
        do {
            let saved = try ConfigFile.BrowserAudio(dataDirectory: dataDirectory)
            let prompt = BrowserAudioPrompt(
                saved: saved,
                loaded: context?.exclusions.current,
                control: try? controller.control.read(),
                leavesPrivateWindowsOut: RecordChoiceFile.read(in: dataDirectory)
                    == .privateWindowsLeftOut
            )
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "System audio from unverified browser windows"
            alert.informativeText = prompt.details
            alert.addButton(withTitle: prompt.action == nil ? "Close" : "Cancel")
            let change = alert.addButton(withTitle: prompt.action ?? "Allow on Next Launch")
            change.isEnabled = prompt.action != nil
            if !saved.enabled { change.markDestructive() }
            guard alert.runModal() == .alertSecondButtonReturn, prompt.action != nil else { return }
            guard saved.enabled || context != nil else {
                throw ConfigFile.BrowserAudio.Failure.changed
            }
            try saved.save(!saved.enabled)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Browser audio settings were not changed"
            if case ConfigFile.BrowserAudio.Failure.changed = error {
                alert.informativeText =
                    "The settings or recording session changed while this dialog was open. Reopen the setting to review the latest values."
            } else if (error as? ConfigFileError)?.isLost == true {
                alert.informativeText =
                    "\(LostSettings.advice) The current recording settings are unchanged."
            } else {
                alert.informativeText =
                    "Check that config.json is valid and writable, then reopen this setting. The current recording settings are unchanged."
            }
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }
}
