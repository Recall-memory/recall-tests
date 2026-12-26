import AppKit
import RecallKit
import Testing

@testable import RecallApp
@testable import RecallCore

extension SettingsRow {
    fileprivate var title: String? {
        switch self {
        case .toggle(let item, _), .entry(.button(let item)): item.title
        default: nil
        }
    }
}

@MainActor
struct SettingsSearchTests {
    private func model(_ change: (inout MenuState) -> Void = { _ in }) -> SettingsModel {
        let model = SettingsModel(
            dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString
            ),
            usage: { nil },
            handle: { _ in Issue.record("Searching must not change a setting") }
        )
        var state = MenuState()
        change(&state)
        model.present(.first, state: state)
        return model
    }

    private var everything: MenuState {
        var state = MenuState()
        state.recordsPrivateWindows = true
        state.screenImagesOffered = true
        state.isDatabaseOpen = true
        state.googleDrive = GoogleDriveStatus(isOn: true, needsSignIn: true)
        var backup = FullBackupStatus()
        backup.isOn = true
        backup.facts.hasOldMacsBackup = true
        backup.completeThrough = Date(timeIntervalSince1970: 0)
        backup.recordings = RecordingsCount()
        state.fullBackup = backup
        state.appUpdate = AppUpdateMenuState(
            availability: .ready(feed: URL(filePath: "/feed")),
            consent: .notify,
            canCheck: true,
            nowStep: .downloading("9.9"),
            commandStarted: true
        )
        return state
    }

    @Test func everySectionIsInTheSidebarOnceAndSaysWhatItIsFor() {
        let listed = SettingsSection.sidebar.flatMap { $0 }
        #expect(listed == SettingsSection.allCases && listed.first == .first)
        #expect(Set(listed.map(\.purpose)).count == listed.count)
        #expect(listed.allSatisfy { !$0.purpose.isEmpty })
        #expect(SettingsItem.all.count == SettingsItem.allCases.count)
    }

    @Test func everySwitchAndButtonCanBeFoundByItsOwnName() {
        let state = everything
        for section in SettingsSection.allCases {
            for row in section.groups(section.entries(for: state)).flatMap(\.rows) {
                switch row {
                case .entry(.info), .entry(.separator), .entry(.submenu): continue
                case .value where section == .diagnostics: continue
                default: break
                }
                let item = SettingsItem(row: row)
                #expect(item?.section == section, "\(row)")
                if let item {
                    if case .value = row {
                    } else if case .updateChoice = row {
                    } else {
                        let title = row.title?.trimmingCharacters(
                            in: CharacterSet(charactersIn: "…")
                        )
                        #expect(title == item.title)
                    }
                    #expect(SettingsItem.matching(item.title, in: SettingsItem.all).first == item)
                }
            }
        }
    }

    @Test(arguments: [
        ("Grok", SettingsItem.remoteMCP), ("cloud", .remoteMCP),
        ("mic", .recordMicrophone), ("microphone access", .microphone),
        ("incognito", .privateWindows), ("battery", .steadySampling),
        ("zoom", .meetingNotes), ("webex", .meetingNotes), ("hotkey", .quickSearch),
        ("key", .quickSearch),
        ("delete everything", .dataFolder), ("broken", .status), ("how do I update", .updates),
        ("API", .localServer), ("start at login", .login), ("screenshots", .screenVideo),
        ("turn off video", .screenVideo), ("check for updates", .checkUpdates),
        ("update now", .updateNow), ("revoke", .remoteMCP), ("remote access", .remoteMCP),
        ("new mac", .connectDrive), ("recovery code", .connectDrive), ("back up now", .backUpNow),
        ("restore", .restoreHistory), ("privacy policy", .privacyPolicy),
        ("color", .theme), ("glass", .theme), ("follow the day", .followTheDay),
        ("clear", .dataFolder), ("dark mode", .theme),
    ])
    func everydayWordsFindTheSetting(_ words: String, _ item: SettingsItem) {
        #expect(SettingsItem.matching(words, in: SettingsItem.all).first == item)
    }

    @Test func markingFindsTheTimeMarkerAndTheOwnWindowsChoice() {
        let found = SettingsItem.matching("marking", in: SettingsItem.all)
        #expect(found.contains(.timeMarker))
        #expect(found.contains(.ownWindows))
    }

    @Test func grokFindsOnlyRemoteMCPAndNonsenseFindsNothing() {
        let model = model()
        model.remote = RemoteAccess(directory: FileManager.default.temporaryDirectory)
        model.query = "grok"
        #expect(model.matches == [.remoteMCP])
        model.query = "zzz"
        #expect(model.matches.isEmpty)
        model.moveMatch(1)
        model.openMatch()
        #expect(model.section == .first && model.mark == nil)
        model.query = "   "
        #expect(model.matches.isEmpty && !model.isSearching)
    }

    @Test(arguments: ["ChatGPT", "OpenAI", "Gemini", "Claude"])
    func appsThatCannotConnectOnlineDoNotLeadToCloudAIApps(_ name: String) {
        #expect(!SettingsItem.matching(name, in: SettingsItem.all).contains(.remoteMCP))
    }

    @Test func openAIAndClaudeStillFindTheAppsOnThisMac() {
        for name in ["OpenAI", "Claude"] {
            #expect(SettingsItem.matching(name, in: SettingsItem.all).first == .connectApps)
        }
    }

    @Test func settingsThatAreNotShownAreNotFound() {
        let plain = model()
        for item in [
            SettingsItem.googleDrive, .screenImages, .meetingNotes, .quickSearch, .timeMarker,
            .updates, .privateWindows,
        ] {
            #expect(!plain.shownItems.contains(item), "\(item.title)")
        }
        let full = model { $0 = everything }
        for item in [
            SettingsItem.googleDrive, .screenImages, .updates, .checkUpdates, .privateWindows,
        ] {
            #expect(full.shownItems.contains(item), "\(item.title)")
        }
    }

    @Test func openingAMatchShowsAndMarksItWithoutLosingTheSearch() {
        let model = model()
        model.query = "address"
        #expect(model.section == .recording && model.mark == nil)
        model.openMatch()
        #expect(model.mark?.item == .unreadAddress && model.query == "address")
        let first = model.mark
        model.openMatch()
        #expect(model.mark != first)
        model.section = .storage
        #expect(model.mark == nil)
        model.openMatch()
        model.query = "addres"
        #expect(model.mark == nil && model.section == .recording)
    }

    @Test func theKeyboardFindsMovesOpensAndLeaves() throws {
        _ = NSApplication.shared
        let panel = SearchPanelController()
        panel.present = { _ in }
        panel.restore = { _ in }
        panel.frontmost = { nil }
        var typing = true
        panel.isTyping = { _ in typing }
        let model = model()
        panel.show(search: nil, state: MenuState(), settings: model) { _ in false }
        defer { panel.dismiss() }
        #expect(panel.handle(3, .command) && model.searchRequests == 1)
        #expect(!panel.handle(125))
        model.query = "permission"
        let found = model.matches
        try #require(found.count > 2)
        #expect(panel.handle(125) && model.matchIndex == 1)
        #expect(panel.handle(126) && panel.handle(126) && model.matchIndex == 0)
        #expect(panel.handle(125) && panel.handle(36))
        #expect(model.section == found[1].section && model.mark?.item == found[1])
        typing = false
        #expect(!panel.handle(125) && !panel.handle(36))
        #expect(panel.handle(53) && model.query.isEmpty && panel.model?.settings === model)
        #expect(panel.handle(53) && panel.model?.settings == nil && panel.window != nil)
    }

    @Test func openingSettingsAgainStartsWithoutTheOldSearch() {
        let model = model()
        model.query = "mic"
        model.openMatch()
        model.present(.storage, state: MenuState())
        #expect(model.query.isEmpty && model.mark == nil && model.section == .storage)
        model.present(.aiApps, state: MenuState())
        #expect(model.mark?.item == .firstAnswer && model.firstSearchExpanded)
    }

    @Test func shortcutsReadLikeKeys() {
        let groups = SettingsSection.shortcuts.groups([
            .info("Pause ctrl+opt+cmd+R"), .info("Call mode off"),
            .info("Pin opt+P not registered (taken)"), .info("unavailable: failed"),
        ])
        #expect(
            groups.first?.rows == [
                .value("Pause", "⌃⌥⌘R"), .value("Call mode", "Off"),
                .value("Pin window", "Opt+P not registered (taken)"),
                .entry(.info("unavailable: failed")),
            ]
        )
    }

    @Test func searchingEndsRecordingAShortcut() {
        let model = model()
        let shortcut = QuickSearchShortcut(
            configured: HotKeyCombo(parsing: "option+f"),
            saved: nil,
            save: { _ in Issue.record("Unexpected shortcut change") },
            register: { _ in {} },
            changed: { _, _ in }
        )
        model.quickSearchShortcut = shortcut
        model.section = .shortcuts
        shortcut.startListening()
        #expect(shortcut.listening)
        model.focusSearch()
        #expect(!shortcut.listening)
    }

    @Test func aSelectionInTheSearchFieldIsWhatCommandCCopies() {
        let editor = NSTextView()
        editor.string = "remote"
        editor.setSelectedRange(NSRange(location: 0, length: 3))
        #expect(SearchWindow.selection(in: editor) == nil)
        editor.isFieldEditor = true
        #expect(SearchWindow.selection(in: editor) === editor)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(SearchWindow.selection(in: editor) == nil)
        #expect(SearchWindow.selection(in: NSView()) == nil)
    }
}
