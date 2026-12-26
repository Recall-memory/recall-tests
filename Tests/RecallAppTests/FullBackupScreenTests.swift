import AppKit
import Foundation
import RecallDrive
import RecallKit
import RecallTestSupport
import Testing

@testable import RecallApp
@testable import RecallStorage

private let day = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 60 * 60

@MainActor
private final class Calls {
    var signIns = 0
    var codes: [RecoveryCode] = []
    var failure: (any Error)?
    var isBackupOn = false

    func signIn() throws {
        signIns += 1
        if let failure { throw failure }
    }

    func use(_ code: RecoveryCode) throws {
        if let failure { throw failure }
        codes.append(code)
    }
}

private func infos(_ entries: [MenuEntry]) -> [String] {
    entries.compactMap { if case .info(let text) = $0 { text } else { nil } }
}

private func more(_ entries: [MenuEntry]) -> [String]? {
    for case .submenu(FullBackupStatus.howItWorksTitle, let inside) in entries {
        return SettingsMore.lines(in: inside)
    }
    return nil
}

private func buttons(_ entries: [MenuEntry]) -> [MenuButton] {
    entries.compactMap { if case .button(let button) = $0 { button } else { nil } }
}

private func status(_ change: (inout FullBackupStatus) -> Void = { _ in }) -> FullBackupStatus {
    var status = FullBackupStatus()
    status.isOn = true
    status.turnedOnAt = day
    status.lastFinishedAt = day
    change(&status)
    return status
}

@MainActor @Suite struct FullBackupScreenTests {
    private func setup(_ calls: Calls) -> FullBackupSetup {
        FullBackupSetup(
            signIn: { try calls.signIn() },
            turnOn: { try calls.use($0) },
            copyCode: { _ in true }
        )
    }

    @Test func theFirstBackupStartsByItselfOnceTheEndOfTheSavedCodeIsTyped() async {
        let calls = Calls()
        let model = setup(calls)
        await model.check()
        #expect(model.step == .notConnected)
        await model.connect()
        #expect(model.step == .code && !model.hidesCode)

        let end = String(model.code.text.suffix(4))
        model.typed = String(end.prefix(2))
        await model.check()
        #expect(model.step == .code && model.problem == nil && model.hidesCode)
        model.typed = end.first == "2" ? "3333" : "2222"
        await model.check()
        #expect(model.step == .code)
        #expect(model.problem == "That doesn’t match. Check your saved copy.")
        #expect(calls.codes.isEmpty)
        model.showCode()
        #expect(!model.hidesCode && model.problem == nil)

        model.typed = end.lowercased()
        await model.check()
        #expect(model.step == .done)
        #expect(calls.codes == [model.code])
    }

    @Test func leavingGoogleOrTheCodeUnfinishedSendsNothing() async {
        let calls = Calls()
        let model = setup(calls)
        let address = "https://www.googleapis.com/upload?upload_id=secret"
        calls.failure = URLError(
            .timedOut,
            userInfo: [NSURLErrorFailingURLStringErrorKey: address]
        )
        await model.connect()
        #expect(model.step == .notConnected)
        #expect(model.problem == "Google Drive isn’t connected yet. Nothing has changed.")

        calls.failure = nil
        await model.connect()
        #expect(calls.signIns == 2 && model.step == .code)
        model.copy()
        model.typed = String(model.code.text.suffix(4).prefix(3))
        await model.check()
        #expect(model.step == .code && model.problem == nil)
        #expect(calls.codes.isEmpty)
    }

    @Test func aBackupThatCouldNotStartSaysWhyWithoutContradictingItself() async {
        for (error, start) in [
            (URLError(.timedOut), "The backup is still off, and nothing was sent."),
            (FullBackupError.alreadyOn, "The full backup is already on."),
        ] as [(any Error, String)] {
            let calls = Calls()
            let model = setup(calls)
            await model.connect()
            calls.failure = error
            model.typed = model.code.text
            await model.check()
            #expect(model.step == .code && model.typed.isEmpty)
            #expect(model.problem?.hasPrefix(start) == true)
            #expect(calls.codes.isEmpty)
        }
    }

