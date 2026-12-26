import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallApp

private func flat(_ entries: [MenuEntry]) -> [MenuEntry] {
    entries.flatMap { entry -> [MenuEntry] in
        if case .submenu(_, let children) = entry { return flat(children) }
        return [entry]
    }
}

private func buttons(_ entries: [MenuEntry]) -> [MenuButton] {
    flat(entries).compactMap {
        if case .button(let button) = $0 { return button }
        return nil
    }
}

private func submenu(_ title: String, in entries: [MenuEntry]) -> [MenuEntry]? {
    for case .submenu(title, let children) in entries {
        return children
    }
    return nil
}

private func infoLines(_ entries: [MenuEntry]) -> [String] {
    entries.compactMap {
        if case .info(let text) = $0 { return text }
        return nil
    }
}

@Test func whileRecordingTheMenuOffersPauseAndTimedPauses() {
    var state = MenuState()
    state.lastTick = .recording
    state.momentCount = 42
    state.isDatabaseOpen = true
    state.pauseHotKey = HotKeyCombo(parsing: "ctrl+opt+cmd+R")

    let entries = MenuModel.entries(for: state)
    let titles = buttons(entries).map(\.title)

    #expect(infoLines(entries).contains("Recording"))
    #expect(infoLines(entries) == ["Recording"])
    #expect(infoLines(SettingsSection.diagnostics.entries(for: state)).contains("42 moments saved"))
    #expect(titles.contains("Pause Recording"))
    let timed = buttons(submenu("Pause For", in: entries) ?? [])
    #expect(timed.map(\.title) == ["15 Minutes", "1 Hour"])
    #expect(!titles.contains("Resume Recording"))
    #expect(!titles.contains("Retry"))
    let pause = buttons(entries).first { $0.action == .control(.pause) }
    #expect(pause?.shortcut == nil)
    #expect(timed.map(\.shortcut?.symbols) == [nil, "⌃⌥⌘R"])
    let deletes = buttons(submenu("Delete Recent", in: entries) ?? [])
    #expect(
        deletes.map(\.title) == [
            "Last 5 Minutes…", "Last 15 Minutes…", "Last Hour…", "Last 24 Hours…",
        ]
    )
    #expect(deletes.map(\.action) == MenuModel.deleteChoices.map { .deleteLast(minutes: $0) })
    #expect(deletes.allSatisfy { $0.isEnabled })
    #expect(
        entries.compactMap { entry -> String? in
            switch entry {
            case .button(let item): item.title
            case .submenu(let title, _): title
            default: nil
            }
        } == [
            "Search Recall…", "Replay Last 30 Seconds", "Pin This Window", "Pause Recording",
            "Pause For", "Delete Recent",
            "Settings…",
            "Quit & Close AI Connections", "Quit Recall",
        ]
    )
    #expect(
        buttons(entries).map(\.action).suffix(3) == [
            .openSettings, .quitClosingConnections, .quit,
        ]
    )
}

@Test func aPauseBeforeAnythingWasSavedOffersToFinishSetup() {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.control.paused = true
    state.hasEverSaved = false
    state.learnEarlierHistory(false)
    let entries = MenuModel.entries(for: state)
    #expect(entries.first == .info("Paused • Setup Not Finished"))
    #expect(
        entries.dropFirst().first
            == .button(MenuButton(title: "Finish Setup…", action: .finishSetup))
    )
    #expect(buttons(entries).contains { $0.action == .control(.resume) })
    #expect(state.reopenAction == .finishSetup)

    state.hasReopenedSetup = true
    #expect(state.reopenAction == .openSearchPage)
    let later = buttons(MenuModel.entries(for: state)).map(\.action)
    #expect(later.contains(.finishSetup))
    #expect(later.contains(.openSearchPage))
    #expect(later.contains(.openSettings))
}

@Test func finishingSetupAndTwoCopiesBothStayInTheMenu() {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.control.paused = true
    state.hasEverSaved = false
    state.learnEarlierHistory(false)
    state.otherCopy = OtherCopy(mine: URL(filePath: "/a"), other: URL(filePath: "/b"))
    let actions = buttons(MenuModel.entries(for: state)).map(\.action)
    #expect(actions.filter { $0 == .finishSetup }.count == 1)
    #expect(actions.filter { $0 == .explainOtherCopy }.count == 1)
}

@Test(arguments: [
    "saved", "unknown", "timed", "recording", "closed", "upgrading", "locked", "asleep", "pausing",
    "failed", "lost", "older recordings", "older recordings removed", "search failed",
])
func otherwiseSetupIsNotMentioned(_ reason: String) {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.control.paused = true
    state.hasEverSaved = false
    #expect(!state.isSetupUnfinished)
    state.learnEarlierHistory(false)
    #expect(state.isSetupUnfinished)
    switch reason {
    case "saved": state.hasEverSaved = true
    case "unknown": state.hasEverSaved = nil
    case "timed": state.pausedUntil = Date().addingTimeInterval(900)
    case "recording":
        state.control.paused = false
        state.lastTick = .recording
    case "closed": state.isDatabaseOpen = false
    case "upgrading":
        state.isDatabaseOpen = false
        state.upgrade = UpgradeProgress(toVersion: 6, done: 1, total: 2)
    case "locked": state.isAway = true
    case "asleep": state.isAsleep = true
    case "pausing": state.isPausing = true
    case "lost": state.markDatabaseLost()
    case "older recordings": state.learnEarlierHistory(true)
    case "older recordings removed":
        state.learnEarlierHistory(true)
        state.learnEarlierHistory(false)
    case "search failed": state.learnEarlierHistory(nil)
    default: state.openFailure = "synthetic failure"
    }
    #expect(!state.isSetupUnfinished)
    #expect(state.reopenAction == .openSearchPage)
    #expect(!buttons(MenuModel.entries(for: state)).contains { $0.action == .finishSetup })
}

