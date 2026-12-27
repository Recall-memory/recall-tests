import RecallCore
import RecallKit
import Testing

@testable import RecallApp

@Test func theVersionIsAValueAndUpdateSentencesAreANoteBelowIt() {
    var state = MenuState()
    state.appUpdate = AppUpdateMenuState(
        availability: .unavailable(.notConfigured),
        consent: .undecided,
        canCheck: false
    )
    let section = SettingsSection.general
    let groups = section.groups(section.entries(for: state))
    #expect(groups.count == 1)
    #expect(groups.first?.rows == [.value("Version", "\(RecallVersion.current)")])
    let note = groups.first?.footer ?? ""
    #expect(note.contains("can’t update itself"))
    #expect(note.contains("release notes"))
}

@Test func updateLinesAndButtonsStayInTheGeneralGroup() {
    let section = SettingsSection.general
    let plain = section.groups([
        .info("Recall 1.0.0"), .info("Status"),
        .button(MenuButton(title: "Check for Updates…", action: .checkForUpdates)),
    ])
    #expect(
        plain.first?.rows == [
            .value("Version", "1.0.0"), .entry(.info("Status")),
            .entry(.button(MenuButton(title: "Check for Updates…", action: .checkForUpdates))),
        ]
    )
    #expect(plain.first?.footer == nil)
}

@Test func everyRecordingLineIsStillShownBesideTheSwitchItExplains() {
    var state = MenuState()
    state.recordsPrivateWindows = true
    let sections: [SettingsSection] = [.sound, .recording]
    let entries = sections.flatMap { $0.entries(for: state) }
    let groups = sections.flatMap { $0.groups($0.entries(for: state)) }
    #expect(groups.map(\.title) == [nil, nil, nil, "Trials"])
    var shown: [String] = groups.compactMap(\.footer)
    var switches: [MenuAction] = []
    for row in groups.flatMap(\.rows) {
        switch row {
        case .toggle(let item, let note):
            switches.append(item.action)
            if let note { shown.append(note) }
        case .value(let name, let value): shown.append("\(name) \(value.lowercased())")
        case .entry(.info(let text)): shown.append(text)
        default: break
        }
    }
    for case .info(let text) in entries { #expect(shown.contains(text), "\(text)") }
    func note(_ action: ControlAction) -> String {
        for case .toggle(let item, let note?) in groups.flatMap(\.rows)
        where item.action == .control(action) {
            return note
        }
        return ""
    }
    #expect(note(.toggleMicrophone) == SettingsSection.microphoneNote)
    #expect(note(.toggleCallMode) == SettingsSection.callModeNote)
    #expect(note(.toggleVisualRecord).contains("screen text"))
    #expect(note(.toggleSteadySampling).contains("every second"))
    #expect(note(.toggleKeepUnreadAddressLocally).contains("address"))
    #expect(
        switches == [
            .control(.toggleMicrophone), .control(.toggleCallMode), .control(.toggleVisualRecord),
            .control(.toggleSteadySampling), .control(.toggleKeepUnreadAddressLocally),
        ]
    )
    #expect(shown.contains { $0.contains("Get their consent first") })
    #expect(shown.contains { $0.contains("may save sites you excluded") })
}

@Test func diagnosticsReadAsNamesAndValues() {
    let groups = SettingsSection.diagnostics.groups([
        .info("Recording"), .info("Screen text: recording, 3 moments"),
        .info("An old database copy may still contain deleted history."),
    ])
    #expect(
        groups.first?.rows == [
            .entry(.info("Recording")), .value("Screen text", "Recording, 3 moments"),
            .entry(.info("An old database copy may still contain deleted history.")),
        ]
    )
}

@Test func storageSaysHowToRemoveEverythingNextToTheFolder() {
    let section = SettingsSection.storage
    let note = section.groups(section.entries(for: MenuState())).first?.footer ?? ""
    for part in [
        "open the data folder", "Close connected apps", "stop other Recall commands",
        "Quit & Close AI Connections", "Once Recall quits", "Trash", "Other copies may remain",
    ] {
        #expect(note.contains(part), "\(part)")
    }
}

@Test func theFullBackupHasItsOwnGroupAndTheOldArchiveIsOnlyShownWhileOn() {
    var state = MenuState()
    state.isDatabaseOpen = true
    let section = SettingsSection.storage
    let before = section.groups(section.entries(for: state))
    state.googleDrive = GoogleDriveStatus(isOn: false, note: "Not finished.")
    #expect(section.groups(section.entries(for: state)) == before)
    state.fullBackup = FullBackupStatus()
    let groups = section.groups(section.entries(for: state))
    #expect(groups.count == 2)
    #expect(groups.first == before.first)
    #expect(groups.first?.footer?.contains(SettingsSection.backupRemovalNote) == false)
    #expect(groups.last?.title == "Back Up Everything" && groups.last?.footer == nil)
    #expect(groups.last?.rows.first?.action == .connectGoogleDrive)

    var status = FullBackupStatus()
    status.isOn = true
    state.fullBackup = status
    state.googleDrive = GoogleDriveStatus(isOn: true)
    let on = section.groups(section.entries(for: state))
    #expect(on.first?.rows.contains { $0.action == .toggleGoogleDrive } == true)
    #expect(on.first?.footer?.contains(SettingsSection.backupRemovalNote) == true)
    status.facts.deletes = .damaged
    state.fullBackup = status
    let damaged = section.groups(section.entries(for: state))
    #expect(damaged.first?.footer?.contains(SettingsSection.backupRemovalNote) == false)
    guard case .toggle(let item, let note)? = on.last?.rows.first else {
        Issue.record("A backup that is on must be a switch")
        return
    }
    #expect(item.action == .toggleFullBackup && item.isChecked && note != nil)
}

@Test func hidingSaysWhichScreensItCoversBeforeYouChoose() {
    #expect(AppHideDuration.groups.flatMap(\.choices) == AppHideDuration.allCases)
    #expect(AppHideDuration.groups.map(\.title) == ["New screens", "Old and new screens"])
    #expect(AppHideDuration.groups.last?.choices == [.always])
    let note = FrontApp.hiddenAppsNote
    for part in [
        "next request", "recall search, recall context and the full-token API",
        "Recall still records", "AI apps can still read all audio transcripts",
        "hides screens recorded during that time or in the 3 seconds before",
        "what it showed earlier can be hidden too",
        "its later text can stay hidden for good too",
        "for example when the page changes, you come back to it or Recall restarts",
        "AI apps may still find words that were on screen as you chose",
        "words from the end of that time, usually the last few seconds",
        "Recall can save the same text again", "AI apps can then find it",
        "those stay hidden for good", "midnight",
        "shorten or remove Always",
    ] {
        #expect(note.contains(part), "\(part)")
    }
}
