import Foundation

final class LeftOutPrograms: @unchecked Sendable {
    typealias Instant = ContinuousClock.Instant

    static let shared = LeftOutPrograms()
    static let memory: Duration = .seconds(60)

    struct Found: Sendable {
        var program: ProgramStamp?
        var bundleIDs: Set<String>
    }

    private struct Member {
        var program: ProgramStamp?
        var bundleIDs: Set<String>
        var endedAt: Instant?
    }

    private let lock = NSLock()
    private var members: [Int32: Member] = [:]

    func add(_ found: [Int32: Found]) {
        lock.withLock {
            for (process, one) in found where !one.bundleIDs.isEmpty {
                let before = members[process]
                members[process] = Member(
                    program: one.program ?? before?.program,
                    bundleIDs: one.bundleIDs.union(before?.bundleIDs ?? [])
                )
            }
        }
    }

    var processes: Set<Int32> { lock.withLock { Set(members.keys) } }

    func bundleIDs(of process: Int32, running program: ProgramStamp?) -> Set<String> {
        guard let member = lock.withLock({ members[process] }) else { return [] }
        guard let known = member.program, let program else { return member.bundleIDs }
        return known.startedWith(program) ? member.bundleIDs : []
    }

    func belongs(_ process: Int32, to isLeftOut: (String) -> Bool) -> Bool {
        lock.withLock { members[process]?.bundleIDs }?.contains(where: isLeftOut) == true
    }

    func forgetEnded(
        at now: () -> Instant,
        isAlive: (Int32) -> Bool,
        stamp: (Int32) -> ProgramStamp?
    ) {
        let before = lock.withLock { members.mapValues(\.program) }
        let running = before.filter { process, program in
            guard isAlive(process) else { return false }
            guard let program, let current = stamp(process) else { return true }
            return program.startedWith(current)
        }
        lock.withLock {
            let time = now()
            for (process, program) in before {
                guard let member = members[process], member.program == program else { continue }
                if running.keys.contains(process) {
                    members[process]?.endedAt = nil
                } else if let ended = member.endedAt {
                    if time - ended >= Self.memory { members[process] = nil }
                } else {
                    members[process]?.endedAt = time
                }
            }
        }
    }
}