@Test func todaysSummaryReplacesTheMomentCount() {
    var state = MenuState()
    state.momentCount = 42
    state.today = TodaySummary(apps: 6, searches: 14)
    let lines = infoLines(SettingsSection.diagnostics.entries(for: state))
    #expect(lines.contains("Today: 6 apps, 14 web searches"))
    #expect(!lines.contains("42 moments saved"))
}

@Test func theMenuOpensNativeSearch() {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.searchHotKey = HotKeySettings().searchCombo
    let search = buttons(MenuModel.entries(for: state)).first { $0.title == "Search Recall…" }
    #expect(search?.action == .openSearchPage)
    #expect(search?.isEnabled == true)
    #expect(search?.shortcut?.symbols == "⌥F")
}

@Test func settingsCopyContextForClaudeOnceTheDatabaseIsOpen() {
    var state = MenuState()
    state.contextHotKey = HotKeyCombo(parsing: "ctrl+opt+cmd+K")
    let closed = buttons(SettingsSection.aiApps.entries(for: state)).first {
        $0.action == .copyContext
    }
    #expect(closed?.isEnabled == false)
    state.isDatabaseOpen = true
    let copy = buttons(SettingsSection.aiApps.entries(for: state)).first {
        $0.action == .copyContext
    }
    #expect(copy?.title == "Copy Context for Claude")
    #expect(copy?.isEnabled == true)
    #expect(copy?.shortcut?.symbols == "⌃⌥⌘K")
}

@Test func theMenuPinsTheFrontWindowWithItsShortcut() {
    var state = MenuState()
    state.pinHotKey = HotKeyCombo(parsing: "ctrl+opt+cmd+P")
    let closed = buttons(MenuModel.entries(for: state)).first { $0.action == .pinFrontWindow }
    #expect(closed?.isEnabled == false)
    state.isDatabaseOpen = true
    let pin = buttons(MenuModel.entries(for: state)).first { $0.action == .pinFrontWindow }
    #expect(pin?.title == "Pin This Window")
    #expect(pin?.isEnabled == true)
    #expect(pin?.shortcut?.symbols == "⌃⌥⌘P")
}

@Test func timedAndPermanentFiltersExplainTheirDifferentScopes() {
    let app = FrontApp(name: "Notes", bundleID: "com.example.notes")
    #expect(app.hideNotice(.untilTomorrow).contains("local midnight"))
    #expect(app.hideNotice(.always).contains("until removed"))
    #expect(app.hideNotice(nil).contains("Removed"))
    let kept = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(
        app.keptNotice(until: kept)
            .contains("until \(kept.formatted(date: .abbreviated, time: .standard))")
    )
    let details = FrontApp.sharingScope
    #expect(details.contains("forever, even after removal"))
    #expect(details.contains("Always hides past and future screen data while active"))
    #expect(details.contains("audio transcripts and local search stay available"))
    #expect(details.contains("Changes apply on the next request"))
    #expect(
        SettingsSection.hiddenApps.entries(for: MenuState()) == [.info(FrontApp.hiddenAppsNote)]
    )
}

@Test func theMenuOffersScreenFilteringOnlyForAFrontApp() throws {
    var state = MenuState()
    let title = "Hide Notes from AI"
    #expect(submenu(title, in: MenuModel.entries(for: state)) == nil)
    let notes = FrontApp(name: "Notes", bundleID: "com.apple.Notes")
    state.frontApp = notes
    let entries = MenuModel.entries(for: state)
    let options = try #require(submenu(title, in: entries))
    let items = buttons(options)
    #expect(
        items.map(\.title) == [
            "For 15 Minutes", "For 1 Hour", "Until Tomorrow", "Always",
            "Manage What’s Hidden from AI…",
        ]
    )
    #expect(
        items.map(\.action) == [
            .setAppHide(notes, .fifteenMinutes), .setAppHide(notes, .oneHour),
            .setAppHide(notes, .untilTomorrow), .setAppHide(notes, .always), .settings(.hiddenApps),
        ]
    )
    #expect(options.dropLast().last == .separator)
    let hideIndex = try #require(entries.firstIndex(of: .submenu(title, options)))
    #expect(hideIndex >= 3)
    #expect(
        buttons(Array(entries.prefix(hideIndex).suffix(3))).map(\.action) == [
            .openSearchPage, .openRecentReplay, .pinFrontWindow,
        ]
    )
    state.isAway = true
    #expect(submenu(title, in: MenuModel.entries(for: state)) == nil)
    state.isAway = false
    state.isAsleep = true
    #expect(submenu(title, in: MenuModel.entries(for: state)) == nil)
}

@MainActor @Test func hiddenAppSettingsRefreshTimersChangesAndRemoval() throws {
    let folder = temporaryFolder()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = SettingsModel(
        dataDirectory: folder,
        usage: { nil },
        handle: { _ in
            Issue.record("Reading settings should never change a filter")
        }
    )
    model.section = .hiddenApps
    let timed = "com.example.timed"
    let permanent = "com.example.permanent"
    try ConfigFile.setAppHide(timed, duration: .fifteenMinutes, dataDirectory: folder)
    try ConfigFile.setAppHide(permanent, duration: .always, dataDirectory: folder)
    model.refresh()
    #expect(!model.hiddenAppsUnavailable)
    #expect(model.hiddenApps.count == 2)
    let timer = try #require(model.hiddenApps.first { $0.bundleID == timed })
    let firstEnd = try #require(timer.until)
    #expect(timer.expiryLabel.contains(firstEnd.formatted(date: .abbreviated, time: .shortened)))
    #expect(model.hiddenApps.first { $0.bundleID == permanent }?.expiryLabel == "Always")
    try ConfigFile.setAppHide(timed, duration: .oneHour, dataDirectory: folder)
    try ConfigFile.setAppHide(
        permanent,
        duration: nil,
        dataDirectory: folder,
        replacing: model.hiddenApps.first { $0.bundleID == permanent }
    )
    model.refresh()
    #expect(model.hiddenApps.map(\.bundleID) == [timed])
    let changedEnd = try #require(model.hiddenApps.first?.until)
    #expect(changedEnd > firstEnd)
    try ConfigFile.setAppHide(
        timed,
        duration: nil,
        dataDirectory: folder,
        latest: LatestRecord(before: .distantFuture, time: nil),
        replacing: model.hiddenApps.first
    )
    model.refresh()
    #expect(model.hiddenApps.isEmpty)
    #expect(!model.hiddenAppsUnavailable)
}

