import Foundation
import OSLog
import RecallCore
import RecallKit

@MainActor
final class AppStatusWriter {
    private let dataDirectory: URL
    private let omitsMicrophone: Bool
    private let logger: Logger
    private var lastStatus: AppStatus?
    private(set) var previousRun: AppStatus?
    private var lastCaptureAt: Date?
    var retention: String?
    var hotKeys: [String]?
    var buffersDiscardedAt: Date?
    var quitRefusedAt: Date?
    var lifecycle: LifecycleStatus?
    var loginItem: LoginItemStatus?
    var updateReady: (() -> Bool)?
    var databaseSchema: (() -> Int?)?
    var willReplaceStatus: (() -> Void)?
    private var lastSavedAt: Date?
    private var loginItemReadAt = Date.distantPast
    private let unsavedPause: UnsavedPauseSignal
    private let readPermissions: () -> PermissionReport
    private let readLoginItem: () -> LoginItemStatus
    private let appPath = LoginItemReport.appBundlePath()

    init(
        dataDirectory: URL,
        logger: Logger,
        omitsMicrophone: Bool = VerificationLaunch.current?.omitsMicrophone == true,
        readPermissions: @escaping () -> PermissionReport = Permissions.current,
        readLoginItem: @escaping () -> LoginItemStatus = { LoginItem.system.status }
    ) {
        self.dataDirectory = dataDirectory
        self.logger = logger
        self.omitsMicrophone = omitsMicrophone
        unsavedPause = UnsavedPauseSignal(dataDirectory: dataDirectory)
        self.readPermissions = readPermissions
        self.readLoginItem = readLoginItem
    }

    func captured(at date: Date) {
        lastCaptureAt = date
    }

    func saved(at date: Date) {
        lastSavedAt = date
    }

    private func heartbeatDue(at now: Date) -> Bool {
        guard let lastStatus else { return true }
        let age = now.timeIntervalSince(lastStatus.writtenAt)
        return age < 0 || age >= AppStatus.heartbeat
    }

    func refreshStartupIfDue(_ state: MenuState, now: Date = Date()) {
        guard state.isSetupPending || state.shownQuietStop != nil || state.isSavingStopped,
            heartbeatDue(at: now)
        else { return }
        write(state, now: now)
    }

    func write(_ state: MenuState, now: Date = Date(), evenIfUnchanged: Bool = false) {
        let holdsUnsavedPause =
            state.initialPauseUnconfirmed
            || RecordingControl(dataDirectory: dataDirectory).holdsUnsavedPause
        unsavedPause.isOn = holdsUnsavedPause
        let holdsUnsavedChoice = holdsUnsavedPause || state.recordChoiceIsUnsaved
        let permissions = readPermissions()
        let (appState, message) = state.appStatus
        if loginItem == nil || now.timeIntervalSince(loginItemReadAt) > 60 {
            loginItem = readLoginItem()
            loginItemReadAt = now
        }
        var sources = state.sourceLines
        if omitsMicrophone {
            sources.append("Verification only: microphone omitted, system audio requires Call mode")
        }
        var status = AppStatus(
            pid: ProcessInfo.processInfo.processIdentifier,
            version: RecallVersion.current,
            accessibilityTrusted: permissions.accessibility == .granted,
            state: appState,
            message: message,
            lastCaptureAt: lastCaptureAt,
            writtenAt: now,
            screenRecording: permissions.screenRecording,
            microphone: permissions.microphone,
            sources: sources.isEmpty ? nil : sources,
            pausedUntil: state.control.pausedUntil,
            retention: retention,
            hotKeys: hotKeys,
            buffersDiscardedAt: buffersDiscardedAt,
            lifecycle: lifecycle,
            loginItem: loginItem,
            appPath: appPath,
            menuBarItemShown: state.menuBarItemShown,
            recordsPrivateWindows: state.recordsPrivateWindows
        )
        status.buildStamp = state.buildStamp
        status.launchID = UpdateLaunchID.current
        status.databaseOpen = state.isDatabaseOpen
        status.keychainBlocked = state.keychainBlocked ? true : nil
        status.holdsUnsavedChoice = holdsUnsavedChoice ? true : nil
        status.quitRefusedAt = quitRefusedAt
        status.updateReady = updateReady?()
        status.appUpdate = state.updateView?.report(at: now)
        status.databaseSchema = databaseSchema?() ?? nil
        status.lastSavedAt = databaseSchema == nil ? nil : lastSavedAt
        if !evenIfUnchanged, let last = lastStatus, !heartbeatDue(at: now),
            Self.sameExceptTimes(last, status)
        {
            return
        }
        if lastStatus == nil { previousRun = try? AppStatusFile.read(in: dataDirectory) }
        willReplaceStatus?()
        do {
            try AppStatusFile.write(status, in: dataDirectory)
            lastStatus = status
        } catch {
            logger.error("status write failed: \(String(describing: error), privacy: .public)")
        }
    }

    private static func sameExceptTimes(_ old: AppStatus, _ new: AppStatus) -> Bool {
        var adjusted = new
        adjusted.writtenAt = old.writtenAt
        adjusted.lastCaptureAt = old.lastCaptureAt
        adjusted.lastSavedAt = old.lastSavedAt
        return adjusted == old
    }
}
