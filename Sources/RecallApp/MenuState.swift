import Foundation
import RecallCore
import RecallKit
import RecallStorage

struct MenuState: Equatable {
    static let runningBuild = AppBuildStamp(info: Bundle.main.infoDictionary ?? [:])
    var buildStamp = MenuState.runningBuild

    enum TickResult: Equatable {
        case recording
        case needsPermission
        case failed(String)
    }

    enum Phase: Equatable {
        case starting
        case recording
        case paused(until: Date?)
        case asleep
        case away
        case needsPermission
        case upgrading(UpgradeProgress)
        case error(String)
    }

    var control = RecordingState()
    var pausedUntil: Date?
    var quitCleanupPending = false
    var isAway = false
    var isAsleep = false
    var lastTick: TickResult?
    var openFailure: String?
    var settingsWentMissing = false {
        didSet {
            let areMissing = settingsWentMissing
            savingStopped?.settingsAreMissing = areMissing
        }
    }
    private(set) var databaseLost = false
    var savingStopped: SavingStop? {
        didSet { savingStopped?.settingsAreMissing = settingsWentMissing }
    }
    var initialPauseUnconfirmed = false
    var isDatabaseOpen = false
    var backupRemovalPending = false
    var deletionsRunning = 0
    var isCleaningUp = false
    var earlierRecordings: EarlierRecordingsNote?
    var storageLimitNote: String?
    var leavesOutLimitAdvice: Bool { settingsWentMissing || databaseLost }
    var shownStorageLimitNote: String? {
        leavesOutLimitAdvice
            ? storageLimitNote.map(RetentionReport.withoutAdvice) : storageLimitNote
    }
    var dateJump: DateJump?
    var keptAfterJump: Date?
    var asksAboutDate: Bool { dateJump?.asks == true && dateJump?.since != keptAfterJump }
    var upgrade: UpgradeProgress?
    var momentCount: Int?
    var hasEverSaved: Bool?
    private(set) var hasEarlierHistory: Bool?
    var hasReopenedSetup = false
    var lastScreenText: Date?
    var lastMicEnd: Date?
    var today: TodaySummary?
    var sourceLines: [String] = []
    var screenIsHeld = false
    var stillClosing: [String] = []
    var isPausing = false
    var showsVideoRemoval: Bool {
        sourceLines.contains { $0.hasPrefix("Visual record: ") && $0.contains(" discarded video") }
    }
    var quietStop: QuietStop?
    var pauseHotKey: HotKeyCombo?
    var searchShortcutIssue: String?
    var searchHotKey: HotKeyCombo?
    var replayHotKey: HotKeyCombo?
    var contextHotKey: HotKeyCombo?
    var contextRange: ContextRangeMenu = .off
    var meeting = MeetingStatus()
    var meetingNeedsLock = false
    var pinHotKey: HotKeyCombo?
    var frontApp: FrontApp?
    var isServerEnabled = false
    var screenImages = VisualSharingState.off
    var screenImagesOffered = false
    var menuBarItemShown: Bool?
    var recordsPrivateWindows: Bool?
    var readsOnlyChosenApps = false
    var claudeLine: String?
    var googleDrive: GoogleDriveStatus?
    var driveCopiesNote: String?
    var fullBackup: FullBackupStatus?
    var updates: UpdateMenuState?
    var localUpdate: LocalUpdateMonitor.Progress?
    var appUpdate: AppUpdateMenuState?
    var otherCopy: OtherCopy?

    enum VideoStorageIssue {
        case low, unknown

        var title: String {
            switch self {
            case .low: "Video Paused • Low Disk Space"
            case .unknown: "Video Paused • Disk Space Unknown"
            }
        }

        var explanation: String {
            switch self {
            case .low:
                "Screen video is paused because disk space is low. Check Settings → Storage."
            case .unknown:
                "Screen video is paused because Recall can’t check disk space. "
                    + "Check Settings → Status."
            }
        }
    }

    var videoStorageIssue: VideoStorageIssue? {
        guard phase == .recording, control.recordsScreenPixels, !backupRemovalPending,
            permissionProblem == nil, audioIssue == nil, !hasFailureBesidesVideo,
            !showsVideoRemoval
        else { return nil }
        let prefix = "Visual record: stopped ("
        if sourceLines.contains(where: { $0.hasPrefix(prefix + "low disk space,") }) {
            return .low
        }
        if sourceLines.contains(where: { $0.hasPrefix(prefix + "cannot check disk space,") }) {
            return .unknown
        }
        return nil
    }