@Test func searchIsAvailableDuringStartupUnlessLockedOrAsleep() {
    func searchEnabled(_ state: MenuState) -> Bool? {
        buttons(MenuModel.entries(for: state)).first { $0.action == .openSearchPage }?.isEnabled
    }

    var state = MenuState()
    #expect(searchEnabled(state) == true)
    state.control.paused = true
    #expect(searchEnabled(state) == true)
    state.isAway = true
    #expect(searchEnabled(state) == false)
    state.isAway = false
    state.isAsleep = true
    #expect(searchEnabled(state) == false)
    state.isDatabaseOpen = true
    #expect(searchEnabled(state) == false)
    state.isAsleep = false
    #expect(searchEnabled(state) == true)
}

@Test func whenTheDatabaseFailsToOpenTheSearchItemIsOff() {
    var state = MenuState()
    state.openFailure = "recall.db was deleted or replaced while Recall was running"
    let search = buttons(MenuModel.entries(for: state)).first { $0.title == "Search Recall…" }
    #expect(search?.isEnabled == false)
}

@Test func whilePausedTheMenuOffersResumeOnly() {
    var state = MenuState()
    state.control.paused = true
    let titles = buttons(MenuModel.entries(for: state)).map(\.title)
    #expect(titles.contains("Resume Recording"))
    #expect(!titles.contains("Pause Recording"))
    #expect(submenu("Pause For", in: MenuModel.entries(for: state)) == nil)
}

@Test func switchesShowAsCheckmarks() {
    var state = MenuState()
    state.control = RecordingState(paused: false, callMode: true, visualRecordEnabled: false)
    let all = buttons(
        SettingsSection.sound.entries(for: state) + SettingsSection.recording.entries(for: state)
    )
    #expect(all.first { $0.action == .control(.toggleCallMode) }?.isChecked == true)
    #expect(all.first { $0.action == .control(.toggleVisualRecord) }?.isChecked == false)
}

@Test func theLocalServerSwitchShowsWhetherTheServerIsOn() {
    var state = MenuState()
    let off = buttons(SettingsSection.developer.entries(for: state)).first {
        $0.action == .toggleLocalServer
    }
    #expect(off?.title == "Local Server")
    #expect(off?.isChecked == false)
    #expect(off?.isEnabled == true)
    state.isServerEnabled = true
    let on = buttons(SettingsSection.developer.entries(for: state)).first {
        $0.action == .toggleLocalServer
    }
    #expect(on?.isChecked == true)
}

@Test func deleteWaitsForTheDatabaseAndAFailureOffersRetry() {
    var state = MenuState()
    state.openFailure = "wrong key"
    let entries = MenuModel.entries(for: state)
    #expect(infoLines(entries) == ["Database Unavailable"])
    #expect(infoLines(SettingsSection.diagnostics.entries(for: state)).contains("Error: wrong key"))
    #expect(buttons(entries).contains { $0.action == .retry })
    #expect(buttons(entries).filter { !$0.isEnabled }.count == 7)
    #expect(buttons(entries).first { $0.action == .openRecentReplay }?.isEnabled == false)
}

@Test func sourceLinesRemainInDiagnostics() {
    var state = MenuState()
    state.sourceLines = ["Screen text: recording, 3 moments", "Audio: not built yet"]
    let lines = infoLines(SettingsSection.diagnostics.entries(for: state))
    #expect(lines.contains("Screen text: recording, 3 moments"))
    #expect(lines.contains("Audio: not built yet"))
}

@Test func thePhaseFollowsAFixedPriority() {
    var state = MenuState()
    #expect(state.phase == .starting)
    state.lastTick = .needsPermission
    #expect(state.phase == .needsPermission)
    state.isAway = true
    #expect(state.phase == .away)
    state.control.paused = true
    #expect(state.phase == .paused(until: nil))
    state.openFailure = "boom"
    #expect(state.phase == .error("boom"))
}

@Test func lockedAndPausedReportAsPausedInTheStatusFile() {
    var state = MenuState()
    state.isAway = true
    #expect(state.appStatus.state == .paused)
    #expect(state.appStatus.message == "screen locked")
    state.isAway = false
    state.lastTick = .failed("disk full")
    #expect(state.appStatus.state == .error)
    #expect(state.appStatus.message == "disk full")
}

@Test func setupActionsOpenFromTheirSettingsSections() {
    let state = MenuState()
    #expect(
        buttons(SettingsSection.aiApps.entries(for: state)).map(\.action) == [
            .openAIApps, .connectClaude, .copyContext,
        ]
    )
    #expect(
        buttons(SettingsSection.recording.entries(for: state)).map(\.action) == [
            .control(.toggleVisualRecord), .control(.toggleSteadySampling),
            .control(.toggleKeepUnreadAddressLocally),
        ]
    )
    #expect(
        buttons(SettingsSection.sound.entries(for: state)).map(\.action) == [
            .control(.toggleMicrophone), .control(.toggleCallMode), .browserAudioSettings,
        ]
    )
    #expect(
        buttons(SettingsSection.permissions.entries(for: state)).map(\.action) == [
            .requestPermissions
        ]
    )
    #expect(buttons(SettingsSection.storage.entries(for: state)).map(\.action) == [.openDataFolder])
}

