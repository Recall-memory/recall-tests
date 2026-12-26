import Foundation

final class MeetingAudioPermission: @unchecked Sendable {
    private struct Ending {
        let generation: Int
        let app: ListedApp
        let privateWindows: Bool
        let through: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private var app: ListedApp?
    private var until: ContinuousClock.Instant?
    private var manual = true
    private var privateWindows = false
    private var suspended = false
    private var drainingManual: Int?
    private var ending: Ending?
    private var revision = 0
    private var approvedAt: ContinuousClock.Instant?
    private var confirmedAt: ContinuousClock.Instant?
    private var unclear = false
    private var mayWait = false
    private var blocked: Int32?
    static let longestOrdinaryStart: Duration = .seconds(3)
    static let lifetime: Duration = .milliseconds(2500)
    static let longestWait = AudioRecorder.longestUnclearCall + lifetime

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    private var end: ContinuousClock.Instant? {
        guard let until, mayWait, !manual, let confirmedAt, confirmedAt > until else { return until }
        return max(until, confirmedAt + Self.longestWait)
    }

    private func isValid(at instant: ContinuousClock.Instant) -> Bool {
        end.map { instant < $0 } == true
    }

    @discardableResult
    func renew(
        _ app: ListedApp,
        continuing: Bool = false,
        includingPrivateWindows: Bool = false,
        mayWait: Bool = false
    ) -> Bool {
        lock.withLock {
            guard !suspended else { return false }
            let instant = now()
            let current =
                self.app == app && isValid(at: instant)
                && privateWindows == includingPrivateWindows
            if continuing && (manual || !current) { return false }
            if !manual && !current {
                revision += 1
                approvedAt = instant
            }
            if !continuing { blocked = nil }
            self.app = app
            privateWindows = includingPrivateWindows
            until = instant + Self.lifetime
            confirmedAt = instant
            unclear = false
            self.mayWait = mayWait
            return true
        }
    }

    func waitUnclear(_ app: ListedApp) -> Bool {
        lock.withLock {
            let instant = now()
            guard !manual, !suspended, self.app == app, isValid(at: instant),
                let confirmedAt, instant - confirmedAt < AudioRecorder.longestUnclearCall
            else { return false }
            self.until = instant + Self.lifetime
            unclear = true
            return true
        }
    }

    func isBlocked(_ processID: Int32) -> Bool { lock.withLock { blocked == processID } }

    func refuseWait() {
        lock.withLock { mayWait = false }
    }

    var unclearSince: ContinuousClock.Instant? {
        lock.withLock {
            guard !manual, app != nil else { return nil }
            let hasLapsed = mayWait && until.map { now() >= $0 } == true
            return unclear || hasLapsed ? confirmedAt : nil
        }
    }

    @discardableResult
    func end(generation: Int? = nil, isBlockedSite: Bool = false) -> Bool {
        lock.withLock {
            if isBlockedSite, !manual, let generation {
                if let ending, ending.generation == generation {
                    blocked = ending.app.processID
                } else if generation == revision, let app {
                    blocked = app.processID
                }
            }
            var ended = false
            if generation == nil || ending?.generation == generation {
                ended = ending != nil
                ending = nil
            }
            if let generation, manual || revision != generation { return ended }
            if !manual, app != nil {
                revision += 1
                ended = true
            }
            app = nil
            until = nil
            return ended
        }
    }

    func finish() -> Int? {
        lock.withLock {
            guard !manual, !suspended, let app, isValid(at: now()), let confirmedAt
            else { return nil }
            let generation = revision
            ending = Ending(
                generation: generation,
                app: app,
                privateWindows: privateWindows,
                through: confirmedAt
            )
            revision += 1
            self.app = nil
            self.until = nil
            return generation
        }
    }

    func closeEnding(generation: Int) {
        lock.withLock {
            if ending?.generation == generation { ending = nil }
        }
    }

    func endingThrough(generation: Int) -> ContinuousClock.Instant? {
        lock.withLock { ending?.generation == generation ? ending?.through : nil }
    }

    var isEnding: Bool { lock.withLock { ending != nil } }

    func setSuspended(_ suspended: Bool, discarding: Bool) {
        lock.withLock {
            if suspended && !self.suspended {
                revision += 1
                app = nil
                until = nil
            }
            if discarding { drainingManual = nil }
            if suspended || discarding { ending = nil }
            self.suspended = suspended
        }
    }

    func beginBuffering(generation: Int) {
        lock.withLock {
            guard manual, !suspended, generation == revision else { return }
            drainingManual = generation
        }
    }

    func endBuffering(generation: Int) {
        lock.withLock {
            if drainingManual == generation { drainingManual = nil }
        }
    }

    func discardManualBuffer(generation: Int) {
        lock.withLock {
            guard manual, drainingManual == generation else { return }
            drainingManual = nil
            if revision == generation {
                revision += 1
                app = nil
                until = nil
            }
        }
    }

    func allowsManualTail(_ generation: Int) -> Bool {
        lock.withLock { drainingManual == generation }
    }

    func useManual(_ enabled: Bool) {
        lock.withLock {
            if manual != enabled {
                drainingManual = nil
                ending = nil
                revision += 1
            }
            manual = enabled
        }
    }

    var generation: Int { lock.withLock { revision } }
    var isManual: Bool { lock.withLock { manual } }
    var remaining: Duration? {
        lock.withLock {
            guard let end else { return nil }
            let remaining = end - now()
            return remaining > .zero ? remaining : nil
        }
    }

    var approvedApp: ListedApp? {
        lock.withLock {
            guard isValid(at: now()) else { return nil }
            return app
        }
    }

    func startedLate(_ generation: Int) -> Bool {
        lock.withLock {
            guard !manual, generation == revision, let approvedAt else { return false }
            return now() - approvedAt > Self.longestOrdinaryStart
        }
    }

    func app(for generation: Int) -> ListedApp? {
        lock.withLock {
            if let ending, ending.generation == generation { return ending.app }
            guard generation == revision, isValid(at: now()) else { return nil }
            return app
        }
    }

    func includesPrivateWindows(_ generation: Int) -> Bool {
        lock.withLock {
            if let ending, ending.generation == generation { return ending.privateWindows }
            guard !manual, app != nil, generation == revision, isValid(at: now())
            else { return false }
            return privateWindows
        }
    }

    func allows(_ generation: Int, ending: Bool = false) -> Bool {
        lock.withLock {
            if ending { return self.ending?.generation == generation }
            guard !suspended, generation == revision else { return false }
            return manual || (app != nil && isValid(at: now()))
        }
    }
}
