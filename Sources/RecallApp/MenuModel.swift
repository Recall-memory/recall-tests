import Foundation
import RecallCore
import RecallKit
import RecallScreen

enum MenuModel {
    static let deleteChoices = RecentDuration.menuChoices
    static let pauseChoices = [(15, "15 Minutes"), (60, "1 Hour")]
    static let hotKeyPauseMinutes = 60
    static let keptTitle = "Old Recordings Kept: Check the Date…"

    static func entries(for state: MenuState, now: Date = Date()) -> [MenuEntry] {
        if state.quitCleanupPending {
            return [
                .info(state.menuStatus),
                .button(MenuButton(title: "Remote Cleanup…", action: .remoteMCP)),
                .button(MenuButton(title: "Retry Quit", action: .quit)),
            ]
        }
        var entries: [MenuEntry] = [.info(state.menuStatus)]
        if let ages = state.savedAges(at: now) { entries.append(.info(ages)) }
        if state.isDatabaseOpen, state.phase == .recording, state.menuWarning == nil,
            state.sourceLines.contains(where: {
                $0.hasPrefix("Transcription: ") && $0.contains(", processing mic audio")
            })
        {
            entries.append(.info("Processing mic audio…"))
        }
        if let line = state.privateWindowsLine { entries.append(.info(line)) }
        if state.recordChoiceIsUnsaved {
            entries.append(
                .button(
                    MenuButton(title: RecordChoiceWords.unsavedMenu, action: .settings(.recording))
                )
            )
        }
        if state.asksWhatToRecord {
            entries.append(
                .button(MenuButton(title: RecordChoiceWords.menu, action: .settings(.recording)))
            )
        }
        if state.readsOnlyChosenApps, state.phase == .recording {
            entries.append(
                .button(MenuButton(title: OverrideWords.menu, action: .settings(.permissions)))
            )
        }
        if let notice = state.lostChoiceNotice { entries.append(notice) }
        entries += state.videoNote.map { .info($0) }
        entries += state.mutedSoundLines.map(MenuEntry.info)
        if let warning = state.menuWarning { entries.append(.button(warning)) }
        if state.asksAboutDate {
            entries.append(.button(MenuButton(title: keptTitle, action: .settings(.storage))))
        }
        if state.isSetupUnfinished {
            entries.append(.button(MenuButton(title: "Finish Setup…", action: .finishSetup)))
        }
        entries += [
            .separator,
            .button(
                MenuButton(
                    title: "Search Recall…",
                    action: .openSearchPage,
                    isEnabled: !state.isAway && !state.isAsleep && state.openFailure == nil,
                    shortcut: state.searchHotKey
                )
            ),
            .button(
                MenuButton(
                    title: "Replay Last 30 Seconds",
                    action: .openRecentReplay,
                    isEnabled: state.isDatabaseOpen && state.openFailure == nil && !state.isAway
                        && !state.isAsleep,
                    shortcut: state.replayHotKey
                )
            ),
            .button(
                MenuButton(
                    title: "Pin This Window",
                    action: .pinFrontWindow,
                    isEnabled: state.isDatabaseOpen && state.openFailure == nil && !state.isAway
                        && !state.isAsleep,
                    shortcut: state.pinHotKey
                )
            ),
        ]
        if !state.isAway, !state.isAsleep, state.phase == .recording {
            switch state.contextRange {
            case .off: break
            case .ready:
                entries.append(
                    .button(MenuButton(title: "Mark Context Start", action: .beginContextRange))
                )
            case .marking:
                entries.append(
                    .button(
                        MenuButton(title: "Stop and Copy Time Range", action: .copyContextRange)
                    )
                )
                entries.append(
                    .button(MenuButton(title: "Cancel Context Marker", action: .cancelContextRange))
                )
            }
        }
        if !state.isAway, !state.isAsleep, state.isDatabaseOpen, state.openFailure == nil {
            entries += pictureEntries(for: state.pictureRange)
            if state.phase == .recording, !state.control.callMode {
                if let offer = state.meeting.offer {
                    entries.append(
                        .submenu(
                            "Notes for \(offer.endpoint.app.displayName)?",
                            [
                                .button(
                                    MenuButton(
                                        title: offer.menuTitle,
                                        action: .replyToMeeting(offer, true)
                                    )
                                ),
                                .button(
                                    MenuButton(
                                        title: "Skip This Meeting",
                                        action: .replyToMeeting(offer, false)
                                    )
                                ),
                            ]
                        )
                    )
                }
                if state.meeting.episode == nil, let notice = state.meeting.notice {
                    entries.append(
                        .button(MenuButton(title: notice.menuTitle, action: .settings(.sound)))
                    )
                }
                if let episode = state.meeting.episode {
                    if let caption = state.meetingCaption { entries.append(.info(caption)) }
                    entries.append(
                        .button(
                            MenuButton(title: "Stop Meeting Notes", action: .stopMeeting(episode))
                        )
                    )
                }
            }
            if state.phase == .recording, !state.control.callMode, state.meetingNeedsLock,
                state.meeting.offer == nil, state.meeting.episode == nil,
                state.meeting.notice == nil
            {
                entries.append(
                    .button(
                        MenuButton(
                            title: "Meeting Notes: Lock Mac Once…",
                            action: .settings(.sound)
                        )
                    )
                )
            }
            if let review = state.meeting.previous {
                entries.append(
                    .button(
                        MenuButton(title: "Review Last Meeting…", action: .reviewMeeting(review))
                    )
                )
            }
        }
        if let app = state.frontApp, !state.isAway, !state.isAsleep {
            var options = AppHideDuration.allCases.map { duration in
                MenuEntry.button(
                    MenuButton(title: duration.menuTitle, action: .setAppHide(app, duration))
                )
            }
            options.append(.separator)
            options.append(
                .button(
                    MenuButton(
                        title: "Manage What’s Hidden from AI…",
                        action: .settings(.hiddenApps)
                    )
                )
            )
            entries.append(.submenu("Hide \(app.name) from AI", options))
        }
        entries.append(.separator)
        if state.control.paused {
            entries.append(
                .button(
                    MenuButton(
                        title: "Resume Recording",
                        action: .control(.resume),
                        shortcut: state.pauseHotKey
                    )
                )
            )
        } else {
            entries.append(.button(MenuButton(title: "Pause Recording", action: .control(.pause))))
            let timed = pauseChoices.map { minutes, title in
                MenuEntry.button(
                    MenuButton(
                        title: title,
                        action: .control(.pauseFor(minutes: minutes)),
                        shortcut: minutes == hotKeyPauseMinutes ? state.pauseHotKey : nil
                    )
                )
            }
            entries.append(.submenu("Pause For", timed))
        }
        let deletes = deleteChoices.map { minutes in
            let duration =
                switch minutes {
                case 60: "Hour"
                case RecentDuration.minutesPerDay: "24 Hours"
                default: "\(minutes) Minutes"
                }
            return MenuEntry.button(
                MenuButton(
                    title: "Last \(duration)…",
                    action: .deleteLast(minutes: minutes),
                    isEnabled: state.isDatabaseOpen && state.openFailure == nil && !state.isAway
                        && !state.isAsleep
                )
            )
        }
        if state.deletionsRunning > 0 { entries.append(.info(MenuState.deletingLine)) }
        entries += [.submenu("Delete Recent", deletes), .separator]
        if let update = state.updateView, update.isReady {
            let reachable = !state.isAway && !state.isAsleep
            entries += update.menuLines(at: now).map { .info($0) }
            entries += update.nowButtons(reachable: reachable).map { .button($0) }
            if update.consent == .undecided {
                entries.append(
                    .button(
                        MenuButton(
                            title: "Choose How Recall Updates…",
                            action: .chooseUpdates,
                            isEnabled: reachable
                        )
                    )
                )
            }
            entries.append(
                .button(
                    MenuButton(
                        title: "Check for Updates…",
                        action: .checkForUpdates,
                        isEnabled: update.canCheck && reachable
                    )
                )
            )
        }
        if state.otherCopy != nil {
            entries.append(
                .button(
                    MenuButton(
                        title: "Two Copies of Recall…",
                        action: .explainOtherCopy,
                        isEnabled: !state.isAway && !state.isAsleep
                    )
                )
            )
        }
        entries += [
            .button(
                MenuButton(
                    title: "Settings…",
                    action: .openSettings,
                    isEnabled: !state.isAway && !state.isAsleep
                )
            ),
            .separator,
            .button(
                MenuButton(title: "Quit & Close AI Connections", action: .quitClosingConnections)
            ),
            .button(MenuButton(title: "Quit Recall", action: .quit)),
        ]
        return entries
    }
}