@Test func whileTheDatabaseUpgradesTheMenuSaysHowFarItIs() {
    var state = MenuState()
    state.upgrade = UpgradeProgress(toVersion: 6, done: 420, total: 1_000)

    #expect(state.stateLine == "Upgrading the database: 420 of 1000 moments (42%)")
    #expect(state.appStatus.message == "Upgrading the database: 420 of 1000 moments (42%)")

    state.isDatabaseOpen = true
    #expect(state.stateLine == "Starting…")
}

@Test func settingsOfferToConnectClaude() {
    let connect = buttons(SettingsSection.aiApps.entries(for: MenuState())).first {
        $0.title == "Connect to Claude Code…"
    }
    #expect(connect?.action == .connectClaude)
}

@Test func theClaudeReceiptShowsUnderConnectToClaude() {
    var state = MenuState()
    #expect(
        !infoLines(SettingsSection.aiApps.entries(for: state)).contains {
            $0.hasPrefix("AI apps asked")
        }
    )
    state.claudeLine = "AI apps asked 4 times today, about 1.2k tokens"
    let entries = SettingsSection.aiApps.entries(for: state)
    let connect = entries.firstIndex {
        if case .button(let button) = $0 { return button.action == .connectClaude }
        return false
    }
    let line = entries.firstIndex(of: .info("AI apps asked 4 times today, about 1.2k tokens"))
    #expect(line == connect.map { $0 + 1 })
}

@Test func theClaudeCommandUsesTheRecallInsideTheApp() {
    let setup = ClaudeSetup(
        recall: URL(fileURLWithPath: "/Users/a b/Applications/Recall.app/Contents/MacOS/recall"),
        dataDirectory: RecallConfig.defaultDataDirectory
    )
    #expect(
        setup.command
            == "claude mcp add --scope user recall -- "
            + "'/Users/a b/Applications/Recall.app/Contents/MacOS/recall' mcp"
    )
}

@Test func theClaudeCommandPassesAnOtherDataFolder() {
    let setup = ClaudeSetup(
        recall: URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall"),
        dataDirectory: URL(fileURLWithPath: "/Volumes/it's mine/Recall")
    )
    #expect(
        setup.command
            == "claude mcp add --scope user recall "
            + #"-e 'RECALL_DATA_DIR=/Volumes/it'\''s mine/Recall' "#
            + "-- '/Applications/Recall.app/Contents/MacOS/recall' mcp"
    )
}

@Test func theMenuSaysWhetherPrivateWindowsAreRecorded() {
    var state = MenuState()
    #expect(!infoLines(MenuModel.entries(for: state)).contains { $0.hasPrefix("Private windows") })

    state.recordsPrivateWindows = false
    #expect(!infoLines(MenuModel.entries(for: state)).contains("Private windows included"))
    #expect(
        infoLines(SettingsSection.recording.entries(for: state)).contains(
            "Private windows excluded"
        )
    )

    state.recordsPrivateWindows = true
    #expect(infoLines(MenuModel.entries(for: state)).contains("Private windows included"))
}

@Test func aSearchShortcutConflictLeavesTheMenuAvailableWithRecoveryAdvice() {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.searchShortcutIssue = "Shortcut unavailable"
    let entries = MenuModel.entries(for: state)
    #expect(!infoLines(entries).contains("Shortcut unavailable"))
    #expect(
        infoLines(SettingsSection.shortcuts.entries(for: state)).contains("Shortcut unavailable")
    )
    let search = buttons(entries).first { $0.action == .openSearchPage }
    #expect(search?.isEnabled == true)
    #expect(search?.shortcut == nil)
    #expect(!state.isServerEnabled)
}

@Test func theOldDriveArchiveShowsOnlyWhileItIsOn() throws {
    var state = MenuState()
    for drive in [nil, GoogleDriveStatus(isOn: false)] {
        state.googleDrive = drive
        let plain = SettingsSection.storage.entries(for: state)
        #expect(!buttons(plain).contains { $0.action == .toggleGoogleDrive })
    }

    state.googleDrive = GoogleDriveStatus(isOn: true, note: "Drive is full.")
    let settings = SettingsSection.storage.entries(for: state)
    let drive = try #require(buttons(settings).first { $0.action == .toggleGoogleDrive })

    #expect(drive.title == "Keep old video and audio on Google Drive")
    #expect(drive.isChecked)
    #expect(infoLines(settings) == ["Drive is full."])
    #expect(!buttons(settings).contains { $0.action == .signInToGoogleDrive })
}

@MainActor @Test func theMenuSaysThatStorageLimitsAreOffWhileTheOldArchiveIsOn() {
    var state = MenuState()
    #expect(state.menuWarning == nil)
    state.googleDrive = GoogleDriveStatus(isOn: false)
    #expect(state.menuWarning == nil)
    state.googleDrive = GoogleDriveStatus(isOn: true)
    #expect(state.menuWarning?.title == "Storage Limits Are Off…")
    #expect(state.menuWarning?.action == .settings(.storage))
    state.driveCopiesNote = "Copies stay."
    #expect(infoLines(SettingsSection.storage.entries(for: state)).contains("Copies stay."))
    let held = DateJumpNote.choice(OldRecordings(videos: 3), isHeld: true)
    #expect(held.contains("still deletes nothing"))
}

