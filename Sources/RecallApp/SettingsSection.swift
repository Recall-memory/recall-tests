import Foundation
import RecallCore
import RecallKit

enum SettingsSection: String, CaseIterable, Identifiable {
    case recording = "Recording"
    case sound = "Calls & Sound"
    case neverRecorded = "Never Recorded"
    case aiApps = "AI Apps on This Mac"
    case cloudApps = "Cloud AI Apps"
    case hiddenApps = "Hidden from AI"
    case theme = "Theme"
    case shortcuts = "Shortcuts"
    case storage = "Storage"
    case general = "Startup & Updates"
    case permissions = "Permissions"
    case diagnostics = "Status"
    case developer = "Developer"

    static let first = SettingsSection.recording

    static let sidebar: [[SettingsSection]] = [
        [.recording, .sound, .neverRecorded],
        [.aiApps, .cloudApps, .hiddenApps],
        [.theme, .shortcuts, .storage, .general, .permissions, .diagnostics, .developer],
    ]

    static let screenImagesSetup =
        "Pictures show your whole screen, also messages, names and passwords you can see. "
        + "An AI app connected here gets them only after you choose Share Pictures of the Last 10 "
        + "Minutes in Recall’s menu and confirm. Recall picks at most 20, near what you said, or "
        + "spread over the 10 minutes if you said nothing, more of them at the end, and "
        + "stops after 10 minutes. Hiding isn’t a lock: an AI app that you let run commands "
        + "on this Mac can reach more than its connection gives it. What was sent goes to the "
        + "company behind the app. Turn on Save Screen Video and a sampling mode such as Steady Video Sampling in Recording. Screens "
        + "recorded without them, or before you turned this on, can’t be shared."

    static let microphoneNote =
        "Saves speech your microphone hears, and its transcript. When off, nothing new is saved from the microphone, and meeting notes can’t use it. Earlier recordings stay."

    static let noMicrophoneNote =
        "No microphone is connected. Recall starts using one by itself when you connect it."

    static let callModeNote =
        "Records sound from other apps, including people on calls. Get their consent first."

    static let trialNotes =
        "With either trial on, Recall can save encrypted lists of app identifiers, including "
        + "background apps, to check whether images can be shared. It can also save when and "
        + "why a picture was skipped."

    var id: Self { self }

    var symbol: String {
        switch self {
        case .general: "arrow.triangle.2.circlepath"
        case .recording: "record.circle"
        case .sound: "waveform"
        case .neverRecorded: "nosign"
        case .aiApps: "sparkles"
        case .cloudApps: "cloud"
        case .hiddenApps: "eye.slash"
        case .storage: "externaldrive"
        case .permissions: "hand.raised"
        case .theme: "paintpalette"
        case .shortcuts: "keyboard"
        case .diagnostics: "waveform.path.ecg"
        case .developer: "terminal"
        }
    }

    var purpose: String {
        switch self {
        case .recording: "What Recall saves from your screen."
        case .sound: "Your microphone, sound from other apps, and notes from your calls."
        case .neverRecorded: "Apps and websites Recall leaves out from now on."
        case .aiApps: "Let Claude, Codex and other AI apps on this Mac search your history."
        case .cloudApps:
            "For AI apps that run online instead of on this Mac. Also called Remote MCP."
        case .hiddenApps: "Keep an app’s screens away from AI apps. Recall still records them."
        case .theme: "The color of Recall’s window."
        case .shortcuts: "Keys that work from any app."
        case .storage: "How much space your history takes, where it is and how to remove it."
        case .general: "Open Recall when you log in, and choose how it updates."
        case .permissions: "What macOS lets Recall see and hear."
        case .diagnostics: "What Recall is doing now, and anything that needs fixing."
        case .developer: "Let your own scripts on this Mac ask Recall."
        }
    }

    func purpose(savesEveryWindow: Bool) -> String {
        guard self == .neverRecorded, savesEveryWindow else { return purpose }
        return "Apps Recall never records, and websites whose text it doesn’t save."
    }

