import Foundation
import OSLog
import RecallCore

public enum FrameDrop: String, CaseIterable, Comparable, Sendable {
    case filterChanging = "filter changing"
    case ownWindowUnchecked = "Recall window not checked"
    case unjudgedWindow = "window not judged yet"
    case windowAppeared = "window appeared"
    case settle = "filter settling"
    case holdFull = "hold full"
    case filterFailed = "filter update failed"
    case copyFailed = "copy failed"
    case savingBehind = "saving fell behind"
    case frontWindow = "private window in front"
    case browserAddressUnavailable = "browser address unavailable"
    case frontChanged = "front window changed"
    case unknownApp = "front app unidentified"
    case blockedApp = "blocked app in front"
    case blockedSite = "blocked site in front"
    case nothingToSee = "nothing to see"
    case away = "screen locked or asleep"

    static func front(_ reason: ExclusionReason) -> FrameDrop {
        switch reason {
        case .browserURLUnavailable: .browserAddressUnavailable
        case .frontWindowChanged: .frontChanged
        case .unidentifiedApp: .unknownApp
        case .blockedApp: .blockedApp
        case .blockedHost: .blockedSite
        case .privateWindow: .frontWindow
        }
    }

    public static func < (lhs: FrameDrop, rhs: FrameDrop) -> Bool {
        allCases.firstIndex(of: lhs) ?? 0 < allCases.firstIndex(of: rhs) ?? 0
    }
}

struct ScreenSurveyCounts: Equatable, Sendable {
    var enumerations = 0
    var startupFilters = 0
    var displayChecks = 0
    var filtersBuilt = 0
    var updatesAttempted = 0
    var updatesSucceeded = 0

    var line: String {
        "screen totals: window list attempts \(enumerations), startup filters \(startupFilters), "
            + "display checks \(displayChecks), refresh filters \(filtersBuilt), "
            + "updates attempted \(updatesAttempted), succeeded \(updatesSucceeded)"
    }
}

public struct FrameTally: Equatable, Sendable {
    public var received = 0
    public var held = 0
    public var released = 0
    public var askedFor = 0
    public var drops: [FrameDrop: Int] = [:]
    public var lastSurvey: Duration?
    public var longestSurvey: Duration?
    public var surveys = SurveyTimes()
    var surveyCounts: ScreenSurveyCounts?
    public var sharing = ShareTally()

    public init() {}

    public var dropped: Int { drops.values.reduce(0, +) }

    static func dropList(_ drops: [FrameDrop: Int]) -> String {
        drops.keys.sorted().compactMap { reason in
            drops[reason].flatMap { $0 > 0 ? "\($0) \(reason.rawValue)" : nil }
        }
        .joined(separator: ", ")
    }

    public var lines: [String] {
        frameLines + [sharing.line, surveyCounts?.line].compactMap(\.self)
    }

    private var frameLines: [String] {
        var frames = "frames: \(received) received, \(held) held, \(released) released"
        if askedFor > 0 { frames += ", \(askedFor) asked for" }
        let dropped = Self.dropList(drops)
        frames += dropped.isEmpty ? ", none dropped" : ", dropped \(dropped)"
        guard let lastSurvey, let longestSurvey else { return [frames] }
        var line =
            "filter surveys: last took \(Self.seconds(lastSurvey)), "
            + "longest \(Self.seconds(longestSurvey))"
        if let wait = surveys.longestWait {
            line += ", longest wait for one \(Self.seconds(wait))"
        }
        if let running = surveys.runningFor, running >= SurveyWatch.slow {
            let phase = surveys.runningPhase.map { " (\($0))" } ?? ""
            line += ", one running for \(Self.seconds(running))\(phase)"
        }
        return [frames, line]
    }

    static func seconds(_ duration: Duration) -> String {
        let value =
            Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.1f s", value)
    }
}

public final class FrameLedger: @unchecked Sendable, Equatable {
    public static let logInterval: Duration = .seconds(1)
    public static let sharingLogInterval: Duration = .seconds(60)