    @Test func anotherAccountIsConnectedWithoutTypingTheCodeAgain() async {
        var signIns = 0
        var codes: [RecoveryCode] = []
        let model = FullBackupSetup(
            signIn: { signIns += 1 },
            turnOn: { code in
                if signIns == 1 { throw WantsAnotherAccount() }
                codes.append(code)
            },
            copyCode: { _ in true },
            accountName: { "account \(signIns)" }
        )
        await model.connect()
        #expect(model.account == "account 1")
        model.typed = model.code.text
        await model.check()
        #expect(model.step == .done && model.account == "account 2")
        #expect(signIns == 2 && codes == [model.code])
    }

    @Test func restoringAsksWhichHistoryAndThenWhetherToBackUp() async throws {
        let calls = Calls()
        let choices = [
            BackupChoice(id: UUID(), madeAt: day, bytes: 10),
            BackupChoice(id: UUID(), madeAt: day, bytes: 20),
        ]
        let code = RecoveryCode()
        let model = FullRestoreModel(
            signIn: { try calls.signIn() },
            restore: { typed, choice in
                guard typed == code else { throw RecoveryKeysError.wrongCode }
                guard choice != nil else {
                    throw HistoryBackupError.severalHistories(choices, unreadable: 1)
                }
                return RestoredHistory(madeAt: day, bytes: 20, deletionsReplayed: 1)
            },
            keepBackingUp: { try calls.use($0) }
        )
        await model.connect()
        model.typed = RecoveryCode().text
        await model.useCode()
        #expect(model.step == .code)
        #expect(model.problem == RecoveryKeysError.wrongCode.description)
        #expect(!model.hasRestored)

        model.typed = code.text
        await model.useCode()
        #expect(model.step == .choosing(choices, unreadable: 1))
        await model.choose(choices[1].id)
        #expect(model.hasRestored)
        #expect(calls.codes.isEmpty)

        calls.failure = DriveErrorStandIn()
        await model.backUp()
        #expect(model.problem?.hasPrefix("Your history is back, but the backup is off.") == true)
        #expect(model.hasRestored)
        calls.failure = nil
        await model.backUp()
        #expect(model.step == .backingUp && model.isFromDrive)
        #expect(calls.codes == [code])
    }

    @Test func aBackupThatIsStillOnAfterOnlyTheKeysCameBackIsNotCalledOff() async {
        let restored = RestoredHistory(madeAt: nil, bytes: 1)
        for isOn in [true, false] {
            let model = FullRestoreModel(
                signIn: {},
                restore: { _, _ in restored },
                keepBackingUp: { _ in },
                settings: { RestoreSettings(hasBackup: true, isBackupOn: isOn) }
            )
            await model.connect()
            model.typed = RecoveryCode().text
            await model.useCode()
            #expect(model.step == (isOn ? .stillOn(restored) : .done(restored)))
            #expect(!model.isFromDrive)
            #expect(model.hasRestored)
            #expect(!model.turnedOffBackup)
        }
    }

    @Test func aRestoreSaysThatItTurnedOffAnEarlierBackup() async {
        for wasOn in [false, true] {
            let calls = Calls()
            calls.isBackupOn = wasOn
            calls.failure = DriveErrorStandIn()
            let model = FullRestoreModel(
                signIn: {},
                restore: { _, _ in
                    calls.isBackupOn = false
                    if let failure = calls.failure { throw failure }
                    return RestoredHistory(madeAt: day, bytes: 1)
                },
                keepBackingUp: { try calls.use($0) },
                settings: {
                    RestoreSettings(hasBackup: calls.isBackupOn, isBackupOn: calls.isBackupOn)
                }
            )
            await model.connect()
            model.typed = RecoveryCode().text
            await model.useCode()
            #expect(!model.hasRestored)
            calls.failure = nil
            await model.useCode()
            #expect(model.hasRestored)
            #expect(model.turnedOffBackup == wasOn)
        }
    }

