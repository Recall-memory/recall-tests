import Foundation
import RecallKit

@MainActor
final class UpdateHolds {
    enum Reason: String, CaseIterable, Sendable {
        case recording
        case clientRequest
        case userInteraction
        case onboarding
    }

    private var taken: [UUID: Reason] = [:]

    var active: [Reason] {
        let reasons = Set(taken.values)
        return Reason.allCases.filter { reasons.contains($0) }
    }

    func take(_ reason: Reason) -> UpdateHold {
        let id = UUID()
        taken[id] = reason
        return UpdateHold { [weak self] in self?.taken[id] = nil }
    }
}

@MainActor
final class UpdateHold {
    private var end: (() -> Void)?

    init(end: @escaping () -> Void) {
        self.end = end
    }

    var isHeld: Bool { end != nil }

    func release() {
        end?()
        end = nil
    }
}

enum UpdateWait: Equatable, Sendable {
    case held(UpdateHolds.Reason)
    case locked
    case inCall
    case onCall
    case backupRemoval
    case unsavedPause
    case unsavedRecordChoice
    case busy
    case startupFailed
    case settingsMissing
    case checkingClients
    case restartChoice
    case userActive
    case savingWayBack
    case noWayBack

    static let quietInput: TimeInterval = 90

    static func app(
        callMode: Bool,
        onCall: @autoclosure () -> Bool,
        savingCall: Bool,
        backupRemoval: Bool,
        libraryOpen: Bool,
        libraryFailed: Bool,
        workIdle: @autoclosure () -> Bool
    ) -> UpdateWait? {
        if callMode { return .inCall }
        if onCall() { return .onCall }
        if savingCall { return .held(.recording) }
        if backupRemoval { return .backupRemoval }
        guard libraryOpen else { return libraryFailed ? .startupFailed : .busy }
        return workIdle() ? nil : .busy
    }

    static func decide(
        requested: Bool,
        holds: [UpdateHolds.Reason],
        app: UpdateWait?,
        idle: TimeInterval,
        interacting: Bool
    ) -> UpdateWait? {
        if let hold = holds.first { return .held(hold) }
        if app == .startupFailed, requested { return nil }
        if let app { return app }
        if requested { return nil }
        return idle >= quietInput && !interacting ? nil : .userActive
    }

    static let longestGap: TimeInterval = 2 * 60

    static func needsAGap(
        appUpdate: Bool,
        waitingFor: UpdateWait?,
        localUpdate: Bool,
        sinceLastRound: TimeInterval?
    ) -> Bool {
        guard let sinceLastRound, (0..<longestGap).contains(sinceLastRound) else { return false }
        return localUpdate || appUpdate && [nil, .busy, .checkingClients].contains(waitingFor)
    }

    static func keepingPause(_ control: RecordingControl) -> UpdateWait? {
        control.holdsUnsavedPause ? .unsavedPause : nil
    }

    var explanation: String {
        switch self {
        case .held(.recording): "Waiting for Recall to finish saving or cleaning up recordings."
        case .held(.clientRequest): "Waiting for a connected app to finish its request."
        case .held(.userInteraction): "Waiting for you to answer an open Recall window."
        case .held(.onboarding): "Waiting for setup to finish."
        case .locked: "Waiting until this Mac is unlocked."
        case .inCall: "Waiting for call mode to end."
        case .onCall: "Waiting for your call to end."
        case .backupRemoval: "Waiting for a backup cleanup to finish."
        case .unsavedPause: "Waiting until Recall can save your pause."
        case .unsavedRecordChoice:
            "Waiting until Recall can save your choice in Settings → Recording."
        case .busy: "Waiting for Recall to finish background work."
        case .settingsMissing:
            "Waiting until Recall’s settings file, config.json, is back. Recall may restart soon after that, so check an older copy before you put it there."
        case .startupFailed:
            "Recall can’t install the downloaded update while its library is unavailable. Follow Recall’s steps for the library first. The update may install when Recall quits."
        case .checkingClients: "Checking that Recall is ready to restart."
        case .restartChoice:
            "Choose Update Now when it suits you. Otherwise it may install when you quit Recall."
        case .savingWayBack:
            "Keeping a copy of this version, in case the new one doesn’t start."
        case .noWayBack:
            "Recall couldn’t keep a checked copy of this version, so it hasn’t installed the update. If the disk is nearly full, free up some space. If that doesn’t help, download Recall again and replace this copy. Recall tries again every minute."
        case .userActive: "Will restart Recall after a short break from the keyboard and mouse."
        }
    }
}

struct UpdateClientWindow {
    private var quietSince: ContinuousClock.Instant?

    mutating func ready(busy: Bool, at now: ContinuousClock.Instant) -> Bool {
        if busy {
            quietSince = nil
            return false
        }
        guard let quietSince, now >= quietSince else {
            quietSince = now
            return false
        }
        return now - quietSince >= .milliseconds(350)
    }
}
