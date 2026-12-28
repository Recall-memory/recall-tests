import Foundation
import RecallCore
import os

package struct VisualConnection: Hashable, Sendable {
    let id: UUID
    package let recipient: VisualRecipient
}

struct VisualReservation: Sendable {
    fileprivate let id = UUID()
    fileprivate let connection: VisualConnection
    fileprivate let permission: VisualPermission
}

package struct VisualChannel: Sendable {
    package let gate: VisualGate
    package let connection: VisualConnection

    package init(gate: VisualGate, connection: VisualConnection) {
        self.gate = gate
        self.connection = connection
    }
}

package enum VisualAttestRefusal: Error, Equatable, Sendable {
    case malformed, replayed, stale, otherUser, untrustedRelay, unidentifiedLauncher, sameProcess
    case notRegistered
}

package enum VisualAttemptStatus: Equatable, Sendable {
    case awaiting, approved, delivering, sending, delivered
    case declined, cancelled, expired, revoked, disconnected, failed, interrupted, unconfirmed
}

package struct VisualOutcome: Equatable, Sendable {
    package let status: VisualAttemptStatus
    package let at: Date

    package init(status: VisualAttemptStatus, at: Date) {
        self.status = status
        self.at = at
    }
}

package enum VisualCheckResult: Equatable, Sendable {
    case issued(Date), confirmed(Date), mismatched(Date), expired(Date)
}

package enum VisualCheckIssue: Equatable, Sendable {
    case issued, review, unavailable
}

package enum VisualCheckAnswer: Equatable, Sendable {
    case confirmed, mismatched, noCard
}

package enum VisualRelease: Equatable, Sendable {
    case whole, partial, nothing
}

package enum VisualApproveOutcome: Equatable, Sendable {
    case recorded(fetchUntil: Date)
    case unavailable, expired, outsideLimits, alreadyDecided
}

package struct VisualPending: Equatable, Sendable {
    package let attempt: UUID
    package let recipient: VisualRecipient
    package let ask: VisualAsk
    package let display: UInt32?
    package let candidates: [Int64]
    package let reviewUntil: Date
    package var region: VisualRegion?
    package var permission: VisualPermission = .review
}

package enum VisualEvent: Equatable, Sendable {
    case requested(VisualPending)
    case changed(attempt: UUID, status: VisualAttemptStatus, at: Date)
}

package struct VisualLimits: Sendable {
    package var attestation: Duration = .seconds(10)
    package var review: Duration = .seconds(120)
    package var fetch: Duration = .seconds(60)
    package var wait: Duration = .seconds(20)
    package var poll: Duration = .milliseconds(50)
    package var memory: Duration = .seconds(86_400)
    package var requests = 6
    package var requestWindow: Duration = .seconds(60)
    package var settle: Duration = .seconds(30)
    package var check: Duration = .seconds(120)
    package var regions = false
    package var sharesOpenRange = false

    package init() {}
}

struct VisualClaim: Equatable, Sendable {
    let attempt: UUID
    let ticket: UUID
    let ask: VisualAsk
    let stills: [VisualApprovedStill]
}

enum VisualDecision: Equatable, Sendable {
    case approved, awaiting, ended
}

