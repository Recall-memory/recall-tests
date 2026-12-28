import AppKit
import Observation
import RecallCore
import RecallKit

@MainActor
@Observable
final class OnboardingModel {
    private(set) var steps: [OnboardingStep]
    private(set) var startsAtLogin: Bool
    private(set) var loginItemMessage: String?
    private(set) var menuBarIconHidden = false
    private(set) var startError: String?
    var maxHeight = CGFloat.infinity

    @ObservationIgnored private let permissions: [Permission]
    @ObservationIgnored private let check: () -> PermissionReport
    @ObservationIgnored private let ask: (Permission) async -> Void
    @ObservationIgnored private let openSettings: (URL) -> Void
    @ObservationIgnored private let guide: @MainActor (Permission) -> Void
    @ObservationIgnored private let endGuide: @MainActor () -> Void
    @ObservationIgnored private let loginItem: LoginItem
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private let menuBarItemShown: () -> Bool?
    @ObservationIgnored private let checkPause: () -> Bool
    @ObservationIgnored private let checkUnfinished: () -> Bool
    @ObservationIgnored private var changedAt: ContinuousClock.Instant?
    @ObservationIgnored private var asked: Set<Permission> = []
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var surelyReadsEveryApp: () -> Bool = EveryAppAccess.surelyReadsEveryApp
    @ObservationIgnored var answered: @MainActor () -> Void = {}
    @ObservationIgnored var leaves: @MainActor () -> Void = {}

    init(
        loginItem: LoginItem = .system,
        permissions: [Permission] = Permission.requestable,
        check: @escaping () -> PermissionReport = { Permissions.currentWithChosenApps() },
        ask: @escaping (Permission) async -> Void = { await Permissions.request($0) },
        openSettings: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        guide: @escaping @MainActor (Permission) -> Void = { permission in
            Task { await PermissionGuide.shared.begin(permission) }
        },
        endGuide: @escaping @MainActor () -> Void = { PermissionGuide.shared.close() },
        menuBarItemShown: @escaping () -> Bool? = { nil },
        isPaused: @escaping () -> Bool = { false },
        isUnfinished: @escaping () -> Bool = { false }
    ) {
        self.checkUnfinished = isUnfinished
        self.isUnfinished = isUnfinished()
        self.checkPause = isPaused
        self.isPaused = isPaused()
        self.menuBarItemShown = menuBarItemShown
        self.menuBarIconHidden = menuBarItemShown() == false
        self.permissions = permissions
        self.check = check
        self.ask = ask
        self.openSettings = openSettings
        self.guide = guide
        self.endGuide = endGuide
        self.loginItem = loginItem
        self.steps = OnboardingStep.steps(for: check(), permissions: permissions)
        self.startsAtLogin = loginItem.isOn
        let status = loginItem.status
        self.loginItemMessage = status == .requiresApproval ? LoginItem.describe(status) : nil
    }

    var offersRestore = true
    var isReturning = false
    var wasSetUp = false
    var wasAskedFor = false {
        didSet { if wasAskedFor { offersRestore = false } }
    }
    private(set) var isPaused: Bool
    private(set) var isUnfinished: Bool
    private(set) var hasJustChanged = false

    var keepsRecording: Bool { (wasAskedFor || isReturning && wasSetUp) && !isUnfinished }

    var pauseNote: String? {
        keepsRecording && isPaused
            ? "Recall is paused. To record again, choose Resume Recording in the Recall menu." : nil
    }
    var hasMoved = false
    var wasSkipped: [Permission] = []

    var returnSummary: String? {
        guard isReturning else { return nil }
        let done = steps.filter(\.isComplete).map(\.title)
        let some = steps.contains(where: \.isPartial) ? OverrideWords.partial : nil
        guard !done.isEmpty else { return some }
        let on = "\(done.formatted(.list(type: .and))) \(done.count == 1 ? "is" : "are") on."
        let left = missing.map(\.title)
        let rest =
            left.isEmpty
            ? some == nil ? "Nothing is left to allow." : nil
            : "Left to allow, if you want: \(left.formatted(.list(type: .and)))."
        return [on, some, rest].compactMap(\.self).joined(separator: " ")
    }

    var movedLimit: String? {
        let left = stillWanted
        return switch (left.contains(.screenRecording), left.contains(.accessibility)) {
        case (true, true): "Until you do, Recall can’t record your screen or read its text."
        case (true, false): "Until you do, Recall can’t record your screen."
        case (false, true): "Until you do, Recall can’t read the text on your screen."
        case (false, false): nil
        }
    }

    var stillWanted: [Permission] { missing.filter { !wasSkipped.contains($0) } }