extension MenuState {
    func savedAges(at now: Date) -> String? {
        guard isDatabaseOpen, phase == .recording, menuWarning == nil, control.recordsScreen
        else { return nil }
        func age(_ date: Date?) -> String? {
            guard let date, date <= now else { return nil }
            let seconds = now.timeIntervalSince(date)
            if seconds < 60 { return "\(Int(seconds))s" }
            if seconds < 3600 { return "\(Int(seconds / 60))m" }
            if seconds < 86400 { return "\(Int(seconds / 3600))h" }
            let days = Int(seconds / 86400)
            if days < 100 { return "\(days)d" }
            if days < 365 { return "\(days / 7)w" }
            return "\(days / 365)y"
        }
        var ages: [String] = []
        if let screen = age(lastScreenText) { ages.append("Screen \(screen)") }
        if sourceLines.contains(where: { $0.hasPrefix("Audio: mic recording") }),
            let mic = age(lastMicEnd)
        {
            ages.append("Mic \(mic)")
        }
        return ages.isEmpty ? nil : ages.joined(separator: " · ") + " ago"
    }

    var permissionProblem: String? { permissionProblem(compact: false) }

    private func permissionProblem(compact: Bool) -> String? {
        if phase == .needsPermission { return "Accessibility Access Needed" }
        guard phase == .recording else { return nil }
        if sourceLines.contains(where: {
            $0.hasPrefix("Screen text: needs Accessibility permission")
        }) {
            return "Accessibility Access Needed"
        }
        if control.recordsScreenPixels
            && sourceLines.contains(where: {
                $0.hasPrefix("Visual record: stopped (needs Screen Recording permission)")
                    || $0.hasPrefix("Visual record: needs Screen Recording permission")
            })
            || control.recordsSystemAudio
                && systemStatus.hasPrefix("needs Screen Recording permission")
        {
            return compact ? "Screen Access Needed" : Self.screenAccessNeeded
        }
        if sourceLines.contains(where: { $0.hasPrefix("Audio: mic needs Microphone permission") }) {
            return Self.microphoneAccessNeeded
        }
        return nil
    }

