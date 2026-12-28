import Foundation

public final class OwnWindows: @unchecked Sendable {
    public static let shared = OwnWindows()
    public static let longestWait: Duration = .seconds(4)
    static let longestTail: TimeInterval = 2

    private struct Shown {
        var windowID: UInt32
        var token: UUID
        var since: ContinuousClock.Instant
        var approved = false
        var streams = false
        var isProven = true
    }

    private let lock = NSLock()
    private var shown: Shown?
    private var seen: [UUID: [UInt32: Date]] = [:]
    private var seenOrder: [UUID] = []
    private var approvals: [Approval] = []

    private struct Approval {
        var token: UUID
        var start: ContinuousClock.Instant
        var end: ContinuousClock.Instant?
        var isProven: Bool
    }
    private var changed: (@Sendable () -> Void)?
    private var saved: (@Sendable (UUID) -> [UUID])?
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    public func lookUpCopies(_ saved: (@Sendable (UUID) -> [UUID])?) {
        lock.withLock { self.saved = saved }
    }

    public func show(_ windowID: UInt32, as token: UUID) {
        lock.withLock {
            let streams = shown.map { $0.windowID == windowID && $0.streams } ?? false
            endApprovalLocked()
            shown = Shown(windowID: windowID, token: token, since: now(), streams: streams)
        }
    }

    private func endApprovalLocked() {
        guard let last = approvals.last, last.end == nil else { return }
        approvals[approvals.count - 1].end = now()
    }

    @discardableResult
    public func approve(_ token: UUID, isProven: Bool) -> Bool {
        let tell: (@Sendable () -> Void)?? = lock.withLock {
            guard let current = shown, current.token == token else { return .none }
            let staysProven = isProven && current.isProven
            if !staysProven {
                shown?.isProven = false
                for index in approvals.indices where approvals[index].token == token {
                    approvals[index].isProven = false
                }
            }
            guard !current.approved else { return .some(nil) }
            shown?.approved = true
            approvals.append(Approval(token: token, start: now(), isProven: staysProven))
            if approvals.count > 256 { approvals.removeFirst() }
            shown?.streams = true
            return .some(changed)
        }
        guard let tell else { return false }
        tell?()
        return true
    }

    public func hold(_ token: UUID) {
        lock.withLock {
            guard shown?.token == token else { return }
            endApprovalLocked()
            shown?.approved = false
            shown?.since = now()
        }
    }

    public func leaveOut(_ token: UUID) {
        let tell: (@Sendable () -> Void)? = lock.withLock {
            guard shown?.token == token else { return nil }
            endApprovalLocked()
            let streamed = shown?.streams == true
            shown = nil
            return streamed ? changed : nil
        }
        tell?()
    }

    public func clear() {
        let tell: (@Sendable () -> Void)? = lock.withLock {
            endApprovalLocked()
            let streamed = shown?.streams == true
            shown = nil
            return streamed ? changed : nil
        }
        tell?()
    }

    func onChange(_ changed: (@Sendable () -> Void)?) {
        lock.withLock { self.changed = changed }
    }

    struct Approved: Equatable, Sendable {
        var windowID: UInt32
        var token: UUID
        var since: ContinuousClock.Instant
        var isProven: Bool
    }

    func approved() -> Approved? {
        lock.withLock {
            guard let shown, shown.approved, let last = approvals.last, last.end == nil,
                last.token == shown.token
            else { return nil }
            return Approved(
                windowID: shown.windowID,
                token: shown.token,
                since: last.start,
                isProven: shown.isProven
            )
        }
    }

    package func isApproved(_ windowID: UInt32) -> Bool { admitted(windowID) != nil }

    package func approvedToken(_ windowID: UInt32) -> UUID? { admitted(windowID) }

    func admitted(_ windowID: UInt32) -> UUID? {
        lock.withLock {
            guard let shown, shown.windowID == windowID, shown.approved else { return nil }
            return shown.token
        }
    }

    package func isKnownUnproven(_ token: UUID) -> Bool {
        lock.withLock { shown?.token == token && shown?.isProven == false }
    }

    package func isProven(_ token: UUID) -> Bool {
        lock.withLock { approvals.last { $0.token == token }?.isProven ?? false }
    }

    func wasApproved(
        _ token: UUID,
        at drawn: ContinuousClock.Instant,
        untilNow: Bool = false
    ) -> Bool {
        lock.withLock {
            approvals.contains { approval in
                guard approval.token == token, approval.start <= drawn else { return false }
                return approval.end.map { !untilNow && drawn < $0 } ?? true
            }
        }
    }

    func streamed(among windows: [ScreenWindow], ownProcessID: Int32) -> [UInt32: UUID] {
        let current: Shown? = lock.withLock {
            guard let shown, shown.streams,
                shown.approved || now() - shown.since < Self.longestWait
            else { return nil }
            return shown
        }
        guard let current else { return [:] }
        let own = windows.filter { $0.processID == ownProcessID && $0.isOnScreen }
        guard let window = own.first(where: { $0.windowID == current.windowID }),
            !own.contains(where: {
                $0.windowID != window.windowID && $0.frame.intersects(window.frame)
            })
        else { return [:] }
        return [current.windowID: current.token]
    }

    func saw(_ token: UUID, on displayID: UInt32, at time: Date) {
        lock.withLock {
            if seen[token] == nil { seenOrder.append(token) }
            seen[token, default: [:]][displayID] = time
            while seenOrder.count > 256 { seen[seenOrder.removeFirst()] = nil }
        }
    }

    func lastSaw(_ token: UUID, on displayID: UInt32) -> Date? {
        lock.withLock { seen[token]?[displayID] }
    }

    package func copies(of token: UUID) -> [UUID] {
        lock.withLock { saved }?(token) ?? []
    }
}
