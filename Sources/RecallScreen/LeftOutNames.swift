import AppKit
import Darwin
import Foundation

final class LeftOutNames: @unchecked Sendable {
    static let memory: Duration = .seconds(60)
    static let stay: Duration = .seconds(15)
    static let anyName = "*"

    private struct Member {
        var names: Set<String>
        var started: UInt64?
        var learned: ContinuousClock.Instant
        var noted: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var members: [Int32: Member] = [:]
    private var shown: [Int32: ContinuousClock.Instant] = [:]
    private var streamed: Set<String> = []
    private var surveyed: Set<Int32> = []
    private var replaced: Set<Int32> = []
    private var lastSettled: ContinuousClock.Instant?
    private var identified: Set<Int32> = []
    private var traces: [Int32: [ProgramTrace]] = [:]
    private var followed: [Int32: ContinuousClock.Instant] = [:]
    private var maybe: [Int32: Set<String>] = [:]
    private var answers: [Int32: (started: UInt64, id: ProgramID)] = [:]
    private var kept: Set<String> = []
    private var lastOut: [String: ContinuousClock.Instant] = [:]
    private let lingers: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        lingers: Duration = LeftOutNames.stay,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.lingers = lingers
        self.now = now
    }

    func surveyed(
        leftOut: [Int32: Set<String>],
        living others: Set<Int32>,
        started: [Int32: UInt64],
        since: ContinuousClock.Instant
    ) {
        let time = now()
        lock.withLock {
            surveyed = others.union(leftOut.keys)
            for processID in others {
                guard let member = members[processID], member.learned < since
                else { continue }
                if member.started == started[processID] {
                    members[processID] = nil
                } else {
                    replaced.insert(processID)
                }
            }
            for (processID, names) in leftOut {
                let earlier = members[processID]
                let isSame = earlier?.started == started[processID]
                members[processID] = Member(
                    names: isSame ? names : names.union(earlier?.names ?? []),
                    started: started[processID],
                    learned: time,
                    noted: time
                )
            }
        }
    }

    var time: ContinuousClock.Instant { now() }

    func learned(since time: ContinuousClock.Instant) -> Set<Int32> {
        lock.withLock { Set(members.filter { $0.value.learned >= time }.keys) }
    }

    func looked(leftOut: [Int32: Set<String>], started: [Int32: UInt64]) {
        let time = now()
        lock.withLock {
            for (processID, names) in leftOut {
                members[processID] = Member(
                    names: names.union(members[processID]?.names ?? []),
                    started: started[processID],
                    learned: time,
                    noted: time
                )
            }
        }
    }

    func saw(_ processIDs: Set<Int32>) {
        let time = now()
        lock.withLock {
            for processID in processIDs {
                shown[processID] = time
                members[processID]?.noted = time
            }
        }
    }

    func unknown(among processIDs: Set<Int32>) -> Set<Int32> {
        lock.withLock {
            identified.formIntersection(processIDs.union(traces.keys))
            return processIDs.subtracting(surveyed).subtracting(identified)
        }
    }

    func follow(_ trace: ProgramTrace, of processID: Int32) {
        let time = now()
        lock.withLock {
            identified.insert(processID)
            traces[processID, default: []].add(trace)
            followed[processID] = time
        }
    }

    var unresolved: [ProgramTrace] { lock.withLock { traces.values.flatMap(\.self) } }

    func resolved(
        _ answers: [ProgramTrace],
        leftOut: [Int32: Set<String>],
        maybe unclear: [Int32: Set<String>]
    ) {
        let started = answers.reduce(into: [Int32: UInt64]()) {
            guard let own = $1.steps.first else { return }
            $0[own.processID] = own.started
        }
        looked(leftOut: leftOut, started: started)
        lock.withLock {
            maybe.merge(unclear) { $0.union($1) }
            for (processID, waiting) in traces {
                let left = waiting.filter { !answers.contains($0) }
                traces[processID] = left.isEmpty ? nil : left
            }
        }
    }

    func mayShow(_ processIDs: Set<Int32>, among streamed: Set<String>) -> Bool {
        guard !processIDs.isEmpty, !streamed.isEmpty else { return false }
        return lock.withLock {
            !processIDs.isDisjoint(with: traces.keys)
                || !names(of: processIDs).isDisjoint(with: streamed)
                || processIDs.contains {
                    let names = maybe[$0] ?? []
                    return names.contains(Self.anyName) || !names.isDisjoint(with: streamed)
                }
        }
    }

    func streams(_ names: Set<String>) {
        lock.withLock { streamed = names }
    }

    func leftOut(showing visible: Set<Int32>) -> Set<String> {
        let time = now()
        return lock.withLock {
            let current = names(of: visible)
                .union(names(of: shown.keys).intersection(streamed))
            for (processID, seen) in shown {
                for name in names(of: [processID])
                where lastOut[name] != nil || current.contains(name) {
                    lastOut[name] = max(lastOut[name] ?? seen, seen)
                }
            }
            lastOut = lastOut.filter {
                current.contains($0.key) || $0.value + lingers > time
            }
            return Set(lastOut.keys).union(current)
        }
    }

