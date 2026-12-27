import AppKit
import os
import RecallCore
import RecallDrive
import RecallKit
import RecallStorage

extension AppDelegate {
    nonisolated static let fullBackupRetry: TimeInterval = 15 * 60
    nonisolated static let runningBackupInterval: TimeInterval = 60 * 60
    nonisolated static let deletionRetry: TimeInterval = 60
    nonisolated static let recordingsInterval: TimeInterval = 15 * 60
    nonisolated static let recordingsPerRun = 100
    var fullBackupState: FullBackupState? {
        try? FullBackupState.load(in: dataDirectory)
    }

    var isFullBackupOn: Bool {
        FileManager.default.fileExists(
            atPath: dataDirectory.appendingPathComponent(FullBackupState.fileName).path
        )
    }

    func refreshFullBackup(now: Date = Date()) async {
        guard let session = googleDrive?.session else { return }
        backupRefresh += 1
        let round = backupRefresh
        let directory = dataDirectory
        var status = FullBackupStatus()
        do {
            let state = try FullBackupState.noticingDatesAhead(in: directory, now: now)
            let signedIn = (try? await session.isSignedIn()) == true
            var facts = FullBackupFacts()
            if let database = context?.database {
                facts = await Task.detached { FullBackupFacts(database, state, in: directory) }
                    .value
                facts.hasOldMacsBackup = await hasOldMacsBackup(session) == true
                facts.earlierRecordings = controller.state.earlierRecordings?.count ?? 0
            }
            status = FullBackupStatus(
                state,
                facts,
                isRunning: isBackingUp,
                needsSignIn: !signedIn,
                recordings: recordingsOnDrive,
                recordingsMoved: recordingsMoved,
                recordingsRoundAt: recordingsRoundAt,
                now: now
            )
            if signedIn, !status.isOn, facts.hasOldMacsBackup {
                status.isInOtherAccount = await isInOtherAccount(session)
            }
        } catch {
            status.isUnreadable = true
        }
        if context == nil {
            status.restoreOffer = await Task.detached {
                FullRestore.offer(dataDirectory: directory)
            }.value
        }
        status.isSendingRecordings = isCopyingRecordings
        status.couldNotCheckRecordings = couldNotCheckRecordings
        status.isRemovingOlderBackup = isRemovingOlderBackup
        status.isRemovingBackup = backupRemovals > 0
        status.signInNote = googleSignInNote
        guard round == backupRefresh, controller.state.fullBackup != status else { return }
        controller.update { $0.fullBackup = status }
    }

    private func isInOtherAccount(_ session: DriveSession) async -> Bool {
        if googleAccount == nil, googleAccountTries.isDue(now: Date()) {
            googleAccountTries.markRun(at: Date())
            let round = recordingsRound
            Task {
                guard let account = try? await account(of: session), round == recordingsRound
                else { return }
                googleAccount = account
                await refreshFullBackup()
            }
        }
        guard let googleAccount, let needed = FullBackup.neededAccount(in: dataDirectory) else {
            return false
        }
        return googleAccount.id != needed
    }

    private func account(of session: DriveSession) async throws -> DriveAccount {
        try await session.pinnedClient().account()
    }

    func runFullBackupIfDue(now: Date = Date()) {
        guard isFullBackupOn, !isFullBackupRunning, !isSendingDeletions, !isCopyingRecordings,
            unfinishedDeletes == 0, fullBackupTries.isDue(now: now),
            let context, let session = googleDrive?.session
        else { return }
        fullBackupTries.markRun(at: now)
        isFullBackupRunning = true
        let database = context.database
        let directory = context.dataDirectory
        Task {
            var hasRun = false
            var isRemoving = false
            do {
                let due = try await Task.detached(priority: .utility) {
                    () -> (backup: FullBackup, isTurningOff: Bool)? in
                    guard let state = try FullBackupState.load(in: directory) else { return nil }
                    if !state.leavesCopy {
                        guard FullBackup.deletes(in: database, state) != .damaged,
                            try await session.isSignedIn()
                        else { return nil }
                    }
                    let backup = try FullBackup.live(
                        database: database,
                        dataDirectory: directory,
                        session: session
                    )
                    guard try state.isTurningOff || backup.isDue() else { return nil }
                    return (backup, state.isTurningOff)
                }.value
                if let due {
                    isBackingUp = !due.isTurningOff
                    isRemoving = due.isTurningOff
                    if isRemoving { backupRemovals += 1 }
                    await refreshFullBackup()
                    guard isRemoving || unfinishedDeletes == 0 else { throw WaitsForADelete() }
                    try await Task.detached(priority: .utility) {
                        if due.isTurningOff {
                            _ = try await due.backup.turnOff()
                        } else {
                            try await due.backup.run()
                        }
                    }.value
                    hasRun = !due.isTurningOff
                }
            } catch is WaitsForADelete {
                fullBackupTries = Self.fullBackupSchedule
            } catch {
                logger.error("full backup: \(FullBackup.plainText(error), privacy: .public)")
            }
            isBackingUp = false
            if isRemoving { backupRemovals -= 1 }
            isFullBackupRunning = false
            if hasRun {
                recordingsTries = Self.recordingsSchedule
                copyRecordingsIfDue()
            }
            try? await signOutIfUnused(session)
            await refreshFullBackup()
        }
    }