    func entries(for state: MenuState, now: Date = .now) -> [MenuEntry] {
        var entries: [MenuEntry] = []
        func button(_ title: String, _ action: MenuAction, checked: Bool = false) {
            entries.append(.button(MenuButton(title: title, action: action, isChecked: checked)))
        }
        switch self {
        case .general:
            let build = "Recall \(RecallVersion.current)\(state.buildStamp?.suffix ?? "")"
            if let local = state.localUpdate, state.buildStamp?.verificationOnly == false,
                state.updates == nil
            {
                entries.append(.info("Running \(build)"))
                entries += localUpdateItems(local, now: now)
            } else {
                entries.append(.info(build))
                if let updates = state.updates {
                    entries += updateItems(updates, state: state, now: now)
                }
            }
            if let update = state.updateView {
                entries += Self.appUpdateEntries(update, state: state, now: now)
            }
        case .sound:
            button(
                "Record Microphone",
                .control(.toggleMicrophone),
                checked: state.control.microphoneEnabled
            )
            entries.append(.info(Self.microphoneNote))
            if state.lacksMicrophone { entries.append(.info(Self.noMicrophoneNote)) }
            if state.control.microphoneIsUnknown {
                button("Keep Microphone Off", .control(.keepMicrophoneOff))
            }
            button(
                "System Audio (Call Mode)",
                .control(.toggleCallMode),
                checked: state.control.callMode
            )
            entries.append(.info(Self.callModeNote))
            button("Review Unverified Browser Audio…", .browserAudioSettings)
        case .recording:
            button(
                "Save Screen Video",
                .control(.toggleVisualRecord),
                checked: state.control.visualRecordEnabled
            )
            entries.append(
                .info(
                    "When off, screen text is still saved, except from apps Recall can only read as a picture."
                )
            )
            if state.control.videoIsUnknown {
                button("Keep Screen Video Off", .control(.keepVisualRecordOff))
            }
            entries += Self.steadyTrialEntries(for: state)
            entries.append(
                .button(
                    MenuButton(
                        title: "Keep Browser Video Without an Address",
                        action: .control(.toggleKeepUnreadAddressLocally),
                        isChecked: state.control.visualTrial.keepUnreadAddressLocally,
                        isEnabled: !state.savesEveryWindow
                    )
                )
            )
            entries.append(
                .info(
                    "Records a browser window even when its address can’t be checked, so it may save sites you excluded. That video stays on this Mac and is never exported or shared with a model. Exclusions Recall can check still apply. This switch doesn’t add windows of Firefox, or of apps Recall recognizes as built on it."
                )
            )
            entries.append(.info(Self.trialNotes))
        case .aiApps:
            button("Manage Codex and Claude Desktop…", .openAIApps)
            button("Connect to Claude Code…", .connectClaude)
            if let line = state.claudeLine { entries.append(.info(line)) }
            entries.append(
                .button(
                    MenuButton(
                        title: "Copy Context for Claude",
                        action: .copyContext,
                        isEnabled: state.isDatabaseOpen && state.openFailure == nil && !state.isAway
                            && !state.isAsleep,
                        shortcut: state.contextHotKey
                    )
                )
            )
            if state.screenImagesOffered {
                button(
                    "Let AI apps see pictures",
                    .toggleScreenImages,
                    checked: state.screenImages == .on
                )
                if case .unavailable(let reason) = state.screenImages {
                    entries.append(.info(reason))
                }
                entries.append(.info(Self.screenImagesSetup))
            }
        case .cloudApps, .neverRecorded, .theme: break
        case .hiddenApps:
            entries.append(.info(FrontApp.hiddenAppsNote))
        case .storage:
            button("Open Data Folder", .openDataFolder)
            if let drive = state.googleDrive, drive.isOn {
                button(
                    "Keep old video and audio on Google Drive",
                    .toggleGoogleDrive,
                    checked: drive.isOn
                )
                if drive.needsSignIn {
                    button("Sign in to Google Drive again…", .signInToGoogleDrive)
                }
                if let note = drive.note { entries.append(.info(note)) }
                if drive.details != nil { button("Copy Details", .copyGoogleDriveDetails) }
            }
            if let note = state.driveCopiesNote { entries.append(.info(note)) }
            if let backup = state.fullBackup {
                entries += Self.fullBackupEntries(backup, isDatabaseOpen: state.isDatabaseOpen)
                button(PrivacyPolicy.title, .openPrivacyPolicy)
            }
        case .permissions:
            button("Request Missing Permissions…", .requestPermissions)
        case .developer:
            button("Local Server", .toggleLocalServer, checked: state.isServerEnabled)
            entries.append(.info("Search Recall works without the local server."))
        case .shortcuts:
            if let shortcut = state.searchHotKey {
                entries.append(.info("Search Shortcut  \(shortcut.symbols)"))
            }
            if let issue = state.searchShortcutIssue { entries.append(.info(issue)) }
        case .diagnostics:
            if let line = state.statusPageLine { entries.append(.info(line)) }
            if let today = state.today {
                entries.append(.info(today.line))
            } else if let count = state.momentCount {
                entries.append(.info("\(count) moments saved"))
            }
            if let permission = state.permissionProblem { entries.append(.info(permission)) }
            if let quiet = state.shownQuietStop {
                entries.append(.info(quiet.message + "."))
                entries.append(
                    .info(
                        state.isHistoryBusy
                            ? "Recall is deleting or cleaning up, which can cause this. Wait until it’s done before you quit Recall."
                                + (state.settingsWentMissing
                                    ? " Before you quit, also choose “Settings File Missing…” in its menu."
                                    : "")
                            : state.settingsWentMissing
                                ? LostSettings.reopening
                                : "If this stays, quit Recall and open it again."
                    )
                )
            }
            if let issue = state.audioIssue {
                entries.append(.info(issue.rawValue))
                if issue == .limited {
                    entries.append(
                        .info(
                            "A privacy check can mute all system audio, including calls. If a browser is involved, save your work, quit the browser completely and keep it closed while you need the sound."
                        )
                    )
                }
            }
            if state.soundRecorderIsStuck, state.shownQuietStop == nil,
                !state.videoNote.contains(where: { $0.contains("eopen") })
            {
                entries.append(.info(state.reopenAdvice))
            }
            if state.permissionProblem != nil
                || state.audioIssue == .unavailable && !state.soundRecorderIsStuck
                    && !state.onlySavingSoundFailed
            {
                button("Review Permissions…", .settings(.permissions))
            }
            if let issue = state.searchShortcutIssue { entries.append(.info(issue)) }
            if let note = state.googleDrive?.note { entries.append(.info(note)) }
            if state.googleDrive?.details != nil {
                button("Copy Details", .copyGoogleDriveDetails)
            }
            if state.backupRemovalPending {
                entries.append(.info("An old database copy may still contain deleted history."))
                entries.append(.info("Resolve the old copy before updating Recall."))
            }
            if let earlier = state.earlierRecordings {
                entries.append(.info(earlier.text))
                let advice = earlier.advice(settingsAreMissing: state.leavesOutLimitAdvice)
                entries.append(.info(advice))
            }
            let videoNote = state.videoNote.filter {
                state.shownQuietStop == nil
                    || ![LostSettings.reopening, LostSettings.reopeningLater].contains($0)
            }
            if !videoNote.isEmpty { entries.append(.info(videoNote.joined(separator: " "))) }
            entries += state.sourceLines.map { line in
                .info(
                    state.settingsWentMissing
                        ? line.replacingOccurrences(of: ", reopen Recall", with: "") : line
                )
            }
        }
        return entries
    }