    @Test func aRestoreReadsTheSettingsThatAreReallyThere() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-restore-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(FullBackupState.fileName)
        #expect(RestoreSettings(in: folder) == RestoreSettings())
        for isTurningOff in [false, true] {
            let state =
                """
                {"id":"\(UUID().uuidString)","account":"a","lockedKeys":"","turnedOnAt":0,
                "driveIsNearlyFull":false,"isTurningOff":\(isTurningOff)}
                """
            try Data(state.utf8).write(to: file)
            let shown = RestoreSettings(in: folder)
            #expect(shown == RestoreSettings(hasBackup: true, isBackupOn: !isTurningOff))
        }
        try Data("{".utf8).write(to: file)
        #expect(
            RestoreSettings(in: folder) == RestoreSettings(hasBackup: true)
        )
        try Data("1\n".utf8).write(to: folder.appendingPathComponent("google-drive-kept"))
        #expect(RestoreSettings(in: folder).olderArchive == RestoreText.olderArchiveText)
    }

    @Test(arguments: [nil, RestoreText.olderArchiveText])
    func aRestoreSaysThatTheOlderArchiveStays(note: String?) async {
        let model = FullRestoreModel(
            signIn: {},
            restore: { _, _ in RestoredHistory(madeAt: day, bytes: 1) },
            keepBackingUp: { _ in },
            settings: { RestoreSettings(olderArchive: note) }
        )
        await model.connect()
        model.typed = RecoveryCode().text
        await model.useCode()
        #expect(model.hasRestored && model.olderArchive == note)
    }

    @Test func aRestoreCountsWhatWillNotPlayWhateverIsChosenNext() async {
        for missing in [nil, 0, 3] {
            let model = FullRestoreModel(
                signIn: {},
                restore: { _, _ in
                    RestoredHistory(madeAt: day, bytes: 1, clipsWithoutWords: 2)
                },
                countNotPlaying: { missing },
                keepBackingUp: { _ in },
                countWithoutWords: { 9 }
            )
            await model.connect()
            model.typed = RecoveryCode().text
            await model.useCode()
            #expect(model.hasRestored)
            #expect(model.notPlaying == missing && model.withoutWords == 2)
        }
    }

    @Test func theWelcomeOfferIsGoneOnceAHistoryIsBack() {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-offer-\(UUID().uuidString)")
        let window = OnboardingWindow(dataDirectory: folder)
        window.restore = {}
        window.historyIsBack()
        #expect(window.restore == nil)
    }

    @MainActor @Test func finishingSetupLaterDoesNotOfferARestoreThatCannotRun() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-offer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = OnboardingWindow(dataDirectory: folder)
        window.restore = {}
        window.isSetupUnfinished = { true }
        #expect(window.makeModel(returning: false, moved: false).offersRestore)
        #expect(window.makeModel(returning: true, moved: false).offersRestore)
        #expect(!window.makeModel(returning: false, moved: false, asked: true).offersRestore)
    }

    @Test func theCopiedCodeIsHiddenFromClipboardHistoryAndCleared() async throws {
        let board = NSPasteboard(name: .init("recall-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let clipboard = SecretClipboard(board: board)
        #expect(clipboard.copy("SECRET", lifetime: .milliseconds(50)))
        #expect(board.string(forType: .string) == "SECRET")
        #expect(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        for _ in 0..<200 where board.string(forType: .string) != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(board.string(forType: .string) == nil)

        #expect(clipboard.copy("SECRET", lifetime: .milliseconds(50)))
        board.clearContents()
        board.setString("mine", forType: .string)
        await clipboard.expiry?.value
        clipboard.clear()
        #expect(board.string(forType: .string) == "mine")

        #expect(clipboard.copy("SECRET", lifetime: .seconds(600)))
        clipboard.clear()
        #expect(board.string(forType: .string) == nil)
    }

    @Test func theCodePageStopsSayingCopiedOnceTheClipboardIsCleared() {
        let board = NSPasteboard(name: .init("recall-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let clipboard = SecretClipboard(board: board)
        let model = FullBackupSetup(
            signIn: {},
            turnOn: { _ in },
            copyCode: { clipboard.copy($0, lifetime: .seconds(600)) }
        )
        clipboard.onClear = { [weak model] in model?.clipboardCleared() }

        model.copy()
        #expect(model.isCopied)
        clipboard.clear()
        #expect(!model.isCopied && board.string(forType: .string) == nil)

        model.copy()
        #expect(model.isCopied)
        board.clearContents()
        board.setString("mine", forType: .string)
        clipboard.clear()
        #expect(!model.isCopied && board.string(forType: .string) == "mine")
    }

    @Test func theCodeWindowAsksToStayOutOfScreenSharing() {
        let window = FullBackupWindow.makeWindow(
            title: "Back Up Everything",
            view: FullBackupSetupView(model: setup(Calls()), onClose: {})
        )
        #expect(window.sharingType == .none)
        #expect(!window.isRestorable)
    }

    @Test(arguments: [485.0, 549, 677, 1000])
    func theCodePageFitsOnALowScreen(screenHeight: Double) async throws {
        _ = NSApplication.shared
        func window(_ model: FullBackupSetup, on screen: Double) -> NSWindow {
            FullBackupWindow.makeWindow(
                title: "Back Up Everything",
                view: FullBackupSetupView(model: model, screenHeight: screen, onClose: {})
            )
        }
        func height(
            of window: NSWindow,
            until isRight: (Double) -> Bool = { $0 > 400 }
        ) async throws -> Double {
            let view = try #require(window.contentView)
            func total() -> Double {
                view.layoutSubtreeIfNeeded()
                let size = NSRect(origin: .zero, size: view.fittingSize)
                return window.frameRect(forContentRect: size).height
            }
            for _ in 0..<1_000 where !isRight(total()) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return total()
        }
        let calls = Calls()
        let model = FullBackupSetup(
            hasOlderBackup: true,
            isRestored: true,
            signIn: {},
            turnOn: { try calls.use($0) },
            copyCode: { _ in true },
            accountName: { "sample@example.com" }
        )
        await model.connect()
        let whole = try await height(of: window(model, on: 5_000))
        #expect(whole > 485 && whole < 677)
        let page = window(model, on: screenHeight)
        let shown = try await height(of: page) { $0 > 400 && $0 <= screenHeight }
        #expect(shown <= screenHeight && shown > 400)
        #expect(screenHeight < 677 || shown == whole)

        calls.failure = URLError(.timedOut)
        model.typed = model.code.text
        await model.check()
        #expect(model.problem?.hasPrefix("The backup is still off") == true)
        if screenHeight >= 677 {
            #expect(try await height(of: page) { $0 > shown } > shown)
        }
        #expect(try await height(of: page) { $0 <= screenHeight } <= screenHeight)

        model.typed = model.code.text.hasSuffix("2222") ? "3333" : "2222"
        await model.check()
        #expect(model.problem == "That doesn’t match. Check your saved copy.")
        #expect(try await height(of: page) { $0 <= screenHeight } <= screenHeight)

        model.showCode()
        #expect(model.problem == nil)
        #expect(try await height(of: page) { $0 == shown } == shown)
    }

    @Test func aMessageTakesItsRoomFromTheTextAboveTheCode() {
        func room(_ screen: CGFloat, _ message: CGFloat) -> CGFloat {
            FullBackupSetupView.roomForText(onScreen: screen, problemHeight: message)
        }
        #expect(room(549, 0) - room(549, 16) == 32)
        #expect(room(549, 0) - room(549, 48) == 64)
        #expect(room(485, 0) >= 128 && room(300, 0) == 60)
    }

    @Test func aCodeCanBePastedWithTheKeyboard() throws {
        let window = FullBackupWindow.makeWindow(
            title: "Restore",
            view: FullBackupSetupView(model: setup(Calls()), onClose: {})
        )
        let editor = PasteCounter(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        window.contentView = editor
        #expect(window.makeFirstResponder(editor))
        let press = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            )
        )
        #expect(window.performKeyEquivalent(with: press))
        #expect(editor.pastes == 1)
    }
}

private final class PasteCounter: NSTextView {
    private(set) var pastes = 0

    override func paste(_ sender: Any?) { pastes += 1 }
}

private struct DriveErrorStandIn: Error {}

@Suite struct FullBackupSettingsTests {
    @Test func settingsOffersOnlyWhatWorks() {
        let off = SettingsSection.fullBackupEntries(FullBackupStatus(), isDatabaseOpen: true)
        #expect(buttons(off).map(\.action) == [.connectGoogleDrive])
        #expect(buttons(off).first?.title == "Connect Google Drive")

        let on = SettingsSection.fullBackupEntries(status(), isDatabaseOpen: true)
        #expect(buttons(on).map(\.action) == [.toggleFullBackup, .backUpNow])
        #expect(buttons(on).allSatisfy { $0.isEnabled })
        let running = status { $0.isRunning = true }
        #expect(
            buttons(SettingsSection.fullBackupEntries(running, isDatabaseOpen: true))
                .last?.isEnabled == false
        )

        for stop in [BackupStop.signedOut, .otherAccount] {
            let stopped = status { $0.stop = stop }
            #expect(
                buttons(SettingsSection.fullBackupEntries(stopped, isDatabaseOpen: true))
                    .map(\.action) == [.toggleFullBackup, .signInToGoogleDrive, .backUpNow]
            )
        }

        let turningOff = status { status in
            status.isOn = false
            status.isTurningOff = true
        }
        let retry = buttons(SettingsSection.fullBackupEntries(turningOff, isDatabaseOpen: true))
        #expect(retry.map(\.title) == ["Try Removing Again"])
        #expect(retry.map(\.action) == [.retryTurningOff])
        #expect(retry.allSatisfy { $0.isEnabled })
        for deletes in [BackupDeletes.none, .damaged] {
            var leaving = turningOff
            leaving.isLeavingCopy = true
            leaving.needsSignIn = true
            leaving.facts.deletes = deletes
            let shown = buttons(SettingsSection.fullBackupEntries(leaving, isDatabaseOpen: true))
            #expect(shown.map(\.title) == ["Try Turning Off Again"])
            #expect(shown.map(\.action) == [.retryTurningOff])
        }
        for deletes in [BackupDeletes.none, .damaged] {
            var removing = turningOff
            removing.isRemovingBackup = true
            removing.facts.deletes = deletes
            let busy = buttons(SettingsSection.fullBackupEntries(removing, isDatabaseOpen: true))
            #expect(busy.count == 1 && busy.allSatisfy { !$0.isEnabled })
        }

        for (isTurningOff, action) in [
            (false, MenuAction.toggleFullBackup), (true, .leaveBackupCopy),
        ] {
            let damaged = status { status in
                status.isOn = !isTurningOff
                status.isTurningOff = isTurningOff
                status.facts.deletes = .damaged
            }
            let shown = buttons(SettingsSection.fullBackupEntries(damaged, isDatabaseOpen: true))
            #expect(shown.map(\.action) == [action] && shown.first?.isEnabled == true)
        }

        let failed = status { status in
            status.needsSignIn = true
            status.signInNote = "Google sign-in was not finished in time. Try again."
        }
        let entries = SettingsSection.fullBackupEntries(failed, isDatabaseOpen: true)
        #expect(entries.contains(.info("Google sign-in was not finished in time. Try again.")))

        for (isOn, waiting) in [(false, 0), (true, 1), (true, 0)] {
            let restored = status { status in
                status.isOn = isOn
                status.completeThrough = status.lastFinishedAt
                status.recordings = RecordingsCount(waiting: waiting)
                status.facts.hasOldMacsBackup = true
            }
            let shown = buttons(SettingsSection.fullBackupEntries(restored, isDatabaseOpen: true))
            let isOffered = shown.contains { $0.action == .removeOldMacsBackup && $0.isEnabled }
            #expect(isOffered == (isOn && waiting == 0))
        }

        var unreadable = FullBackupStatus()
        unreadable.isUnreadable = true
        let broken = SettingsSection.fullBackupEntries(unreadable, isDatabaseOpen: true)
        #expect(buttons(broken).map(\.action) == [.toggleFullBackup])
        #expect(buttons(broken).first?.isEnabled == true)
        #expect(buttons(broken).first?.isChecked == true)

        let offers: [(RestoreOffer, String?)] = [
            (.none, nil), (.restore, "Restore from Google Drive…"),
            (.unlock, "Unlock with Your Recovery Code…"),
        ]
        for (offer, title) in offers {
            var status = FullBackupStatus()
            status.restoreOffer = offer
            let closed = SettingsSection.fullBackupEntries(status, isDatabaseOpen: false)
            #expect(buttons(closed).first?.isEnabled == false)
            #expect(buttons(closed).dropFirst().map(\.title) == [title].compactMap { $0 })
            let open = SettingsSection.fullBackupEntries(status, isDatabaseOpen: true)
            #expect(buttons(open).map(\.action) == [.connectGoogleDrive])
        }
    }

    @Test func howItWorksHoldsTheExplanationsAndNoWarning() throws {
        let on = SettingsSection.fullBackupEntries(
            status { status in
                status.completeThrough = day
                status.recordings = RecordingsCount(waiting: 3)
                status.facts.clipsWithoutWords = 2
            },
            isDatabaseOpen: true
        )
        let shown = infos(on).joined(separator: "\n")
        for text in [
            "Last complete backup:", "3 recordings aren’t safely", "pausing deletes sound",
            FullBackupStatus.videoWithoutAddress, FullBackupStatus.ifYouLoseThisMac,
            FullBackupStatus.experimental ?? "",
        ] {
            #expect(shown.contains(text), "\(text)")
        }
        let hidden = try #require(more(on))
        #expect(hidden.contains(FullBackupStatus.whatGoes))
        #expect(!hidden.joined().contains(FullBackupStatus.newerNote))
        #expect(!shown.contains(FullBackupStatus.whatGoes))
        #expect(Set(hidden).isDisjoint(with: infos(on)))

        let off = SettingsSection.fullBackupEntries(FullBackupStatus(), isDatabaseOpen: true)
        #expect(
            infos(off)
                == [FullBackupStatus.experimental, FullBackupStatus.inShort].compactMap { $0 }
        )
        #expect(more(off) == FullBackupStatus().howItWorks())

        let rows = SettingsSection.storage.groups(on).flatMap(\.rows)
        let folded = rows.filter { if case .entry(.submenu) = $0 { true } else { false } }
        #expect(folded.count == 1)
        #expect(SettingsMore.spoken(isOpen: true) == "Open")
        #expect(SettingsMore.spoken(isOpen: false) == "Closed")
    }

    @MainActor @Test func howItWorksIsClosedWheneverSettingsOpens() {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-more-\(UUID().uuidString)")
        let model = SettingsModel(
            login: LoginItem(service: FakeLoginItemService(afterRegister: .enabled)),
            dataDirectory: folder,
            usage: { nil },
            handle: { _ in }
        )
        #expect(!model.isMoreOpen)
        model.isMoreOpen = true
        model.present(.storage, state: MenuState())
        #expect(!model.isMoreOpen)
    }

    @Test func aLongUploadLeavesAShortGapForAWaitingUpdate() {
        func gap(
            _ waiting: UpdateWait? = .busy,
            app: Bool = true,
            local: Bool = false,
            since: TimeInterval? = 5
        ) -> Bool {
            UpdateWait.needsAGap(
                appUpdate: app,
                waitingFor: waiting,
                localUpdate: local,
                sinceLastRound: since
            )
        }
        #expect(gap() && gap(nil) && gap(.checkingClients))
        #expect(gap(nil, app: false, local: true))
        for other in [UpdateWait.userActive, .onCall, .locked, .restartChoice] {
            #expect(!gap(other))
        }
        #expect(!gap(nil, app: false))
        #expect(!gap(since: nil) && !gap(since: UpdateWait.longestGap) && !gap(since: -5))
        let ready = LocalUpdateMonitor.Progress.finished(
            .verified(revision: "abc", checkedAt: day, expiresAt: day)
        )
        #expect(ready.isReady && !LocalUpdateMonitor.Progress.checking.isReady)
        #expect(!LocalUpdateMonitor.Progress.finished(.empty).isReady)
    }

    @Test func thePrivacyPolicyOpensOverASafeConnection() throws {
        let page = try #require(PrivacyPolicy.page)
        #expect(page.scheme == "https" && page.host() != nil && page.query() == nil)
        #expect(page.absoluteString == PrivacyPolicy.address)
    }

    @Test func withoutAGoogleClientNothingAboutBackupIsShown() {
        #expect(GoogleClient.fromInfo([:]) == nil)
        let backup: [MenuAction] = [
            .connectGoogleDrive, .toggleFullBackup, .retryTurningOff, .leaveBackupCopy, .backUpNow,
            .removeOldMacsBackup, .restoreFromDrive, .signInToGoogleDrive, .toggleGoogleDrive,
            .openPrivacyPolicy,
        ]
        func offered(_ state: MenuState) -> [MenuAction] {
            SettingsSection.allCases.flatMap { buttons($0.entries(for: state)) }.map(\.action)
                .filter(backup.contains)
        }
        for isDatabaseOpen in [false, true] {
            var state = MenuState()
            state.isDatabaseOpen = isDatabaseOpen
            state.lastTick = .recording
            #expect(offered(state).isEmpty)
            #expect(state.menuWarning?.action != .settings(.storage))
            state.fullBackup = FullBackupStatus()
            #expect(offered(state) == [.connectGoogleDrive, .openPrivacyPolicy])
        }
    }

    @Test func theMenuLeadsToStorageWhenBackupsStop() {
        var state = MenuState()
        state.lastTick = .recording
        state.isDatabaseOpen = true
        state.fullBackup = status { $0.isStale = true }
        #expect(state.menuWarning?.title == "Backup Has Stopped…")
        #expect(state.menuWarning?.action == .settings(.storage))
    }
}