    func checkRunningBackupIfDue(now: Date = Date()) {
        guard isBackingUp, runningBackupChecks.isDue(now: now) else { return }
        runningBackupChecks.markRun(at: now)
        Task { await refreshFullBackup(now: now) }
    }

    func sendDeletionsIfDue(now: Date = Date()) {
        guard isFullBackupOn, !isFullBackupRunning, !isSendingDeletions,
            deletionTries.isDue(now: now), let context, let session = googleDrive?.session
        else { return }
        deletionTries.markRun(at: now)
        isSendingDeletions = true
        let database = context.database
        let directory = context.dataDirectory
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    let state = try FullBackupState.load(in: directory)
                    guard FullBackup.deletes(in: database, state) == .notSent,
                        try await session.isSignedIn()
                    else { return }
                    try await FullBackup.live(
                        database: database,
                        dataDirectory: directory,
                        session: session
                    ).sendDeletions()
                }.value
            } catch {
                logger.error("full backup: \(FullBackup.plainText(error), privacy: .public)")
            }
            isSendingDeletions = false
            await refreshFullBackup()
        }
    }

    func copyRecordingsIfDue(now: Date = Date()) {
        guard isFullBackupOn, !isFullBackupRunning, !isCopyingRecordings, !isGoogleBackUpRunning,
            unfinishedDeletes == 0,
            recordingsTries.isDue(now: now), !leavesAGapForAnUpdate(now: now),
            fullBackupState?.isTurningOff == false,
            let context, let session = googleDrive?.session
        else { return }
        recordingsTries.markRun(at: now)
        isCopyingRecordings = true
        let database = context.database
        let directory = context.dataDirectory
        let cutoff = now.addingTimeInterval(-Self.googleBackUpSettle)
        let round = recordingsRound
        Task {
            await refreshFullBackup()
            var report: RecordingsReport?
            var isIncomplete = false
            var isInterrupted = false
            do {
                let backup = try await Task.detached(priority: .utility) { () -> FullBackup? in
                    let state = try FullBackupState.load(in: directory)
                    guard FullBackup.deletes(in: database, state) != .damaged,
                        try await session.isSignedIn()
                    else { return nil }
                    return try FullBackup.live(
                        database: database,
                        dataDirectory: directory,
                        session: session
                    )
                }.value
                if let backup {
                    guard unfinishedDeletes == 0 else { throw WaitsForADelete() }
                    report = try await Task.detached(priority: .utility) {
                        try await backup.copyRecordings(
                            finishedBefore: cutoff,
                            limit: Self.recordingsPerRun,
                            counted: { count in
                                Task { @MainActor in self.show(count, in: round) }
                            }
                        )
                    }.value
                    isIncomplete = try await Task.detached(priority: .utility) {
                        try await backup.startOverIfIncomplete()
                    }.value
                }
            } catch HistoryBackupError.anotherIsRunning, HistoryBackupError.deletedMeanwhile {
                isInterrupted = report == nil
            } catch is WaitsForADelete {
                isInterrupted = true
                recordingsTries = Self.recordingsSchedule
            } catch {
                logger.error("recordings: \(FullBackup.plainText(error), privacy: .public)")
            }
            isCopyingRecordings = false
            recordingsRoundEndedAt = Date()
            if round == recordingsRound, !isInterrupted {
                show(report, startedAt: now)
                if isIncomplete {
                    logger.log("full backup: the last one is no longer complete on Google Drive")
                    backUpSoon()
                }
            }
            await refreshFullBackup()
        }
    }

    private func leavesAGapForAnUpdate(now: Date) -> Bool {
        UpdateWait.needsAGap(
            appUpdate: appUpdater.pendingVersion != nil,
            waitingFor: appUpdater.waitingFor,
            localUpdate: controller.state.updates != nil
                || controller.state.localUpdate?.isReady == true,
            sinceLastRound: recordingsRoundEndedAt.map { now.timeIntervalSince($0) }
        )
    }

    private func show(_ count: RecordingsCount, in round: Int) {
        guard isCopyingRecordings, round == recordingsRound else { return }
        recordingsOnDrive = count
        couldNotCheckRecordings = false
        Task { await refreshFullBackup() }
    }

    private func show(_ report: RecordingsReport?, startedAt: Date) {
        recordingsOnDrive = report?.count
        recordingsMoved = (report?.uploaded ?? 0) > 0
        couldNotCheckRecordings = report == nil
        guard let report else { return }
        recordingsRoundAt = startedAt
        if report.uploaded > 0, report.count.waiting > 0 {
            recordingsTries = Self.recordingsSchedule
        }
        let ended: Set<BackupStop> = [.noConnection, .otherAccount, .signedOut]
        if report.stop.map(ended.contains) != true { tryBackup(after: ended) }
    }

    func forgetRecordingsCount() {
        recordingsRound += 1
        recordingsOnDrive = nil
        recordingsRoundAt = nil
        couldNotCheckRecordings = false
        recordingsTries = Self.recordingsSchedule
        googleAccount = nil
        googleAccountTries = Self.recordingsSchedule
    }

    private func tryBackup(after stops: Set<BackupStop>) {
        guard (try? FullBackup.trySoon(after: stops, in: dataDirectory)) == true else { return }
        backUpSoon()
    }

    private func tryBackupAfterSignIn() async {
        tryBackup(after: [.signedOut, .otherAccount, .noConnection])
        guard isFullBackupOn, let database = context?.database, let session = googleDrive?.session
        else { return }
        let directory = dataDirectory
        do {
            try await Task.detached {
                try FullBackup.live(
                    database: database,
                    dataDirectory: directory,
                    session: session
                ).tryAgainSoon()
            }.value
            backUpSoon()
        } catch {
            logger.error("full backup: \(FullBackup.plainText(error), privacy: .public)")
        }
    }

    nonisolated static var recordingsSchedule: RetentionSchedule {
        RetentionSchedule(interval: recordingsInterval)
    }

    nonisolated static var runningBackupSchedule: RetentionSchedule {
        RetentionSchedule(interval: runningBackupInterval)
    }

    nonisolated static var deletionSchedule: RetentionSchedule {
        RetentionSchedule(interval: deletionRetry)
    }

    nonisolated static var fullBackupSchedule: RetentionSchedule {
        RetentionSchedule(interval: fullBackupRetry)
    }

    func backUpNow() {
        guard isFullBackupOn, !isFullBackupRunning else { return }
        do {
            try FullBackup.askForBackup(in: dataDirectory)
        } catch {
            tell("Recall couldn’t start a backup", FullBackup.plainText(error))
            return
        }
        recordingsTries = Self.recordingsSchedule
        backUpSoon()
        Task { await refreshFullBackup() }
    }

    func sendDeletionsSoon() {
        guard isFullBackupOn else { return }
        deletionTries = Self.deletionSchedule
        recordingsTries = Self.recordingsSchedule
        backUpSoon()
        Task { await refreshFullBackup() }
    }

    func backUpSoon() {
        fullBackupTries = Self.fullBackupSchedule
        runFullBackupIfDue()
    }

    func toggleFullBackup() {
        if controller.state.fullBackup?.isUnreadable == true {
            askToForgetUnreadableBackup()
        } else if controller.state.fullBackup?.hasDamagedRecords == true {
            askToTurnOffDamagedBackup()
        } else if isFullBackupOn {
            askToTurnOffFullBackup()
        } else {
            connectGoogleDrive()
        }
    }

    func connectGoogleDrive() {
        guard !isFullBackupOn else { return }
        guard let drive = googleDrive, let context else { return }
        guard !isTurningOffGoogleDrive else {
            tell(
                "Recall is still turning off Google Drive",
                "Try again when it’s done with your recordings."
            )
            return
        }
        guard !fullBackupWindow.isOpen else { return fullBackupWindow.bringForward() }
        let session = drive.session
        signsInAgain = false
        let model = FullBackupSetup(
            hasOlderBackup: FullBackup.hasEarlierCode(for: context.database, in: dataDirectory),
            isRestored: (try? context.database.restoredBackup()) != nil,
            signIn: { [weak self] in try await self?.connect(drive.client, session) },
            turnOn: { [weak self] code in
                try await self?.turnOnFullBackup(code, context.database, session)
            },
            copyCode: { [secretClipboard] in secretClipboard.copy($0) },
            accountName: { [weak self] in self?.googleAccount?.name }
        )
        secretClipboard.onClear = { [weak model] in model?.clipboardCleared() }
        fullBackupWindow.show(
            title: "Back Up Everything",
            mayClose: { model.step != .starting },
            onClose: { [weak self] in
                guard let self else { return }
                Task {
                    await self.endGoogleSignIn()
                    await self.signOutOfUnfinishedSetup(session)
                    await self.showGoogleDrive(note: nil)
                }
            }
        ) { close in FullBackupSetupView(model: model, onClose: close) }
        Task { await model.connect() }
    }

    private func turnOnFullBackup(
        _ code: RecoveryCode,
        _ database: RecallDatabase,
        _ session: DriveSession
    ) async throws {
        let directory = dataDirectory
        let turnOn = { @Sendable (leavingOldBackup: Bool) in
            let backup = try FullBackup.live(
                database: database,
                dataDirectory: directory,
                session: session
            )
            try await backup.turnOn(code: code, leavingOldBackup: leavingOldBackup)
            try backup.tryAgainSoon()
        }
        let earlier = fullBackupState?.id
        do {
            try await Task.detached { try await turnOn(false) }.value
        } catch let error as FullBackupError where error == .restoredFromElsewhere {
            switch await RunLoopCall.answer({ self.askAboutAnotherAccount() }) {
            case .cancel: throw error
            case .signInToAnother:
                signsInAgain = true
                throw WantsAnotherAccount()
            case .useThis: try await Task.detached { try await turnOn(true) }.value
            }
        } catch {
            guard let now = fullBackupState, now.id != earlier, !now.isTurningOff else {
                throw error
            }
        }
        forgetRecordingsCount()
        logger.log("full backup: turned on")
        await showGoogleDrive(note: nil)
        await refreshFullBackup()
        backUpSoon()
    }

    private enum AccountChoice { case cancel, signInToAnother, useThis }

    private func askAboutAnotherAccount() -> AccountChoice {
        let alert = NSAlert()
        alert.messageText = "This history came from a backup in another place"
        alert.informativeText =
            "That backup isn’t in the Google account you’re signed in to. If you use this account, "
            + "Recall can’t remove the other backup or anything you’ve deleted since from it. "
            + "Someone with that backup and its recovery code could restore them. Recordings that "
            + "are only in the other account can’t be played on this Mac any more."
        alert.addButton(withTitle: "Sign In to Another Account…")
        alert.addButton(withTitle: "Use This Account").markDestructive()
        alert.addButton(withTitle: "Cancel")
        return switch show(alert) {
        case .alertFirstButtonReturn: .signInToAnother
        case .alertSecondButtonReturn: .useThis
        default: .cancel
        }
    }

    private func connect(_ client: GoogleClient, _ session: DriveSession) async throws {
        let opened = fullBackupWindow.timesOpened
        let account = try await GoogleConnection.open(
            again: signsInAgain,
            isSignedIn: { try await session.isSignedIn() },
            signIn: { try await signInForWindow(client, session) },
            account: { try await self.account(of: session) },
            isStillWanted: { fullBackupWindow.isOpen && fullBackupWindow.timesOpened == opened }
        )
        signsInAgain = false
        googleAccount = account
        if fullBackupWindow.isOpen { fullBackupWindow.bringForward() }
    }

    private func signInForWindow(_ client: GoogleClient, _ session: DriveSession) async throws {
        await endGoogleSignIn()
        guard fullBackupWindow.isOpen, googleSignIn == nil else { throw CancellationError() }
        let work = Task { try await signIn(client, session) }
        googleSignIn = Task {
            await withTaskCancellationHandler {
                _ = await work.result
            } onCancel: {
                work.cancel()
            }
        }
        defer { googleSignIn = nil }
        try await work.value
    }

    func signIn(_ client: GoogleClient, _ session: DriveSession) async throws {
        let receiver = try await SignInReceiver()
        defer { receiver.stop() }
        let timer = Task {
            try await Task.sleep(for: Self.googleSignInTimeout)
            receiver.stop()
        }
        defer { timer.cancel() }
        let signIn = GoogleSignIn(client: client, redirect: receiver.redirect)
        let page = try signIn.authorizationURL()
        googleSignInPage = page
        defer { googleSignInPage = nil }
        _ = NSWorkspace.shared.open(page)
        let callback = try await withTaskCancellationHandler {
            try await receiver.callback()
        } onCancel: {
            receiver.stop()
        }
        try Task.checkCancellation()
        let isUsed = isFullBackupOn || keepsOldMediaOnGoogleDrive
        try await session.finishSignIn(signIn, callback: callback) { [dataDirectory] id in
            if !isUsed { try GoogleSetupMark.set(id, in: dataDirectory) }
        }
        googleSignInNote = nil
        controller.update { $0.googleDrive?.asksToSignIn = false }
        forgetRecordingsCount()
        await tryBackupAfterSignIn()
    }

    private func endGoogleSignIn() async {
        guard let open = googleSignIn else { return }
        open.cancel()
        await open.value
    }

    func signOutAfterAnUnfinishedSetup() {
        guard let session = googleDrive?.session else { return }
        Task {
            await signOutOfUnfinishedSetup(session)
            await refreshFullBackup()
        }
    }

    private func signOutOfUnfinishedSetup(_ session: DriveSession) async {
        guard let id = try? await session.signInID(),
            GoogleSetupMark.isFor(id, in: dataDirectory)
        else { return }
        try? await signOutIfUnused(session)
    }

    func signOutIfUnused(_ session: DriveSession) async throws {
        func maySignOut(_ hasOlderBackup: Bool?) -> Bool {
            GoogleConnection.maySignOut(
                isBackupOn: isFullBackupOn,
                keepsArchive: keepsOldMediaOnGoogleDrive,
                isWindowOpen: fullBackupWindow.isOpen,
                hasOlderBackup: hasOlderBackup
            )
        }
        guard maySignOut(false) else { return }
        if let id = try await session.signInID() {
            try? GoogleSetupMark.set(id, in: dataDirectory)
        }
        let hasOlderBackup = await hasOldMacsBackup(session)
        guard maySignOut(hasOlderBackup) else { return }
        try await session.signOut()
        GoogleSetupMark.clear(in: dataDirectory)
        forgetRecordingsCount()
    }

    private func hasOldMacsBackup(_ session: DriveSession) async -> Bool? {
        guard let database = context?.database else { return nil }
        let directory = dataDirectory
        return await Task.detached {
            try? FullBackup.live(
                database: database,
                dataDirectory: directory,
                session: session
            ).hasOldMacsBackup()
        }.value
    }

    func askToRemoveOldMacsBackup() {
        guard controller.state.fullBackup?.offersOldMacsRemoval == true else {
            tell("Keep the older backup for now", OldMacsBackup.needed.text ?? "")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remove the older backup?"
        alert.informativeText =
            "Recall removes the backup this history came from: its text, database, video and audio "
            + "on Google Drive. This Mac’s own backup stays, and Recall first copies any recording "
            + "that’s missing from it. If another Mac made the older backup, keep Recall quit there. "
            + "If it runs with its backup on, it sends everything again. Another Mac restored from "
            + "the same backup can lose recordings it hasn’t copied yet. You can’t undo this."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Backup").markDestructive()
        guard show(alert) == .alertSecondButtonReturn else { return }
        removeOldMacsBackup()
    }

    private func askToRemoveEvenMore(_ extras: OlderBackupExtras) {
        guard
            agrees(
                to: "Remove Backup",
                "The older backup may hold more than this Mac",
                "\(FullBackupError.oldMacHoldsMore(extras)) You can’t undo this."
            )
        else { return }
        removeOldMacsBackup(agreedTo: extras)
    }

    private func removeOldMacsBackup(agreedTo agreed: OlderBackupExtras = OlderBackupExtras()) {
        guard let context, let session = googleDrive?.session else { return }
        guard !isFullBackupRunning, !isCopyingRecordings, !isSendingDeletions,
            unfinishedDeletes == 0
        else {
            tell("Recall is busy with your backup", "Try again in a few minutes.")
            return
        }
        isFullBackupRunning = true
        isRemovingOlderBackup = true
        let database = context.database
        let directory = context.dataDirectory
        Task {
            await refreshFullBackup()
            var problem: String?
            var question: OlderBackupExtras?
            do {
                guard unfinishedDeletes == 0 else { throw WaitsForADelete() }
                try await Task.detached {
                    try await FullBackup.live(
                        database: database,
                        dataDirectory: directory,
                        session: session
                    ).removeOldMacsBackup(agreedTo: agreed)
                }.value
                logger.log("full backup: removed the older backup")
            } catch FullBackupError.oldMacHoldsMore(let extras) {
                question = extras
            } catch let error as WaitsForADelete {
                problem = error.description
            } catch {
                problem = FullBackup.plainText(error)
            }
            isFullBackupRunning = false
            isRemovingOlderBackup = false
            try? await signOutIfUnused(session)
            await refreshFullBackup()
            await RunLoopCall.answer {
                if let question { self.askToRemoveEvenMore(question) }
                if let problem {
                    self.tell(
                        "Recall couldn’t remove the older backup",
                        "All or part of it is still on Google Drive. Try again.\n\n\(problem)"
                    )
                }
            }
        }
    }

    func fetchFromGoogleDrive(_ file: String, media: MediaFolder) async throws {
        var failure: any Error = CocoaError(.fileReadNoSuchFile)
        if let archive = googleDriveRestorer(media: media) {
            do {
                _ = try await archive.restore(file)
                return
            } catch {
                failure = error
            }
        }
        guard let player = try await fullBackupPlayer() else { throw failure }
        _ = try await player.restore(file)
    }

    private func fullBackupPlayer() async throws -> MediaRestorer? {
        guard let database = context?.database, let session = googleDrive?.session else {
            return nil
        }
        let directory = dataDirectory
        return try await Task.detached {
            try FullBackup.live(
                database: database,
                dataDirectory: directory,
                session: session
            ).player()
        }.value
    }

    private func askToTurnOffFullBackup() {
        guard
            agrees(
                to: "Turn Off and Remove Backup",
                "Turn off Back Up Everything?",
                "Recall stops backing up and removes this Mac’s backup from Google Drive, with its "
                    + "video and audio. Everything stored on this Mac stays. If you lose this Mac "
                    + "after that, your history can’t be restored. Backups of other Macs stay.\n\n"
                    + "If you restored this history onto another Mac, and that Mac hasn’t finished "
                    + "copying its recordings yet, turning this off removes the only copies it can "
                    + "play. Settings → Storage on that Mac says when it’s done."
            )
        else { return }
        turnOffFullBackup()
    }

    private func askToTurnOffDamagedBackup() {
        guard
            agrees(
                to: "Turn Off, Leave the Copy There",
                "Turn off Back Up Everything?",
                FullBackupStatus.turnOffWithDamagedRecords
            )
        else { return }
        turnOffFullBackup(.withoutRemoving)
    }

    private func askToTurnOffAnyway(_ reason: String) {
        guard agrees(to: "Turn Off Anyway", "Some recordings are only on Google Drive", reason)
        else { return }
        turnOffFullBackup(.evenIfOnlyOnDrive)
    }

    enum TurnOff {
        case removing, evenIfOnlyOnDrive, evenIfNotFound, withoutRemoving, unreadable
    }

    func turnOffFullBackup(_ way: TurnOff = .removing) {
        guard let context, let session = googleDrive?.session else { return }
        let database = context.database
        let directory = context.dataDirectory
        let older = OSAllocatedUnfairLock(initialState: 0)
        let recordings = OSAllocatedUnfairLock(initialState: 0)
        backupRemovals += 1
        Task {
            await endGoogleSignIn()
            await refreshFullBackup()
            do {
                let left = try await Task.detached { () -> Int in
                    let backup = try FullBackup.live(
                        database: database,
                        dataDirectory: directory,
                        session: session
                    )
                    switch way {
                    case .removing, .evenIfOnlyOnDrive, .evenIfNotFound:
                        return try await backup.turnOff(
                            evenIfNotFound: way == .evenIfNotFound,
                            evenIfOnlyOnDrive: way == .evenIfOnlyOnDrive,
                            foundOlder: { count in older.withLock { $0 = count } },
                            foundRecordings: { count in recordings.withLock { $0 = count } }
                        )
                    case .withoutRemoving:
                        try await backup.turnOffWithoutRemoving()
                        return 0
                    case .unreadable:
                        try await backup.turnOffUnreadable()
                        return 0
                    }
                }.value
                backupRemovals -= 1
                forgetRecordingsCount()
                logger.log("full backup: turned off")
                try? await signOutIfUnused(session)
                await refreshFullBackup()
                if let text = FullBackupStatus.leftAfterTurningOff(
                    left,
                    older: older.withLock { $0 },
                    recordings: recordings.withLock { $0 }
                ) {
                    await RunLoopCall.answer { self.tell("The backup is off", text) }
                }
            } catch {
                backupRemovals -= 1
                await refreshFullBackup()
                let state = fullBackupState
                let answer = TurnOffAnswer(
                    error,
                    isTurningOff: state?.isTurningOff == true,
                    leaving: state
                )
                await RunLoopCall.answer { self.showTurnOff(answer) }
            }
        }
    }

    private func showTurnOff(_ answer: TurnOffAnswer) {
        switch answer {
        case .isOff: break
        case .tryLater: fullBackupTries = Self.fullBackupSchedule
        case .backupNotFound: askAboutMissingBackup()
        case .question(let reason): askToTurnOffAnyway(reason)
        case .unreachable(let reason): askAboutUnreachableDrive(reason)
        case .cannotRemove(let reason): askToLeaveTheCopy(reason)
        case .failed(let title, let text): tell(title, text)
        }
    }

    private func askToForgetUnreadableBackup() {
        let alert = NSAlert()
        alert.messageText = "Turn off the backup without removing it?"
        alert.informativeText =
            "Recall can’t read its backup settings, so it can’t find the last backup to remove it. "
            + "The encrypted copy stays on Google Drive, and recordings that are only there can’t be "
            + "played any more. Someone with that Google account and your "
            + "recovery code could still restore it. After this you can turn the backup on again "
            + "with a new code. The earlier code keeps working as long as that copy is on Google Drive."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off").markDestructive()
        guard show(alert) == .alertSecondButtonReturn else { return }
        turnOffFullBackup(.unreadable)
    }

    private func askAboutMissingBackup() {
        let alert = NSAlert()
        alert.messageText = "Recall can’t find the backup"
        alert.informativeText =
            "It may already be gone from Google Drive. If a copy still exists somewhere, Recall "
            + "can’t remove it after this, and someone with your recovery code could restore it, "
            + "including history you deleted since."
        alert.addButton(withTitle: "Keep Trying")
        alert.addButton(withTitle: "Turn Off Anyway").markDestructive()
        guard show(alert) == .alertSecondButtonReturn else { return }
        turnOffFullBackup(.evenIfNotFound)
    }

    func askToLeaveTheCopy() {
        let error = HistoryBackupError.tablesDamaged
        guard case .cannotRemove(let reason) = TurnOffAnswer(error, isTurningOff: true) else {
            return
        }
        askToLeaveTheCopy(reason)
    }

    private func askToLeaveTheCopy(_ reason: String) {
        guard agrees(to: "Leave the Copy There", "Recall can’t remove the backup", reason) else {
            return
        }
        turnOffFullBackup(.withoutRemoving)
    }

    private func askAboutUnreachableDrive(_ reason: String) {
        let isTurningOff = fullBackupState?.isTurningOff == true
        let alert = NSAlert()
        alert.messageText =
            isTurningOff
            ? "Backups have stopped, but the last one is still on Google Drive"
            : "The backup is still on"
        alert.informativeText =
            "\(reason)\n\n"
            + (isTurningOff
                ? "Sign in again so Recall can remove it."
                : "Sign in again, then turn it off once more.")
            + " If you can’t, you can turn it off and leave the encrypted copy there. Someone with "
            + "that Google account and your recovery code could still restore it. Recordings that "
            + "are only there can’t be played on this Mac any more."
        alert.addButton(withTitle: "Sign In Again…")
        alert.addButton(withTitle: "Leave the Copy There").markDestructive()
        alert.addButton(withTitle: "Not Now")
        switch show(alert) {
        case .alertFirstButtonReturn: signInToGoogleDriveAgain()
        case .alertSecondButtonReturn: turnOffFullBackup(.withoutRemoving)
        default: break
        }
    }

    private func agrees(to button: String, _ title: String, _ text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: button).markDestructive()
        return show(alert) == .alertSecondButtonReturn
    }

    func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        show(alert)
    }

    @discardableResult
    private func show(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        return alert.runModal()
    }
}