    var systemStatus: String {
        guard let audio = sourceLines.first(where: { $0.hasPrefix("Audio: ") }) else { return "" }
        if audio.hasPrefix("Audio: system ") {
            return String(audio.dropFirst("Audio: system ".count))
        }
        return audio.components(separatedBy: ", system ").dropFirst().first ?? ""
    }

    private var wholeRecorderIsDown: Bool {
        systemStatus.isEmpty
            && sourceLines.contains {
                $0.hasPrefix("Audio: ") && !$0.hasPrefix("Audio: mic ")
            }
    }

    var meetingCaption: String? {
        if let app = meeting.active?.app, !meeting.microphoneOnly,
            wholeRecorderIsDown
                || ["waiting to retry", "off", "stopping", "still closing", "not answering"]
                    .contains(where: systemStatus.hasPrefix)
        {
            return app.displayName + " · Waiting to record its sound"
        }
        if let app = meeting.active?.app, !meeting.microphoneOnly,
            ["saving nothing", "recording (silenced:", "needs "].contains(
                where: systemStatus.hasPrefix
            )
        {
            return app.displayName + " · Its sound isn’t being saved"
        }
        return meeting.caption
    }

    enum AudioIssue: String {
        case unavailable = "System audio needs attention."
        case limited = "System audio may be limited."
    }

    var lacksMicrophone: Bool {
        control.recordsMicrophone && phase == .recording
            && sourceLines.contains { $0.hasPrefix("Audio: mic not connected") }
    }

    var callSoundIsNotSaved: Bool {
        phase == .recording && audioIssue == .unavailable && !systemStatus.hasPrefix("off")
    }

    var soundRecorderIsStuck: Bool {
        audioIssue == .unavailable
            && (systemStatus.hasPrefix("not answering")
                || sourceLines.contains {
                    $0.hasPrefix("Audio: not answering")
                        || $0.hasPrefix("Audio: stop still running")
                })
    }

    var onlySavingSoundFailed: Bool {
        audioIssue == .unavailable && systemStatus.hasPrefix("recording")
            && systemStatus.contains(", last save failed:")
    }

    var systemAudioWarning: String? {
        audioIssue.map { $0.rawValue + " Check Settings → Status." }
    }

    var audioIssue: AudioIssue? {
        let autoAudio = meeting.active != nil && !meeting.microphoneOnly
        guard control.recordsSystemAudio || autoAudio,
            phase == .recording || phase == .needsPermission,
            let audio = sourceLines.first(where: { $0.hasPrefix("Audio: ") })
        else { return nil }
        let system = systemStatus
        let mutedByCheck =
            system.hasPrefix("saving nothing (") && system.contains("; silenced: ")
        if audio.hasPrefix("Audio: failed to start") || audio.hasPrefix("Audio: stop still running")
            || audio.hasPrefix("Audio: not answering") || system.hasPrefix("not answering")
            || system.hasPrefix("off") || system.hasPrefix("needs ")
            || system.hasPrefix("waiting to retry")
            || system.hasPrefix("saving nothing") && !mutedByCheck
            || system.contains(", last save failed:")
        {
            return .unavailable
        }
        if mutedByCheck || system.hasPrefix("recording (silenced:")
            || sourceLines.contains(where: { $0.hasPrefix("  Recent window privacy check.") })
        {
            return .limited
        }
        return nil
    }

    var mutedSoundLines: [String] {
        guard phase == .recording, audioIssue == .limited,
            permissionProblem == nil || permissionProblem == Self.microphoneAccessNeeded,
            let start = systemStatus.range(of: "silenced: ")?.upperBound,
            let end = systemStatus.range(of: ")", options: .backwards)?.lowerBound, start < end
        else { return [] }
        return ["App sound isn’t recorded"]
            + [Self.muteHelp(String(systemStatus[start..<end]))].compactMap { $0 }
            .filter { $0.count <= Self.longestMenuHelp }
    }

    private static let longestMenuHelp = 40

    private static func muteHelp(_ reason: String) -> String? {
        let unread = " window that could not be read"
        let privateWindow = "a private window"
        let blockedSite = "a blocked site"
        var hidden: String?
        for app in reason.components(separatedBy: "; ") {
            let owner = app.range(of: " has a ")
            let player = owner.map {
                String(app[..<$0.lowerBound]).replacingOccurrences(of: " is playing and", with: "")
            }
            let facts = owner.map { "a " + app[$0.upperBound...] } ?? app
            for fact in facts.replacingOccurrences(of: ", and ", with: ", ")
                .replacingOccurrences(of: " and ", with: ", ").components(separatedBy: ", ")
            {
                if fact.hasPrefix("a "), fact.hasSuffix(unread) {
                    let name = player ?? String(fact.dropFirst(2).dropLast(unread.count))
                    return "Quit \(name) to record it"
                }
                for (words, situation) in [
                    (privateWindow, "has a private window"),
                    (blockedSite, "has a blocked site open"),
                ] where fact.hasPrefix(words) && hidden == nil {
                    let name = player ?? String(fact.dropFirst(words.count + " in ".count))
                    hidden = "\(name) \(situation)"
                }
            }
        }
        return hidden
    }

