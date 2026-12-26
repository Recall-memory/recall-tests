import Foundation
import RecallCore
import RecallKit

actor LifecycleSource: CaptureSource {
    nonisolated let name: String
    private(set) var events: [String] = []
    private(set) var lastApplied: RecordingState?
    private var holds: Set<String> = []
    private var entered: Set<String> = []
    private var enteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var releases: [String: CheckedContinuation<Void, Never>] = [:]

    init(name: String = "Fake") {
        self.name = name
    }

    func start() async throws {
        events.append("start")
        await holdIfAsked("start")
    }

    func stop() async {
        events.append("stop")
        await holdIfAsked("stop")
    }

    func apply(_ state: RecordingState) async {
        lastApplied = state
        events.append(state.isStopped ? "stopped" : "recording")
    }

    private var line = "fine"

    func say(_ line: String) { self.line = line }

    func statusLine() async -> String { line }

    func holdNextStop() { hold("stop") }

    func holdNextStart() { hold("start") }

    func waitUntilStopIsEntered() async { await waitUntilEntered("stop") }

    func waitUntilStartIsEntered() async { await waitUntilEntered("start") }

    func releaseStop() { release("stop") }

    func releaseStart() { release("start") }

    func count(_ event: String) -> Int { events.filter { $0 == event }.count }

    private func hold(_ step: String) {
        holds.insert(step)
        entered.remove(step)
    }

    private func holdIfAsked(_ step: String) async {
        guard holds.contains(step) else { return }
        holds.remove(step)
        entered.insert(step)
        enteredWaiters.removeValue(forKey: step)?.resume()
        await withCheckedContinuation { releases[step] = $0 }
    }

    private func waitUntilEntered(_ step: String) async {
        guard !entered.contains(step) else { return }
        await withCheckedContinuation { enteredWaiters[step] = $0 }
    }

    private func release(_ step: String) {
        holds.remove(step)
        releases.removeValue(forKey: step)?.resume()
    }
}

@MainActor
final class FakeSystem: SystemStateSource {
    var seen = SessionProbe.unlocked
    private var deliver: ((SystemEvent, SleepAcknowledgement?) -> Void)?

    func start(deliver: @escaping @MainActor (SystemEvent, SleepAcknowledgement?) -> Void) {
        self.deliver = deliver
    }

    func stop() { deliver = nil }

    func probe() -> SessionProbe { seen }

    func send(_ event: SystemEvent, acknowledge: SleepAcknowledgement? = nil) {
        deliver?(event, acknowledge)
    }
}

final class ManualDeadline: @unchecked Sendable {
    private struct Waiter {
        let seconds: TimeInterval
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var waiters: [UUID: Waiter] = [:]
    private var cancelled: Set<UUID> = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    var pending: [TimeInterval] { lock.withLock { waiters.values.map(\.seconds).sorted() } }

    func wait(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (early, arrived) = lock.withLock {
                    () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    if cancelled.remove(id) != nil { return (true, []) }
                    waiters[id] = Waiter(seconds: seconds, continuation: continuation)
                    defer { arrivals = [] }
                    return (false, arrivals)
                }
                if early { continuation.resume(throwing: CancellationError()) }
                arrived.forEach { $0.resume() }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> Waiter? in
                guard let waiter = waiters.removeValue(forKey: id) else {
                    cancelled.insert(id)
                    return nil
                }
                return waiter
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func fire(_ seconds: TimeInterval) async {
        while true {
            let due = lock.withLock { () -> [Waiter]? in
                let matching = waiters.filter { $0.value.seconds == seconds }
                guard !matching.isEmpty else { return nil }
                matching.keys.forEach { waiters.removeValue(forKey: $0) }
                return Array(matching.values)
            }
            if let due {
                due.forEach { $0.continuation.resume() }
                return
            }
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> Bool in
                    if waiters.values.contains(where: { $0.seconds == seconds }) { return true }
                    arrivals.append(continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        }
    }

    func fireAll() {
        let all = lock.withLock { () -> [Waiter] in
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        all.forEach { $0.continuation.resume() }
    }
}

final class Signal: Sendable {
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    func send() { continuation.yield() }

    func next() async {
        for await _ in stream { return }
    }
}

final class MemoryLockCheckStore: LockCheckStore {
    var saved: LockCheckCalibration?
    private(set) var writes = 0

    init(_ saved: LockCheckCalibration? = nil) {
        self.saved = saved
    }

    func read() -> LockCheckCalibration? { saved }

    func write(_ calibration: LockCheckCalibration?) {
        saved = calibration
        writes += 1
    }
}

final class FakeBuild: SystemBuildSource {
    var current: String?

    init(_ current: String? = "25A100") {
        self.current = current
    }

    func build() -> String? { current }
}

@MainActor
struct LifecycleRig {
    let folder: URL
    let gate = AwayGate()
    let control: RecordingControl
    let source = LifecycleSource()
    let other = LifecycleSource(name: "Other")
    let system = FakeSystem()
    let deadline = ManualDeadline()
    let lockStore: MemoryLockCheckStore
    let builds: FakeBuild
    let coordinator: LifecycleCoordinator

    init(
        lockStore: MemoryLockCheckStore = MemoryLockCheckStore(),
        builds: FakeBuild = FakeBuild(),
        setUp: (RecordingControl) throws -> Void = { _ in }
    ) throws {
        self.lockStore = lockStore
        self.builds = builds
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-lifecycle-tests-\(UUID().uuidString)")
        control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        try setUp(control)
        let deadline = deadline
        coordinator = LifecycleCoordinator(
            gate: gate,
            control: control,
            lockCheckStore: lockStore,
            builds: builds,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            wait: { try await deadline.wait($0) }
        )
        coordinator.sources = LiveSources(
            sources: [
                AwayAwareSource(wrapping: source, gate: gate),
                AwayAwareSource(wrapping: other, gate: gate),
            ],
            stopWait: { try await deadline.wait($0) }
        )
        coordinator.attach(system)
    }

    func started() async {
        coordinator.startSources()
        await coordinator.idle()
    }

    func send(_ event: SystemEvent, acknowledge: SleepAcknowledgement? = nil) async {
        system.send(event, acknowledge: acknowledge)
        await coordinator.idle()
    }

    func finish() async {
        deadline.fireAll()
        coordinator.stopSources()
        await coordinator.idle()
        deadline.fireAll()
        try? FileManager.default.removeItem(at: folder)
    }
}
