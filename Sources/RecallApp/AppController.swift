import Foundation
import RecallCore
import RecallKit
import RecallStorage

@MainActor
final class AppController {
    let control: RecordingControl
    private(set) var state = MenuState()
    var recordChoiceRetry: Task<Void, Never>?

    var onChange: (MenuState) -> Void = { _ in }
    var onSave: () -> Void = {}
    private weak var watcher: RecordingObservation?

    init(control: RecordingControl) {
        self.control = control
        state.control = control.currentOrPaused()
        state.pausedUntil = state.control.pausedUntil
    }

    func perform(_ action: ControlAction, now: Date = Date()) throws {
        switch action {
        case .pause:
            try save { $0.paused = true }
        case .resume:
            try save { $0.paused = false }
        case .togglePause:
            guard !state.control.paused else { return try perform(.resume, now: now) }
            let end = Self.end(ofMinutes: MenuModel.hotKeyPauseMinutes, from: now)
            try save { saved in
                if saved.paused, (saved.pausedUntil ?? .distantFuture) >= end { return }
                saved.pause(until: end)
            }
        case .pauseFor(let minutes):
            try save { $0.pause(until: Self.end(ofMinutes: minutes, from: now)) }
        case .toggleCallMode:
            let wanted = !state.control.callMode
            try save { $0.callMode = wanted }
        case .toggleMicrophone:
            let wanted = !state.control.microphoneEnabled
            try save { $0.microphoneEnabled = wanted }
        case .keepMicrophoneOff:
            try save { $0.microphoneEnabled = false }
        case .toggleVisualRecord:
            let wanted = !state.control.visualRecordEnabled
            try save { $0.visualRecordEnabled = wanted }
        case .keepVisualRecordOff:
            try save { $0.visualRecordEnabled = false }
        case .toggleSteadySampling:
            let wanted = !state.control.visualTrial.steadySampling
            try save { $0.visualTrial.steadySampling = wanted }
        case .toggleKeepUnreadAddressLocally:
            let wanted = !state.control.visualTrial.keepUnreadAddressLocally
            try save { $0.visualTrial.keepUnreadAddressLocally = wanted }
        case .saveEveryWindow(let every):
            try save { $0.visualTrial.saveEveryWindow = every }
        case .recordOwnWindows(let choice):
            try save { $0.ownWindows = choice }
        case .recordMoreOwnWindows(let more):
            try save { $0.ownWindowsMore = more }
        }
    }

    private static func end(ofMinutes minutes: Int, from now: Date) -> Date {
        now.addingTimeInterval(Double(minutes) * 60)
    }

    @discardableResult
    func pauseIfFirstLaunch(record: OnboardingRecord?) -> Bool {
        guard record == nil else { return true }
        do {
            try perform(.pause)
        } catch {
            return false
        }
        if state.control.isIncomplete { try? save { $0.useNewInstallDefaults() } }
        return true
    }

    func noticeFirstSave(in database: RecallDatabase) async {
        guard state.hasEverSaved == false else { return }
        let saved = await Task.detached { try? database.hasEverSaved() }.value
        guard saved == true, state.hasEverSaved == false else { return }
        update { $0.hasEverSaved = true }
    }

    func lookForEarlierHistory(
        in database: RecallDatabase,
        dataDirectory: URL,
        otherFolder: @escaping @Sendable () -> URL?,
        isCurrent: () -> Bool = { true }
    ) async {
        guard state.hasEverSaved == false, state.hasEarlierHistory != true else { return }
        let found = await Task.detached {
            try? OlderHistorySearch.finds(
                besides: database,
                in: dataDirectory,
                otherFolder: otherFolder()
            )
        }.value
        guard isCurrent(), state.hasEarlierHistory != found else { return }
        update { $0.learnEarlierHistory(found) }
    }

    func resumeIfTimedPauseEnded(now: Date = Date()) throws {
        guard try control.read().timedPauseIsOver(at: now) else { return }
        try save { saved in
            if saved.timedPauseIsOver(at: now) {
                saved.paused = false
            }
        }
    }

    func follow(_ watcher: RecordingObservation) {
        self.watcher = watcher
        controlChanged(watcher.initial)
    }

    func controlChanged(_ newState: RecordingState) {
        watcher?.recheckIfDifferent(from: newState)
        state.control = newState
        state.pausedUntil = newState.pausedUntil
        if state.recordChoice == .everyWindow, !newState.visualTrial.saveEveryWindow {
            forgetUnusedRecordChoice()
        }
        onChange(state)
    }

    func show(_ report: ScreenTextSource.Report) {
        switch report {
        case .captured(let outcome, let total):
            switch outcome {
            case .saved(let moment), .updated(let moment):
                state.lastScreenText = moment.updatedAt ?? moment.timestamp
                state.hasEverSaved = true
            default: break
            }
            state.lastTick = .recording
            state.momentCount = total
        case .paused:
            break
        case .needsPermission:
            state.lastTick = .needsPermission
        case .failed(let message):
            state.lastTick = .failed(message)
        }
        onChange(state)
    }

    func update(_ change: (inout MenuState) -> Void) {
        change(&state)
        onChange(state)
    }

    private func save(_ change: (inout RecordingState) -> Void) throws {
        do {
            controlChanged(try control.update(change))
        } catch let error as RecordingControlError where error.isPausedAnyway {
            controlChanged(control.currentOrPaused())
            onSave()
            throw error
        }
        onSave()
    }
}