    var missing: [Permission] {
        steps.filter { !$0.isDone }.map(\.permission)
    }

    func refresh() {
        let kept = keepsRecording
        steps = OnboardingStep.steps(for: check(), permissions: permissions)
        var arrived = asked.subtracting(steps.filter { !$0.isComplete }.map(\.permission))
        if arrived.contains(.accessibility), !surelyReadsEveryApp() {
            arrived.remove(.accessibility)
        }
        asked.subtract(arrived)
        if !arrived.isEmpty { answered() }
        let hidden = menuBarItemShown() == false
        if hidden != menuBarIconHidden {
            menuBarIconHidden = hidden
        }
        let paused = checkPause()
        if paused != isPaused { isPaused = paused }
        let unfinished = checkUnfinished()
        if unfinished != isUnfinished { isUnfinished = unfinished }
        if kept != keepsRecording { changedAt = now() }
        let isRecent = changedAt.map { $0.duration(to: now()) < .seconds(1) } ?? false
        if isRecent != hasJustChanged { hasJustChanged = isRecent }
    }

    static let startFailed =
        "Recall couldn’t save your choice. Check that this Mac has free disk space and that "
        + "Recall can write to its data folder. Then choose Start recording again."

    static let startRefused =
        "Recording hasn’t started, because Recall’s recording settings were being changed at the "
        + "same moment. Choose Start recording again. If this keeps happening, choose Resume "
        + "Recording in the Recall menu, which gives the details."

    static let startUnreadable =
        "Recording hasn’t started, because Recall couldn’t read its recording settings. Choose "
        + "Resume Recording in the Recall menu, which says how to fix them."

    func startRecording(
        in dataDirectory: URL,
        onlyIfResumed: Bool = false,
        isRelease: Bool = SignedUpdateIdentity.isRelease
    ) -> Bool {
        do {
            try OnboardingChoice.start(
                skipped: missing,
                isRelease: isRelease,
                onlyIfResumed: onlyIfResumed,
                in: dataDirectory
            )
            startError = nil
            return true
        } catch is PausedAgain {
            startError = nil
            return false
        } catch {
            startError =
                switch (error as? RecordingControlError)?.isUnsavedChange {
                case true?: Self.startRefused
                case false?: Self.startUnreadable
                case nil: Self.startFailed
                }
            return false
        }
    }

    static let skipFailed =
        "Recall couldn’t save your choice. Setup stays open, and Recall isn’t recording. Check that "
        + "this Mac has free disk space and that Recall can write to its data folder. Then choose "
        + "Skip for now again."

    static let skipUnreadable =
        "Recall isn’t recording, because it couldn’t read its recording settings. Setup stays open. "
        + "Choose Resume Recording in the Recall menu, which says how to fix them."

    func skip(
        firstPauseSaved: Bool,
        in dataDirectory: URL,
        isRelease: Bool = SignedUpdateIdentity.isRelease
    ) -> Bool {
        let record = OnboardingRecord.afterClosing(
            missing: missing,
            moved: hasMoved,
            wasSkipped: wasSkipped,
            isRelease: isRelease
        )
        do {
            try OnboardingChoice.skip(
                leaving: record,
                firstPauseSaved: firstPauseSaved,
                in: dataDirectory
            )
            startError = nil
            return true
        } catch {
            let isUnreadable = (error as? RecordingControlError)?.isUnsavedChange == false
            startError = isUnreadable ? Self.skipUnreadable : Self.skipFailed
            return false
        }
    }

    func startPolling() {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.refresh()
            }
        }
    }

    func stopPolling() {
        endGuide()
        polling?.cancel()
        polling = nil
    }

    func allow(_ permission: Permission) async {
        guard permissions.contains(permission) else { return }
        leaves()
        let report = check()
        let before = report.state(of: permission)
        if before != .granted || report.isPartial(permission), permission != .screenRecording {
            asked.insert(permission)
        }
        guard !PermissionGuide.guided.contains(permission) else { return guide(permission) }
        endGuide()
        await ask(permission)
        refresh()
        let after = check().state(of: permission)
        guard after != .granted else { return }
        if before == .denied, let url = permission.settingsURL {
            openSettings(url)
        } else if before == .notAsked, after == .denied {
            answered()
        }
    }

    func setStartsAtLogin(_ enabled: Bool) {
        do {
            let status = try loginItem.setEnabled(enabled)
            if status == .requiresApproval { endGuide() }
            loginItemMessage = status == .requiresApproval ? LoginItem.describe(status) : nil
        } catch {
            loginItemMessage =
                "Recall couldn’t change this setting. \(error.localizedDescription)"
        }
        startsAtLogin = loginItem.isOn
    }
}