@Test func driveDetailsCanBeCopiedOnlyWhenThereAreSome() {
    var state = MenuState()
    state.googleDrive = GoogleDriveStatus(isOn: true, note: "Plain words.")
    #expect(state.googleDrive?.copyText == nil)
    #expect(
        !buttons(SettingsSection.storage.entries(for: state)).contains {
            $0.action == .copyGoogleDriveDetails
        }
    )
    state.googleDrive?.details = "Code=-1009"
    let settings = SettingsSection.storage.entries(for: state)
    #expect(buttons(settings).last?.title == "Copy Details")
    #expect(buttons(settings).last?.action == .copyGoogleDriveDetails)
    #expect(infoLines(settings) == ["Plain words."])
    #expect(state.googleDrive?.copyText == "Plain words.\n\nCode=-1009")
    let status = SettingsSection.diagnostics.entries(for: state)
    #expect(buttons(status).contains { $0.action == .copyGoogleDriveDetails })
}

@Test func anExpiredGoogleSignInOffersToSignInAgain() throws {
    var state = MenuState()
    state.googleDrive = GoogleDriveStatus(isOn: true, needsSignIn: true)
    let settings = SettingsSection.storage.entries(for: state)

    #expect(buttons(settings).contains { $0.action == .signInToGoogleDrive })
}

@Test func verificationLaunchSkipsAssistantSetupBeforeCommandResolution() {
    let setup = ClaudeSetup.forThisApp(
        dataDirectory: URL(fileURLWithPath: "/fixture", isDirectory: true),
        marked: true
    ) {
        Issue.record("Verification must skip assistant setup")
        return URL(fileURLWithPath: "/unused", isDirectory: false)
    }
    #expect(setup == nil)
}

@Test func onlyOneProblemSurfacesAndDetailsStayInSettings() {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.control.callMode = true
    state.lastTick = .recording
    state.sourceLines = [
        "Visual record: stopped (needs Screen Recording permission), trying again in 15 s",
        "Audio: mic recording, system recording (silenced: synthetic window)",
        "  OCR: slow", "Transcription: retrying", "Indexing: 47 items",
    ]
    state.searchShortcutIssue = "Shortcut conflict"
    state.googleDrive = GoogleDriveStatus(isOn: true, note: "Drive is full.")
    let original = state
    let entries = MenuModel.entries(for: state)
    #expect(state == original)
    #expect(infoLines(entries) == ["Screen Access Needed"])
    #expect(buttons(entries).first?.action == .settings(.permissions))
    #expect(!buttons(entries).contains { $0.action == .settings(.diagnostics) })
    #expect(buttons(entries).first { $0.action == .openSearchPage }?.isEnabled == true)
    let details = infoLines(SettingsSection.diagnostics.entries(for: state))
    #expect(Array(details.suffix(state.sourceLines.count)) == state.sourceLines)
    #expect(details.contains("Screen Recording Access Needed"))
    #expect(details.contains("Shortcut conflict"))
    #expect(details.contains("Drive is full."))
    state.sourceLines.removeFirst()
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    state.lastTick = .needsPermission
    #expect(state.menuStatus == "Accessibility Access Needed")
    #expect(state.menuWarning?.action == .settings(.permissions))
    state.openFailure = "synthetic failure"
    #expect(state.menuWarning?.action == .retry)
    #expect(infoLines(MenuModel.entries(for: state)) == ["Database Unavailable"])
    state.openFailure = nil
    state.lastTick = .recording
    state.sourceLines = ["Audio: mic recording, system recording"]
    #expect(state.menuWarning?.title == "Storage Limits Are Off…")
    state.googleDrive = nil
    #expect(state.menuWarning == nil)
}

@Test(arguments: [
    ("recording (silenced: a synthetic window)", true),
    ("saving nothing (no system audio arrived; silenced: a synthetic window)", true),
    ("saving nothing (mostly silenced by a rule; silenced: a synthetic window)", true),
    ("saving nothing (no system audio arrived)", false),
    (
        "saving nothing (no system audio arrived; silenced: a synthetic window), last save failed: synthetic",
        false
    ),
])
func mutedSystemAudioKeepsTheBrowserAdvice(system: String, advises: Bool) {
    var state = MenuState()
    state.lastTick = .recording
    state.control.callMode = true
    state.sourceLines = ["Audio: mic recording, system \(system)"]
    #expect(state.menuWarning?.title == "System Audio Limited…")
    let entries = SettingsSection.diagnostics.entries(for: state)
    let advice = infoLines(entries).contains {
        $0.contains("browser completely and keep it closed")
    }
    #expect(advice == advises)
    let sendsToPermissions = buttons(entries).contains { $0.action == .settings(.permissions) }
    #expect(sendsToPermissions == !advises)
}

@Test(arguments: [
    ("a Safari window that could not be read", "Quit Safari to record it"),
    (
        "a private window in Safari and a Safari window that could not be read",
        "Quit Safari to record it"
    ),
    ("a private window in Firefox", "Firefox has a private window"),
    ("a blocked site in Safari", "Safari has a blocked site open"),
    (
        "Google Chrome is playing and has a window that could not be read",
        "Quit Google Chrome to record it"
    ),
    (
        "Google Chrome is playing and has a private window and a blocked site open",
        "Google Chrome has a private window"
    ),
    (
        "Google Chrome has a window that could not be read, and its sound process has not been seen",
        "Quit Google Chrome to record it"
    ),
    (
        "Google Chrome has a private window and a blocked site open, and its sound process has not been seen",
        "Google Chrome has a private window"
    ),
    (
        "Microsoft Edge has a blocked site open, and sound processes cannot be read",
        "Microsoft Edge has a blocked site open"
    ),
    ("a private window in Safari Technology Preview Nightly", nil),
    ("com.example.vault is excluded and has no window, and its sound has not been seen", nil),
    ("the window list could not be read", nil),
    ("the privacy check did not finish", nil),
])
func theMenuSaysWhenAppSoundIsMutedAndWhatHelps(reason: String, help: String?) {
    var state = MenuState()
    state.lastTick = .recording
    state.control.callMode = true
    for status in [
        "recording (silenced: \(reason))",
        "saving nothing (no system audio arrived; silenced: \(reason))",
    ] {
        state.sourceLines = ["Audio: mic recording, system \(status), 2 clips saved"]
        let lines = infoLines(MenuModel.entries(for: state))
        #expect(lines == ["Recording", "App sound isn’t recorded"] + [help].compactMap { $0 })
    }
    state.control.callMode = false
    #expect(infoLines(MenuModel.entries(for: state)) == ["Recording"])
    state.control.callMode = true
    state.sourceLines = [
        "Audio: mic recording, system recording (Google Chrome has a window that could not be read; system audio is silenced while Google Chrome plays)"
    ]
    #expect(infoLines(MenuModel.entries(for: state)) == ["Recording"])
}

