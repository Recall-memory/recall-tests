import AppKit
import RecallKit

@MainActor
enum ContextRangeFrames {
    static func request(
        _ bounds: ClosedRange<Date>,
        sharing: @escaping @MainActor () -> VisualSharingState,
        recordingEvidence: @escaping @MainActor () -> Bool,
        isCurrent: @escaping @MainActor () -> Bool,
        save: ([ClosedRange<Date>], @escaping @Sendable () async -> Bool) -> Void
    ) {
        let wanted: @MainActor () -> Bool = {
            sharing() == .on && recordingEvidence() && isCurrent()
        }
        guard wanted() else { return }
        save([bounds]) { await MainActor.run { wanted() } }
    }
}

enum ContextRangeAvailability: Equatable {
    case starting
    case paused
    case needsAccessibility
    case recordingUnavailable
    case sessionUnavailable
    case needsCalibration
    case ready

    static func evaluate(
        _ state: MenuState,
        running: Bool,
        away: Bool,
        session: LifecycleCoordinator.SessionEvidence
    ) -> Self {
        switch state.phase {
        case .starting, .upgrading: return .starting
        case .paused: return .paused
        case .needsPermission: return .needsAccessibility
        case .error: return .recordingUnavailable
        case .away, .asleep: return .sessionUnavailable
        case .recording: break
        }
        guard !away, !state.isAway, !state.isAsleep else { return .sessionUnavailable }
        guard !state.control.paused else { return .paused }
        guard running, state.isDatabaseOpen else { return .starting }
        switch session {
        case .unavailable: return .sessionUnavailable
        case .needsCalibration: return .needsCalibration
        case .confirmed: return .ready
        }
    }
}

extension AppDelegate {
    func makeContextRangeController() -> ContextRangeController {
        let isolated =
            VerificationLaunch.marked
            || ProcessInfo.processInfo.environment[TestHooks.environmentKey] == "1"
        let defaults = isolated ? nil : UserDefaults.standard
        let preference = "contextRangeFnGesture"
        let store = ContextRangeStore(for: dataDirectory, defaults: defaults) { [logger] in
            logger.log("\($0, privacy: .public)")
        }
        let marker = ContextRangeController(
            input: ContextRangeMacInput(),
            savedMode: defaults?.string(forKey: preference),
            saveMode: { defaults?.set($0, forKey: preference) },
            savedOn: store.isOn,
            saveOn: { store.saveOn($0) },
            savedMark: store.start,
            saveMark: { store.save($0) },
            wasDeleted: { [weak self] start in
                guard let self else { return true }
                return OnboardingRecord.load(from: self.dataDirectory) == nil
                    || ContextRangeStore.wasDeleted(
                        since: start,
                        lastDelete: self.controller.state.control.discardBuffersRequestedAt
                    )
            },
            availability: { [weak self] in
                guard let self else { return .recordingUnavailable }
                let session = self.lifecycleCoordinator.sessionEvidence
                return .evaluate(
                    self.controller.state,
                    running: self.context != nil && self.sources != nil
                        && self.lifecycleCoordinator.running,
                    away: self.awayGate.isAway || self.awayGate.stopsAudio,
                    session: session
                )
            },
            copy: { command in
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                return pasteboard.setString(command, forType: .string)
            }
        )
        marker.onChange = { [weak self] in
            self?.statusItem.updateMarker($0)
            self?.ownWindowScene.setMarking($0 == .marking)
        }
        marker.onCopied = { [weak self] in self?.statusItem.flash() }
        marker.requestFrames = { [weak self] bounds, current in
            guard let self, let sources = self.sources, let context = self.context,
                let access = self.visualSharing.access
            else { return }
            let discard = self.controller.state.control.discardBuffersRequestedAt
            ContextRangeFrames.request(
                bounds,
                sharing: { [weak self] in self?.visualSharing.state ?? .off },
                recordingEvidence: { [weak self] in
                    guard let self else { return false }
                    return self.controller.state.control.visualTrial != .off
                },
                isCurrent: { [weak self] in
                    guard let self, current(), self.sources === sources,
                        self.visualSharing.access === access, self.canAccess(context),
                        self.controller.state.control.discardBuffersRequestedAt == discard,
                        self.databaseWatch?.isStillThere() == true
                    else { return false }
                    return RecentCapture(
                        self.controller.state,
                        visualAllowed: self.lifecycleCoordinator.visualRecordAllowed
                    ) == .recording
                }
            ) { ranges, isWanted in
                Task { await sources.saveBuffered(capturedIn: ranges, isWanted: isWanted) }
            }
        }
        return marker
    }
}