    static let microphoneAccessNeeded = "Microphone Access Needed"
    private static let screenAccessNeeded = "Screen Recording Access Needed"

    var hasFailureBesidesPermission: Bool {
        let others: [String]
        switch permissionProblem {
        case Self.microphoneAccessNeeded: others = ["Screen text: ", "Visual record: "]
        case Self.screenAccessNeeded: others = ["Screen text: ", "Audio: "]
        default: return false
        }
        let speechFails =
            permissionProblem == Self.screenAccessNeeded && control.recordsMicrophone
            && !lacksMicrophone
            && !sourceLines.contains { $0.hasPrefix("Audio: mic needs ") }
        return shownQuietStop != nil || isScreenStuck
            || sourceFailure { line in
                others.contains(where: line.hasPrefix)
                    || speechFails && line.hasPrefix("Transcription: ")
                        && line.contains(" failed, last: ")
            }
    }

    var sourceFailure: Bool { isScreenStuck || sourceFailure { _ in true } }

    private var isScreenStuck: Bool {
        guard phase == .recording, screenIsHeld else { return false }
        return sourceLines.contains { line in
            ["Screen text: ", "Visual record: "].contains { source in
                line.hasPrefix(source + "not answering")
                    || line.hasPrefix(source + "stop still running")
            }
        }
    }

