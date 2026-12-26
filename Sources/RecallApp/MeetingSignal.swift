import AppKit
import Foundation
import IOKit.pwr_mgt

nonisolated enum MeetingApp: String, CaseIterable, Sendable, Hashable {
    case teams
    case zoom
    case webex
    case meet
    case other

    static let allCases: [MeetingApp] = [.teams, .zoom, .webex, .meet]

    var displayName: String {
        switch self {
        case .teams: "Microsoft Teams"
        case .zoom: "Zoom"
        case .webex: "Webex"
        case .meet: "Google Meet"
        case .other: "Any other call"
        }
    }

    var bundleID: String? {
        switch self {
        case .teams: "com.microsoft.teams2"
        case .zoom: "us.zoom.xos"
        case .webex: "Cisco-Systems.Spark"
        case .meet, .other: nil
        }
    }

    var asksEveryTime: Bool { self == .zoom || self == .meet || self == .other }

    var callAssertionName: String? {
        switch self {
        case .teams: "Microsoft Teams Call in progress"
        case .webex: "On a call"
        case .zoom, .meet, .other: nil
        }
    }
}

nonisolated struct MeetingEndpoint: Equatable, Sendable {
    let app: MeetingApp
    let pid: Int32
    var call: Int?
    var source: CallSource?

    var displayName: String { source?.name ?? app.displayName }

    var bundleID: String? {
        if let source { return source.bundleID }
        if let known = app.bundleID { return known }
        return CallApp.running(pid)?.bundleIdentifier.flatMap {
            MeetBrowser(rawValue: $0)?.rawValue
        }
    }
}

nonisolated enum MeetingSignal: Equatable, Sendable {
    case none
    case uncertain
    case possible(MeetingEndpoint)
    case confirmed(MeetingEndpoint)

    var unconfirmed: MeetingSignal {
        if case .confirmed(let endpoint) = self { .possible(endpoint) } else { self }
    }
}

nonisolated struct MeetingSignalProcess: Equatable, Sendable {
    let endpoint: MeetingEndpoint
    let input: Bool
    let output: Bool
}

nonisolated struct MeetingSignalAssertion: Equatable, Sendable {
    let pid: Int32
    let name: String
    let type: String
    let level: Int
}

nonisolated struct MeetingSignalSnapshot: Equatable, Sendable {
    let processes: [MeetingSignalProcess]
    let assertions: [MeetingSignalAssertion]
    var meet = MeetCheck()
    var zoomCalls: [MeetingEndpoint] = []
    var zoomGap = false
}

nonisolated struct MeetingSignalReader: Sendable {
    typealias Note = (MeetingDoubt) -> Void
    private let sample: @Sendable (Set<MeetingApp>, Note) -> MeetingSignalSnapshot?

    init(access: @escaping @Sendable () -> MeetingAccess?) {
        sample = { MeetingSignalHardware.sample(enabled: $0, access: access, note: $1) }
    }

    init(sample: @escaping @Sendable () -> MeetingSignalSnapshot?) {
        self.sample = { _, _ in sample() }
    }

    func read(enabled: Set<MeetingApp>, note: Note = { _ in }) -> MeetingSignal {
        func unclear(_ doubt: MeetingDoubt) -> MeetingSignal {
            note(doubt)
            return .uncertain
        }
        guard !enabled.isEmpty else { return .uncertain }
        guard let first = sample(enabled, note), let second = sample(enabled, note) else {
            return .uncertain
        }
        guard first.processes == second.processes else { return unclear(.changedPrograms) }
        guard first.assertions == second.assertions, first.meet == second.meet,
            first.zoomGap == second.zoomGap
        else { return unclear(.changedSign) }
        let active = first.processes.filter { $0.input || $0.output }
        let candidates = active.filter { enabled.contains($0.endpoint.app) && $0.input }
        let callAssertions = first.assertions.filter { assertion in
            assertion.level != Int(kIOPMAssertionLevelOff)
                && MeetingApp.allCases.contains { $0.callAssertionName == assertion.name }
        }
        guard !candidates.isEmpty else {
            return active.isEmpty && callAssertions.isEmpty && !first.meet.isGap
                && !first.zoomGap
                ? .none : unclear(.callAppQuiet)
        }
        guard active.count == 1, let candidate = candidates.first else {
            return unclear(.severalCalls)
        }
        let endpoint = candidate.endpoint
        if endpoint.app == .meet {
            guard let call = first.meet.call, call.pid == endpoint.pid, callAssertions.isEmpty
            else { return unclear(.missingSign) }
            return first.meet.isHidden ? .possible(call) : .confirmed(call)
        }
        guard let expected = endpoint.app.callAssertionName else {
            guard first.zoomCalls.count == 1, first.zoomCalls == second.zoomCalls,
                let call = first.zoomCalls.first, call.pid == endpoint.pid, callAssertions.isEmpty
            else { return .possible(endpoint) }
            return .confirmed(call)
        }
        guard !callAssertions.isEmpty else { return .possible(endpoint) }
        guard callAssertions.count == 1, let assertion = callAssertions.first,
            assertion.level == Int(kIOPMAssertionLevelOn),
            assertion.pid == endpoint.pid, assertion.name == expected,
            assertion.type == "PreventUserIdleDisplaySleep", candidate.output
        else { return unclear(.missingSign) }
        return .confirmed(endpoint)
    }
}