    static func fullBackupEntries(
        _ backup: FullBackupStatus,
        isDatabaseOpen: Bool,
        now: Date = .now
    ) -> [MenuEntry] {
        let first =
            if backup.isTurningOff, backup.hasDamagedRecords {
                MenuButton(
                    title: "Leave the Copy There…",
                    action: .leaveBackupCopy,
                    isEnabled: isDatabaseOpen && !backup.isRemovingBackup
                )
            } else if backup.isTurningOff {
                MenuButton(
                    title: backup.isLeavingCopy
                        ? "Try Turning Off Again" : "Try Removing Again",
                    action: .retryTurningOff,
                    isEnabled: isDatabaseOpen && !backup.isRemovingBackup
                )
            } else if backup.isOn || backup.isUnreadable {
                MenuButton(
                    title: "Back Up Everything to Google Drive",
                    action: .toggleFullBackup,
                    isChecked: true,
                    isEnabled: isDatabaseOpen && !backup.isRemovingBackup
                )
            } else {
                MenuButton(
                    title: "Connect Google Drive",
                    action: .connectGoogleDrive,
                    isEnabled: isDatabaseOpen
                )
            }
        let isFree =
            isDatabaseOpen && !backup.isRunning && !backup.isRemovingOlderBackup
            && !backup.needsSignIn
        var entries: [MenuEntry] = [.button(first)]
        entries += backup.lines(now: now).map { .info($0) }
        if backup.offersSignIn {
            let title = "Sign in to Google Drive again…"
            entries.append(.button(MenuButton(title: title, action: .signInToGoogleDrive)))
            if let note = backup.signInNote { entries.append(.info(note)) }
        }
        if backup.isOn, !backup.hasDamagedRecords {
            entries.append(
                .button(
                    MenuButton(
                        title: "Back Up Now",
                        action: .backUpNow,
                        isEnabled: isFree
                    )
                )
            )
        }
        if backup.offersOldMacsRemoval {
            entries.append(
                .button(
                    MenuButton(
                        title: "Remove the Older Backup…",
                        action: .removeOldMacsBackup,
                        isEnabled: isFree
                    )
                )
            )
        }
        let more = backup.howItWorks().map { MenuEntry.info($0) }
        if !more.isEmpty { entries.append(.submenu(FullBackupStatus.howItWorksTitle, more)) }
        if !isDatabaseOpen, backup.restoreOffer != .none {
            let title =
                backup.restoreOffer == .unlock
                ? "Unlock with Your Recovery Code…" : "Restore from Google Drive…"
            entries.append(.button(MenuButton(title: title, action: .restoreFromDrive)))
        }
        return entries
    }