    func keepsOut(_ names: Set<String>) {
        lock.withLock { kept = names }
    }

    var untilBack: Duration? {
        let time = now()
        return lock.withLock {
            lastOut.filter { kept.contains($0.key) }.values
                .map { max($0 + lingers - time, .milliseconds(50)) }.min()
        }
    }

    func programID(
        of processID: Int32,
        started: UInt64?,
        registered: (Int32) -> String?,
        look: (Int32) -> ProgramID
    ) -> ProgramID {
        if let bundleID = registered(processID) { return .known(bundleID) }
        guard let started else { return look(processID) }
        if let known = lock.withLock({ answers[processID] }), known.started == started,
            known.id != .none
        {
            return known.id
        }
        let found = look(processID)
        return lock.withLock {
            if found == .unreadable, let known = answers[processID], known.started == started {
                return known.id
            }
            if found != .unreadable { answers[processID] = (started, found) }
            return found
        }
    }

    func settled(before time: ContinuousClock.Instant) {
        lock.withLock {
            shown = shown.filter { $0.value >= time }
            followed = followed.filter { processID, seen in
                let limit = surveyed.contains(processID) ? time : lastSettled
                return limit.map { seen >= $0 } ?? true || traces[processID] != nil
            }
            lastSettled = time
            answers = answers.filter { surveyed.contains($0.key) }
            for processID in replaced { members[processID] = nil }
            replaced = []
            maybe = maybe.filter { followed[$0.key] != nil }
            let earlier = Set(members.keys)
            members = members.filter {
                $0.value.noted + Self.memory >= time || shown[$0.key] != nil
            }
            identified.subtract(earlier.subtracting(members.keys))
        }
    }

    private func names(of processIDs: some Sequence<Int32>) -> Set<String> {
        processIDs.reduce(into: []) { $0.formUnion(members[$1]?.names ?? []) }
    }
}

struct LeftOutWatch: Sendable {
    var names: LeftOutNames
    var trace: @Sendable (Int32) -> ProgramTrace = { ProgramTrace.of($0) }

    func note(_ windows: [OnScreenWindow]) -> Set<Int32> {
        let shown = Set(
            windows.lazy.filter { !$0.isClear && !$0.frame.isEmpty }.map(\.processID)
        )
        names.saw(shown)
        for processID in names.unknown(among: shown) {
            names.follow(trace(processID), of: processID)
        }
        return shown
    }
}

struct ProgramTrace: Hashable, Sendable {
    struct Step: Hashable, Sendable {
        var processID: Int32
        var started: UInt64?
        var path: String?
    }

    var steps: [Step]

    func isSameProgram(as other: ProgramTrace) -> Bool {
        steps.first?.processID == other.steps.first?.processID
            && steps.first?.started == other.steps.first?.started
    }

    static func of(
        _ processID: Int32,
        processes: LeftOutFamily.Processes = LeftOutFamily.Processes(),
        path: (Int32) -> String? = ProgramID.path(of:)
    ) -> ProgramTrace {
        ProgramTrace(
            steps: ([processID] + processes.ancestors(processID)).map {
                Step(processID: $0, started: processes.started($0), path: path($0))
            }
        )
    }
}

extension [ProgramTrace] {
    mutating func add(_ trace: ProgramTrace) {
        guard let index = firstIndex(where: { $0.isSameProgram(as: trace) }) else {
            append(trace)
            return
        }
        let known = self[index].steps
        self[index].steps += trace.steps.filter { !known.contains($0) }
    }
}

struct SeenNames: Equatable, Sendable {
    var bundleIDs: Set<String> = []

    static func == (first: SeenNames, second: SeenNames) -> Bool { true }
}

enum ProgramID: Equatable, Sendable {
    case known(String)
    case unreadable
    case none

    var isKnown: Bool {
        if case .known = self { true } else { false }
    }

    static func of(_ processID: Int32) -> ProgramID {
        registered(processID).map(ProgramID.known) ?? at(path(of: processID))
    }

    static func registered(_ processID: Int32) -> String? {
        let app = NSRunningApplication(processIdentifier: processID)
        return app?.bundleIdentifier.flatMap { isBlank($0) ? nil : $0 }
    }

    static func path(of processID: Int32) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(processID, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
    }

    static func at(_ path: String?) -> ProgramID {
        path.map { inside(URL(filePath: $0)) } ?? .unreadable
    }

    static func inside(_ program: URL) -> ProgramID {
        var folder = program
        while folder.pathComponents.count > 1 {
            if folder.pathExtension.lowercased() == "app" {
                guard let bundle = Bundle(url: folder), let info = bundle.infoDictionary,
                    info["CFBundleExecutable"] != nil || info["CFBundlePackageType"] != nil
                        || bundle.bundleIdentifier != nil
                else { return .unreadable }
                if let known = bundle.bundleIdentifier, !isBlank(known) { return .known(known) }
            }
            folder.deleteLastPathComponent()
        }
        return .none
    }

    static func isBlank(_ bundleID: String) -> Bool { bundleID.allSatisfy(\.isWhitespace) }
}
