import AppKit
import Darwin
import Foundation
import RecallCore

final class LeftOutFamily: @unchecked Sendable {
    static let systemDialogs = [
        "com.apple.appkit.xpc.openandsavepanelservice",
        "com.apple.appkit.xpc.trusteduiservice",
        "com.apple.authkitui.akauthorizationremoteviewservice",
        "com.apple.authorizationhost",
        "com.apple.authorizationhosthelper",
        "com.apple.autofillpanelservice",
        "com.apple.escrowsecurityalert",
        "com.apple.frameworks.diskimages.diuiagent",
        "com.apple.kerberosagent",
        "com.apple.localauthentication",
        "com.apple.localauthenticationremoteservice",
        "com.apple.netauthagent",
        "com.apple.passkituixpcservice",
        "com.apple.securityagent",
        "com.apple.securityagenthelper",
        "com.apple.usernotificationcenter",
        "com.apple.wifi.wifiagent",
    ]

    static func isSystemDialog(bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return systemDialogs.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    static let always = ""

    struct Processes: Sendable {
        var isGone: @Sendable (Int32) -> Bool = LeftOutFamily.isGone
        var ancestors: @Sendable (Int32) -> [Int32] = LeftOutFamily.ancestors
        var started: @Sendable (Int32) -> UInt64? = GeckoBrowser.started
        var running: @Sendable () -> [Int32] = LeftOutFamily.running
        var apps: @Sendable () -> [ScreenApp] = LeftOutFamily.apps
    }

    private struct Member {
        var started: UInt64?
        var because: Set<String> = []
    }

    private let lock = NSLock()
    private var known: [Int32: Member] = [:]
    private var list: Set<String>?
    private let processes: Processes

    init(processes: Processes = Processes()) {
        self.processes = processes
    }

    func follow(_ list: Set<String>) {
        let bundles = list.map { $0.lowercased() }
        lock.withLock {
            self.list = list
            known = known.compactMapValues { member in
                var member = member
                member.because = member.because.filter {
                    $0 == Self.always
                        || CaptureFilterPlan.belongs(bundleID: $0, toAnyOf: bundles)
                }
                return member.because.isEmpty ? nil : member
            }
        }
    }

    func living(_ apps: [ScreenApp]) -> [ScreenApp] {
        apps.filter { !processes.isGone($0.processID) }
    }

    func started(_ processIDs: some Sequence<Int32>) -> [Int32: UInt64] {
        processIDs.reduce(into: [:]) { $0[$1] = processes.started($1) }
    }

    func unseen(besides apps: [ScreenApp]) -> [ScreenApp] {
        let seen = Set(apps.map(\.processID))
        return processes.apps().filter { !seen.contains($0.processID) }
    }

    func learn(
        _ traces: [ProgramTrace],
        because reasons: (ProgramTrace) -> Set<String>,
        following list: Set<String>
    ) -> Set<ProgramTrace> {
        let found = traces.map { (trace: $0, reasons: reasons($0)) }
        return lock.withLock {
            let isCurrent = self.list == nil || list == self.list
            var sure: Set<ProgramTrace> = []
            for (trace, listed) in found {
                guard let own = trace.steps.first else { continue }
                let because = trace.steps.reduce(into: listed) {
                    guard let member = known[$1.processID], member.started == $1.started
                    else { return }
                    $0.formUnion(member.because)
                }
                guard !because.isEmpty else { continue }
                sure.insert(trace)
                guard isCurrent, !processes.isGone(own.processID),
                    processes.started(own.processID) == own.started
                else { continue }
                known[own.processID, default: Member(started: own.started)].because
                    .formUnion(because)
            }
            return sure
        }
    }

    func all(
        among apps: [ScreenApp],
        from leftOut: [Int32: String],
        unsure: Set<Int32> = [],
        following list: Set<String>? = nil
    ) -> Set<Int32> {
        lock.withLock {
            let isCurrent = list == nil || self.list == nil || list == self.list
            let running = Set(processes.running()).union(apps.map(\.processID))
            var members = known.filter {
                !processes.isGone($0.key) && processes.started($0.key) == $0.value.started
            }
            join(leftOut, to: &members, among: running)
            if isCurrent { known = members }
            guard !unsure.isEmpty else { return Set(members.keys) }
            let doubtful = unsure.map { ($0, Self.always) }
            join(Dictionary(uniqueKeysWithValues: doubtful), to: &members, among: running)
            return Set(members.keys)
        }
    }

    private func join(
        _ leftOut: [Int32: String],
        to members: inout [Int32: Member],
        among running: Set<Int32>
    ) {
        func add(_ because: Set<String>, to processID: Int32) {
            var member =
                members[processID] ?? Member(started: processes.started(processID))
            member.because.formUnion(because)
            members[processID] = member
        }
        for (processID, reason) in leftOut { add([reason], to: processID) }
        for processID in running {
            let because = processes.ancestors(processID).reduce(into: Set<String>()) {
                $0.formUnion(members[$1]?.because ?? [])
            }
            if !because.isEmpty { add(because, to: processID) }
        }
    }

    private static func apps() -> [ScreenApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard let bundleID = app.bundleIdentifier, app.processIdentifier > 1 else { return nil }
            return ScreenApp(
                processID: app.processIdentifier,
                bundleID: bundleID,
                name: "",
                kind: .other
            )
        }
    }

    private static func running() -> [Int32] {
        let room = Int(proc_listallpids(nil, 0)) + 256
        var found = [Int32](repeating: 0, count: max(room, 256))
        let size = Int32(found.count * MemoryLayout<Int32>.size)
        let count = Int(proc_listallpids(&found, size))
        return found.prefix(max(0, count)).filter { $0 > 1 }
    }

    private static func isGone(_ processID: Int32) -> Bool {
        shortInfo(of: processID) == nil && errno == ESRCH
    }

    private static func shortInfo(of processID: Int32) -> proc_bsdshortinfo? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info
    }

    private static func ancestors(_ processID: Int32) -> [Int32] {
        var chain: [Int32] = []
        var current = processID
        while chain.count < 32 {
            guard let info = shortInfo(of: current) else { break }
            current = Int32(bitPattern: info.pbsi_ppid)
            guard current > 1, !chain.contains(current) else { break }
            chain.append(current)
        }
        return chain
    }
}