    var phase: Phase {
        if quitCleanupPending { return .error("Recording stopped. Remote cleanup pending.") }
        if let openFailure {
            return .error(openFailure)
        }
        if let savingStopped {
            let lines = [savingStopped.message, closingLine].compactMap { $0 }
            return .error(lines.joined(separator: " "))
        }
        if let upgrade, !isDatabaseOpen {
            return .upgrading(upgrade)
        }
        if isAsleep { return .asleep }
        if control.paused {
            return .paused(until: pausedUntil)
        }
        if isAway {
            return .away
        }
        switch lastTick {
        case nil: return .starting
        case .recording: return .recording
        case .needsPermission: return .needsPermission
        case .failed(let message): return .error(message)
        }
    }

    static let deletingLine = "Deleting…"

    var stateLine: String {
        switch phase {
        case .starting: "Starting…"
        case .recording: "Recording"
        case .paused where closingNote != nil: "Pausing. \(closingNote ?? "")"
        case .paused where isPausing: "Pausing…"
        case .paused(nil): "Paused"
        case .paused(let until?):
            "Paused until \(Self.time(until))"
        case .asleep: "Paused while the Mac is asleep"
        case .away: "Paused while the screen is locked"
        case .needsPermission: "Needs Accessibility permission"
        case .upgrading(let progress): progress.line
        case .error(let message) where isSavingStopped: message
        case .error(let message): "Error: \(detailedError(message))"
        }
    }

    var closingNote: String? {
        control.paused ? closingLine : nil
    }

    var closingLine: String? {
        guard !stillClosing.isEmpty else { return nil }
        let names = stillClosing.map { $0 == "Audio" ? "Sound recording" : $0 }
        return "Still closing: \(names.joined(separator: ", ")). Nothing new is saved."
    }

    static let preserveHistory =
        "If the database is missing, trying again can create an empty one. "
        + "Quit Recall and connected apps. Keep the original data folder intact and "
        + "make a copy of the whole folder before attempting recovery."

    static let databaseChanged =
        "Recall stopped saving because it couldn’t verify the original database. "
        + "It may have been deleted or replaced. " + preserveHistory

    mutating func markDatabaseLost() {
        databaseLost = true
        isDatabaseOpen = false
        openFailure = Self.databaseChanged
        today = nil
        lastScreenText = nil
        momentCount = nil
        sourceLines = []
    }

    mutating func historyRestored() {
        databaseLost = false
        openFailure = nil
        savingStopped = nil
        initialPauseUnconfirmed = false
    }

    var canRetryStartup: Bool { openFailure != nil && !databaseLost }

    var settingsAreLost: Bool { openFailure?.hasPrefix(ConfigFileError.lost) == true }

    var historyUnavailable: String? {
        if databaseLost { return Self.databaseChanged }
        if settingsAreLost { return LostSettings.message }
        guard openFailure != nil else { return nil }
        if initialPauseUnconfirmed {
            return
                "Recall couldn’t confirm the first pause. Finish setup or choose Pause Recording "
                + "in the Recall menu. Then choose Retry."
        }
        if let keyDeniedAdvice { return keyDeniedAdvice }
        return Self.preserveHistory
    }

    var keychainBlocked: Bool {
        guard let openFailure else { return false }
        return openFailure.hasPrefix("Keychain error")
            || openFailure.contains("Keychain password prompt")
    }

    mutating func learnEarlierHistory(_ found: Bool?) {
        guard hasEarlierHistory != true else { return }
        hasEarlierHistory = found
    }

    var isSetupUnfinished: Bool {
        guard hasEverSaved == false, hasEarlierHistory == false, isDatabaseOpen, !isAway,
            stillClosing.isEmpty, !isPausing
        else { return false }
        return phase == .paused(until: nil)
    }

    var reopenAction: MenuAction {
        isSetupUnfinished && !hasReopenedSetup ? .finishSetup : .openSearchPage
    }

    var isSetupPending: Bool {
        !isDatabaseOpen && openFailure == nil && lastTick == nil
    }