    var screenTextFails: Bool {
        if shownQuietStop?.part == .looking || isScreenStuck { return true }
        return switch phase {
        case .needsPermission, .error: true
        case .recording: SourceTrouble(lines: sourceLines).contains(.screenText)
        default: false
        }
    }

    var screenVideoFails: Bool {
        phase == .recording && control.recordsScreenPixels
            && (shownQuietStop?.part == .pictures
                || SourceTrouble(lines: sourceLines).contains(.video))
    }

    private func sourceFailure(in isIncluded: (String) -> Bool) -> Bool {
        guard phase == .recording else { return false }
        return sourceLines.filter(isIncluded).contains { line in
            if line.hasPrefix("Audio: mic ") {
                let end = line.range(of: ", system ")?.lowerBound ?? line.endIndex
                return line.hasPrefix("Audio: mic waiting to retry")
                    || line.hasPrefix("Audio: mic saving nothing")
                    || line.hasPrefix("Audio: mic not answering")
                    || line[..<end].contains(", last save failed:")
            }
            if control.recordsScreenPixels && line.hasPrefix("Visual record: ") {
                return line.hasPrefix("Visual record: stopped")
                    || line.hasPrefix("Visual record: failed to start")
                    || line.hasPrefix("Visual record: not answering")
                    || line.hasPrefix("Visual record: stop still running")
                    || line.contains(", last failure:")
            }
            if line.hasPrefix("Transcription: ") {
                return line.contains(" failed, last: ")
                    || control.recordsSystemAudio
                        && line.contains(" failed in system audio, last: ")
            }
            return line.hasPrefix("Screen text: error:")
                || line.hasPrefix("Screen text: failed to start")
                || line.hasPrefix("Screen text: not answering")
                || line.hasPrefix("Screen text: stop still running")
                || line.hasPrefix("Audio: failed to start")
                || line.hasPrefix("Audio: not answering")
                || line.hasPrefix("Audio: stop still running")
        }
    }

    private static let reopenLater =
        "Recall is deleting or cleaning up. Reopen it only after that."

    var reopenAdvice: String {
        if isHistoryBusy {
            return settingsWentMissing ? LostSettings.reopeningLater : Self.reopenLater
        }
        return settingsWentMissing ? LostSettings.reopening : "If this stays, reopen Recall."
    }

    var videoNote: [String] {
        let ifThisStays = reopenAdvice
        if isScreenStuck { return ["Your screen isn’t being recorded right now.", ifThisStays] }
        guard phase == .recording, control.recordsScreenPixels,
            let line = sourceLines.first(where: { $0.hasPrefix("Visual record: ") })
        else { return [] }
        let state = line.dropFirst("Visual record: ".count)
        let advice =
            state.contains("\(EncoderTrouble.tooManyStuck)")
            ? [isHistoryBusy || settingsWentMissing ? reopenAdvice : "Reopen Recall to fix it."]
            : ["Recall is trying again by itself.", ifThisStays]
        let troubles = [EncoderTrouble.notAnswering, .notReady].map { "\($0)" }
        if troubles.contains(where: { state.hasPrefix("stopped (" + $0) }) {
            return ["Video isn’t being saved.", "Text in pictures isn’t read either."] + advice
        }
        if state.hasPrefix("not answering") {
            return ["Video may not be saved right now.", ifThisStays]
        }
        guard state.contains(", last failure:"), troubles.contains(where: state.contains) else {
            return []
        }
        return ["Some video wasn’t saved."]
            + (state.contains("\(EncoderTrouble.recovered)")
                ? ["Recall is recording again."] : advice)
    }