@Test func manualAndTimedPauseShowOnlyTheActualResumeTime() {
    var state = MenuState()
    state.control.paused = true
    #expect(infoLines(MenuModel.entries(for: state)) == ["Paused"])
    let end = Date(timeIntervalSince1970: 1_800_000_000)
    state.pausedUntil = end
    #expect(infoLines(MenuModel.entries(for: state)) == ["Paused until \(MenuState.time(end))"])
    state.isAsleep = true
    #expect(state.menuStatus == "Paused While Asleep")
    state.isAsleep = false
    state.control.paused = false
    state.isAway = true
    #expect(state.menuStatus == "Paused While Locked")
    state.isAway = false
    state.upgrade = UpgradeProgress(toVersion: 6, done: 420, total: 1_000)
    #expect(state.menuStatus == "Upgrading Database (42%)")
}

@MainActor @Test func viewingWarningsOnlyReadsTheSelectedSettings() {
    let login = FakeLoginItemService(afterRegister: .requiresApproval)
    var checks = 0
    var usageReads = 0
    let report = PermissionReport(
        accessibility: .granted,
        screenRecording: .denied,
        microphone: .notAsked
    )
    let model = SettingsModel(
        login: LoginItem(service: login),
        check: {
            checks += 1
            return report
        },
        dataDirectory: temporaryFolder(),
        usage: {
            usageReads += 1
            return "Synthetic usage"
        },
        handle: { _ in Issue.record("Opening Settings must not run a command") }
    )
    model.state.lastTick = .recording
    model.state.control.callMode = true
    model.state.sourceLines = ["Audio: system recording (silenced: privacy)"]
    let original = model.state
    model.section = .diagnostics
    model.refresh()
    #expect(model.entries.contains(.info(original.sourceLines[0])))
    #expect(checks == 0)
    model.section = .permissions
    model.refresh()
    #expect(checks == 1)
    #expect(model.permissions == report)
    #expect(model.state == original)
    #expect(usageReads == 0)
    model.section = .aiApps
    model.refresh()
    #expect(usageReads == 1)
    #expect(model.entries.contains(.info("Synthetic usage")))
    model.section = .general
    model.refresh()
    #expect(login.registerCalls == 0 && login.unregisterCalls == 0 && login.settingsOpened == 0)
    model.setLogin(true)
    #expect(model.loginStatus == .requiresApproval)
    #expect(login.registerCalls == 1 && login.settingsOpened == 1)
    model.setLogin(false)
    #expect(model.loginStatus == .disabled)
    #expect(login.unregisterCalls == 1)
}

@Test(arguments: [
    (
        "Audio: mic needs Microphone permission, system recording", "Microphone Access Needed",
        SettingsSection.permissions
    ),
    (
        "Audio: mic recording, system needs Screen Recording permission",
        "Screen Access Needed", .permissions
    ),
    (
        "Visual record: stopped (no displays found), trying again in 10 s", "Recording Limited",
        .diagnostics
    ),
    (
        "Audio: mic waiting to retry (synthetic failure), system recording", "Recording Limited",
        .diagnostics
    ),
])
func partialFailuresPointToRecovery(_ line: String, _ status: String, _ section: SettingsSection) {
    var state = MenuState()
    state.lastTick = .recording
    state.control.callMode = true
    state.sourceLines = [line]
    #expect(state.menuStatus == status)
    #expect(state.menuWarning?.action == .settings(section))
    #expect(SettingsSection.diagnostics.entries(for: state).contains(.info(line)))
    state.control.paused = true
    #expect(state.menuStatus == "Paused")
    #expect(state.menuWarning == nil)
}

@Test(arguments: [
    "Visual record: stopped (low disk space, video resumes at 6 GB free)",
    "Visual record: failed to start: synthetic",
    "Screen text: not answering after 10 s",
])
func aSkippedMicrophoneNeverHidesThatTheScreenIsNotSaved(_ failure: String) {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    state.sourceLines = [failure, "Audio: mic needs Microphone permission, system off"]
    #expect(infoLines(MenuModel.entries(for: state)) == ["Recording Limited"])
    #expect(
        state.menuWarning
            == MenuButton(title: "Review Status…", action: .settings(.diagnostics))
    )
    let details = SettingsSection.diagnostics.entries(for: state)
    #expect(details.contains(.info("Microphone Access Needed")))
    #expect(buttons(details).contains { $0.action == .settings(.permissions) })
    state.sourceLines[0] = "Visual record: recording"
    #expect(infoLines(MenuModel.entries(for: state)) == ["Microphone Access Needed"])
    #expect(state.menuWarning?.action == .settings(.permissions))
}

@Test(arguments: [
    "mic waiting to retry (synthetic failure)",
    "mic recording, last save failed: synthetic",
])
func aDeclinedScreenNeverHidesThatSpeechIsNotSaved(_ microphone: String) {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    let declined = "Visual record: stopped (needs Screen Recording permission)"
    state.sourceLines = [declined, "Audio: \(microphone), system off"]
    #expect(infoLines(MenuModel.entries(for: state)) == ["Recording Limited"])
    #expect(
        state.menuWarning
            == MenuButton(title: "Review Status…", action: .settings(.diagnostics))
    )
    state.sourceLines = [declined, "Audio: mic recording, system off"]
    #expect(infoLines(MenuModel.entries(for: state)) == ["Screen Access Needed"])
    #expect(state.menuWarning?.action == .settings(.permissions))
}

