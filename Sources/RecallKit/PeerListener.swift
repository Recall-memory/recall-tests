import Darwin
import Foundation
import os

package struct PeerAdmission: Sendable {
    package let session: UUID
    package let nonce: Data
    package let observedAt: ContinuousClock.Instant
    package let userID: UInt32
    package let relay: PeerIdentity
    package let relayProcess: PeerProcess
    package let launcher: PeerLauncher
    package let registration: UUID?
}

package enum PeerRelease: Equatable, Sendable {
    case whole, partial, none
}

package protocol PeerSession: Sendable {
    func handle(_ message: Data) async -> Data?
    func mayRelease(_ request: Data) -> Bool
    func released(_ request: Data, _ release: PeerRelease)
    func ended()
}

extension PeerSession {
    package func mayRelease(_ request: Data) -> Bool { true }
}

package final class PeerListener: Sendable {
    package static let sessionLimit = 4
    static let pendingLimit = 8

    private struct State {
        var open: [UUID: PeerConnection] = [:]
        var admitting: Set<UUID> = []
        var revoked: Set<UUID> = []
        var pending = 0
        var stopped = false
    }

    private let fd: Int32
    private let wake: (read: Int32, write: Int32)
    private let path: String
    private let file: (device: dev_t, inode: ino_t)
    private let policy: PeerPolicy
    private let admit: @Sendable (PeerAdmission) -> (any PeerSession)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(
        dataDirectory: URL,
        policy: PeerPolicy,
        admit: @escaping @Sendable (PeerAdmission) -> (any PeerSession)?
    ) throws {
        let folder = PeerSocket.folder(in: dataDirectory)
        if mkdir(folder.path, 0o700) != 0 && errno != EEXIST {
            throw PeerFailure.system(errno)
        }
        try PeerSocket.requirePrivateFolder(folder)
        let path = PeerSocket.path(in: dataDirectory).path
        _ = try PeerSocket.address(path)
        if let existing = PeerSocket.entry(at: path) {
            guard PeerSocket.isOwnSocket(existing) else { throw PeerFailure.unsafeFolder }
            let probe = try PeerSocket.stream()
            defer { Darwin.close(probe) }
            guard !PeerSocket.connect(probe, to: path) else { throw PeerFailure.busy }
            guard unlink(path) == 0 else { throw PeerFailure.system(errno) }
        }
        let fd = try PeerSocket.stream()
        var pipe: [Int32] = [-1, -1]
        var bound = false
        do {
            try PeerSocket.bind(fd, to: path)
            bound = true
            guard chmod(path, 0o600) == 0, listen(fd, Int32(Self.pendingLimit)) == 0,
                Darwin.pipe(&pipe) == 0, fcntl(pipe[1], F_SETNOSIGPIPE, 1) == 0,
                let entry = PeerSocket.entry(at: path)
            else { throw PeerFailure.system(errno) }
            file = (entry.st_dev, entry.st_ino)
        } catch {
            if bound { unlink(path) }
            Darwin.close(fd)
            if pipe[0] >= 0 { Darwin.close(pipe[0]) }
            if pipe[1] >= 0 { Darwin.close(pipe[1]) }
            throw error
        }
        self.fd = fd
        self.path = path
        self.policy = policy
        self.admit = admit
        wake = (pipe[0], pipe[1])
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit {
        if !state.withLock({ $0.stopped }) { Darwin.close(wake.write) }
    }

    package var sessions: Set<UUID> {
        state.withLock { Set($0.open.keys) }
    }

    package func recheck(session: UUID) -> Bool {
        state.withLock { $0.open[session] }?.isLive(policy) ?? false
    }

    package func close(session: UUID) {
        let connection = state.withLock { state -> PeerConnection? in
            if state.admitting.contains(session) { state.revoked.insert(session) }
            return state.open.removeValue(forKey: session)
        }
        connection?.end()
    }

    package func closeAll() {
        let connections = state.withLock { state -> [PeerConnection] in
            state.revoked.formUnion(state.admitting)
            defer { state.open.removeAll() }
            return Array(state.open.values)
        }
        connections.forEach { $0.end() }
    }

    package func stop() {
        let first = state.withLock { state in
            defer { state.stopped = true }
            return !state.stopped
        }
        closeAll()
        guard first else { return }
        if let current = PeerSocket.entry(at: path), current.st_dev == file.device,
            current.st_ino == file.inode
        {
            unlink(path)
        }
        var byte: UInt8 = 1
        _ = Darwin.write(wake.write, &byte, 1)
        Darwin.close(wake.write)
    }

    private func acceptLoop() {
        var watched = [
            pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            if poll(&watched, 2, -1) < 0 {
                if errno == EINTR { continue }
                break
            }
            if watched[1].revents != 0 { break }
            guard watched[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { break }
            guard watched[0].revents & Int16(POLLIN) != 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else {
                if errno == EMFILE || errno == ENFILE { usleep(100_000) }
                continue
            }
            let taken = state.withLock { state -> Bool in
                guard !state.stopped, state.pending < Self.pendingLimit else { return false }
                state.pending += 1
                return true
            }
            guard taken else {
                Darwin.close(client)
                continue
            }
            Thread.detachNewThread { [self] in
                serve(client)
                state.withLock { $0.pending -= 1 }
            }
        }
        Darwin.close(fd)
        Darwin.close(wake.read)
    }

    private func serve(_ client: Int32) {
        guard let (admission, session, lines, token) = open(client) else {
            Darwin.close(client)
            return
        }
        let connection = PeerConnection(
            fd: client,
            session: session,
            token: token,
            launcher: admission.launcher
        )
        let live = state.withLock { state -> Bool in
            state.admitting.remove(admission.session)
            let revoked = state.revoked.remove(admission.session) != nil
            guard !state.stopped, !revoked else { return false }
            state.open[admission.session] = connection
            return true
        }
        if live && PeerSocket.send(client, PeerSocket.welcome) {
            connection.run(lines)
        }
        state.withLock { _ = $0.open.removeValue(forKey: admission.session) }
        connection.end()
        connection.release()
    }

    private func open(
        _ client: Int32
    ) -> (PeerAdmission, any PeerSession, PeerLines, audit_token_t)? {
        PeerSocket.configure(client)
        PeerSocket.timeout(client, SO_RCVTIMEO, seconds: 2)
        let observedAt = ContinuousClock.now
        guard let token = PeerSocket.token(client) else { return nil }
        let process = PeerProcess(token)
        let launcher = PeerLauncher.parent(of: process)
        let lines = PeerLines(fd: client)
        guard let relay = policy.admit(token), let line = lines.next(),
            let hello = PeerHello(line), let again = PeerSocket.token(client),
            PeerProcess(again) == process
        else { return nil }
        PeerSocket.timeout(client, SO_RCVTIMEO, seconds: 0)
        let session = UUID()
        let reserved = state.withLock { state -> Bool in
            guard !state.stopped, state.open.count + state.admitting.count < Self.sessionLimit
            else { return false }
            state.admitting.insert(session)
            return true
        }
        guard reserved else { return nil }
        var generator = SystemRandomNumberGenerator()
        let admission = PeerAdmission(
            session: session,
            nonce: Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }),
            observedAt: observedAt,
            userID: token.val.1,
            relay: relay,
            relayProcess: process,
            launcher: launcher,
            registration: hello.registration
        )
        guard let peer = admit(admission) else {
            state.withLock { state in
                state.admitting.remove(session)
                state.revoked.remove(session)
            }
            return nil
        }
        return (admission, peer, lines, token)
    }
}