    static func steadyTrialEntries(for state: MenuState) -> [MenuEntry] {
        [
            .button(
                MenuButton(
                    title: "Steady Video Sampling",
                    action: .control(.toggleSteadySampling),
                    isChecked: state.control.visualTrial.steadySampling
                )
            ),
            .info(
                "Saves a picture of each display every second, with the pointer, even when nothing changes. Uses more disk and energy, so older video is removed sooner."
            ),
        ]
    }

    static func appUpdateEntries(
        _ update: AppUpdateMenuState,
        state: MenuState,
        now: Date
    ) -> [MenuEntry] {
        if case .unavailable(let reason) = update.availability {
            return [.info(reason.settingsExplanation)]
                + (reason.nextStep.map { [.info($0)] } ?? [])
        }
        var entries: [MenuEntry] = [.info(update.statusLine)]
        entries += update.choices.map { choice in
            .button(
                MenuButton(
                    title: choice.settingsTitle,
                    action: .setUpdateConsent(choice),
                    isChecked: update.consent == choice
                )
            )
        }
        if update.consent == .automatic, !update.allowsAutomatic {
            entries.append(
                .info("This build asks before installing, so Recall will ask you first.")
            )
        }
        let reachable = !state.isAway && !state.isAsleep
        entries += update.settingsLines(at: now).map { .info($0) }
        entries += update.nowButtons(reachable: reachable).map { .button($0) }
        entries.append(
            .button(
                MenuButton(
                    title: "Check for Updates…",
                    action: .checkForUpdates,
                    isEnabled: update.canCheck && reachable
                )
            )
        )
        return entries
    }

