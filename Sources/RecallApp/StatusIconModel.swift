import RecallCore

struct StatusIconModel: Equatable {
    enum Glyph: String, CaseIterable {
        case starting
        case recording
        case paused
        case away
        case needsPermission
        case error
    }

    var glyph: Glyph
    var showsCallMark: Bool
    var tooltip: String

    static let callMarkSymbol = "phone.fill"

    init(glyph: Glyph, showsCallMark: Bool, tooltip: String) {
        self.glyph = glyph
        self.showsCallMark = showsCallMark
        self.tooltip = tooltip
    }

    init(state: MenuState) {
        let quiet = state.shownQuietStop.map { (Glyph.error, $0.message + ".") }
        let (shape, picture) = quiet ?? Self.picture(for: state)
        let lost = Self.lostChoices(state.control)
        let choice =
            state.control.videoIsUnknown && state.control.microphoneIsUnknown
            ? "choices were" : "choice was"
        let glyph = shape == .recording && lost != nil ? .needsPermission : shape
        let words =
            switch shape {
            case .paused where state.control.pauseIsUnsaved:
                String(picture.dropLast())
                    + ", but the pause isn’t saved. A restart may not keep it."
            case .paused where state.control.pauseIsUnknown && lost != nil:
                "Recall is paused and \(lost ?? "") because your saved choices were lost."
            case .paused where state.control.pauseIsUnknown:
                "Recall is paused because your saved choice was lost."
            case .recording where lost != nil, .paused where lost != nil:
                picture + " \((lost ?? "").capitalizedFirst) because your saved \(choice) lost."
            default: picture
            }
        let callMode = state.control.callMode && !state.isAsleep
        self.init(
            glyph: glyph,
            showsCallMark: callMode,
            tooltip: callMode
                ? words + " " + (state.systemAudioWarning ?? "Call mode is on.") : words
        )
        if quiet == nil, state.hasFailureBesidesPermission {
            tooltip += " Recall recording is limited."
        }
    }

    private static func lostChoices(_ control: RecordingState) -> String? {
        switch (control.videoIsUnknown, control.microphoneIsUnknown) {
        case (false, false): nil
        case (true, false): "screen video is off"
        case (false, true): "the microphone is off"
        case (true, true): "screen video and the microphone are off"
        }
    }

    private static func picture(for state: MenuState) -> (Glyph, String) {
        switch state.phase {
        case .starting:
            (.starting, "Recall is starting.")
        case .recording:
            if let problem = state.permissionProblem {
                (.recording, problem + ".")
            } else if let issue = state.videoStorageIssue {
                (.recording, issue.explanation)
            } else if state.sourceFailure {
                (.recording, "Recall recording is limited.")
            } else if state.lacksMicrophone {
                (.recording, "Recall is recording. No microphone is connected.")
            } else {
                (.recording, "Recall is recording.")
            }
        case .paused(nil):
            (.paused, "Recall is paused.")
        case .paused(let until?):
            (.paused, "Recall is paused until \(MenuState.time(until)).")
        case .asleep:
            (.paused, "Recall is paused while the Mac is asleep.")
        case .away:
            (.away, "Recall is paused while the screen is locked.")
        case .needsPermission:
            (.needsPermission, "Recall needs the Accessibility permission.")
        case .upgrading(let progress):
            (.starting, "Recall is upgrading its database, \(progress.percent)% done.")
        case .error(let message) where state.isSavingStopped:
            (.error, message)
        case .error(let message) where state.openFailure == nil && !state.quitCleanupPending:
            (.error, "Recall couldn’t save the screen’s text: \(state.plainError(message))")
        case .error(let message):
            (.error, "Recall stopped: \(state.plainError(message))")
        }
    }
}
