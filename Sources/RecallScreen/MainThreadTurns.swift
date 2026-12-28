import CoreFoundation
import Foundation

struct MainThreadTurns: Sendable {
    typealias Instant = ContinuousClock.Instant

    static let longestTurn: Duration = .milliseconds(100)

    static let shortestRest: Duration = .milliseconds(5)

    private var working: Instant
    private var resting: Instant?

    init(from start: Instant) { working = start }

    mutating func reached(_ activity: CFRunLoopActivity, at time: Instant) -> Duration? {
        if let resting, time - resting >= Self.shortestRest { working = time }
        resting = activity == .beforeWaiting ? time : nil
        let spent = time - working
        guard spent > Self.longestTurn else { return nil }
        working = time
        return spent
    }
}

final class MainThreadWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var turns = MainThreadTurns(from: .now)
    private var observers: [CFRunLoopObserver] = []

    init(
        on runLoop: CFRunLoop = CFRunLoopGetMain(),
        onStall: @escaping @Sendable (Duration) -> Void
    ) {
        let first: CFRunLoopActivity = [.beforeTimers, .afterWaiting]
        let last: CFRunLoopActivity = .beforeWaiting
        for (activities, order) in [(first, CFIndex.min), (last, CFIndex.max)] {
            let observer = CFRunLoopObserverCreateWithHandler(
                nil,
                activities.rawValue,
                true,
                order
            ) { [weak self] _, activity in
                guard let self else { return }
                let spent = lock.withLock { self.turns.reached(activity, at: .now) }
                if let spent { onStall(spent) }
            }
            guard let observer else { continue }
            observers.append(observer)
            CFRunLoopAddObserver(runLoop, observer, .commonModes)
        }
    }

    func stop() {
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers = []
    }

    deinit { stop() }
}