@Test func aSkippedMicrophoneNeverHidesThatACallIsSilenced() {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    state.control.callMode = true
    let silenced = "system recording (silenced: a Safari window that could not be read)"
    state.sourceLines = ["Audio: mic needs Microphone permission, " + silenced]
    #expect(state.menuStatus == "Microphone Access Needed")
    #expect(
        state.menuWarning
            == MenuButton(title: "System Audio Limited…", action: .settings(.diagnostics))
    )
    state.sourceLines = ["Audio: mic needs Microphone permission, system recording"]
    #expect(state.menuWarning?.action == .settings(.permissions))
}

@Test(arguments: [
    (
        "Audio: mic recording, last save failed: synthetic, system off, 0 clips saved",
        "Audio: mic recording, system off, 1 clip saved"
    ),
    (
        "Audio: mic recording, last save failed: synthetic, 0 clips saved",
        "Audio: mic recording, 1 clip saved"
    ),
    (
        "Visual record: recording, 4 frames kept, 0 segments saved, last failure: could not save video: synthetic",
        "Visual record: recording, 5 frames kept, 1 segments saved"
    ),
    (
        "Visual record: stop still running after 10 s",
        "Visual record: recording, 5 frames kept, 1 segments saved"
    ),
    ("Screen text: stop still running after 10 s", "Screen text: recording, 5 moments"),
])
func saveFailuresStayVisibleUntilRecovery(_ failure: String, _ healthy: String) {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    state.lastScreenText = now
    state.sourceLines = [failure]
    let entries = MenuModel.entries(for: state, now: now)
    #expect(infoLines(entries) == ["Recording Limited"])
    #expect(
        state.menuWarning
            == MenuButton(title: "Review Status…", action: .settings(.diagnostics))
    )
    #expect(SettingsSection.diagnostics.entries(for: state).contains(.info(failure)))
    state.control.paused = true
    #expect(state.menuStatus == "Paused")
    #expect(state.menuWarning == nil)
    #expect(buttons(MenuModel.entries(for: state)).contains { $0.action == .control(.resume) })
    state.control.paused = false
    state.sourceLines = [healthy]
    #expect(state.savedAges(at: now) != nil)
    #expect(state.menuStatus == "Recording")
    #expect(state.menuWarning == nil)
    #expect(!SettingsSection.diagnostics.entries(for: state).contains(.info(failure)))
}

private let videoOff = ["Video isn’t being saved.", "Text in pictures isn’t read either."]
private let someVideoLost = "Some video wasn’t saved."
private let tryingAgain = "Recall is trying again by itself."
private let ifThisStays = "If this stays, reopen Recall."
private let reopenRecall = "Reopen Recall to fix it."

@Test(arguments: [
    (
        "stopped (the video encoder stopped answering, text in pictures isn't read either), trying again in 40 s",
        videoOff + [tryingAgain, ifThisStays]
    ),
    (
        "stopped (the video encoder took no more pictures, text in pictures isn't read either)",
        videoOff + [tryingAgain, ifThisStays]
    ),
    (
        "stopped (the video encoder stopped answering too often, reopen Recall, text in pictures isn't read either)",
        videoOff + [reopenRecall]
    ),
    ("not answering after 10 s", ["Video may not be saved right now.", ifThisStays]),
    (
        "recording, 4 frames kept, 0 segments saved, last failure: could not save video: the video encoder stopped answering",
        [someVideoLost, tryingAgain, ifThisStays]
    ),
    (
        "recording, 4 frames kept, 0 segments saved, last failure: could not encode a frame: the video encoder stopped answering too often, reopen Recall",
        [someVideoLost, reopenRecall]
    ),
    (
        "recording, 4 frames kept, 0 segments saved, last failure: could not save video: the video encoder stopped answering, recording again",
        [someVideoLost, "Recall is recording again."]
    ),
])
func theMenuSaysInPlainWordsThatVideoIsNotSaved(video: String, note: [String]) {
    let line = "Visual record: " + video
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    state.sourceLines = [line]
    #expect(infoLines(MenuModel.entries(for: state)) == ["Recording Limited"] + note)
    let details = SettingsSection.diagnostics.entries(for: state)
    #expect(details.contains(.info(note.joined(separator: " "))))
    #expect(details.contains(.info(line)))
    state.control.paused = true
    #expect(state.videoNote.isEmpty)
    state.control.paused = false
    state.control.visualRecordEnabled = false
    #expect(state.videoNote.isEmpty)
}

@Test func systemSaveFailuresStayScopedToCallMode() {
    var state = MenuState()
    state.lastTick = .recording
    state.sourceLines = [
        "Audio: mic recording, system recording, last save failed: synthetic, 0 clips saved"
    ]
    #expect(state.menuWarning == nil)
    #expect(state.menuStatus == "Recording")
    state.control.callMode = true
    #expect(state.menuWarning?.title == "System Audio Limited…")
    state.control.callMode = false
    state.control.visualRecordEnabled = false
    state.sourceLines = [
        "Visual record: stop still running after 10 s",
        "Visual record: recording, 4 frames kept, 0 segments saved, last failure: could not save video: synthetic",
    ]
    #expect(state.menuStatus == "Recording")
    #expect(state.menuWarning == nil)
}

