import Foundation
import RecallKit
import RecallServer

protocol VisualListening: AnyObject {
    var hasActiveRequests: Bool { get }
    func close(session: UUID)
    func closeAll()
    func stop()
}

extension VisualListening {
    var hasActiveRequests: Bool { false }
}

protocol VisualPeerSockets: AnyObject, Sendable {
    func recheck(session: UUID) -> Bool
    func close(session: UUID)
    func closeAll()
    func stop()
}

extension PeerListener: VisualPeerSockets {}

final class VisualPeerGlue: VisualListening, @unchecked Sendable {
    private let gate: VisualGate
    private let serve: @Sendable (VisualChannel) -> MCPServer
    private let connected: @Sendable (UUID) -> Void
    private let isLocked: @Sendable () -> Bool
    private let passes: @Sendable ([VisualApprovedStill]) -> Bool
    private let activity = RequestActivity()
    private let lock = NSLock()
    private var listener: (any VisualPeerSockets)?
    private var peers: [UUID: UUID] = [:]
    private var replies: [UUID: VisualReleases] = [:]

    init(
        gate: VisualGate,
        serve: @escaping @Sendable (VisualChannel) -> MCPServer,
        connected: @escaping @Sendable (UUID) -> Void = { _ in },
        isLocked: @escaping @Sendable () -> Bool,
        passes: @escaping @Sendable ([VisualApprovedStill]) -> Bool = { _ in true }
    ) {
        self.gate = gate
        self.serve = serve
        self.connected = connected
        self.isLocked = isLocked
        self.passes = passes
    }

    var hasActiveRequests: Bool { activity.isBusy }

    func attach(_ listener: any VisualPeerSockets) {
        lock.withLock { self.listener = listener }
    }

    func admit(_ admission: PeerAdmission) -> (any PeerSession)? {
        guard !isLocked(), lock.withLock({ listener }) != nil,
            case .signed(let host, let process) = admission.launcher,
            let registration = admission.registration
        else { return nil }
        let evidence = VisualPeerEvidence(
            transport: .signedRelay,
            nonce: admission.nonce,
            observedAt: admission.observedAt,
            userID: admission.userID,
            relay: VisualCodeIdentity(
                team: admission.relay.team,
                identifier: admission.relay.identifier
            ),
            relayProcess: admission.relayProcess.unique,
            launcher: VisualCodeIdentity(team: host.team, identifier: host.identifier),
            launcherProcess: process.unique,
            registration: registration
        )
        guard case .success(let connection) = gate.attest(evidence) else { return nil }
        guard !isLocked() else {
            gate.disconnect(connection)
            return nil
        }
        let peer = admission.session
        let releases = VisualReleases(activity: activity)
        lock.withLock {
            peers[connection.recipient.session] = peer
            replies[peer] = releases
        }
        connected(registration)
        let server = serve(VisualChannel(gate: gate, connection: connection))
        return VisualPeerSession(
            serve: { await server.handle($0) },
            live: { [weak self] in
                guard let self, !self.isLocked() else { return false }
                return self.live(peer) && self.gate.isRegistered(connection)
            },
            close: { [weak self] in self?.closePeer(peer) },
            end: { [weak self] in self?.ended(connection, peer: peer) },
            releases: releases,
            settle: { [gate] attempt, release in
                gate.settle(attempt: attempt, on: connection, release: release, at: Date())
            },
            activity: activity,
            permitsImage: { [gate, passes] in
                gate.permitsRelease(of: $0, on: connection) && passes(gate.sending($0))
            },
            historyMoved: { server.historyMovedReply(to: $0) }
        )
    }

    func close(session: UUID) {
        guard let peer = lock.withLock({ peers[session] }) else { return }
        closePeer(peer)
    }

    func closeSending() {
        let sending = lock.withLock { replies.filter { !$0.value.isEmpty }.map(\.key) }
        for peer in sending { closePeer(peer) }
    }

    func closeAll() {
        lock.withLock { listener }?.closeAll()
    }

    func stop() {
        lock.withLock { listener }?.stop()
    }

    private func live(_ peer: UUID) -> Bool {
        lock.withLock { listener }?.recheck(session: peer) ?? false
    }

    private func closePeer(_ peer: UUID) {
        lock.withLock { listener }?.close(session: peer)
    }

    private func ended(_ connection: VisualConnection, peer: UUID) {
        gate.disconnect(connection)
        lock.withLock {
            peers[connection.recipient.session] = nil
            replies[peer] = nil
        }
    }
}

struct VisualPeerSession: PeerSession {
    let serve: @Sendable (Data) async -> Data?
    let live: @Sendable () -> Bool
    let close: @Sendable () -> Void
    let end: @Sendable () -> Void
    let releases: VisualReleases
    let settle: @Sendable (UUID, VisualRelease) -> Void
    var activity = RequestActivity()
    var permitsImage: @Sendable (UUID) -> Bool = { _ in false }
    var historyMoved: @Sendable (Data) -> Data? = { _ in nil }

    func handle(_ message: Data) async -> Data? {
        let hold = activity.begin()
        defer { hold.end() }
        guard live() else {
            if let moved = historyMoved(message) { return moved }
            close()
            return nil
        }
        guard let reply = await serve(message) else { return nil }
        let attempt = MCPServer.releasedScreenAttempt(in: reply)
        guard live(), attempt.map(permitsImage) ?? true else {
            if let attempt { settle(attempt, .nothing) }
            if let moved = historyMoved(message) { return moved }
            close()
            return nil
        }
        if let attempt { releases.expect(request: message, attempt: attempt) }
        return reply
    }

    func mayRelease(_ request: Data) -> Bool {
        releases.attempts(for: request).allSatisfy(permitsImage)
    }

    func released(_ request: Data, _ release: PeerRelease) {
        guard let (attempt, shared) = releases.take(request: request) else { return }
        let outcome = VisualReleases.outcome(release)
        settle(attempt, shared && outcome == .nothing ? .partial : outcome)
    }

    func ended() {
        releases.drop()
        end()
    }
}

final class VisualReleases: @unchecked Sendable {
    private struct Expected {
        let attempt: UUID
        let hold: RequestActivity.Hold
    }

    private let lock = NSLock()
    private let activity: RequestActivity
    private var waiting: [Data: [Expected]] = [:]

    init(activity: RequestActivity = RequestActivity()) {
        self.activity = activity
    }

    static func outcome(_ release: PeerRelease) -> VisualRelease {
        switch release {
        case .whole: .whole
        case .partial: .partial
        case .none: .nothing
        }
    }

    var isEmpty: Bool { lock.withLock { waiting.isEmpty } }

    func attempts(for request: Data) -> [UUID] {
        lock.withLock { waiting[request, default: []].map(\.attempt) }
    }

    func expect(request: Data, attempt: UUID) {
        let expected = Expected(attempt: attempt, hold: activity.begin())
        lock.withLock { waiting[request, default: []].append(expected) }
    }

    func take(request: Data) -> (attempt: UUID, shared: Bool)? {
        let taken: (Expected, Bool)? = lock.withLock {
            guard var attempts = waiting[request], !attempts.isEmpty else { return nil }
            let shared = attempts.count > 1
            let expected = attempts.removeFirst()
            waiting[request] = attempts.isEmpty ? nil : attempts
            return (expected, shared)
        }
        guard let (expected, shared) = taken else { return nil }
        expected.hold.end()
        return (expected.attempt, shared)
    }

    func drop() {
        let dropped = lock.withLock { waiting.values.flatMap { $0 } }
        for expected in dropped { expected.hold.end() }
    }
}
