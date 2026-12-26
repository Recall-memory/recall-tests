import AppKit
import RecallDrive
import RecallKit
import RecallStorage

extension AppDelegate {
    static let googleSignInTimeout: Duration = .seconds(300)
    nonisolated static let googleBackUpInterval: TimeInterval = 15 * 60
    static let googleBackUpSettle: TimeInterval = 5 * 60
    static let needsHistoryNote =
        "Recall needs your history open to delete the copies on Google Drive. Nothing changed. Try "
        + "again once it’s open."

    var keepsOldMediaOnGoogleDrive: Bool {
        GoogleDriveSwitch.isOn(in: dataDirectory)
    }

    var googleDriveWork: GoogleDriveWork {
        GoogleDriveWork(
            isRetentionRunning: isRetentionRunning,
            isBackUpRunning: isGoogleBackUpRunning,
            isTurningOff: isTurningOffGoogleDrive
        )
    }

    func setUpGoogleDrive() {
        if let client = GoogleClient.fromInfo(Bundle.main.infoDictionary) {
            googleDrive = (client, DriveSession(client: client, vault: .keychain()))
        }
        Task { await showGoogleDrive(note: nil) }
    }

    func showGoogleDrive(
        note: String?,
        details: String? = nil,
        asksToSignIn: Bool = false
    ) async {
        let isOn = keepsOldMediaOnGoogleDrive
        let session = googleDrive?.session
        let copies = DriveCopiesLeft.note(in: dataDirectory)
        if copies != controller.state.driveCopiesNote {
            controller.update { $0.driveCopiesNote = copies }
        }
        guard session != nil || isOn || note != nil else {
            return controller.update { $0.googleDrive = nil }
        }
        let signedIn = (try? await session?.isSignedIn()) == true
        let asked = controller.state.googleDrive?.asksToSignIn == true
        let status = GoogleDriveStatus.current(
            isOn: isOn,
            canReachDrive: session != nil,
            isSignedIn: signedIn,
            asksToSignIn: asksToSignIn || asked,
            note: note,
            details: details
        )
        controller.update { $0.googleDrive = status }
        await refreshFullBackup()
    }

    func followGoogleDriveSwitch() {
        let isOn = keepsOldMediaOnGoogleDrive
        guard isOn != (controller.state.googleDrive?.isOn == true) else { return }
        if !isOn { try? useSavedLimits() }
        controller.update { $0.googleDrive = GoogleDriveStatus(isOn: isOn) }
        Task { await showGoogleDrive(note: nil) }
    }

    func toggleGoogleDrive() {
        followGoogleDriveSwitch()
        guard keepsOldMediaOnGoogleDrive else { return }
        turnOffGoogleDrive(googleDrive?.session)
    }

    func signInToGoogleDriveAgain() {
        guard let drive = googleDrive else { return }
        signInToGoogleDrive(drive.client, drive.session)
    }

    func forgetOnGoogleDriveIfDue(now: Date = Date()) {
        guard keepsOldMediaOnGoogleDrive, let session = googleDrive?.session, let context,
            googleDriveWork.canStartRetentionOrBackUp, googleBackUp.isDue(now: now)
        else { return }
        googleBackUp.markRun(at: now)
        isGoogleBackUpRunning = true
        let database = context.database
        let media = MediaFolder(dataDirectory: context.dataDirectory)
        Task {
            defer { isGoogleBackUpRunning = false }
            let archiver = MediaArchiver(drive: await session.pinnedClient(), mediaFolder: media)
            guard (try? await session.isSignedIn()) == true else {
                return await showGoogleDrive(note: nil)
            }
            do {
                let report = try await Task.detached {
                    try await archiver.forgetPending(knownTo: database)
                }.value
                guard !report.forgotten.isEmpty || !report.errors.isEmpty else { return }
                let summary = report.summary
                logger.log(
                    "google drive: \(report.errors.count) errors; \(summary, privacy: .private)"
                )
            } catch {
                let reason = String(describing: error)
                logger.error("google drive: \(reason, privacy: .private)")
            }
        }
    }