    private func localUpdateItems(
        _ progress: LocalUpdateMonitor.Progress,
        now: Date
    ) -> [MenuEntry] {
        let line: String
        switch progress {
        case .checking: line = "Checking local update files…"
        case .finished(.empty): line = "No local update staged"
        case .finished(.unavailable): line = "Couldn’t verify the local update"
        case .finished(.onDisk(let revision)):
            line = "Installed on disk · \(revision.prefix(8))"
        case .finished(.verified(let revision, let checked, let expires)):
            if checked <= now, now < expires {
                let time = checked.formatted(date: .omitted, time: .shortened)
                line = "Update \(revision.prefix(8)) · Files verified at \(time)"
            } else {
                line = "Update needs a fresh check"
            }
        }
        return [
            .info(line),
            .button(
                MenuButton(
                    title: "Check for Local Updates",
                    action: .checkLocalUpdate,
                    isEnabled: progress != .checking
                )
            ),
        ]
    }

    private func updateItems(
        _ updates: UpdateMenuState,
        state: MenuState,
        now: Date
    ) -> [MenuEntry] {
        let status = updates.availability(in: state)
        var entries: [MenuEntry] = [
            .button(
                MenuButton(
                    title: "Update Now",
                    action: .updateNow(updates.id),
                    isEnabled: status == .ready && !updates.isChecking
                )
            )
        ]
        let statusLine: String? =
            switch status {
            case .ready: nil
            case .call: "Update deferred until call mode is off"
            case .unsafeCapture: "Update deferred until capture is safe"
            case .paused: "Update deferred until recording resumes"
            case .uncertain: "Update unavailable until Recall can check safely"
            case .busy: "Updater busy. Try again in a moment."
            }
        if updates.isChecking {
            entries.append(.info("Checking for updates…"))
        } else if let statusLine {
            entries.append(.info(statusLine))
        }
        let revision = updates.candidateRevision
        if revision.wholeMatch(of: /[0-9a-f]{40}/) != nil {
            entries.append(.info("Candidate revision \(revision.prefix(8))"))
        }
        if updates.nextCheck <= now {
            entries.append(.info("Daily update check due"))
        } else {
            let relative = RelativeDateTimeFormatter().localizedString(
                for: updates.nextCheck,
                relativeTo: now
            )
            entries.append(.info("Next daily update check \(relative)"))
        }
        return entries
    }
}

extension AppUpdateMenuState {
    var statusLine: String {
        if let version = pendingVersion { return pendingLine(version) }
        switch consent {
        case .undecided:
            return
                "Automatic updates are off. Choose below if you want Recall to check for updates. Nothing changes until you choose."
        case .off:
            return "Recall checks for updates only when you ask."
        case .notify:
            return "Recall checks once a day and asks before installing."
        case .automatic:
            return allowsAutomatic
                ? "Recall checks once a day and installs updates when you take a short break. Your other apps stay open. Open text connections can keep using the previous version. Screen image connections may need to reconnect."
                : "Recall checks once a day and asks before installing."
        }
    }

    var hasRestart: Bool { pendingVersion != nil || waiting != nil }

    func pendingLine(_ version: String) -> String {
        libraryUnavailable || waiting == .startupFailed
            ? "Recall \(version) is downloaded." : "Recall \(version) is ready to install."
    }

    func recentResult(at now: Date) -> UpdateNowResult? {
        guard let nowResult, let nowResultAt, now >= nowResultAt,
            now.timeIntervalSince(nowResultAt) < nowResult.shownFor
        else { return nil }
        return nowResult
    }

    func menuLines(at now: Date) -> [String] {
        let wait = waitLine.map { [$0] } ?? []
        if let step = nowStep {
            if case .waiting = step { return [step.line] + wait }
            return [step.line]
        }
        if let result = recentResult(at: now) { return [result.line] }
        if !mayUpdateNow { return [UpdateNowResult.notSigned.line] }
        if let version = pendingVersion { return [pendingLine(version)] + wait }
        if hasRestart { return wait }
        if let version = offeredVersion { return ["Recall \(version) is available."] }
        return []
    }