extension AppDelegate {
    func holdForRestoreChoice() -> Bool {
        guard googleDrive != nil, OnboardingRecord.load(from: dataDirectory) == nil else {
            return false
        }
        return FullRestore.isFreshMac(dataDirectory: dataDirectory)
    }

    func showRestore() {
        guard let drive = googleDrive, context == nil else { return }
        guard !fullBackupWindow.isOpen else { return fullBackupWindow.bringForward() }
        guard !isStarting else {
            tell("Recall is still opening", "Try again in a moment.")
            return
        }
        let session = drive.session
        let directory = dataDirectory
        restoreChoice.restoreOpened()
        signsInAgain = false
        let model = FullRestoreModel(
            signIn: { [weak self] in try await self?.connect(drive.client, session) },
            restore: { code, choice in
                try await Task.detached {
                    try await FullRestore.live(dataDirectory: directory, session: session)
                        .run(code: code, choosing: choice)
                }.value
            },
            countNotPlaying: {
                await Task.detached {
                    await FullRestore.live(dataDirectory: directory, session: session)
                        .countNotPlaying()
                }.value
            },
            keepBackingUp: { [weak self] code in
                try await self?.openRestoredHistory()
                guard let self, let database = context?.database else {
                    throw RestoredHistoryNotOpen()
                }
                try await turnOnFullBackup(code, database, session)
            },
            settings: { RestoreSettings(in: directory) },
            accountName: { [weak self] in self?.googleAccount?.name },
            countWithoutWords: {
                await Task.detached {
                    FullRestore.live(dataDirectory: directory, session: session)
                        .countWithoutWords()
                }.value
            }
        )
        fullBackupWindow.show(
            title: "Restore",
            mayClose: { !model.isBusy || model.step == .connecting },
            onClose: { [weak self] in
                guard let self else { return }
                if model.hasRestored {
                    restoreChoice.historyIsBack()
                    _ = restoreChoice.restoreClosed()
                    startRestoredHistory()
                } else if restoreChoice.restoreClosed() {
                    start()
                }
                Task {
                    await self.endGoogleSignIn()
                    await self.signOutOfUnfinishedSetup(session)
                    await self.showGoogleDrive(note: nil)
                }
            }
        ) { close in FullRestoreView(model: model, onClose: close) }
        Task { await model.connect() }
    }

    private func startRestoredHistory() {
        OnboardingWindow.shared(for: dataDirectory).historyIsBack()
        guard context == nil, !isStarting else { return }
        cleanupDates = CleanupDates(dataDirectory: dataDirectory)
        cleanupDates.launched()
        if OnboardingRecord.load(from: dataDirectory) == nil {
            _ = try? RecordingControl(dataDirectory: dataDirectory).update {
                $0.paused = true
                $0.pausedUntil = nil
            }
        }
        controller.openRestoredHistory { start() }
    }

    private func openRestoredHistory() async throws {
        restoreChoice.historyIsBack()
        startRestoredHistory()
        for _ in 0..<600 {
            if context != nil { return }
            if controller.state.openFailure != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw RestoredHistoryNotOpen()
    }
}

struct WantsAnotherAccount: Error {}

private struct WaitsForADelete: Error, CustomStringConvertible {
    var description: String {
        "Something is being deleted on this Mac. Try again when that’s done."
    }
}

struct RestoredHistoryNotOpen: Error, CustomStringConvertible {
    var description: String {
        "Recall couldn’t open the restored history yet. Quit and reopen Recall, then turn on the "
            + "backup in Settings → Storage."
    }
}