    var appStatus: (state: AppStatus.State, message: String?) {
        let setup = isSetupPending ? "Setup pending" : nil
        return switch phase {
        case .starting: (.starting, setup)
        case .recording: (.recording, shownQuietStop?.message)
        case .paused: (.paused, setup ?? closingNote ?? (isPausing ? "Pausing" : nil))
        case .asleep: (.paused, "Mac asleep")
        case .away: (.paused, "screen locked")
        case .needsPermission: (.needsPermission, nil)
        case .upgrading(let progress): (.starting, progress.line)
        case .error(let message): (.error, message)
        }
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}

struct GoogleDriveStatus: Equatable {
    var isOn: Bool
    var needsSignIn = false
    var asksToSignIn = false
    var note: String?
    var details: String?

    static let signInAgain =
        "Sign in to Google Drive again to play recordings that are only there, and to remove copies "
        + "of recordings you delete."
    static let cannotReachDrive =
        "This version of Recall can’t reach Google Drive. It can’t play recordings that are only "
        + "there, or remove copies of recordings you delete."

    static func current(
        isOn: Bool,
        canReachDrive: Bool = true,
        isSignedIn: Bool,
        asksToSignIn: Bool = false,
        note: String? = nil,
        details: String? = nil
    ) -> GoogleDriveStatus {
        let asks = isOn && canReachDrive && asksToSignIn
        let needsSignIn = asks || isOn && canReachDrive && !isSignedIn
        let usual = needsSignIn ? signInAgain : canReachDrive ? nil : cannotReachDrive
        return GoogleDriveStatus(
            isOn: isOn,
            needsSignIn: needsSignIn,
            asksToSignIn: asks,
            note: note ?? usual,
            details: details
        )
    }

    var copyText: String? {
        details.map { [note, $0].compactMap { $0 }.joined(separator: "\n\n") }
    }
}

struct AppUpdateMenuState: Equatable {
    var availability: UpdateAvailability
    var consent: UpdateConsent
    var canCheck: Bool
    var pendingVersion: String?
    var heldBy: [UpdateHolds.Reason] = []
    var waiting: UpdateWait?
    var allowsAutomatic = true
    var offeredVersion: String?
    var nowStep: UpdateNowStep?
    var nowResult: UpdateNowResult?
    var nowResultAt: Date?
    var answers: [AppUpdateReport.Answer] = []
    var libraryUnavailable = false
    var mayUpdateNow = true
    var commandStarted = false
    var session: UUID?

    var isReady: Bool {
        if case .ready = availability { return true }
        return false
    }

    var choices: [UpdateConsent] {
        allowsAutomatic || consent == .automatic
            ? [.off, .notify, .automatic] : [.off, .notify]
    }
}

extension AppUpdateMenuState {
    @MainActor
    init(_ updater: AppUpdater, info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        self.init(
            availability: updater.availability,
            consent: updater.consent,
            canCheck: updater.mayCheck,
            pendingVersion: updater.pendingVersion,
            heldBy: updater.holds.active,
            waiting: updater.waitingFor,
            allowsAutomatic: (info["SUAllowsAutomaticUpdates"] as? Bool) != false,
            offeredVersion: updater.offeredVersion,
            nowStep: updater.nowStep,
            nowResult: updater.nowResult,
            nowResultAt: updater.nowResultAt,
            answers: updater.answers,
            mayUpdateNow: updater.mayUpdateNow,
            commandStarted: updater.nowOrigin == .command,
            session: updater.nowSession
        )
    }
}

extension MenuState {
    var updateView: AppUpdateMenuState? {
        guard var update = appUpdate else { return nil }
        update.libraryUnavailable = openFailure != nil && !isDatabaseOpen
        return update
    }
}

struct UpdateMenuState: Equatable {
    enum Status: Equatable {
        case ready
        case call
        case unsafeCapture
        case paused
        case uncertain
        case busy
    }

    let id: UUID
    let candidateRevision: String
    let nextCheck: Date
    var isChecking = false
    var status: Status = .ready

    func availability(in state: MenuState) -> Status {
        if status != .ready { return status }
        if state.control.paused { return .paused }
        if state.control.callMode { return .call }
        if !state.control.recordsScreen { return .unsafeCapture }
        guard state.isDatabaseOpen, state.phase == .recording,
            state.buildStamp?.verificationOnly == true,
            state.buildStamp?.revision != candidateRevision,
            candidateRevision.utf8.count == 40,
            candidateRevision.wholeMatch(of: /[0-9a-f]{40}/) != nil
        else { return .uncertain }
        return .ready
    }
}
