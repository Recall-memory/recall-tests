import AppKit
import RecallScreen
import os

nonisolated struct CallSource: Hashable, Sendable {
    let pid: Int32
    let bundleID: String
    let name: String
    var isBrowser = false
}

nonisolated struct CallSoundUser: Equatable, Sendable {
    let source: CallSource
    let input: Bool
    let output: Bool
}

nonisolated struct AnyCallTracker: Sendable {
    static let settling: Duration = .seconds(5)
    static let quiet: Duration = .seconds(3)
    static let gap: Duration = .seconds(5)
    static let hungUp: Duration = .seconds(2)
    static let reconnecting: Duration = .seconds(5)
    static let returning: Duration = .seconds(6)
    static let mutedWithoutSign: Duration = .seconds(120)
    static let mutedWhileConnected: Duration = .seconds(1800)
    static let skippedAndMuted: Duration = .seconds(600)
    static let skippedWithoutSign: Duration = .seconds(10)
    static let sameStart: Duration = .seconds(60)
    static let silent: Duration = .seconds(300)
    static let unreadable: Duration = .seconds(5)
    static let mostMisses = 2
    static let stale: Duration = .seconds(10)
    static let forgotten: Duration = .seconds(600)

    private struct Candidate {
        let source: CallSource
        let since: ContinuousClock.Instant
        var heard: ContinuousClock.Instant
    }

    private struct Current {
        let endpoint: MeetingEndpoint
        let since: ContinuousClock.Instant
        var microphone: ContinuousClock.Instant
        var heard: ContinuousClock.Instant
        var either: ContinuousClock.Instant
        var connected: ContinuousClock.Instant?
        var quietSince: ContinuousClock.Instant?
        var kept: ContinuousClock.Instant?
        var misses = 0
        var listened = true
        var isClaimed = false
        var countsForMeet = false
        var room: Int?

        mutating func refresh(at now: ContinuousClock.Instant) {
            microphone = now
            heard = now
            either = now
            if connected != nil { connected = now }
        }

        mutating func keep(at now: ContinuousClock.Instant) {
            kept = now
        }
    }

    private var candidates: [Int32: Candidate] = [:]
    private var current: Current?
    private var refused: [Int32: Current] = [:]
    private var ended: Set<Int32> = []
    private var stops: Set<Int32> = []
    private var read: ContinuousClock.Instant?
    private var calls = 0
    private var unreadInARow = 0
    private(set) var doubt: MeetingDoubt?
    private(set) var mutedFor: Duration?
    private(set) var isLive = false
    private(set) var isSeen = false
    private(set) var ranOut: Duration?

    mutating func check(
        _ users: [CallSoundUser]?,
        connected: Set<Int32>,
        isKnownCall: Bool,
        knownAppListens: Bool = false,
        claimed: CallSource? = nil,
        room: Int? = nil,
        accepted: MeetingEndpoint? = nil,
        refused endpoints: [MeetingEndpoint] = [],
        interrupted: MeetingEndpoint? = nil,
        holding: MeetingEndpoint? = nil,
        kept: MeetingEndpoint? = nil,
        stopped: Set<Int32> = [],
        unread: MeetingDoubt = .soundList,
        mayAsk: (CallSource) -> Bool = { _ in true },
        now: ContinuousClock.Instant
    ) -> MeetingSignal {
        doubt = nil
        mutedFor = nil
        isLive = false
        isSeen = false
        ranOut = nil
        if let known = current, endpoints.contains(known.endpoint) {
            refused[known.endpoint.pid] = known
            current = nil
        }
        if let known = current, known.endpoint == interrupted { current = nil }
        if let known = current, known.endpoint != accepted, stopped.contains(known.endpoint.pid) {
            refused[known.endpoint.pid] = known
            current = nil
        }
        candidates = candidates.filter { !stopped.contains($0.key) }
        if let known = current, known.endpoint == kept, known.connected != nil {
            current?.keep(at: now)
        }
        if current?.endpoint.source.map(mayAsk) == false { current = nil }
        if let read, now - read >= Self.stale { resume(after: now - read, now: now) }
        if let claimed, isSkipped(claimed.pid, in: room, now: now) {
            refused[claimed.pid]?.countsForMeet = true
            refused[claimed.pid]?.room = room
        } else if let claimed, refused[claimed.pid]?.isClaimed != true,
            current == nil || current?.endpoint != accepted
        {
            if current?.endpoint.pid == claimed.pid { current = nil }
            refused[claimed.pid] = Current(
                endpoint: MeetingEndpoint(app: .other, pid: claimed.pid, source: claimed),
                since: now,
                microphone: now,
                heard: now,
                either: now,
                isClaimed: true
            )
        }
        guard let users else {
            doubt = unread
            guard let known = current, let read else { return .uncertain }
            unreadInARow += 1
            let isHeld = known.endpoint == holding
            current?.misses += 1
            if isHeld, known.endpoint.source?.isBrowser == true,
                unreadInARow >= Self.mostMisses
                    || known.connected != nil && !known.listened
                        && known.misses + 1 >= Self.mostMisses
            {
                current = nil
                doubt = .unchecked
                return .uncertain
            }
            guard now - read < Self.unreadable else { return .uncertain }
            return isHeld ? .uncertain : .confirmed(known.endpoint)
        }
        read = now
        unreadInARow = 0
        let apps = Dictionary(grouping: users, by: \.source.pid)
        let listening = Set(apps.filter { $0.value.contains(where: \.input) }.keys)
        let playing = Set(apps.filter { $0.value.contains(where: \.output) }.keys)
        ended.formIntersection(listening.subtracting(connected))
        for (pid, users) in apps
        where stopped.contains(pid) && !stops.contains(pid) && refused[pid] == nil
            && current?.endpoint.pid != pid
        {
            let signs = [listening, playing, connected].filter { $0.contains(pid) }.count
            guard signs >= 2, let source = users.first?.source else { continue }
            refused[pid] = Current(
                endpoint: MeetingEndpoint(app: .other, pid: pid, source: source),
                since: now,
                microphone: now,
                heard: now,
                either: now,
                connected: connected.contains(pid) ? now : nil
            )
        }
        stops = stopped
        for (pid, known) in refused {
            let going = stays(
                known,
                listens: listening.contains(pid),
                plays: playing.contains(pid),
                isConnected: connected.contains(pid),
                isSkipped: true,
                now: now
            )
            refused[pid] = going
            if going == nil, known.connected != nil, listening.contains(pid) { ended.insert(pid) }
        }
        if let known = current {
            let isReplaced = knownAppListens && !listening.contains(known.endpoint.pid)
            let going =
                isReplaced
                ? nil
                : stays(
                    known,
                    listens: listening.contains(known.endpoint.pid),
                    plays: playing.contains(known.endpoint.pid),
                    isConnected: connected.contains(known.endpoint.pid),
                    now: now
                )
            current = going
            if let going {
                if !going.listened { mutedFor = now - going.microphone }
                let pid = going.endpoint.pid
                let isConnected = connected.contains(pid)
                isLive = going.listened || isConnected
                isSeen = isLive || playing.contains(pid)
                let isLost = going.connected != nil && !isConnected
                let isQuiet =
                    !isConnected && !listening.contains(pid) && !playing.contains(pid)
                guard isLost || isQuiet, going.endpoint == holding else {
                    return .confirmed(going.endpoint)
                }
                doubt = isLost ? .connection : .quiet
                return .uncertain
            }
            candidates = [:]
            if stopped.contains(known.endpoint.pid) { refused[known.endpoint.pid] = known }
            if !isReplaced, !listening.contains(known.endpoint.pid) {
                ranOut = limit(
                    of: known,
                    plays: playing.contains(known.endpoint.pid),
                    isConnected: connected.contains(known.endpoint.pid),
                    now: now
                )
            }
            if known.connected != nil, listening.contains(known.endpoint.pid) {
                ended.insert(known.endpoint.pid)
            }
            return .none
        }
        for (pid, users) in apps
        where !ended.contains(pid) && refused[pid] == nil && !stopped.contains(pid) {
            let signs = [listening, playing, connected].filter { $0.contains(pid) }.count
            guard signs >= 2, !knownAppListens || listening.contains(pid),
                let source = users.first?.source
            else { continue }
            if candidates[pid]?.source != source {
                candidates[pid] = Candidate(source: source, since: now, heard: now)
            }
            candidates[pid]?.heard = now
        }
        candidates = candidates.filter { now - $0.value.heard < Self.quiet }
        guard !isKnownCall,
            let found = candidates.values.filter({ now - $0.since >= Self.settling })
                .filter({ !knownAppListens || listening.contains($0.source.pid) })
                .min(by: { ($0.since, $0.source.pid) < ($1.since, $1.source.pid) })
        else { return .none }
        calls += 1
        let endpoint = MeetingEndpoint(
            app: .other,
            pid: found.source.pid,
            call: calls,
            source: found.source
        )
        candidates = [:]
        current = Current(
            endpoint: endpoint,
            since: now,
            microphone: now,
            heard: now,
            either: now,
            connected: connected.contains(endpoint.pid) ? now : nil
        )
        isLive = true
        isSeen = true
        return .confirmed(endpoint)
    }

    init() {}

    func wasSkipped(_ pid: Int32) -> Bool {
        refused[pid].map { !$0.isClaimed } == true
    }

    private func isSkipped(_ pid: Int32, in room: Int?, now: ContinuousClock.Instant) -> Bool {
        guard let call = refused[pid], !call.isClaimed else { return false }
        return call.countsForMeet ? call.room == room : now - call.since < Self.sameStart
    }

    private mutating func resume(after pause: Duration, now: ContinuousClock.Instant) {
        candidates = [:]
        current = nil
        guard pause < Self.forgotten else {
            refused = [:]
            ended = []
            return
        }
        for pid in refused.keys { refused[pid]?.refresh(at: now) }
    }

    private func limit(
        of call: Current,
        plays: Bool,
        isConnected: Bool,
        now: ContinuousClock.Instant
    ) -> Duration? {
        guard isConnected || (call.connected == nil && plays) else { return nil }
        let limit = isConnected ? Self.mutedWhileConnected : Self.mutedWithoutSign
        let last =
            isConnected ? max(call.microphone, call.kept ?? call.microphone) : call.microphone
        return now - last >= limit ? limit : nil
    }

    private func stays(
        _ call: Current,
        listens: Bool,
        plays: Bool,
        isConnected: Bool,
        isSkipped: Bool = false,
        now: ContinuousClock.Instant
    ) -> Current? {
        var call = call
        if now - call.either >= Self.gap, call.quietSince == nil { call.quietSince = call.either }
        let mayBeAnother = call.connected != nil ? call.quietSince != nil : !isSkipped
        if listens, mayBeAnother, now - call.microphone >= Self.mutedWithoutSign { return nil }
        if listens {
            call.microphone = now
            call.quietSince = nil
        }
        if plays { call.heard = now }
        if listens || plays { call.either = now }
        call.listened = listens
        if isConnected {
            if !isSkipped, let last = call.connected, now - last >= Self.returning {
                return nil
            }
            call.connected = now
            call.misses = 0
            let isLive =
                isSkipped
                ? now - call.either < Self.skippedAndMuted
                : now - max(call.microphone, call.kept ?? call.microphone)
                    < Self.mutedWhileConnected
            return isLive ? call : nil
        }
        if let last = call.connected {
            call.misses += 1
            if !isSkipped, !listens, call.misses >= Self.mostMisses { return nil }
            let ownLimit = listens ? Self.reconnecting : Self.hungUp
            return now - last < (isSkipped ? Self.skippedWithoutSign : ownLimit) ? call : nil
        }
        guard now - call.either < Self.gap else { return nil }
        let muted = isSkipped ? Self.skippedAndMuted : Self.mutedWithoutSign
        if !listens, now - call.microphone >= muted { return nil }
        if !isSkipped, !plays, now - call.heard >= Self.silent { return nil }
        return call
    }
}

