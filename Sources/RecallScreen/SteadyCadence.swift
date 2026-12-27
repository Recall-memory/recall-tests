import Foundation

public struct SteadyCounts: Equatable, Sendable {
    public enum Skip: String, CaseIterable, Sendable {
        case pending, asleep, blank, suspended, stopped, noTicket
    }

    public enum Failure: String, CaseIterable, Sendable {
        case error, slow, lost, filterChanged, format
    }

    public var slots = 0
    public var stream = 0
    public var extra = 0
    public var snapshots = 0
    public var idle = 0
    public var skipped: [Skip: Int] = [:]
    public var failed: [Failure: Int] = [:]
    public var longestGap: Duration = .zero

    public init() {}

    public var fresh: Int { stream + snapshots }

    public mutating func add(_ other: SteadyCounts) {
        slots += other.slots
        stream += other.stream
        extra += other.extra
        snapshots += other.snapshots
        idle += other.idle
        skipped.merge(other.skipped, uniquingKeysWith: +)
        failed.merge(other.failed, uniquingKeysWith: +)
        longestGap = max(longestGap, other.longestGap)
    }

    public var line: String {
        let gap =
            Double(longestGap.components.seconds)
            + Double(longestGap.components.attoseconds) / 1e18
        var parts = [
            "steady 1/s: \(slots) slots, \(fresh) fresh (\(stream) stream, \(snapshots) filled)",
            "\(extra) extra stream frames",
            "\(idle) idle reports",
        ]
        let skips = Skip.allCases.compactMap { skip in
            skipped[skip].map { "\($0) \(skip.rawValue)" }
        }
        if !skips.isEmpty { parts.append("skipped " + skips.joined(separator: ", ")) }
        let failures = Failure.allCases.compactMap { failure in
            failed[failure].map { "\($0) \(failure.rawValue)" }
        }
        if !failures.isEmpty { parts.append("failed " + failures.joined(separator: ", ")) }
        parts.append("longest gap \(gap.formatted(.number.precision(.fractionLength(1)))) s")
        return parts.joined(separator: ", ")
    }
}

struct SteadyCadence: Sendable {
    typealias Instant = ContinuousClock.Instant

    enum StreamStatus: Sendable {
        case fresh, idle, blank, suspended, stopped, other
    }

    static let period: Duration = .seconds(1)
    static let spacing: Duration = .milliseconds(Int(FrameKeeper.steadyShortestGap * 1_000))
    static let streamGrace: Duration = .milliseconds(150)
    static let slowest: Duration = .milliseconds(150)
    static let lost: Duration = .seconds(2)
    static let margin: Duration = .milliseconds(25)
    static let mostAbandoned = 3
    static let mostOutstanding = 8
    static let firstProbe: Duration = .seconds(60)

    private let startedAt: Instant
    private(set) var due: Instant
    private var lastFresh: Instant?
    private var lastStream: Instant?
    private var lastStatus = StreamStatus.other
    private var inFlight: (token: Int, at: Instant, filter: Int)?
    private var abandoned: [Int: Instant] = [:]
    private var denied = false
    private var tokens = 0
    private var counts = SteadyCounts()

    init(startedAt: Instant) {
        self.startedAt = startedAt
        due = startedAt + Self.period
    }

    mutating func streamReported(_ status: StreamStatus, at now: Instant) {
        lastStatus = status
        switch status {
        case .fresh:
            lastStream = now
            guard lastFresh.map({ now - $0 >= Self.spacing }) ?? true else {
                counts.extra += 1
                return
            }
            freshFrame(at: now)
            counts.stream += 1
            due = now + Self.period + Self.streamGrace
        case .idle:
            counts.idle += 1
        case .blank, .suspended, .stopped, .other:
            break
        }
    }

    mutating func tick(at now: Instant, displayAsleep: Bool, filter: Int = 0) -> Int? {
        guard now >= due else { return nil }
        if let lastFresh, now - lastFresh < Self.spacing + Self.margin {
            due = lastFresh + Self.spacing + Self.margin
            return nil
        }
        due += Self.period
        if due <= now { due = now + Self.period }
        let status = lastStatus
        lastStatus = .other
        if let request = inFlight {
            guard now - request.at >= Self.lost, mayAbandon(at: now) else {
                return skip(.pending)
            }
            abandoned[request.token] = now
            inFlight = nil
            counts.failed[.lost, default: 0] += 1
            LossDiary.shared.note(.failed, SteadyCounts.Failure.lost.rawValue, at: now)
        }
        if displayAsleep { return skip(.asleep) }
        switch status {
        case .blank: return skip(.blank)
        case .suspended: return skip(.suspended)
        case .stopped: return skip(.stopped)
        case .fresh, .idle, .other: break
        }
        tokens += 1
        inFlight = (tokens, now, filter)
        return tokens
    }

    mutating func withdraw(_ token: Int) {
        guard inFlight?.token == token else { return }
        inFlight = nil
        denied = true
        counts.skipped[.noTicket, default: 0] += 1
    }

    mutating func takeDenial() -> Bool {
        defer { denied = false }
        return denied
    }

    mutating func snapshotFinished(
        _ token: Int,
        at now: Instant,
        filter: Int = 0,
        failure: SteadyCounts.Failure?
    ) -> Bool {
        guard let request = inFlight, request.token == token else {
            abandoned[token] = nil
            return false
        }
        inFlight = nil
        let outcome =
            failure
            ?? (now - request.at > Self.slowest
                ? .slow : request.filter != filter ? .filterChanged : nil)
        if let outcome {
            counts.failed[outcome, default: 0] += 1
            LossDiary.shared.note(.failed, outcome.rawValue, at: request.at)
            return false
        }
        if let lastStream, lastStream >= request.at {
            counts.extra += 1
            return false
        }
        freshFrame(at: request.at)
        counts.snapshots += 1
        return true
    }

    func report(at now: Instant) -> SteadyCounts {
        var report = counts
        report.slots = Int((now - startedAt) / Self.period)
        report.longestGap = max(report.longestGap, now - (lastFresh ?? startedAt))
        return report
    }

    private func mayAbandon(at now: Instant) -> Bool {
        guard abandoned.count >= Self.mostAbandoned else { return true }
        guard abandoned.count < Self.mostOutstanding,
            let latest = abandoned.values.max()
        else { return false }
        return now - latest >= Self.firstProbe * (1 << (abandoned.count - Self.mostAbandoned))
    }

    private mutating func skip(_ reason: SteadyCounts.Skip) -> Int? {
        counts.skipped[reason, default: 0] += 1
        LossDiary.shared.note(.failed, reason.rawValue)
        return nil
    }

    private mutating func freshFrame(at now: Instant) {
        counts.longestGap = max(counts.longestGap, now - (lastFresh ?? startedAt))
        lastFresh = now
    }
}