    func settingsLines(at now: Date) -> [String] {
        if let step = nowStep {
            if case .waiting = step { return waitLine.map { [$0] } ?? [step.line] }
            return [step.line]
        }
        if let result = recentResult(at: now) { return [result.line] }
        if !mayUpdateNow { return [UpdateNowResult.notSigned.line] }
        if hasRestart { return waitLine.map { [$0] } ?? [] }
        if let version = offeredVersion { return ["Recall \(version) is available."] }
        return []
    }

    func nowButtons(reachable: Bool) -> [MenuButton] {
        guard isReady, mayUpdateNow else { return [] }
        let update = MenuButton(title: "Update Now", action: .updateAppNow, isEnabled: reachable)
        let blocked = libraryUnavailable || waiting == .startupFailed
        guard let step = nowStep else { return blocked ? [] : [update] }
        if case .handedOff = step { return [] }
        let cancel = MenuButton(title: "Cancel Update", action: .cancelAppUpdate)
        return commandStarted && step.isStaged && !blocked ? [update, cancel] : [cancel]
    }

    var activityLabel: String? {
        switch nowStep {
        case .checking?, .downloading?: "Updating"
        case .restarting?, .handedOff?: "Restarting"
        case .waiting?, nil: nil
        }
    }

    func report(at now: Date) -> AppUpdateReport {
        var report = summary(at: now)
        let recent = answers.filter {
            now >= $0.at && now.timeIntervalSince($0.at) < Self.answersShownFor
        }
        report.answers = recent.isEmpty ? nil : recent
        report.session = session
        if case .ready = availability { report.requests = AppUpdateReport.requestsVersion }
        return report
    }

    private func summary(at now: Date) -> AppUpdateReport {
        if case .unavailable(let reason) = availability {
            let line = ([reason.explanation] + [reason.nextStep].compactMap { $0 })
                .joined(separator: " ")
            return AppUpdateReport(phase: .unavailable, line: line)
        }
        if let step = nowStep {
            let phase: AppUpdateReport.Phase =
                switch step {
                case .checking: .checking
                case .downloading: .downloading
                case .waiting: .waiting
                case .restarting, .handedOff: .restarting
                }
            let handedOff = if case .handedOff = step { true } else { false }
            return AppUpdateReport(
                phase: phase,
                line: menuLines(at: now).joined(separator: " "),
                version: step.version,
                cancelable: !handedOff
            )
        }
        if let result = recentResult(at: now) {
            return AppUpdateReport(phase: result.phase, line: result.line, version: result.version)
        }
        guard mayUpdateNow else {
            return AppUpdateReport(phase: .unavailable, line: UpdateNowResult.notSigned.line)
        }
        return AppUpdateReport(
            phase: .available,
            line: menuLines(at: now).joined(separator: " "),
            version: pendingVersion ?? offeredVersion
        )
    }

    static let answersShownFor: TimeInterval = 60

    var waitLine: String? {
        if libraryUnavailable, pendingVersion != nil || nowStep != nil {
            return UpdateWait.startupFailed.explanation
        }
        var reasons: [String] = []
        for hold in heldBy where !reasons.contains(hold.settingsPhrase) {
            reasons.append(hold.settingsPhrase)
        }
        if !reasons.isEmpty {
            return "Waiting until \(reasons.joined(separator: " and ")) before restarting."
        }
        if let waiting { return waiting.explanation }
        guard consent == .automatic, allowsAutomatic else { return nil }
        return "Recall will restart to finish when it’s idle, or when you quit it."
    }
}

extension UpdateConsent {
    var settingsTitle: String {
        switch self {
        case .undecided: "Not Chosen"
        case .off: "Don’t Check Automatically"
        case .notify: "Check Daily and Ask Before Installing"
        case .automatic: "Install Updates Automatically"
        }
    }
}

extension UpdateHolds.Reason {
    var settingsPhrase: String {
        switch self {
        case .recording: "the current moment is saved"
        case .clientRequest: "an AI app request finishes"
        case .userInteraction: "an open Recall dialog closes"
        case .onboarding: "setup finishes"
        }
    }
}