@Suite struct RestoreChoiceTests {
    @Test func recallStartsOnceTheWelcomeWindowCloses() {
        var choice = RestoreChoice(isWaiting: true)
        let first = choice.welcomeClosed()
        #expect(first)
        #expect(!choice.isWaiting)
        let second = choice.welcomeClosed()
        #expect(!second)
    }

    @Test func cancellingARestoreAfterClosingWelcomeStillStartsRecall() {
        var choice = RestoreChoice(isWaiting: true)
        choice.restoreOpened()
        let first = choice.welcomeClosed()
        #expect(!first)
        #expect(choice.isWaiting)
        let second = choice.restoreClosed()
        #expect(second)
        #expect(!choice.isWaiting)
    }

    @Test func cancellingARestoreWithWelcomeOpenKeepsWaiting() {
        var choice = RestoreChoice(isWaiting: true)
        choice.restoreOpened()
        let first = choice.restoreClosed()
        #expect(!first)
        #expect(choice.isWaiting)
        choice.restoreOpened()
        let second = choice.restoreClosed()
        #expect(!second)
        let third = choice.welcomeClosed()
        #expect(third)
    }

    @Test func aRestoredHistoryIsStartedByTheRestoreAlone() {
        var choice = RestoreChoice(isWaiting: true)
        choice.restoreOpened()
        #expect(choice.isRestoring)
        choice.historyIsBack()
        #expect(!choice.isRestoring)
        let first = choice.restoreClosed()
        #expect(!first)
        let second = choice.welcomeClosed()
        #expect(!second)
    }

