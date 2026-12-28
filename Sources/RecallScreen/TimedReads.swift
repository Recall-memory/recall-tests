import Foundation

final class TimedReads: @unchecked Sendable {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        var value: Value? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "recall.app-files", qos: .userInteractive)
    private let longest: Duration
    private var began: ContinuousClock.Instant?

    init(longest: Duration = .milliseconds(100)) { self.longest = longest }

    func answer<Value: Sendable>(_ read: @escaping @Sendable () -> Value) -> Value? {
        let isStuck = lock.withLock {
            began.map { ContinuousClock.now - $0 > longest } ?? false
        }
        guard !isStuck else { return nil }
        let box = Box<Value>()
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            lock.withLock { began = .now }
            box.value = read()
            lock.withLock { began = nil }
            done.signal()
        }
        let seconds = longest / .seconds(1)
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        return box.value
    }
}