@Test func theMenuShowsOnlyKnownSaveAgesWhileRecordingWithoutWarnings() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var state = MenuState()
    state.isDatabaseOpen = true
    state.lastTick = .recording
    state.sourceLines = ["Audio: mic recording, system recording"]
    state.lastScreenText = now.addingTimeInterval(-8)
    state.lastMicEnd = now.addingTimeInterval(-120)
    let entries = MenuModel.entries(for: state, now: now)
    #expect(infoLines(entries) == ["Recording", "Screen 8s · Mic 2m ago"])
    #expect(state.savedAges(at: now.addingTimeInterval(60)) == "Screen 1m · Mic 3m ago")
    state.control.paused = true
    #expect(state.savedAges(at: now) == nil)
    state.control.paused = false
    state.isAway = true
    #expect(state.savedAges(at: now) == nil)
    state.isAway = false
    state.sourceLines = ["Audio: mic needs Microphone permission"]
    #expect(state.savedAges(at: now) == nil)
    state.sourceLines = ["Audio: system recording"]
    #expect(state.savedAges(at: now) == "Screen 8s ago")
    #expect(state.savedAges(at: now.addingTimeInterval(100 * 86400)) == "Screen 14w ago")
    #expect(state.savedAges(at: now.addingTimeInterval(888 * 86400)) == "Screen 2y ago")
    state.lastScreenText = now.addingTimeInterval(1)
    #expect(state.savedAges(at: now) == nil)
}

@Test func pendingDatabaseCopyWarnsWithoutClaimingRecordingStopped() {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    state.backupRemovalPending = true
    #expect(state.menuWarning?.title == "Deletion Incomplete…")
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(state.stateLine == "Recording")
    let details = infoLines(SettingsSection.diagnostics.entries(for: state))
    #expect(details.contains { $0.contains("deleted history") })
    state.backupRemovalPending = false
    #expect(state.menuWarning == nil)
    #expect(
        !infoLines(SettingsSection.diagnostics.entries(for: state)).contains {
            $0.contains("deleted history")
        }
    )
}

@Test func aPausedStatusKeepsRefreshingUntilADiscardedVideoIsGone() {
    var state = MenuState()
    #expect(!state.showsVideoRemoval)
    state.sourceLines = ["Visual record: paused, 1 discarded video is still being removed"]
    #expect(state.showsVideoRemoval)
    state.sourceLines = ["Visual record: paused"]
    #expect(!state.showsVideoRemoval)
}

@Test func theMenuSaysADeleteIsStillRunningUntilItEnds() {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    #expect(!infoLines(MenuModel.entries(for: state)).contains(MenuState.deletingLine))
    state.deletionsRunning = 1
    #expect(infoLines(MenuModel.entries(for: state)).contains(MenuState.deletingLine))
    #expect(state.menuStatus == "Recording")
    state.deletionsRunning = 0
    #expect(!infoLines(MenuModel.entries(for: state)).contains(MenuState.deletingLine))
}

@Test func recordingsOutsideTheHistoryAreSaidInTheMenuAndInSettings() {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    let title = "Older Recordings Not Listed…"
    func details() -> [String] { infoLines(SettingsSection.diagnostics.entries(for: state)) }
    #expect(state.menuWarning == nil)

    state.earlierRecordings = EarlierRecordingsNote(count: 12, since: Date())
    #expect(state.menuWarning?.title == title)
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(details().contains { $0.hasPrefix("12 recordings from before ") })
    #expect(details().contains(state.earlierRecordings?.advice ?? "none"))
    state.storageLimitNote = "Recall deleted video. To keep more, set storage.budgetGB"
    #expect(state.shownStorageLimitNote == state.storageLimitNote)
    state.settingsWentMissing = true
    #expect(!details().contains { $0.contains("config.json") })
    #expect(details().contains { $0.contains("If you put back an older recall.db") })
    #expect(state.shownStorageLimitNote == "Recall deleted video.")
    state.settingsWentMissing = false
    var withoutHistory = state
    withoutHistory.markDatabaseLost()
    #expect(withoutHistory.shownStorageLimitNote == "Recall deleted video.")
    #expect(withoutHistory.leavesOutLimitAdvice)

    state.earlierRecordings = EarlierRecordingsNote(count: 12, since: Date() - 8 * 86_400)
    #expect(state.menuWarning == nil)
    #expect(details().contains { $0.hasPrefix("12 recordings from before ") })
}

@Test func theMenuSaysThatAStuckListChangeStopsTheWholeScreen() {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    state.sourceLines = ["Screen text: paused", "Visual record: not answering after 10 s"]
    #expect(state.videoNote == ["Video may not be saved right now.", ifThisStays])
    state.screenIsHeld = true
    #expect(state.videoNote == ["Your screen isn’t being recorded right now.", ifThisStays])
    #expect(state.menuStatus == "Recording Limited")
    state.control.visualRecordEnabled = false
    #expect(state.videoNote == ["Your screen isn’t being recorded right now.", ifThisStays])
    #expect(state.menuStatus == "Recording Limited")
    state.control.visualRecordEnabled = true
    state.sourceLines = ["Screen text: stop still running", "Visual record: recording"]
    #expect(state.videoNote == ["Your screen isn’t being recorded right now.", ifThisStays])
    state.sourceLines = ["Screen text: recording", "Visual record: recording, 4 frames kept"]
    #expect(state.videoNote.isEmpty)
    #expect(state.menuStatus == "Recording")
}

@Test func aMissingMicrophonePermissionDoesNotHideAStuckScreen() {
    var state = MenuState()
    state.lastTick = .recording
    state.isDatabaseOpen = true
    state.control.visualRecordEnabled = false
    state.sourceLines = [
        "Visual record: not answering after 10 s",
        "Audio: mic needs Microphone permission, system off",
    ]
    #expect(state.menuStatus == "Microphone Access Needed")
    #expect(state.menuWarning?.action == .settings(.permissions))
    state.screenIsHeld = true
    #expect(state.menuStatus == "Recording Limited")
    #expect(state.statusPageLine == "Recording Limited")
    #expect(state.menuWarning?.action == .settings(.diagnostics))
}