package final class VisualGate: Sendable {
    package let origin: any VisualOrigin
    let limits: VisualLimits
    private let trust: any VisualTrust
    private let locked: @Sendable () -> Bool
    private let sessionsChanged: @Sendable () -> Void
    private let onEvent: @Sendable (VisualEvent) -> Void
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let wallClock: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void
    private let userID: UInt32
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let delivery = DispatchQueue(label: "recall.visual.events")

    package init(
        trust: any VisualTrust,
        origin: any VisualOrigin,
        locked: @escaping @Sendable () -> Bool,
        limits: VisualLimits = VisualLimits(),
        sessionsChanged: @escaping @Sendable () -> Void = {},
        onEvent: @escaping @Sendable (VisualEvent) -> Void = { _ in },
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        wallClock: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (Duration) async throws -> Void = Waits.duration,
        userID: UInt32 = getuid()
    ) {
        self.trust = trust
        self.origin = origin
        self.locked = locked
        self.limits = limits
        self.sessionsChanged = sessionsChanged
        self.onEvent = onEvent
        self.clock = clock
        self.wallClock = wallClock
        self.pause = pause
        self.userID = userID
    }

    func remoteConnection(for pairing: RemotePairing) -> VisualConnection? {
        guard let remote = trust as? RemotePairing, remote == pairing, !locked() else { return nil }
        let recipient = VisualRecipient(
            client: VisualClient(
                kind: RemotePairing.kind,
                launcher: .init(team: "", identifier: "")
            ),
            registration: pairing.id,
            session: UUID()
        )
        let connection = VisualConnection(id: UUID(), recipient: recipient)
        update { state, _ in state.connections[connection.id] = recipient }
        return connection
    }

    package func attest(
        _ evidence: VisualPeerEvidence
    ) -> Result<VisualConnection, VisualAttestRefusal> {
        guard !locked() else { return .failure(.notRegistered) }
        let relay = trust.relay
        let owner = trust.owner(of: evidence.registration)
        let result: Result<VisualConnection, VisualAttestRefusal> = update { state, now in
            guard evidence.nonce.count == 32 else { return .failure(.malformed) }
            guard evidence.observedAt <= now + limits.attestation else {
                return .failure(.stale)
            }
            guard state.nonces[evidence.nonce] == nil else { return .failure(.replayed) }
            state.nonces[evidence.nonce] = max(now, evidence.observedAt)
            guard evidence.observedAt <= now, now - evidence.observedAt < limits.attestation else {
                return .failure(.stale)
            }
            guard evidence.userID == userID else { return .failure(.otherUser) }
            guard let relay, relay.isSpecific, evidence.relay == relay else {
                return .failure(.untrustedRelay)
            }
            guard let launcher = evidence.launcher, launcher.isSpecific else {
                return .failure(.unidentifiedLauncher)
            }
            guard evidence.relayProcess != evidence.launcherProcess else {
                return .failure(.sameProcess)
            }
            guard let owner, !owner.isEmpty else { return .failure(.notRegistered) }
            let recipient = VisualRecipient(
                client: VisualClient(kind: owner, launcher: launcher),
                registration: evidence.registration,
                session: UUID()
            )
            let connection = VisualConnection(id: UUID(), recipient: recipient)
            state.connections[connection.id] = recipient
            return .success(connection)
        }
        if case .success(let connection) = result {
            guard !locked(), isRegistered(connection) else {
                disconnect(connection)
                return .failure(.notRegistered)
            }
            sessionsChanged()
        }
        return result
    }

    package var sessions: [VisualRecipient] {
        update { state, _ in Array(state.connections.values) }
    }

    package var lookupIssues: [UUID: VisualLookupIssue] {
        guard !locked() else { return [:] }
        return update { state, _ in state.lookupIssues }
    }

    package var outcomes: [UUID: VisualOutcome] {
        guard !locked() else { return [:] }
        return update { state, _ in state.outcomes }
    }

    package var awaitingReview: Set<UUID> {
        guard !locked() else { return [] }
        return update { state, _ in
            Set(
                state.attempts.values.filter {
                    $0.permission == .review && $0.status == .awaiting
                        && state.connections[$0.connection] == $0.recipient
                }.map(\.recipient.session)
            )
        }
    }

    package var checkResults: [UUID: VisualCheckResult] {
        guard !locked() else { return [:] }
        return update { state, _ in state.checkResults }
    }

    package func issueCheck(_ code: String, on connection: VisualConnection) -> VisualCheckIssue {
        let recipient = connection.recipient
        guard !locked(), standing(recipient), let permission = self.cardPermission(for: recipient)
        else { return .unavailable }
        guard case .full = permission else { return .review }
        let issued: VisualCheckIssue = update { state, now in
            guard state.connections[connection.id] == recipient else { return .unavailable }
            let recent = state.asked[connection.id, default: []]
            guard recent.count < limits.requests else { return .unavailable }
            state.asked[connection.id] = recent + [now]
            state.checks[connection.id] = Check(
                code: Array(code.utf8),
                recipient: recipient,
                permission: permission,
                until: now + limits.check
            )
            state.checkResults[recipient.session] = .issued(state.wall)
            return .issued
        }
        if issued == .issued {
            sessionsChanged()
            expireCheck(on: connection, after: limits.check + .milliseconds(500))
        }
        return issued
    }

    package func dropCheck(on connection: VisualConnection) {
        let dropped = update { state, _ in
            guard let check = state.checks.removeValue(forKey: connection.id) else { return false }
            state.checkResults[check.recipient.session] = nil
            return true
        }
        if dropped { sessionsChanged() }
    }

    private func expireCheck(on connection: VisualConnection, after duration: Duration) {
        let pause = pause
        let session = connection.recipient.session
        Task { [weak self] in
            try? await pause(duration)
            guard let self else { return }
            let expired = self.update { state, _ -> Bool in
                guard case .expired = state.checkResults[session] else { return false }
                return true
            }
            if expired { self.sessionsChanged() }
        }
    }

    package func answerCheck(_ answer: String, on connection: VisualConnection)
        -> VisualCheckAnswer
    {
        let recipient = connection.recipient
        let permission = self.cardPermission(for: recipient)
        let refused = locked() || !standing(recipient)
        var voided = false
        let answered: VisualCheckAnswer = update { state, now in
            guard let check = state.checks.removeValue(forKey: connection.id) else {
                return .noCard
            }
            guard !refused, state.connections[connection.id] == recipient,
                check.recipient == recipient, check.permission == permission, now < check.until
            else {
                voided = state.checkResults.removeValue(forKey: recipient.session) != nil
                return .noCard
            }
            let given = Array(answer.utf8)
            let same =
                given.count == check.code.count
                && zip(given, check.code).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
            state.checkResults[recipient.session] =
                same ? .confirmed(state.wall) : .mismatched(state.wall)
            return same ? .confirmed : .mismatched
        }
        if answered != .noCard || voided { sessionsChanged() }
        return answered
    }

    package func disconnect(_ connection: VisualConnection) {
        let closed = update { state, now in
            guard state.connections.removeValue(forKey: connection.id) != nil else { return false }
            state.reservations[connection.id] = nil
            state.lookupIssues[connection.recipient.session] = nil
            for (id, attempt) in state.attempts where attempt.connection == connection.id {
                state.end(id, .disconnected, now: now)
            }
            state.checks[connection.id] = nil
            if !state.connections.values.contains(where: {
                $0.session == connection.recipient.session
            }) {
                state.outcomes[connection.recipient.session] = nil
                state.checkResults[connection.recipient.session] = nil
            }
            return true
        }
        if closed { sessionsChanged() }
    }

    package func revoke(session: UUID) {
        let closed = update { state, now in
            for (id, attempt) in state.attempts where attempt.recipient.session == session {
                state.end(id, .revoked, now: now)
            }
            let open = state.connections.count
            state.lookupIssues[session] = nil
            state.outcomes[session] = nil
            state.checkResults[session] = nil
            state.checks = state.checks.filter { $0.value.recipient.session != session }
            state.connections = state.connections.filter { $0.value.session != session }
            state.reservations = state.reservations.filter { state.connections[$0.key] != nil }
            return state.connections.count < open
        }
        if closed { sessionsChanged() }
    }

    package func permissionChanged(registration: UUID) {
        update { state, now in
            for (id, recipient) in state.connections where recipient.registration == registration {
                state.reservations[id] = nil
                state.lookupIssues[recipient.session] = nil
                state.checks[id] = nil
                state.checkResults[recipient.session] = nil
            }
            for (id, attempt) in state.attempts where attempt.recipient.registration == registration
            {
                state.end(id, .revoked, now: now)
            }
            if state.open?.share.registration == registration { state.endShare(now: now) }
        }
    }

    package func revokeAll() {
        let closed = update { state, now in
            let hadShare = state.endShare(now: now)
            for id in state.attempts.keys { state.end(id, .revoked, now: now) }
            let hadSessions = !state.connections.isEmpty || hadShare
            state.connections.removeAll()
            state.reservations.removeAll()
            state.lookupIssues.removeAll()
            state.outcomes.removeAll()
            state.checks.removeAll()
            state.checkResults.removeAll()
            return hadSessions
        }
        if closed { sessionsChanged() }
    }

    package func canReview(_ pending: VisualPending) -> Bool {
        let recipient = pending.recipient
        guard !locked(), pending.permission == .review, standing(recipient),
            self.permission(for: recipient) == .review
        else { return false }
        return update { state, _ in
            guard let attempt = state.attempts[pending.attempt],
                attempt.recipient == recipient, attempt.permission == .review,
                state.connections[attempt.connection] == recipient,
                case .awaiting = attempt.phase
            else { return false }
            return true
        }
    }

    package func previewUnavailable(_ id: UUID) {
        update { state, now in
            guard let attempt = state.attempts[id], attempt.permission == .review,
                case .awaiting = attempt.phase
            else { return }
            state.end(id, .failed, now: now)
        }
    }

    package func status(attempt: UUID) -> VisualAttemptStatus? {
        update { state, _ in state.attempts[attempt]?.status }
    }

    package func approve(
        attempt id: UUID,
        submission: UUID,
        recipient: VisualRecipient,
        stills: [VisualApprovedStill]
    ) -> VisualApproveOutcome {
        let refused =
            locked() || !standing(recipient) || self.permission(for: recipient) != .review
        let outcome: VisualApproveOutcome = update { state, now in
            guard state.submissions[submission] == nil else { return .alreadyDecided }
            guard var attempt = state.attempts[id] else { return .unavailable }
            switch attempt.phase {
            case .ended(.expired): return .expired
            case .ended: return .unavailable
            case .approved, .delivering, .sending: return .alreadyDecided
            case .awaiting: break
            }
            guard !refused, attempt.permission == .review,
                state.connections[attempt.connection] == recipient,
                attempt.recipient == recipient
            else { return .unavailable }
            guard Self.fits(stills, attempt: attempt, now: state.wall) else {
                return .outsideLimits
            }
            state.submissions[submission] = Use(status: .approved, at: now)
            attempt.submission = submission
            attempt.phase = .approved(stills: stills, fetchUntil: now + limits.fetch)
            state.attempts[id] = attempt
            state.events.append(.changed(attempt: id, status: .approved, at: state.wall))
            return .recorded(fetchUntil: state.wall.addingTimeInterval(Self.seconds(limits.fetch)))
        }
        if case .recorded = outcome { wake(after: limits.fetch + .milliseconds(500)) }
        return outcome
    }

    @discardableResult
    package func decline(attempt id: UUID) -> VisualAttemptStatus? {
        update { state, now in
            switch state.attempts[id]?.phase {
            case .awaiting, .approved, .delivering: state.end(id, .declined, now: now)
            default: break
            }
            return state.attempts[id]?.status
        }
    }

    @discardableResult
    package func revoke(submission: UUID) -> VisualAttemptStatus {
        update { state, now in
            if let found = state.attempts.first(where: { $0.value.submission == submission }) {
                switch found.value.phase {
                case .approved, .delivering:
                    state.end(found.key, .revoked, now: now)
                    return .revoked
                case .awaiting, .sending, .ended:
                    return found.value.status
                }
            }
            if let use = state.submissions[submission] { return use.status }
            state.submissions[submission] = Use(status: .revoked, at: now)
            return .revoked
        }
    }

    @discardableResult
    package func settle(
        attempt id: UUID,
        on connection: VisualConnection,
        release: VisualRelease,
        at time: Date
    ) -> VisualAttemptStatus? {
        update { state, now in
            guard let attempt = state.attempts[id], attempt.connection == connection.id else {
                return nil
            }
            if release == .nothing { state.unlist(id) }
            guard case .sending(_, let since) = attempt.phase else { return attempt.status }
            let outcome: VisualAttemptStatus =
                switch release {
                case .whole: .delivered
                case .partial: .interrupted
                case .nothing: .failed
                }
            state.resolve(id, outcome, now: now, at: min(max(time, since), state.wall))
            return outcome
        }
    }

    package func isRegistered(_ connection: VisualConnection) -> Bool {
        let recipient = connection.recipient
        return isOpen(connection) && standing(recipient)
    }

    func reserve(on connection: VisualConnection) -> VisualReservation? {
        guard !locked(), standing(connection.recipient),
            let permission = self.permission(for: connection.recipient)
        else { return nil }
        var cleared = false
        let reservation: VisualReservation? = update { state, now in
            guard state.connections[connection.id] == connection.recipient else { return nil }
            let recent = state.asked[connection.id, default: []]
            guard recent.count < limits.requests else { return nil }
            state.asked[connection.id] = recent + [now]
            let ticket = VisualReservation(connection: connection, permission: permission)
            state.reservations[connection.id] = ticket.id
            cleared = state.lookupIssues.removeValue(forKey: connection.recipient.session) != nil
            return ticket
        }
        if cleared { sessionsChanged() }
        return reservation
    }

    func mayLookUp(for reservation: VisualReservation) -> Bool {
        guard reservation.permission == .review else { return true }
        return update { state, _ in !state.isReviewing(besides: reservation.connection.id) }
    }

    @discardableResult
    func noCandidates(for reservation: VisualReservation, issue: VisualLookupIssue) -> Bool {
        let connection = reservation.connection
        let recipient = connection.recipient
        guard !locked(), standing(recipient),
            self.permission(for: recipient) == reservation.permission
        else { return false }
        let changed = update { state, _ in
            guard state.reservations[connection.id] == reservation.id,
                state.connections[connection.id] == recipient
            else { return false }
            state.reservations[connection.id] = nil
            state.lookupIssues[recipient.session] = issue
            return true
        }
        if changed { sessionsChanged() }
        return changed
    }

    func request(
        _ ask: VisualAsk,
        display: UInt32?,
        candidates: [Int64],
        region: VisualRegion? = nil,
        reservation: VisualReservation?
    ) -> VisualPending? {
        guard let reservation else { return nil }
        let connection = reservation.connection
        let permission = reservation.permission
        let eligible =
            !locked() && standing(connection.recipient)
            && self.permission(for: connection.recipient) == permission
        let pending: VisualPending? = update { state, now in
            guard state.reservations[connection.id] == reservation.id else { return nil }
            state.reservations[connection.id] = nil
            guard eligible,
                region == nil || (limits.regions && ask.instant != nil && display != nil),
                let recipient = state.connections[connection.id],
                recipient == connection.recipient,
                permission != .review || !state.isReviewing(besides: connection.id)
            else { return nil }
            for (id, attempt) in state.attempts where attempt.connection == connection.id {
                switch attempt.phase {
                case .awaiting, .approved, .delivering: state.end(id, .cancelled, now: now)
                case .sending, .ended: break
                }
            }
            let id = UUID()
            state.attempts[id] = Attempt(
                connection: connection.id,
                recipient: recipient,
                ask: ask,
                display: display,
                candidates: candidates,
                region: region,
                permission: permission,
                reviewUntil: now + limits.review
            )
            let pending = VisualPending(
                attempt: id,
                recipient: recipient,
                ask: ask,
                display: display,
                candidates: candidates,
                reviewUntil: state.wall.addingTimeInterval(Self.seconds(limits.review)),
                region: region,
                permission: permission
            )
            if permission == .review { state.events.append(.requested(pending)) }
            return pending
        }
        if let pending, pending.permission == .review {
            wake(after: limits.review + .milliseconds(500))
        }
        return pending
    }

    func decision(_ id: UUID, on connection: VisualConnection) async -> VisualDecision {
        let deadline = clock() + limits.wait
        while true {
            let phase = update { state, _ -> VisualDecision in
                guard let attempt = state.attempts[id], attempt.connection == connection.id,
                    attempt.permission == .review
                else {
                    return .ended
                }
                switch attempt.phase {
                case .awaiting: return .awaiting
                case .approved: return .approved
                case .delivering, .sending, .ended: return .ended
                }
            }
            switch phase {
            case .approved: return Task.isCancelled ? .ended : .approved
            case .ended: return .ended
            case .awaiting: break
            }
            guard !Task.isCancelled else { return cancel(id, on: connection) }
            guard clock() < deadline else { return .awaiting }
            do {
                try await pause(limits.poll)
            } catch {
                return cancel(id, on: connection)
            }
        }
    }

    func directClaim(
        _ id: UUID,
        on connection: VisualConnection,
        stills: [VisualApprovedStill]
    ) -> VisualClaim? {
        let permission = self.permission(for: connection.recipient)
        let refused = locked() || !standing(connection.recipient)
        return update { state, now in
            guard var attempt = state.attempts[id], attempt.connection == connection.id,
                case .full = attempt.permission, case .awaiting = attempt.phase
            else { return nil }
            guard !refused, attempt.permission == permission,
                state.allows(attempt, stills: stills, sharesOpenRange: limits.sharesOpenRange),
                state.connections[connection.id] == connection.recipient
            else {
                state.end(id, .revoked, now: now)
                return nil
            }
            guard stills.map(\.frameID) == attempt.candidates,
                Self.fits(stills, attempt: attempt, now: state.wall)
            else {
                state.end(id, .failed, now: now)
                return nil
            }
            let ticket = UUID()
            attempt.phase = .delivering(
                stills: stills,
                fetchUntil: now + limits.fetch,
                ticket: ticket
            )
            state.attempts[id] = attempt
            state.events.append(.changed(attempt: id, status: .delivering, at: state.wall))
            return VisualClaim(attempt: id, ticket: ticket, ask: attempt.ask, stills: stills)
        }
    }

    func consume(_ id: UUID, on connection: VisualConnection) -> VisualClaim? {
        let refused =
            locked() || !standing(connection.recipient)
            || self.permission(for: connection.recipient) != .review
        return update { state, now in
            guard var attempt = state.attempts[id], attempt.connection == connection.id,
                state.connections[connection.id] == connection.recipient,
                attempt.permission == .review,
                case .approved(let stills, let fetchUntil) = attempt.phase
            else { return nil }
            guard !refused else {
                state.end(id, .revoked, now: now)
                return nil
            }
            let ticket = UUID()
            attempt.phase = .delivering(stills: stills, fetchUntil: fetchUntil, ticket: ticket)
            state.attempts[id] = attempt
            state.events.append(.changed(attempt: id, status: .delivering, at: state.wall))
            return VisualClaim(
                attempt: id,
                ticket: ticket,
                ask: attempt.ask,
                stills: stills
            )
        }
    }

    func commit(_ claim: VisualClaim, on connection: VisualConnection, digests: [String]) -> Bool {
        let permission = self.permission(for: connection.recipient)
        let unavailable = locked() || !standing(connection.recipient)
        let committed = update { state, now in
            guard let attempt = state.attempts[claim.attempt],
                attempt.connection == connection.id,
                case .delivering(let stills, let fetchUntil, let ticket) = attempt.phase,
                ticket == claim.ticket
            else { return false }
            let open = state.connections[attempt.connection] == connection.recipient
            let refused =
                unavailable || attempt.permission != permission
                || !state.allows(
                    attempt,
                    stills: stills,
                    sharesOpenRange: limits.sharesOpenRange
                )
            guard open, !refused, now < fetchUntil, digests == stills.map(\.sha256) else {
                let reason: VisualAttemptStatus =
                    !open
                    ? .disconnected : refused ? .revoked : now >= fetchUntil ? .expired : .failed
                state.end(claim.attempt, reason, now: now)
                return false
            }
            var sent = attempt
            sent.phase = .sending(settleBy: now + limits.settle, since: state.wall)
            sent.sending = stills
            state.attempts[claim.attempt] = sent
            if let submission = sent.submission {
                state.submissions[submission] = Use(status: .sending, at: now)
            }
            state.events.append(.changed(attempt: claim.attempt, status: .sending, at: state.wall))
            if limits.sharesOpenRange { state.list(sent) }
            return true
        }
        if committed { wake(after: limits.settle + .milliseconds(500)) }
        return committed
    }

    package func permitsRelease(of id: UUID, on connection: VisualConnection) -> Bool {
        guard !locked(), isRegistered(connection),
            let permission = self.permission(for: connection.recipient)
        else { return false }
        return update { state, _ in
            guard let attempt = state.attempts[id], attempt.connection == connection.id,
                state.connections[connection.id] == connection.recipient,
                case .sending = attempt.phase,
                state.allows(
                    attempt,
                    stills: attempt.sending,
                    sharesOpenRange: limits.sharesOpenRange
                )
            else { return false }
            return attempt.permission == permission
        }
    }

    package func sending(_ id: UUID) -> [VisualApprovedStill] {
        update { state, _ in state.attempts[id]?.sending ?? [] }
    }

    private func wake(after duration: Duration) {
        let pause = pause
        Task { [weak self] in
            try? await pause(duration)
            self?.update { _, _ in }
        }
    }

    func fail(_ claim: VisualClaim) {
        update { state, now in
            guard case .delivering(_, _, let ticket) = state.attempts[claim.attempt]?.phase,
                ticket == claim.ticket
            else { return }
            state.end(claim.attempt, .failed, now: now)
        }
    }

    func release(_ claim: VisualClaim) {
        update { state, now in
            guard var attempt = state.attempts[claim.attempt],
                case .delivering(let stills, let fetchUntil, let ticket) = attempt.phase,
                ticket == claim.ticket
            else { return }
            guard attempt.permission == .review else {
                state.end(claim.attempt, .cancelled, now: now)
                return
            }
            attempt.phase = .approved(stills: stills, fetchUntil: fetchUntil)
            state.attempts[claim.attempt] = attempt
            state.events.append(.changed(attempt: claim.attempt, status: .approved, at: state.wall))
        }
    }

    private func permission(for recipient: VisualRecipient) -> VisualPermission? {
        guard limits.sharesOpenRange else { return trust.permission(for: recipient) }
        guard recipient.client.kind != RemotePairing.kind,
            trust.permission(for: recipient) != nil
        else { return nil }
        return update { state, _ in
            guard let open = state.open, open.share.registration == recipient.registration,
                open.share.launcher == recipient.client.launcher
            else { return nil }
            return .full(open.share.id)
        }
    }

    private func cardPermission(for recipient: VisualRecipient) -> VisualPermission? {
        guard limits.sharesOpenRange else { return trust.permission(for: recipient) }
        return trust.permission(for: recipient).map { _ in .full(recipient.registration) }
    }

    @discardableResult
    package func open(_ share: VisualShare) -> Bool {
        guard limits.sharesOpenRange, share.isWellFormed, !locked(),
            trust.owner(of: share.registration) != nil
        else { return false }
        let opened = update { state, now in
            guard share.choice.until <= state.wall else { return false }
            state.endShare(now: now)
            state.open = OpenShare(
                share: share,
                until: now + VisualShare.openFor,
                closesAt: state.wall.addingTimeInterval(Self.seconds(VisualShare.openFor))
            )
            return true
        }
        guard opened else { return false }
        sessionsChanged()
        let pause = pause
        Task { [weak self] in
            try? await pause(VisualShare.openFor + .milliseconds(500))
            self?.sessionsChanged()
        }
        return true
    }

    package func closeShare() {
        let closed = update { state, now in state.endShare(now: now) }
        if closed { sessionsChanged() }
    }

    package var openShare: VisualShareStatus? {
        guard !locked() else { return nil }
        guard let share = update({ state, _ in state.open?.share }) else { return nil }
        guard trust.owner(of: share.registration) != nil else {
            closeShare()
            return nil
        }
        return update { state, _ in
            state.open.map { VisualShareStatus(share: $0.share, closesAt: $0.closesAt) }
        }
    }

    package var sentPictures: [VisualSentPicture] {
        update { state, _ in state.sent }
    }

    func shareOpen(to connection: VisualConnection) -> VisualShare? {
        guard !locked(), case .full(let id) = self.permission(for: connection.recipient),
            let open = openShare, open.share.id == id
        else { return nil }
        return open.share
    }

    private func standing(_ recipient: VisualRecipient) -> Bool {
        trust.owner(of: recipient.registration) == recipient.client.kind
    }

    private func isOpen(_ connection: VisualConnection) -> Bool {
        update { state, _ in state.connections[connection.id] == connection.recipient }
    }

    private func cancel(_ id: UUID, on connection: VisualConnection) -> VisualDecision {
        update { state, now in
            if let attempt = state.attempts[id], attempt.connection == connection.id,
                case .awaiting = attempt.phase
            {
                state.end(id, .cancelled, now: now)
            }
            return .ended
        }
    }

    private func update<Result>(
        _ body: (inout State, ContinuousClock.Instant) -> Result
    ) -> Result {
        let emit = onEvent
        return state.withLockUnchecked { state in
            let now = clock()
            state.wall = wallClock()
            state.settle(now: now, limits: limits)
            let result = body(&state, now)
            let events = state.events
            state.events = []
            if !events.isEmpty {
                delivery.async { events.forEach(emit) }
            }
            return result
        }
    }

    static func fits(_ stills: [VisualApprovedStill], attempt: Attempt, now: Date) -> Bool {
        let hex = Set("0123456789abcdef")
        guard (1...RecallQueries.visualStillLimit).contains(stills.count),
            Set(stills.map(\.frameID)).count == stills.count,
            stills.allSatisfy({ attempt.candidates.contains($0.frameID) }),
            Set(stills.map(\.displayID)).count == 1,
            attempt.display.map({ wanted in stills.allSatisfy { $0.displayID == wanted } }) ?? true,
            zip(stills, stills.dropFirst()).allSatisfy({ $0.capturedAt < $1.capturedAt }),
            stills.allSatisfy({ $0.sha256.count == 64 && $0.sha256.allSatisfy(hex.contains) }),
            stills.allSatisfy({ $0.capturedAt <= now }),
            stills.allSatisfy({ $0.crop?.region == attempt.region })
        else { return false }
        switch attempt.ask {
        case .instant(let at):
            let oldest = at.addingTimeInterval(-RecallQueries.visualStaleLimit)
            return stills.count == 1
                && stills.allSatisfy { $0.capturedAt <= at && $0.capturedAt >= oldest }
        case .interval(let since, let until):
            return stills.allSatisfy { $0.capturedAt >= since && $0.capturedAt < until }
        }
    }

    static let mostSentShown = 100

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    enum Phase: Equatable, Sendable {
        case awaiting
        case approved(stills: [VisualApprovedStill], fetchUntil: ContinuousClock.Instant)
        case delivering(
            stills: [VisualApprovedStill],
            fetchUntil: ContinuousClock.Instant,
            ticket: UUID
        )
        case sending(settleBy: ContinuousClock.Instant, since: Date)
        case ended(VisualAttemptStatus)
    }

    struct Attempt: Sendable {
        let connection: UUID
        let recipient: VisualRecipient
        let ask: VisualAsk
        let display: UInt32?
        let candidates: [Int64]
        let region: VisualRegion?
        let permission: VisualPermission
        let reviewUntil: ContinuousClock.Instant
        var submission: UUID?
        var sending: [VisualApprovedStill] = []
        var phase = Phase.awaiting
        var endedAt: ContinuousClock.Instant?

        var status: VisualAttemptStatus {
            switch phase {
            case .awaiting: .awaiting
            case .approved: .approved
            case .delivering: .delivering
            case .sending: .sending
            case .ended(let status): status
            }
        }
    }

    struct Check: Sendable {
        let code: [UInt8]
        let recipient: VisualRecipient
        let permission: VisualPermission
        let until: ContinuousClock.Instant
    }

    struct Use: Sendable {
        var status: VisualAttemptStatus
        var at: ContinuousClock.Instant
    }

    struct OpenShare: Sendable {
        let share: VisualShare
        let until: ContinuousClock.Instant
        let closesAt: Date
    }

    struct State: Sendable {
        var open: OpenShare?
        var sent: [VisualSentPicture] = []
        var nonces: [Data: ContinuousClock.Instant] = [:]
        var connections: [UUID: VisualRecipient] = [:]
        var reservations: [UUID: UUID] = [:]
        var lookupIssues: [UUID: VisualLookupIssue] = [:]
        var outcomes: [UUID: VisualOutcome] = [:]
        var checks: [UUID: Check] = [:]
        var checkResults: [UUID: VisualCheckResult] = [:]
        var attempts: [UUID: Attempt] = [:]
        var asked: [UUID: [ContinuousClock.Instant]] = [:]
        var submissions: [UUID: Use] = [:]
        var events: [VisualEvent] = []
        var wall = Date.distantPast

        func isReviewing(besides connection: UUID) -> Bool {
            attempts.values.contains {
                $0.permission == .review && $0.connection != connection && $0.status == .awaiting
            }
        }

        mutating func end(_ id: UUID, _ status: VisualAttemptStatus, now: ContinuousClock.Instant) {
            switch attempts[id]?.phase {
            case .awaiting, .approved, .delivering: close(id, status, now: now, at: wall)
            case .sending, .ended, nil: break
            }
        }

        mutating func resolve(
            _ id: UUID,
            _ status: VisualAttemptStatus,
            now: ContinuousClock.Instant,
            at time: Date
        ) {
            guard case .sending = attempts[id]?.phase else { return }
            close(id, status, now: now, at: time)
        }

        private mutating func close(
            _ id: UUID,
            _ status: VisualAttemptStatus,
            now: ContinuousClock.Instant,
            at time: Date
        ) {
            guard var attempt = attempts[id] else { return }
            attempt.phase = .ended(status)
            attempt.endedAt = now
            attempts[id] = attempt
            if connections.values.contains(attempt.recipient) {
                outcomes[attempt.recipient.session] = VisualOutcome(status: status, at: time)
            }
            if let submission = attempt.submission {
                submissions[submission] = Use(status: status, at: now)
            }
            events.append(.changed(attempt: id, status: status, at: time))
        }

        func allows(
            _ attempt: Attempt,
            stills: [VisualApprovedStill],
            sharesOpenRange: Bool
        ) -> Bool {
            guard sharesOpenRange else { return true }
            guard let share = open?.share else { return false }
            return attempt.permission == .full(share.id) && !stills.isEmpty
                && stills.allSatisfy(share.includes)
        }

        mutating func list(_ attempt: Attempt) {
            guard case .full(let share) = attempt.permission else { return }
            for still in attempt.sending {
                if let known = sent.firstIndex(where: {
                    $0.share == share && $0.frameID == still.frameID
                }) {
                    sent[known].sentAt = wall
                    sent[known].times += 1
                } else {
                    sent.append(
                        VisualSentPicture(
                            share: share,
                            frameID: still.frameID,
                            kind: attempt.recipient.client.kind,
                            capturedAt: still.capturedAt,
                            sentAt: wall
                        )
                    )
                }
            }
            sent.removeFirst(max(0, sent.count - VisualGate.mostSentShown))
        }

        mutating func unlist(_ id: UUID) {
            guard let attempt = attempts[id], case .full(let share) = attempt.permission
            else { return }
            attempts[id]?.sending = []
            for still in attempt.sending {
                guard
                    let known = sent.firstIndex(where: {
                        $0.share == share && $0.frameID == still.frameID
                    })
                else { continue }
                sent[known].times -= 1
                if sent[known].times == 0 { sent.remove(at: known) }
            }
        }

        @discardableResult
        mutating func endShare(now: ContinuousClock.Instant) -> Bool {
            guard let share = open?.share else { return false }
            open = nil
            for (id, attempt) in attempts where attempt.permission == .full(share.id) {
                end(id, .revoked, now: now)
            }
            return true
        }

        mutating func settle(now: ContinuousClock.Instant, limits: VisualLimits) {
            if let open, now >= open.until { endShare(now: now) }
            for (id, attempt) in attempts {
                switch attempt.phase {
                case .awaiting where now >= attempt.reviewUntil:
                    end(id, .expired, now: now)
                case .approved(_, let fetchUntil) where now >= fetchUntil,
                    .delivering(_, let fetchUntil, _) where now >= fetchUntil:
                    end(id, .expired, now: now)
                case .sending(let settleBy, _) where now >= settleBy:
                    let deadline = wall.addingTimeInterval(-VisualGate.seconds(now - settleBy))
                    resolve(id, .unconfirmed, now: now, at: deadline)
                default:
                    break
                }
            }
            for (id, check) in checks where now >= check.until {
                checks[id] = nil
                if case .issued = checkResults[check.recipient.session] {
                    checkResults[check.recipient.session] = .expired(wall)
                }
            }
            let horizon = limits.review + limits.fetch + limits.attestation
            attempts = attempts.filter { entry in
                entry.value.endedAt.map { now - $0 < horizon } ?? true
            }
            asked = asked.compactMapValues { times in
                let recent = times.filter { now - $0 < limits.requestWindow }
                return recent.isEmpty ? nil : recent
            }
            submissions = submissions.filter { now - $0.value.at < limits.memory }
            nonces = nonces.filter { now - $0.value < limits.attestation }
        }
    }
}