final class PeerConnection: Sendable {
    static let flightLimit = 16

    private struct Flight {
        var tasks: [Int: Task<Void, Never>] = [:]
        var ids: [String: Int] = [:]
        var next = 0
        var ended = false
    }

    private let fd: Int32
    private let session: any PeerSession
    private let token: audit_token_t
    private let launcher: PeerLauncher
    private let writes = DispatchQueue(label: "recall.peer.write")
    private let flight = OSAllocatedUnfairLock(initialState: Flight())
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(fd: Int32, session: any PeerSession, token: audit_token_t, launcher: PeerLauncher) {
        self.fd = fd
        self.session = session
        self.token = token
        self.launcher = launcher
    }

    func isLive(_ policy: PeerPolicy) -> Bool {
        let current = closed.withLock { closed in closed ? nil : PeerSocket.token(fd) }
        return current.map(PeerProcess.init) == PeerProcess(token)
            && PeerLauncher.parent(of: PeerProcess(token)) == launcher
            && policy.admit(token) != nil && !flight.withLock { $0.ended }
    }

    func run(_ lines: PeerLines) {
        while let line = lines.next() {
            guard dispatch(line) else { return }
        }
    }

    func end() {
        let tasks = flight.withLock { flight -> [Task<Void, Never>]? in
            guard !flight.ended else { return nil }
            flight.ended = true
            return Array(flight.tasks.values)
        }
        guard let tasks else { return }
        closed.withLock { closed in
            if !closed { shutdown(fd, SHUT_RDWR) }
        }
        tasks.forEach { $0.cancel() }
        session.ended()
    }

    func release() {
        writes.async { [self] in
            closed.withLock { closed in
                closed = true
                Darwin.close(fd)
            }
        }
    }

    private func dispatch(_ line: Data) -> Bool {
        let message = PeerMessage(line)
        if let target = message.cancels {
            flight.withLock { flight in flight.ids[target].flatMap { flight.tasks[$0] } }?.cancel()
            return true
        }
        let session = session
        return flight.withLock { flight -> Bool in
            guard !flight.ended, flight.tasks.count < Self.flightLimit else { return false }
            if let id = message.id {
                guard flight.ids[id] == nil else { return false }
                flight.ids[id] = flight.next
            }
            let number = flight.next
            flight.next += 1
            flight.tasks[number] = Task { [self] in
                let reply = await session.handle(line)
                finish(number, id: message.id, request: line, reply: reply)
            }
            return true
        }
    }

    private func finish(_ number: Int, id: String?, request: Data, reply: Data?) {
        let live = flight.withLock { flight -> Bool in
            flight.tasks[number] = nil
            if let id, flight.ids[id] == number { flight.ids[id] = nil }
            return !flight.ended
        }
        guard let reply else { return }
        guard live else { return session.released(request, .none) }
        let line = reply + Data([0x0A])
        writes.async { [self] in
            let open = !closed.withLock { $0 } && !flight.withLock { $0.ended }
            let release = open && session.mayRelease(request) ? PeerSocket.release(fd, line) : .none
            if open && release != .whole { shutdown(fd, SHUT_RDWR) }
            session.released(request, release)
        }
    }
}

struct PeerMessage {
    let id: String?
    let cancels: String?

    init(_ line: Data) {
        let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        let params = object?["params"] as? [String: Any]
        if object?["method"] as? String == "notifications/cancelled" {
            id = nil
            cancels = Self.key(params?["requestId"])
        } else {
            id = Self.key(object?["id"])
            cancels = nil
        }
    }

    private static func key(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            return "s" + text
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            return "n" + number.stringValue
        default:
            return nil
        }
    }
}
