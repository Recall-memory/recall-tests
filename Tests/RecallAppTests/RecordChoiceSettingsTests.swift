import Foundation
import OSLog
import RecallCore
import RecallKit
import Testing

@testable import RecallApp

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-record-choice-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func buttons(_ entries: [MenuEntry]) -> [String] {
    entries.compactMap { if case .button(let item) = $0 { item.title } else { nil } }
}

private func infos(_ entries: [MenuEntry]) -> [String] {
    entries.compactMap { if case .info(let text) = $0 { text } else { nil } }
}

@MainActor
@Suite struct RecordChoiceSettingsTests {
    @Test func choosingEveryWindowSavesBothAndNothingElse() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        let before = RecordingState(paused: true, callMode: true)
        try control.write(before)
        let controller = AppController(control: control)
        controller.update { $0.recordsPrivateWindows = false }

        try controller.saveEveryWindow()

        #expect(controller.state.recordChoiceState == .everyWindow)
        #expect(RecordChoiceFile.read(in: folder) == .everyWindow)
        #expect(!ConfigFile.exists(in: folder))
        #expect(controller.state.recordsPrivateWindows == false)
        var expected = before
        expected.visualTrial.saveEveryWindow = true
        #expect(try control.read() == expected)

        try controller.leavePrivateWindowsOut()