    func runRetention(_ job: RetentionJob, now: Date) async throws -> RetentionReport {
        return try await Task.detached { try job.runUnlessHeld(now: now) }.value
    }

    func googleDriveRestorer(media: MediaFolder) -> MediaRestorer? {
        guard keepsOldMediaOnGoogleDrive, let session = googleDrive?.session else { return nil }
        return MediaRestorer(
            drive: session.driveClient(),
            mediaFolder: media
        )
    }

    private func signInToGoogleDrive(_ client: GoogleClient, _ session: DriveSession) {
        guard googleSignIn == nil else {
            if let page = googleSignInPage { _ = NSWorkspace.shared.open(page) }
            return
        }
        googleSignInNote =
            "Finish on Google’s page in your browser. If you closed it, choose the button again."
        googleSignIn = Task {
            await refreshFullBackup()
            var note: String?
            var details: String?
            do {
                try await signIn(client, session)
                logger.log("google drive: signed in")
                if !keepsOldMediaOnGoogleDrive { try await signOutIfUnused(session) }
            } catch is CancellationError {
                note = "Google sign-in was not finished in time. Try again."
            } catch {
                logger.error("google drive sign-in: \(String(describing: error), privacy: .public)")
                let problem = DriveProblem(signingIn: error)
                note = problem.note
                details = problem.details
            }
            googleSignIn = nil
            googleSignInNote = note
            await showGoogleDrive(note: note, details: details)
        }
    }

    static func turnOffText(canReachDrive: Bool, settingsAreMissing: Bool = false) -> String {
        let raising =
            settingsAreMissing
            ? "put the old config.json back in Recall’s data folder and raise the limits there first."
            : "raise the limits in config.json first."
        let deleting: String =
            canReachDrive
            ? "\(whatDeletingCopiesReaches) That can’t be undone. Recall signs out of Google "
                + "if nothing else needs it."
            : "This version of Recall can’t reach Google Drive to delete them."
        return "Once this is off, you can’t turn it on again, and your time and space limits "
            + "apply. At the next cleanup, Recall deletes recordings, text and old database copies past "
            + "them from this Mac, also recordings that never reached Google Drive. If Back Up "
            + "Everything is on, they go from that backup too. To keep them longer, choose Cancel "
            + "and \(raising)\n\n"
            + "Recall can’t play recordings that are only on Google Drive any more. Google Drive may "
            + "also have copies of recordings that are still on this Mac.\n\n"
            + "If you keep the copies, Recall can’t delete them later, even when you delete a "
            + "recording here. \(DriveCopiesLeft.howToDelete)\n\n"
            + deleting
    }

    static let whatDeletingCopiesReaches =
        "Turn Off, Delete Copies removes all video and audio Recall archived in this Google "
        + "account, also from another Mac, but leaves full backups."

    static let leftCopiesText =
        "Google Drive may still have copies of recordings you deleted, because Recall couldn’t "
        + "remove them. You can cancel and try again later. If you turn this off now, they stay "
        + "there. \(DriveCopiesLeft.howToDelete)"

    static let foundNoCopiesText =
        "In this Google account, Recall found no copies of recordings that this history knows, so "
        + "it deleted nothing this time. An earlier try may have removed some. Copies may be in "
        + "another account, come from an earlier history, or belong to another build of Recall. If "
        + "you turn this off now, they stay. "
        + DriveCopiesLeft.howToDelete