    @Test func nothingStartsRecallWhileARestoreIsOfferedOrRunning() {
        var choice = RestoreChoice(isWaiting: true)
        #expect(choice.holdsStart)
        choice.restoreOpened()
        #expect(choice.holdsStart)
        choice.historyIsBack()
        #expect(!choice.holdsStart)

        var afterAFailedStart = RestoreChoice()
        #expect(!afterAFailedStart.holdsStart)
        afterAFailedStart.restoreOpened()
        #expect(afterAFailedStart.holdsStart)
        _ = afterAFailedStart.restoreClosed()
        #expect(!afterAFailedStart.holdsStart)
    }

    @Test func resumingWhileWelcomeWaitsStartsOnce() {
        var choice = RestoreChoice(isWaiting: true)
        let states = [false, true, true, false, false].map { choice.resumes(isPaused: $0) }
        #expect(states == [false, false, false, true, false])
        #expect(choice.holdsStart)
        let starts = choice.welcomeClosed()
        #expect(starts && !choice.holdsStart)
        let after = [true, false].map { choice.resumes(isPaused: $0) }
        #expect(after == [false, false])
    }

    @Test func aRestoreInBetweenHoldsAResumeBack() {
        var choice = RestoreChoice(isWaiting: true)
        _ = choice.resumes(isPaused: true)
        choice.restoreOpened()
        let during = choice.resumes(isPaused: false)
        #expect(!during)
        _ = choice.restoreClosed()
        let after = choice.resumes(isPaused: false)
        #expect(after)

        var restored = RestoreChoice(isWaiting: true)
        _ = restored.resumes(isPaused: true)
        restored.restoreOpened()
        restored.historyIsBack()
        let back = restored.resumes(isPaused: false)
        #expect(!back)

        var usual = RestoreChoice()
        let states = [true, false].map { usual.resumes(isPaused: $0) }
        #expect(states == [false, false])
    }