    private let lock = NSLock()
    private var tally = FrameTally()
    private let reportsSurveyCounts: Bool
    private var pendingReleased = 0
    private var pendingDrops: [FrameDrop: Int] = [:]
    private var lastLog: ContinuousClock.Instant?
    private var lastSharingLog: ContinuousClock.Instant?
    private var watchedSince: ContinuousClock.Instant?
    private var lastFrame: ContinuousClock.Instant?
    private let now: @Sendable () -> ContinuousClock.Instant
    public let surveys: SurveyWatch
    private let write: @Sendable (String) -> Void

    public init(
        reportsSurveyCounts: Bool = false,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        write: @escaping @Sendable (String) -> Void = FrameLedger.log
    ) {
        self.reportsSurveyCounts = reportsSurveyCounts
        self.now = now
        self.write = write
        surveys = SurveyWatch(name: "visual filter", now: now, write: write)
        if reportsSurveyCounts { tally.surveyCounts = ScreenSurveyCounts() }
    }

    public static func == (lhs: FrameLedger, rhs: FrameLedger) -> Bool {
        lhs === rhs
    }

    @Sendable public static func log(_ line: String) {
        Logger(subsystem: "io.github.harsha0912.recall", category: "visual").log(
            "\(line, privacy: .public)"
        )
    }

    func encoderSilent(for wait: Duration) {
        write("video not saved, the video encoder hasn't answered for \(wait.components.seconds) s")
    }

    func videoGivenUp(seconds: TimeInterval) {
        write(
            "video given up, the video encoder didn't answer, about \(Int(seconds.rounded())) s lost"
        )
    }

    public var snapshot: FrameTally {
        var found = lock.withLock { tally }
        found.surveys = surveys.snapshot
        return found
    }

    func received() {
        let time = now()
        lock.withLock {
            tally.received += 1
            lastFrame = time
        }
    }

    func watching() {
        let time = now()
        lock.withLock {
            watchedSince = time
            lastFrame = nil
        }
    }

    func quiet() -> Duration? {
        let time = now()
        return lock.withLock {
            (lastFrame ?? watchedSince).map { time - $0 }
        }
    }

    func held() {
        lock.withLock { tally.held += 1 }
    }

    func askedFor() {
        lock.withLock { tally.askedFor += 1 }
    }

    func released(_ count: Int) {
        guard count > 0 else { return }
        lock.withLock {
            tally.released += count
            pendingReleased += count
        }
        report()
    }

    func savedList(_ evidence: SegmentEvidence) {
        write("visual " + evidence.savedLine)
    }

    func judged(_ refusals: [ShareRefusal?]) {
        guard !refusals.isEmpty else { return }
        let time = now()
        let line: String? = lock.withLock {
            for refusal in refusals { tally.sharing.count(refusal) }
            if let lastSharingLog, time - lastSharingLog < Self.sharingLogInterval { return nil }
            lastSharingLog = time
            return tally.sharing.total
        }
        if let line { write("visual " + line) }
    }

    func dropped(_ reason: FrameDrop, count: Int = 1) {
        guard count > 0 else { return }
        lock.withLock {
            tally.drops[reason, default: 0] += count
            pendingDrops[reason, default: 0] += count
        }
        report()
    }

    func dropped(_ drops: [FrameDrop: Int]) {
        for (reason, count) in drops {
            dropped(reason, count: count)
        }
    }

    func countSurvey(_ record: (inout ScreenSurveyCounts) -> Void) {
        guard reportsSurveyCounts else { return }
        lock.withLock {
            if var counts = tally.surveyCounts {
                record(&counts)
                tally.surveyCounts = counts
            }
        }
    }

    func surveyTook(_ duration: Duration) {
        lock.withLock {
            tally.lastSurvey = duration
            tally.longestSurvey = max(tally.longestSurvey ?? duration, duration)
        }
    }

    func report() {
        let time = now()
        let line: String? = lock.withLock {
            guard pendingReleased > 0 || !pendingDrops.isEmpty else { return nil }
            if let lastLog, time - lastLog < Self.logInterval { return nil }
            lastLog = time
            var parts: [String] = []
            if pendingReleased > 0 { parts.append("\(pendingReleased) released") }
            let dropped = pendingDrops.values.reduce(0, +)
            if dropped > 0 {
                parts.append("\(dropped) dropped (\(FrameTally.dropList(pendingDrops)))")
            }
            pendingReleased = 0
            pendingDrops = [:]
            return "visual frames: " + parts.joined(separator: ", ")
        }
        if let line { write(line) }
    }
}
