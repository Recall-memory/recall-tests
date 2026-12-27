import Foundation
import RecallCore

public enum AwayReason: String, CaseIterable, Sendable {
    case screenLocked = "screen locked"
    case screensaver = "screensaver running"
    case otherUser = "another user is active"
    case displayAsleep = "display asleep"
    case simulatedLock = "screen locked (simulated)"
    case darkWake = "awake without the display"

    public var stopsAudio: Bool { self != .displayAsleep }
}

public final class AwayGate: @unchecked Sendable {
    private let lock = NSLock()
    private var audioRevision = 0
    private var sleeping = false
    private var reasons: Set<AwayReason> = []

    public let early: EarlyStop?

    public init(early: EarlyStop? = nil) { self.early = early }

    @discardableResult
    public func set(_ reason: AwayReason, active: Bool) -> Bool {
        if reason == .screenLocked, !active { early?.unlocked() }
        lock.lock()
        defer { lock.unlock() }
        let before = (Self.screenStops(reasons), Self.audioStops(reasons))
        if active {
            reasons.insert(reason)
        } else {
            reasons.remove(reason)
        }
        let after = (Self.screenStops(reasons), Self.audioStops(reasons))
        if !before.1 && after.1 { audioRevision += 1 }
        return before != after
    }

    public var stopsAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        return Self.audioStops(reasons)
    }

    public var audioEpoch: Int? {
        lock.withLock { sleeping || Self.audioStops(reasons) ? nil : audioRevision }
    }

    func setSleeping(_ sleeping: Bool) {
        lock.withLock {
            if sleeping && !self.sleeping { audioRevision += 1 }
            self.sleeping = sleeping
        }
    }

    public var audioCheck: @Sendable () -> Bool {
        { [self] in
            early?.askSoon()
            return stopsAudio
        }
    }

    public var isAway: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !reasons.isEmpty
    }

    public var activeReasons: [AwayReason] {
        lock.lock()
        defer { lock.unlock() }
        return AwayReason.allCases.filter { reasons.contains($0) }
    }

    public func contains(_ reason: AwayReason) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reasons.contains(reason)
    }

    public func adjusted(_ state: RecordingState) -> RecordingState {
        var result = state
        lock.lock()
        defer { lock.unlock() }
        result.isAway = Self.audioStops(reasons)
        result.screenAway = state.screenAway || Self.screenStops(reasons)
        return result
    }

    private static func screenStops(_ reasons: Set<AwayReason>) -> Bool {
        !reasons.isEmpty
    }

    private static func audioStops(_ reasons: Set<AwayReason>) -> Bool {
        reasons.contains { $0.stopsAudio }
    }
}