    @MainActor private func withWelcome(
        _ work: (URL, AppController, WelcomeResume, OnboardingWindow, NSWindow) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = AppController(control: RecordingControl(dataDirectory: folder))
        let resume = WelcomeResume()
        resume.choice = RestoreChoice(isWaiting: true)
        controller.onChange = { resume.stateChanged($0) }
        let welcome = OnboardingWindow(dataDirectory: folder)
        resume.start = { welcome.startAfterResuming() }
        welcome.isSetupUnfinished = { controller.state.isSetupUnfinished }
        try controller.perform(.pause)
        let window = welcome.makeWindow(model: welcome.makeModel(returning: false, moved: false))
        defer { window.close() }
        try await work(folder, controller, resume, welcome, window)
    }

    @MainActor @Test(arguments: ["no pause", "a pause here", "a pause from outside"])
    func aResumeStartsUnlessSomeonePausesAgain(between: String) async throws {
        try await withWelcome { folder, controller, resume, welcome, _ in
            var starts = 0
            welcome.onClosed = { if resume.choice.welcomeClosed() { starts += 1 } }
            try controller.perform(.resume)
            let queued = try #require(resume.queued)
            #expect(starts == 0)
            switch between {
            case "a pause here": try controller.perform(.pause)
            case "a pause from outside":
                _ = try RecordingControl(dataDirectory: folder).update { $0.paused = true }
            default: break
            }
            await queued.value
            let isPaused = between != "no pause"
            #expect(starts == (isPaused ? 0 : 1))
            #expect(try controller.control.read().paused == isPaused)
            #expect((OnboardingRecord.load(from: folder) == nil) == isPaused)
            guard isPaused else { return }
            controller.controlChanged(try controller.control.read())
            try controller.perform(.resume)
            await resume.queued?.value
            #expect(starts == 1)
            #expect(try !controller.control.read().paused)
        }
    }