    var menuStatus: String {
        if quitCleanupPending { return "Recording Stopped • Remote Cleanup Pending" }
        if initialPauseUnconfirmed && openFailure != nil { return "Recording Not Started" }
        if isKeyDenied { return "Keychain Access Needed" }
        if settingsAreLost { return "Not Recording • Settings Missing" }
        if let quiet = shownQuietStop, quiet.part == .looking { return quiet.menuTitle }
        if let problem = permissionProblem(compact: true), !hasFailureBesidesPermission {
            return problem
        }
        if let quiet = shownQuietStop { return quiet.menuTitle }
        if sourceFailure || callSoundIsNotSaved { return "Recording Limited" }
        return switch phase {
        case .error where isSavingStopped:
            closingLine != nil
                ? "Not Saving • Still Closing a Recorder"
                : savingStopped?.since == nil ? "Not Saving • Stopping…" : "Not Saving"
        case .error: openFailure == nil ? "Recording Error" : "Database Unavailable"
        case .upgrading(let progress): "Upgrading Database (\(progress.percent)%)"
        case .asleep: "Paused While Asleep"
        case .away: "Paused While Locked"
        case .paused where closingNote != nil: "Pausing • Still Closing a Recorder"
        case .recording where lacksMicrophone: "Recording • No Microphone"
        case .paused where isSetupUnfinished: "Paused • Setup Not Finished"
        default: stateLine
        }
    }

    var statusPageLine: String? {
        if shownQuietStop?.part == .looking { return menuStatus }
        guard phase == .recording else {
            return shownQuietStop == nil ? stateLine : menuStatus
        }
        return permissionProblem == nil || hasFailureBesidesPermission ? menuStatus : nil
    }

    var lostChoiceNotice: MenuEntry? {
        if control.pauseIsUnsaved { return .info(UnsavedPause.notice) }
        let paused = control.pauseIsUnknown
        let title: String
        switch (control.videoIsUnknown, control.microphoneIsUnknown) {
        case (false, false):
            return paused ? .info("Paused because your saved choice was lost") : nil
        case (true, true):
            title =
                paused
                ? "Paused, Video and Microphone Off: Saved Choices Lost…"
                : "Video and Microphone Are Off: Saved Choices Lost…"
        case (true, false):
            title =
                paused
                ? "Paused, Screen Video Off: Saved Choices Lost…"
                : "Screen Video Is Off: Saved Choice Lost…"
        case (false, true):
            title =
                paused
                ? "Paused, Microphone Off: Saved Choices Lost…"
                : "Microphone Is Off: Saved Choice Lost…"
        }
        return .button(
            MenuButton(
                title: title,
                action: .settings(control.videoIsUnknown ? .recording : .sound)
            )
        )
    }

    var menuWarning: MenuButton? {
        if databaseLost {
            return MenuButton(title: "Review Recovery Steps…", action: .settings(.diagnostics))
        }
        if settingsAreLost { return MenuButton(title: "Settings Missing…", action: .retry) }
        if settingsWentMissing, openFailure == nil {
            return MenuButton(title: "Settings File Missing…", action: .settings(.neverRecorded))
        }
        if canRetryStartup { return MenuButton(title: "Retry", action: .retry) }
        if case .error = phase {
            return MenuButton(title: "Review Status…", action: .settings(.diagnostics))
        }
        if backupRemovalPending {
            return MenuButton(title: "Deletion Incomplete…", action: .settings(.diagnostics))
        }
        if shownQuietStop?.part == .looking {
            return MenuButton(title: "Review Status…", action: .settings(.diagnostics))
        }
        let hidesSoundIssue = permissionProblem == Self.microphoneAccessNeeded && audioIssue != nil
        if permissionProblem != nil, !hasFailureBesidesPermission, !hidesSoundIssue {
            return MenuButton(title: "Review Permissions…", action: .settings(.permissions))
        }
        if audioIssue != nil {
            return MenuButton(title: "System Audio Limited…", action: .settings(.diagnostics))
        }
        if sourceFailure || shownQuietStop != nil {
            return MenuButton(title: "Review Status…", action: .settings(.diagnostics))
        }
        if earlierRecordings?.showsInMenu() == true {
            return MenuButton(
                title: "Older Recordings Not Listed…",
                action: .settings(.diagnostics)
            )
        }
        if let warning = fullBackup?.menuWarning {
            return MenuButton(title: warning + "…", action: .settings(.storage))
        }
        if googleDrive?.isOn == true {
            return MenuButton(title: "Storage Limits Are Off…", action: .settings(.storage))
        }
        return nil
    }
}
