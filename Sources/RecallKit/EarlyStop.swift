import Foundation

public final class EarlyStop: @unchecked Sendable {
    public typealias Moment = ContinuousClock.Instant

    private struct Stretch {
        let from: Moment
        var until: Moment?

        func contains(_ moment: Moment) -> Bool {
            moment >= from && until.map { moment < $0 } ?? true
        }
    }

    static let askAgainAfter: Duration = .milliseconds(100)
    static let remembered: Duration = .seconds(600)

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "io.github.harsha0912.recall.early-stop")
    private let now: @Sendable () -> Moment
    private let readsLocked: @Sendable () -> Bool?
    private var asleep: [Stretch] = []
    private var locked: [Stretch] = []
    private var lastAsked: Moment?
    private var isAsking = false

    public init(
        now: @escaping @Sendable () -> Moment = { .now },
        readsLocked: @escaping @Sendable () -> Bool?
    ) {
        self.now = now
        self.readsLocked = readsLocked
    }

    package static func isLocked(in session: [String: Any]?) -> Bool? {
        guard let session else { return nil }
        return session["CGSSessionScreenIsLocked"] as? Bool == true
    }

    public func sleepBegan() { lock.withLock { begin(&asleep, at: now()) } }

    public func sleepEnded() { lock.withLock { end(&asleep, at: now()) } }

    func unlocked() {
        lock.withLock {
            let moment = now()
            lastAsked = moment
            end(&locked, at: moment)
        }
    }

    var isLockNoted: Bool { lock.withLock { Self.isOpen(locked) } }

    public var isAsleep: Bool { lock.withLock { Self.isOpen(asleep) } }

    public var isClosed: Bool {
        if isAsleep { return true }
        ask()
        return lock.withLock { Self.isOpen(asleep) || Self.isOpen(locked) }
    }

    public func refuses(_ heard: Moment) -> Bool {
        askSoon()
        return lock.withLock { (asleep + locked).contains { $0.contains(heard) } }
    }

    func askSoon() {
        let asks = lock.withLock {
            guard !isAsking, lastAsked.map({ now() - $0 >= Self.askAgainAfter }) ?? true
            else { return false }
            isAsking = true
            return true
        }
        guard asks else { return }
        queue.async { [self] in
            ask()
            lock.withLock { isAsking = false }
        }
    }

    private func ask() {
        let asked = now()
        guard let isLocked = readsLocked() else { return }
        lock.withLock {
            guard lastAsked.map({ $0 <= asked }) ?? true else { return }
            lastAsked = asked
            if isLocked { begin(&locked, at: asked) } else { end(&locked, at: now()) }
        }
    }

    private func begin(_ stretches: inout [Stretch], at moment: Moment) {
        guard !Self.isOpen(stretches) else { return }
        stretches.removeAll { $0.until.map { moment - $0 > Self.remembered } ?? false }
        stretches.append(Stretch(from: moment))
    }

    private func end(_ stretches: inout [Stretch], at moment: Moment) {
        guard Self.isOpen(stretches) else { return }
        stretches[stretches.count - 1].until = moment
    }

    private static func isOpen(_ stretches: [Stretch]) -> Bool {
        stretches.last.map { $0.until == nil } ?? false
    }
}