    @MainActor @Test func aStartThatFailsAfterResumingShowsItsWindow() async throws {
        try await withWelcome { folder, controller, resume, welcome, window in
            var closed = 0
            welcome.onClosed = { closed += 1 }
            try FileManager.default.createDirectory(
                at: OnboardingRecord.url(in: folder).appendingPathComponent("blocked"),
                withIntermediateDirectories: true
            )
            #expect(!window.isVisible)
            try controller.perform(.resume)
            await resume.queued?.value
            #expect(window.isVisible && closed == 0)
            #expect(resume.choice.holdsStart)
        }
    }

    @MainActor @Test func aResumeFromTheMenuIsHeldBackWhileARestoreIsOpen() {
        let resume = WelcomeResume()
        resume.choice = RestoreChoice(isWaiting: true)
        #expect(!resume.holdsBack(.resume))
        resume.choice.restoreOpened()
        #expect(resume.holdsBack(.resume))
        #expect(!resume.holdsBack(.pause))
        resume.choice.historyIsBack()
        #expect(!resume.holdsBack(.resume))
    }

    @Test func aMacWithAHistoryNeverWaits() {
        var choice = RestoreChoice()
        #expect(!choice.isWaiting)
        let first = choice.welcomeClosed()
        #expect(!first)
        choice.restoreOpened()
        let second = choice.restoreClosed()
        #expect(!second)
    }

    @MainActor @Test func aRestoreClearsTheOldFailureBeforeItStarts() {
        let controller = AppController(
            control: RecordingControl(
                dataDirectory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("recall-restored-\(UUID().uuidString)")
            )
        )
        controller.update { $0.markDatabaseLost() }
        #expect(controller.state.historyUnavailable != nil)
        var starts = 0
        controller.openRestoredHistory {
            starts += 1
            #expect(controller.state.openFailure == nil)
            #expect(!controller.state.databaseLost)
            #expect(controller.state.historyUnavailable == nil)
        }
        #expect(starts == 1)
        controller.update { $0.openFailure = "no key" }
        #expect(controller.state.canRetryStartup)
    }
}