nonisolated struct AnyCallAnswer: Sendable {
    var signal: MeetingSignal
    var doubt: MeetingDoubt?
    var mutedFor: Duration?
    var isLive = true
    var isSeen = true
    var ranOut: Duration?
}

nonisolated enum AnyCall {
    static let isOffered = true
    static let switchKey = "asksAboutAnyCall"
    static let neverKey = "neverAskAboutCalls"

    static func isSwitchedOn(_ defaults: UserDefaults?, isOffered: Bool = AnyCall.isOffered) -> Bool
    {
        isOffered && defaults?.bool(forKey: switchKey) == true
    }

    static let capturePaths = [MeetingSignalHardware.capturePath]
    static let webKit = "com.apple.WebKit.GPU"

    private typealias Responsible = @convention(c) (Int32) -> Int32
    private static let responsible: Responsible? = {
        let name = "responsibility_get_pid_responsible_for_pid"
        guard let found = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(found, to: Responsible.self)
    }()

    private static let tracker = OSAllocatedUnfairLock(initialState: AnyCallTracker())

    static func check(
        ordinary: MeetingSignal,
        enabled: Set<MeetingApp>,
        never: Set<String>,
        accepted: MeetingEndpoint?,
        refused: [MeetingEndpoint],
        interrupted: MeetingEndpoint?,
        holding: MeetingEndpoint?,
        kept: MeetingEndpoint? = nil,
        stopped: Set<Int32> = [],
        access: () -> MeetingAccess?
    ) -> AnyCallAnswer {
        guard #available(macOS 14.2, *) else { return AnyCallAnswer(signal: ordinary) }
        let access = access()
        let known = Set(enabled.compactMap(\.bundleID))
        let read = MeetingSignalHardware.soundUsers() ?? MeetingSignalHardware.soundUsers()
        let held = MeetingSignalHardware.heldAssertions()
        let everyone = read.flatMap { users in
            held == nil ? nil : access.map { owners(of: users, access: $0) }
        }
        let asked = everyone.map { users in
            users.filter { user in
                !known.contains(user.source.bundleID) && !never.contains(user.source.bundleID)
                    && access?.mayAsk(about: user.source.bundleID) == true
            }
        }
        let connected = held.map(MeetingSignalHardware.connections) ?? []
        let isKnownCall =
            switch ordinary {
            case .possible, .confirmed: true
            case .none, .uncertain: accepted.map { $0.app != .other } == true
            }
        let knownAppListens =
            everyone?.contains { $0.input && known.contains($0.source.bundleID) } == true
        var claimed: CallSource?
        var room: Int?
        if case .confirmed(let endpoint) = ordinary, endpoint.app == .meet {
            claimed = everyone?.first { $0.source.pid == endpoint.pid }?.source
            room = endpoint.call
        }
        let unread: MeetingDoubt =
            read == nil ? .soundList : held == nil ? .powerList : .settings
        let (answer, own, isSkippedMeet) = tracker.withLock { [claimed, room] tracker in
            let answer = tracker.check(
                asked,
                connected: connected,
                isKnownCall: isKnownCall,
                knownAppListens: knownAppListens,
                claimed: claimed,
                room: room,
                accepted: accepted,
                refused: refused,
                interrupted: interrupted,
                holding: holding,
                kept: kept,
                stopped: stopped,
                unread: unread,
                mayAsk: { source in
                    !known.contains(source.bundleID) && !never.contains(source.bundleID)
                        && access?.mayAsk(about: source.bundleID) != false
                },
                now: .now
            )
            let wasSkipped = claimed.map { tracker.wasSkipped($0.pid) } == true
            let own = AnyCallAnswer(
                signal: answer,
                doubt: tracker.doubt,
                mutedFor: tracker.mutedFor,
                isLive: tracker.isLive,
                isSeen: tracker.isSeen,
                ranOut: tracker.ranOut
            )
            return (answer, own, wasSkipped)
        }
        var result = own
        result.signal = merged(
            answer,
            accepted: accepted,
            ordinary: afterSkip(isSkippedMeet, ordinary, accepted: accepted)
        )
        return result
    }

    static func reason(
        for signal: MeetingSignal,
        accepted: MeetingEndpoint?,
        own: MeetingDoubt?,
        reader: MeetingDoubt?
    ) -> MeetingDoubt? {
        guard signal == .uncertain else { return nil }
        guard let accepted else { return reader ?? own }
        return accepted.app == .other ? own : reader
    }

    static func afterSkip(
        _ isSkippedMeet: Bool,
        _ ordinary: MeetingSignal,
        accepted: MeetingEndpoint?
    ) -> MeetingSignal {
        isSkippedMeet && accepted?.app != .meet ? .none : ordinary
    }

    static func merged(
        _ answer: MeetingSignal,
        accepted: MeetingEndpoint?,
        ordinary: MeetingSignal
    ) -> MeetingSignal {
        if let accepted {
            guard accepted.app == .other else { return ordinary }
            if answer == .confirmed(accepted) || answer == .none || answer == .uncertain {
                return answer
            }
        }
        return switch ordinary {
        case .possible, .confirmed: ordinary
        case .uncertain where answer == .none: ordinary
        case .none, .uncertain: answer
        }
    }

    private static func owners(
        of users: [MeetingSignalHardware.SoundUser],
        access: MeetingAccess
    ) -> [CallSoundUser] {
        guard users.contains(where: \.input) || users.contains(where: \.output) else { return [] }
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let apps = running.compactMap { app -> Running? in
            guard let bundleID = app.bundleIdentifier, let path = app.bundleURL?.path else {
                return nil
            }
            return Running(
                pid: app.processIdentifier,
                bundleID: bundleID,
                name: app.localizedName ?? bundleID,
                path: path
            )
        }
        return users.compactMap { user in
            guard user.pid != ProcessInfo.processInfo.processIdentifier,
                let path = MeetingSignalHardware.path(of: user.pid),
                !capturePaths.contains(path),
                let owner = owner(
                    of: user.pid,
                    bundle: user.bundle,
                    path: path,
                    among: apps,
                    parent: MeetSource.parent,
                    responsible: { pid in responsible?(pid) }
                )
            else { return nil }
            return CallSoundUser(
                source: CallSource(
                    pid: owner.pid,
                    bundleID: owner.bundleID,
                    name: owner.name,
                    isBrowser: access.isBrowser(
                        bundleID: owner.bundleID,
                        bundleURL: URL(fileURLWithPath: owner.path)
                    )
                ),
                input: user.input,
                output: user.output
            )
        }
    }

    struct Running: Equatable, Sendable {
        let pid: Int32
        let bundleID: String
        let name: String
        let path: String
    }

    static func owner(
        of pid: Int32,
        bundle: String?,
        path: String,
        among apps: [Running],
        parent: (Int32) -> Int32?,
        responsible: (Int32) -> Int32?
    ) -> Running? {
        if let same = apps.first(where: { $0.pid == pid }) { return same }
        if bundle == webKit {
            let owner = responsible(pid)
            return apps.first { $0.pid == owner }
        }
        let inside = apps.filter { path.hasPrefix($0.path + "/") }
        var ancestor = parent(pid)
        for _ in 0..<8 {
            guard let known = ancestor else { break }
            if let app = inside.first(where: { $0.pid == known }) { return app }
            ancestor = parent(known)
        }
        return inside.count == 1 ? inside[0] : nil
    }
}