        #expect(controller.state.recordChoiceState == .privateWindowsLeftOut)
        #expect(try control.read() == before)
    }

    @Test func aChoiceThatCannotBeSavedChangesNothing() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let controller = AppController(control: control)
        try Data("damaged".utf8).write(to: control.fileURL)

        #expect(throws: (any Error).self) { try controller.saveEveryWindow() }
        #expect(RecordChoiceFile.read(in: folder) == nil)
        #expect(!controller.state.savesEveryWindow)
    }

    @Test func leavingOutHoldsWhenTheSwitchCannotBeSaved() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let controller = AppController(control: control)
        try controller.saveEveryWindow()
        try Data("damaged".utf8).write(to: control.fileURL)

        try controller.leavePrivateWindowsOut()

        #expect(!controller.state.savesEveryWindow)
        #expect(RecordChoiceFile.read(in: folder) == .privateWindowsLeftOut)
        #expect(!controller.state.recordChoiceIsUnsaved)
    }

    @Test func leavingOutIsSavedAgainUntilItWorks() async throws {
        let folder = try temporaryFolder()
        let file = RecordChoiceFile.url(in: folder)
        func lock(_ on: Bool) {
            try? FileManager.default.setAttributes([.immutable: on], ofItemAtPath: file.path)
        }
        defer {
            lock(false)
            try? RecordChoiceFile.save(.notChosen, in: folder)
            try? FileManager.default.removeItem(at: folder)
        }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let controller = AppController(control: control)
        controller.update { $0.recordsPrivateWindows = false }
        try controller.saveEveryWindow()
        lock(true)

        #expect(throws: (any Error).self) { try controller.leavePrivateWindowsOut() }
        #expect(!controller.state.savesEveryWindow && controller.state.recordChoiceIsUnsaved)
        #expect(
            buttons(MenuModel.entries(for: controller.state)).contains(
                RecordChoiceWords.unsavedMenu
            )
        )

        var attempts: [Int] = []
        controller.keepSavingRecordChoice { attempt in
            attempts.append(attempt)
            if attempt == 2 { lock(false) }
        }
        await controller.recordChoiceRetry?.value

        #expect(attempts == [0, 1, 2])
        #expect(!controller.state.recordChoiceIsUnsaved)
        #expect(RecordChoiceFile.read(in: folder) == .privateWindowsLeftOut)
    }

    @Test func aChangeOfMindEndsTheRetry() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let controller = AppController(control: control)
        controller.update { $0.recordChoiceIsUnsaved = true }

        controller.keepSavingRecordChoice { _ in try? controller.saveEveryWindow() }
        await controller.recordChoiceRetry?.value

        #expect(controller.state.savesEveryWindow)
        #expect(RecordChoiceFile.read(in: folder) == .everyWindow)
    }

    @Test(arguments: ["mistake", "locked"])
    func anOlderSettingThatStaysDoesNotKeepUpdatesWaiting(why: String) throws {
        let folder = try temporaryFolder()
        let config = ConfigFile.url(in: folder)
        func lock(_ on: Bool) throws {
            try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: config.path)
        }
        defer {
            try? lock(false)
            try? FileManager.default.removeItem(at: folder)
        }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let value = why == "mistake" ? #""yes""# : "true"
        try Data("{\"recordPrivateWindows\": \(value)}".utf8).write(to: config)
        if why == "locked" { try lock(true) }
        let controller = AppController(control: control)

        #expect(throws: (any Error).self) { try controller.leavePrivateWindowsOut() }
        #expect(!controller.state.recordChoiceIsUnsaved)
        #expect(RecordChoiceFile.read(in: folder) == .privateWindowsLeftOut)

        try lock(false)
        try Data(#"{"recordPrivateWindows": true}"#.utf8).write(to: config)
        try RecordChoiceFile.finish(in: folder)
        let settings = try UserSettings.decode(from: Data(contentsOf: config))
        #expect(settings.recordPrivateWindows == false)
    }

    @Test func noAdviceSaysBothToQuitAndNotToQuit() {
        #expect(AppDelegate.choiceNotKept.contains("don’t quit Recall"))
        #expect(!AppDelegate.choiceNotKept.contains("open it again"))
        #expect(ProblemAlert.advice(for: CocoaError(.fileNoSuchFile)).contains("Choice Not Saved"))
    }

    @Test func thePointsAreOnlyAboutRecordingPrivateWindowsToo() {
        let lines = RecordChoiceWords.lines(for: MenuState())
        #expect(lines.contains(RecordChoiceWords.heading))
        #expect(RecordChoiceWords.heading.contains("before you record private windows too"))
    }

    @Test func theChoiceIsForgottenWhenItsSwitchDisappears() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let controller = AppController(control: control)
        try controller.saveEveryWindow()

        try Data(#"{"paused": true}"#.utf8).write(to: control.fileURL)
        controller.controlChanged(try control.read())

        #expect(RecordChoiceFile.read(in: folder) == nil)
        #expect(controller.state.recordChoice == nil)
        var state = RecordingState()
        state.visualTrial.saveEveryWindow = true
        try control.write(state)
        #expect(try !control.read().visualTrial.saveEveryWindow)
    }

    @Test func aChoiceWithoutItsSwitchIsForgottenAtTheNextStart() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        try RecordChoiceFile.save(.everyWindow, in: folder)
        let controller = AppController(control: control)

        controller.forgetUnusedRecordChoice()

        #expect(RecordChoiceFile.read(in: folder) == nil)
        var state = RecordingState()
        state.visualTrial.saveEveryWindow = true
        try control.write(state)
        #expect(try !control.read().visualTrial.saveEveryWindow)

        try controller.saveEveryWindow()
        controller.forgetUnusedRecordChoice()
        #expect(RecordChoiceFile.read(in: folder) == .everyWindow)
    }

    @Test func aSettingLeftBehindDoesNotReturnWithTheNextChoice() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"recordPrivateWindows": true}"#.utf8).write(to: ConfigFile.url(in: folder))
        try RecordChoiceFile.save(.privateWindowsLeftOut, in: folder)
        let control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())

        try AppController(control: control).saveEveryWindow()

        #expect(try control.read().visualTrial.saveEveryWindow)
        let config = try ConfigFile.load(dataDirectory: folder)
        #expect(!config.exclusions.recordsPrivateWindows)
    }

    @Test func anUnsavedChoiceIsReportedWithoutPausingOtherCommands() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = AppStatusWriter(
            dataDirectory: folder,
            logger: Logger(),
            readPermissions: {
                PermissionReport(
                    accessibility: .granted,
                    screenRecording: .granted,
                    microphone: .granted
                )
            },
            readLoginItem: { .disabled }
        )
        var state = MenuState()
        state.recordChoiceIsUnsaved = true
        writer.write(state)

        #expect(try AppStatusFile.read(in: folder)?.holdsUnsavedChoice == true)
        #expect(!UnsavedPauseSignal(dataDirectory: folder).isOn)
    }

    @Test func theMenuAsksUntilTheChoiceWasSeen() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = AppController(control: RecordingControl(dataDirectory: folder))
        #expect(!buttons(MenuModel.entries(for: controller.state)).contains(RecordChoiceWords.menu))
        controller.sawRecordChoice()
        #expect(RecordChoiceFile.read(in: folder) == nil)

        controller.update { $0.recordsPrivateWindows = false }
        #expect(buttons(MenuModel.entries(for: controller.state)).contains(RecordChoiceWords.menu))

        controller.sawRecordChoice()
        #expect(!buttons(MenuModel.entries(for: controller.state)).contains(RecordChoiceWords.menu))
        #expect(RecordChoiceFile.read(in: folder) == .notChosen)
        #expect(controller.state.recordChoiceState == .notChosen)
    }

    @Test func theMenuAlwaysSaysWhichOneCounts() {
        var state = MenuState()
        state.recordsPrivateWindows = false
        #expect(infos(MenuModel.entries(for: state)).contains("Private windows left out"))
        state.control.visualTrial.saveEveryWindow = true
        #expect(infos(MenuModel.entries(for: state)).contains("Private windows included"))
        state.control.visualRecordEnabled = false
        #expect(infos(MenuModel.entries(for: state)).contains("Private windows left out"))
        state.recordsPrivateWindows = true
        #expect(
            infos(MenuModel.entries(for: state)).contains(
                "Private windows included, with their text"
            )
        )
    }

    @Test func aSettingMadeByHandIsNeitherChoice() {
        var state = MenuState()
        state.recordsPrivateWindows = true
        #expect(state.recordChoiceState == .asSetInFile)
        #expect(state.recordChoiceState.choice == nil)
        #expect(RecordChoiceWords.status(.asSetInFile)?.contains("config.json") == true)
        state.control.visualTrial.saveEveryWindow = true
        #expect(state.recordChoiceState == .everyWindow)
    }

    @Test func theWordsSayWhatTheVideoIsNotUsedFor() {
        for saved in [false, true] {
            let points = RecordChoiceWords.points(textIsSaved: saved).joined(separator: " ")
            #expect(points.contains("AI apps get no pictures"))
            #expect(points.contains("isn’t in the Google Drive backup"))
            #expect(points.contains("Firefox, Tor"))
            #expect(points.contains("Notifications can show too, whichever app they’re from."))
            #expect(points.contains("Touch ID"))
            #expect(points.contains("also on password websites and in password extensions"))
        }
        #expect(RecordChoiceWords.points(textIsSaved: true)[0].contains("text is saved too"))
        let first = RecordChoiceWords.points(textIsSaved: false)[0]
        #expect(
            first.contains("leaves out their text")
                && first.contains("Replay shows them for an hour")
        )
        #expect(RecordChoiceWords.questionNote(textIsSaved: true).contains("AI apps can read it"))
        #expect(!RecordChoiceWords.questionNote(textIsSaved: false).contains("can read it"))
        var state = MenuState()
        state.videoIsAllowed = false
        #expect(RecordChoiceWords.lines(for: state).contains(RecordChoiceWords.needsVideo))
    }

    @Test func theAddressTrialCannotBeChangedWhileItChangesNothing() {
        var state = MenuState()
        func isEnabled() -> Bool? {
            SettingsSection.recording.entries(for: state).compactMap { entry -> Bool? in
                guard case .button(let item) = entry,
                    item.action == .control(.toggleKeepUnreadAddressLocally)
                else { return nil }
                return item.isEnabled
            }.first
        }
        #expect(isEnabled() == true)
        state.control.visualTrial.saveEveryWindow = true
        #expect(isEnabled() == false)
    }

    @Test func theNeverRecordedPageSaysWebsitesAreInTheVideo() {
        let site = ExclusionEntry.site("a.example")
        let app = ExclusionEntry.app("com.example.Vault")
        let page = SettingsSection.neverRecorded
        #expect(page.purpose(savesEveryWindow: false) == page.purpose)
        #expect(page.purpose(savesEveryWindow: true).contains("websites whose text"))
        #expect(
            NeverRecordedSection.removalQuestion(site, everyWindow: true)
                == "Save text from a.example again?"
        )
        #expect(
            NeverRecordedSection.removalQuestion(site, everyWindow: false)
                == "Record a.example again?"
        )
        #expect(NeverRecordedSection.removalQuestion(app, everyWindow: true).hasPrefix("Record "))
        #expect(site.removalNote(everyWindow: true).contains("saves its text too"))
        let covered = ExclusionEntry.site("chase.com").removalNote(everyWindow: true)
        #expect(covered.contains("still leaves its text out"))
        #expect(app.removalNote(everyWindow: true).contains("like anything else"))
        let own = NeverRecordedSection.answer(to: "chase.com", among: [], everyWindow: true)
        #expect(own.problem == "chase.com is already on Recall’s own list.")
        let part = NeverRecordedSection.answer(to: "www.example.com", among: [], everyWindow: true)
        #expect(part.problem?.contains("counts only for www.example.com") == true)
    }

    @Test(arguments: ["incognito", "private", "private windows", "everything"])
    func searchFindsTheChoice(_ words: String) {
        #expect(SettingsItem.matching(words, in: SettingsItem.all).contains(.privateWindows))
    }
}
