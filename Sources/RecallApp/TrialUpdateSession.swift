import AppKit
import CryptoKit
import Darwin
import Foundation
import RecallCore
import RecallKit

struct TrialUpdateSession: Sendable {
    let bridge: UpdateActivation

    static func open(in directory: URL) -> TrialUpdateSession? {
        guard VerificationLaunch.marked, VerificationLaunch.current?.omitsMicrophone == true,
            let stamp = MenuState.runningBuild, stamp.verificationOnly,
            TestHooks.refusal(dataDirectory: directory) == nil
        else { return nil }
        return connect(in: directory, stamp: stamp)
    }

    static func connect(in directory: URL, stamp: AppBuildStamp) -> TrialUpdateSession? {
        guard stamp.verificationOnly else { return nil }
        let session = directory.appendingPathComponent("update-session", isDirectory: true)
        let folder = Darwin.open(session.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            return nil
        }
        let name = "trial-key"
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var path = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size == 32,
            let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(
                upToCount: 33
            ),
            data.count == 32,
            fstatat(folder, name, &path, AT_SYMLINK_NOFOLLOW) == 0,
            info.st_ino == path.st_ino, info.st_dev == path.st_dev,
            renameatx_np(folder, name, folder, "trial-key.claimed", UInt32(RENAME_EXCL)) == 0
        else { return nil }
        return TrialUpdateSession(
            bridge: UpdateActivation(
                directory: directory,
                key: SymmetricKey(data: data),
                installed: stamp.revision
            )
        )
    }

    func check(
        at now: Date,
        manual: UUID?,
        state: MenuState,
        idle: Bool,
        available: Bool,
        authorize: (UpdateActivation.Trigger) -> Bool = { _ in true }
    ) throws -> UpdateMenuState? {
        guard let offer = try bridge.current(at: now) else { return nil }
        var display = UpdateMenuState(
            id: offer.id,
            candidateRevision: offer.candidate,
            nextCheck: offer.nextDaily,
            isChecking: offer.requested,
            status: state.backupRemovalPending ? .uncertain : (available ? .ready : .unsafeCapture)
        )
        guard !offer.requested, display.availability(in: state) == .ready else { return display }
        let trigger: UpdateActivation.Trigger
        if let manual {
            guard manual == offer.id, let shown = state.updates, shown.id == manual,
                shown.candidateRevision == offer.candidate, shown.availability(in: state) == .ready,
                !shown.isChecking
            else { return display }
            trigger = .manual
        } else {
            guard idle, offer.nextDaily <= now else { return display }
            trigger = .daily
        }
        display.isChecking = try bridge.request(trigger, expected: offer.id, at: now) {
            authorize(trigger)
        }.requested
        return display
    }
}

extension AppDelegate {
    func updateWorkIdle() -> Bool {
        context != nil && !awayGate.isAway && !isRetentionRunning && !isGoogleBackUpRunning
            && googleSignIn == nil && !isFreePageScrubDue && NSApp.modalWindow == nil
            && !isFullBackupRunning
            && !isCopyingRecordings && !isScrubbingFreePages && unfinishedDeletes == 0
            && !runningDeletions.isRunning
    }

    func followUpdateStop(_ state: RecordingState) {
        guard let stop = state.updateStop, stop.requestedAt != handledUpdateStop,
            localUpdates != nil
        else { return }
        handledUpdateStop = stop.requestedAt
        let allowed = updateStopAllowed(stop)
        logger.log("update stop request \(allowed ? "accepted" : "refused", privacy: .public)")
        guard allowed else { return }
        RunLoopCall.soon { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.controller.control.currentOrPaused().updateStop == stop,
                    self.updateStopAllowed(stop)
                else {
                    self.logger.log("update stop request withdrawn before quitting")
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    private func updateStopAllowed(_ stop: UpdateStopRequest) -> Bool {
        let now = Date()
        let current = controller.state
        let recording = if case .recording = current.phase { true } else { false }
        let stamp = current.buildStamp
        return UpdateStopGate.allows(
            stop,
            launch: UpdateLaunchID.current,
            revision: stamp?.verificationOnly == false ? stamp?.revision : nil,
            enrollment: try? UpdateEnrollment.read(in: dataDirectory, at: now),
            ready: recording && updateWorkIdle() && !current.backupRemovalPending
                && !current.recordChoiceIsUnsaved,
            control: controller.control.currentOrPaused(),
            writesIdle: !awayGate.isAway && !isRetentionRunning && !isGoogleBackUpRunning
                && googleSignIn == nil && unfinishedDeletes == 0,
            now: now
        )
    }

    private func readBackupRemovalIfDue() {
        guard let database = context?.database else { return }
        backupRemovalCheck.readIfDue(from: database) { [weak self] isPending in
            guard let self, context?.database === database else { return }
            showBackupRemoval(isPending)
        }
    }

    private func showBackupRemoval(_ isPending: Bool) {
        guard controller.state.backupRemovalPending != isPending else { return }
        controller.update { $0.backupRemovalPending = isPending }
    }

    func checkForUpdate(manual: UUID? = nil) {
        guard let updateSession else {
            readBackupRemovalIfDue()
            return
        }
        if let database = context?.database,
            manual != nil || controller.state.updates != nil || backupCheckDue <= Date()
        {
            backupCheckDue = Date().addingTimeInterval(BackupRemovalCheck.interval)
            showBackupRemoval((try? database.hasPendingBackupRemoval()) != false)
        }
        let state = controller.state
        func idle() -> Bool { ScreenTextSource.secondsSinceLastInput() >= Self.awayAfter }
        func ready() -> Bool {
            updateWorkIdle() && controller.control.currentOrPaused() == state.control
        }
        var display: UpdateMenuState?
        do {
            display = try updateSession.check(
                at: Date(),
                manual: manual,
                state: state,
                idle: idle(),
                available: ready()
            ) { trigger in
                ready() && self.controller.state == state && (trigger == .manual || idle())
                    && (try? self.context?.database.hasPendingBackupRemoval()) == false
            }
        } catch {
            display = state.updates
            display?.isChecking = false
            display?.status = UpdateActivation.busy(error) ? .busy : .uncertain
        }
        if controller.state.updates != display {
            controller.update { $0.updates = display }
        }
    }
}