    private func turnOffGoogleDrive(_ session: DriveSession?) {
        guard !isTurningOffGoogleDrive else { return }
        guard googleDriveWork.canTurnOff else {
            showGoogleDriveBusy()
            return
        }
        isTurningOffGoogleDrive = true
        let alert = NSAlert()
        alert.messageText = "Stop keeping old video and audio on Google Drive?"
        alert.informativeText = Self.turnOffText(
            canReachDrive: session != nil,
            settingsAreMissing: SettingsFileMark.settingsAreLost(in: dataDirectory)
        )
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off, Keep Copies")
        if session != nil {
            alert.addButton(withTitle: "Turn Off, Delete Copies").hasDestructiveAction = true
        }
        let answer = alert.runModal()
        guard answer != .alertFirstButtonReturn else {
            isTurningOffGoogleDrive = false
            return
        }
        guard googleDriveWork.canTurnOff else {
            isTurningOffGoogleDrive = false
            showGoogleDriveBusy()
            return
        }
        let deleteCopies = answer == .alertThirdButtonReturn
        Task {
            defer { isTurningOffGoogleDrive = false }
            var problem: DriveProblem?
            var step = DriveProblem.TurnOffStep.starting
            do {
                try useSavedLimits()
                var deleted: Int?
                if deleteCopies, let session {
                    guard let database = context?.database else {
                        return await showGoogleDrive(note: Self.needsHistoryNote)
                    }
                    step = .deletingCopies
                    deleted = try await deleteEveryCopy(session, database)
                } else if let session {
                    await forgetDeletedCopies(session)
                }
                try useSavedLimits()
                if let deleted, deleted > 0 {
                    try DriveForgetList.turnOffAfterDeletingCopies(in: dataDirectory)
                } else {
                    let hasNoneLeft = try? DriveForgetList.loadPending(in: dataDirectory).isEmpty
                    let isOff =
                        try deleted == nil && hasNoneLeft == true
                        && DriveForgetList.turnOffIfEmpty(in: dataDirectory)
                    if !isOff {
                        let question =
                            deleted == 0 ? Self.foundNoCopiesText : Self.leftCopiesText
                        guard await RunLoopCall.answer({ self.leavesCopies(question) }) else {
                            return await showGoogleDrive(note: nil)
                        }
                        try useSavedLimits()
                        try DriveForgetList.turnOffLeavingCopies(in: dataDirectory)
                    }
                }
                step = .signingOut
                findEarlierRecordings()
                logger.log("google drive: turned off, deleted copies \(deleteCopies)")
                if let session {
                    try await signOutIfUnused(session)
                } else if !isFullBackupOn {
                    try TokenVault.keychain().remove()
                }
            } catch {
                let reason = String(describing: error)
                logger.error("google drive turn off: \(reason, privacy: .private)")
                problem = DriveProblem(
                    turningOff: error,
                    step: step,
                    isOn: keepsOldMediaOnGoogleDrive,
                    signsOutLater: GoogleSetupMark.isFor(
                        try? await session?.signInID(),
                        in: dataDirectory
                    )
                )
            }
            await showGoogleDrive(
                note: problem?.note,
                details: problem?.details,
                asksToSignIn: problem?.asksToSignIn == true
            )
        }
    }

    private func useSavedLimits() throws {
        guard var saved = context else {
            _ = try ConfigFile.load(dataDirectory: dataDirectory)
            return
        }
        try ConfigFile.useSavedLimits(in: &saved)
        context = saved
    }

    private func deleteEveryCopy(_ session: DriveSession, _ database: RecallDatabase) async throws
        -> Int
    {
        let archiver = MediaArchiver(
            drive: await session.pinnedClient(),
            mediaFolder: MediaFolder(dataDirectory: dataDirectory)
        )
        return try await archiver.deleteEveryCopy(ifAnyBelongsTo: database)
    }

    private func forgetDeletedCopies(_ session: DriveSession) async {
        guard let database = context?.database else { return }
        let archiver = MediaArchiver(
            drive: await session.pinnedClient(),
            mediaFolder: MediaFolder(dataDirectory: dataDirectory)
        )
        do {
            let report = try await archiver.forgetPending(knownTo: database)
            guard !report.errors.isEmpty else { return }
            let text = report.errors.joined(separator: "; ")
            logger.error("google drive turn off: \(text, privacy: .private)")
        } catch {
            let reason = String(describing: error)
            logger.error("google drive turn off: \(reason, privacy: .private)")
        }
    }

    private func leavesCopies(_ question: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Turn off Google Drive anyway?"
        alert.informativeText = question
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off Anyway").markDestructive()
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func showGoogleDriveBusy() {
        let note = "Recall is busy with your recordings. Try again soon."
        Task { await showGoogleDrive(note: note) }
    }
}
