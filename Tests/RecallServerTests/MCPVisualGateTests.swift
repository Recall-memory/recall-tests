import Foundation
import Testing

@testable import RecallServer

private struct GateRig {
    let registration = UUID()
    let trust: TestTrust
    let locked = VisualLocks(false)
    let now = VisualLocks(ContinuousClock.now)
    let events = VisualLocks<[VisualEvent]>([])
    let gate: VisualGate
    let asked = Date().addingTimeInterval(-60)

    init(wait: Duration = .zero, wall: Date? = nil, advancing advanced: Duration? = nil) {
        trust = TestTrust(owners: [registration: "t3"])
        var limits = VisualLimits()
        limits.wait = wait
        limits.poll = .milliseconds(1)
        let now = now
        let locked = locked
        let events = events
        gate = VisualGate(
            trust: trust,
            origin: TestOrigin(),
            locked: { locked.value },
            limits: limits,
            onEvent: { event in events.update { $0.append(event) } },
            clock: { now.value },
            wallClock: { wall ?? Date() },
            pause: { duration in
                if duration == advanced {
                    now.update { $0 = $0 + duration }
                } else {
                    try await Task.sleep(for: duration)
                }
            }
        )
    }

    func statuses(of attempt: UUID) -> [VisualAttemptStatus] {
        events.value.compactMap { event in
            guard case .changed(attempt, let status, _) = event else { return nil }
            return status
        }
    }

    func evidence(
        nonce: Data = Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
        observedAt: ContinuousClock.Instant? = nil,
        userID: UInt32 = getuid(),
        relay: VisualCodeIdentity = TestTrust.relayIdentity,
        launcher: VisualCodeIdentity? = TestTrust.launcherIdentity,
        launcherProcess: UInt64 = 6 << 32 | 1,
        registration: UUID? = nil
    ) -> VisualPeerEvidence {
        VisualFixture.evidence(
            registration: registration ?? self.registration,
            nonce: nonce,
            observedAt: observedAt ?? now.value,
            userID: userID,
            relay: relay,
            launcher: launcher,
            launcherProcess: launcherProcess
        )
    }

    func connect() throws -> VisualConnection { try gate.attest(evidence()).get() }

    func advance(_ duration: Duration) { now.update { $0 = $0 + duration } }

    func request(on connection: VisualConnection) throws -> VisualPending {
        let reservation = try #require(gate.reserve(on: connection))
        return try #require(
            gate.request(
                .instant(asked),
                display: nil,
                candidates: [7],
                reservation: reservation
            )
        )
    }

    func reask(on connection: VisualConnection) -> VisualPending? {
        guard let reservation = gate.reserve(on: connection) else { return nil }
        return gate.request(.instant(asked), display: nil, candidates: [], reservation: reservation)
    }

    func still(_ frameID: Int64 = 7, at time: Date? = nil) -> VisualApprovedStill {
        VisualApprovedStill(
            frameID: frameID,
            displayID: 1,
            capturedAt: time ?? asked.addingTimeInterval(-1),
            sha256: String(repeating: "a", count: 64)
        )
    }

    func approve(_ pending: VisualPending, submission: UUID = UUID()) -> VisualApproveOutcome {
        gate.approve(
            attempt: pending.attempt,
            submission: submission,
            recipient: pending.recipient,
            stills: [still()]
        )
    }

    func status(_ pending: VisualPending) -> VisualAttemptStatus? {
        gate.status(attempt: pending.attempt)
    }

    @discardableResult
    func settle(
        _ pending: VisualPending,
        _ release: VisualRelease,
        on connection: VisualConnection,
        at time: Date = Date()
    ) -> VisualAttemptStatus? {
        gate.settle(attempt: pending.attempt, on: connection, release: release, at: time)
    }
}

struct MCPVisualGateTests {
    @Test func attestationAcceptsOnlyFreshOneTimeEvidenceFromTheSignedRelay() throws {
        let rig = GateRig()
        let nonce = Data(repeating: 9, count: 32)
        let first = try rig.gate.attest(rig.evidence(nonce: nonce)).get()
        #expect(first.recipient.client.kind == "t3")
        #expect(first.recipient.client.launcher == TestTrust.launcherIdentity)
        #expect(first.recipient.registration == rig.registration)
        #expect(rig.gate.attest(rig.evidence(nonce: nonce)) == .failure(.replayed))
        let second = try rig.connect()
        #expect(second.recipient.session != first.recipient.session)

        let refused: [(VisualPeerEvidence, VisualAttestRefusal)] = [
            (rig.evidence(nonce: Data(repeating: 1, count: 31)), .malformed),
            (rig.evidence(observedAt: rig.now.value - .seconds(10)), .stale),
            (rig.evidence(observedAt: rig.now.value + .seconds(1)), .stale),
            (rig.evidence(userID: getuid() + 1), .otherUser),
            (
                rig.evidence(
                    relay: VisualCodeIdentity(team: "OTHERTEAM1", identifier: "recall.relay")
                ),
                .untrustedRelay
            ),
            (rig.evidence(launcher: nil), .unidentifiedLauncher),
            (
                rig.evidence(launcher: VisualCodeIdentity(team: "", identifier: "example.host")),
                .unidentifiedLauncher
            ),
            (
                rig.evidence(launcher: VisualCodeIdentity(team: "NODETEAM01", identifier: "node")),
                .unidentifiedLauncher
            ),
            (
                rig.evidence(
                    launcher: VisualCodeIdentity(
                        team: "APPLE00001",
                        identifier: "com.apple.python3"
                    )
                ),
                .unidentifiedLauncher
            ),
            (
                rig.evidence(
                    launcher: VisualCodeIdentity(team: "PYTEAM0001", identifier: "python3.12")
                ),
                .unidentifiedLauncher
            ),
            (
                rig.evidence(
                    launcher: VisualCodeIdentity(
                        team: "MSTEAM0001",
                        identifier: "com.microsoft.pwsh"
                    )
                ),
                .unidentifiedLauncher
            ),
            (rig.evidence(observedAt: rig.now.value + .seconds(11)), .stale),
            (rig.evidence(launcherProcess: 7 << 32 | 1), .sameProcess),
            (rig.evidence(registration: UUID()), .notRegistered),
        ]
        for (evidence, reason) in refused {
            #expect(rig.gate.attest(evidence) == .failure(reason), "\(reason)")
            let unstored =
                reason == .malformed || evidence.observedAt > rig.now.value + .seconds(10)
            let again: VisualAttestRefusal = unstored ? reason : .replayed
            #expect(rig.gate.attest(evidence) == .failure(again), "\(reason)")
        }
        rig.advance(.seconds(11))
        let replayed = rig.evidence(nonce: nonce, observedAt: rig.now.value - .seconds(11))
        #expect(rig.gate.attest(replayed) == .failure(.stale))
    }

    @Test func anApprovalIsBoundToItsAttemptConnectionAndShape() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let other = try rig.connect()
        let pending = try rig.request(on: connection)
        let good = rig.still()
        func digest(_ text: String) -> VisualApprovedStill {
            VisualApprovedStill(
                frameID: 7,
                displayID: 1,
                capturedAt: good.capturedAt,
                sha256: text
            )
        }
        let shapes: [[VisualApprovedStill]] = [
            [],
            [good, rig.still(8, at: good.capturedAt.addingTimeInterval(0.5))],
            [rig.still(at: rig.asked.addingTimeInterval(1))],
            [rig.still(at: rig.asked.addingTimeInterval(-6))],
            [digest(String(repeating: "A", count: 64))],
            [digest(String(repeating: "a", count: 63))],
            [rig.still(9)],
        ]
        for stills in shapes {
            let outcome = rig.gate.approve(
                attempt: pending.attempt,
                submission: UUID(),
                recipient: pending.recipient,
                stills: stills
            )
            #expect(outcome == .outsideLimits, "\(stills)")
        }
        #expect(rig.reask(on: other) == nil)
        #expect(
            rig.gate.approve(
                attempt: pending.attempt,
                submission: UUID(),
                recipient: other.recipient,
                stills: [good]
            ) == .unavailable
        )
        #expect(rig.status(pending) == .awaiting)

        let submission = UUID()
        guard case .recorded = rig.approve(pending, submission: submission) else {
            Issue.record("not recorded")
            return
        }
        #expect(rig.approve(pending) == .alreadyDecided)
        let stranger = try rig.request(on: other)
        #expect(rig.approve(stranger, submission: submission) == .alreadyDecided)
        #expect(rig.gate.consume(pending.attempt, on: other) == nil)
        let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
        #expect(rig.gate.consume(pending.attempt, on: connection) == nil)
        #expect(rig.gate.commit(claim, on: other, digests: [good.sha256]) == false)
        #expect(rig.gate.commit(claim, on: connection, digests: [good.sha256]))
        #expect(rig.status(pending) == .sending)
        #expect(rig.gate.commit(claim, on: connection, digests: [good.sha256]) == false)
        #expect(rig.settle(pending, .whole, on: connection) == .delivered)
    }

    @Test func concurrentFetchesConsumeExactlyOnce() async throws {
        let rig = GateRig()
        for _ in 0..<20 {
            let connection = try rig.connect()
            let pending = try rig.request(on: connection)
            guard case .recorded = rig.approve(pending) else {
                Issue.record("not recorded")
                return
            }
            let gate = rig.gate
            let claims = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<16 {
                    group.addTask { gate.consume(pending.attempt, on: connection) != nil }
                }
                var won = 0
                for await claimed in group where claimed { won += 1 }
                return won
            }
            #expect(claims == 1)
        }
    }

    @Test func expiryEndsReviewsAndUnfetchedApprovals() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let slow = try rig.request(on: connection)
        rig.advance(.seconds(120))
        #expect(rig.status(slow) == .expired)
        #expect(rig.approve(slow) == .expired)

        let unfetched = try rig.request(on: connection)
        guard case .recorded(let until) = rig.approve(unfetched) else {
            Issue.record("not recorded")
            return
        }
        #expect(abs(until.timeIntervalSinceNow - 60) < 5)
        rig.advance(.seconds(60))
        #expect(rig.gate.consume(unfetched.attempt, on: connection) == nil)
        #expect(rig.status(unfetched) == .expired)

        let late = try rig.request(on: connection)
        _ = rig.approve(late)
        let claim = try #require(rig.gate.consume(late.attempt, on: connection))
        rig.advance(.seconds(61))
        let digests = claim.stills.map(\.sha256)
        #expect(rig.gate.commit(claim, on: connection, digests: digests) == false)
        #expect(rig.status(late) == .expired)
    }

    @Test func disconnectLockRevokeAndANewerRequestEndEveryOpenAttempt() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let first = try rig.request(on: connection)
        let second = try rig.request(on: connection)
        #expect(rig.status(first) == .cancelled)
        #expect(rig.approve(first) == .unavailable)

        _ = rig.approve(second)
        rig.gate.disconnect(connection)
        rig.gate.disconnect(connection)
        #expect(rig.status(second) == .disconnected)
        #expect(rig.gate.consume(second.attempt, on: connection) == nil)
        #expect(rig.reask(on: connection) == nil)
        #expect(rig.gate.sessions.isEmpty)

        let live = try rig.connect()
        let locked = try rig.request(on: live)
        rig.locked.update { $0 = true }
        #expect(rig.approve(locked) == .unavailable)
        #expect(rig.reask(on: live) == nil)
        rig.locked.update { $0 = false }
        let approved = try rig.request(on: live)
        _ = rig.approve(approved)
        rig.locked.update { $0 = true }
        #expect(rig.gate.consume(approved.attempt, on: live) == nil)
        #expect(rig.status(approved) == .revoked)
        rig.locked.update { $0 = false }

        let all = try rig.request(on: live)
        rig.gate.revokeAll()
        #expect(rig.status(all) == .revoked)
        #expect(rig.gate.sessions.isEmpty)
        #expect(rig.reask(on: live) == nil)
        let declined = try rig.request(on: try rig.connect())
        rig.gate.decline(attempt: declined.attempt)
        #expect(rig.status(declined) == .declined)

        let cut = try rig.connect()
        let session = try rig.request(on: cut)
        rig.gate.revoke(session: cut.recipient.session)
        rig.gate.revoke(session: cut.recipient.session)
        rig.gate.disconnect(cut)
        #expect(rig.status(session) == .revoked)
        #expect(rig.reask(on: cut) == nil)
        #expect(!rig.gate.isRegistered(cut))
        #expect(!rig.gate.sessions.contains(cut.recipient))
    }

    @Test func aConnectionMayAskSixTimesAMinute() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let limit = VisualLimits().requests
        #expect(limit == 6)
        var last: VisualPending?
        for _ in 0..<limit { last = try rig.request(on: connection) }
        let kept = try #require(last)

        #expect(rig.reask(on: connection) == nil)
        #expect(rig.status(kept) == .awaiting)
        let other = try rig.connect()
        #expect(rig.gate.reserve(on: other) != nil)
        #expect(rig.reask(on: other) == nil)
        #expect(rig.status(kept) == .awaiting)
        #expect(rig.gate.decline(attempt: kept.attempt) == .declined)
        let another = try rig.request(on: other)
        #expect(rig.gate.decline(attempt: another.attempt) == .declined)
        rig.advance(.seconds(60))
        #expect(rig.reask(on: connection) != nil)
    }

    @Test func everyStopEndsADeliveryInProgress() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        func delivering() throws -> (VisualPending, VisualClaim) {
            let pending = try rig.request(on: connection)
            _ = rig.approve(pending)
            return (pending, try #require(rig.gate.consume(pending.attempt, on: connection)))
        }
        func committed(_ claim: VisualClaim) -> Bool {
            rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256))
        }

        let (declined, first) = try delivering()
        #expect(rig.gate.decline(attempt: declined.attempt) == .declined)
        #expect(!committed(first))
        #expect(rig.status(declined) == .declined)

        let (superseded, second) = try delivering()
        let newer = try rig.request(on: connection)
        #expect(rig.status(superseded) == .cancelled)
        rig.gate.release(second)
        #expect(!committed(second))
        #expect(rig.status(superseded) == .cancelled)
        #expect(rig.status(newer) == .awaiting)

        let (stuck, third) = try delivering()
        rig.advance(.seconds(60))
        #expect(rig.status(stuck) == .expired)
        #expect(!committed(third))
        #expect(rig.status(stuck) == .expired)
    }

    @Test func aRevokedSubmissionCanNeverRecordAndRevokeReportsDelivery() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let early = UUID()
        #expect(rig.gate.revoke(submission: early) == .revoked)
        let pending = try rig.request(on: connection)
        #expect(rig.approve(pending, submission: early) == .alreadyDecided)
        #expect(rig.status(pending) == .awaiting)

        let during = UUID()
        _ = rig.approve(pending, submission: during)
        let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
        #expect(rig.gate.revoke(submission: during) == .revoked)
        let digests = claim.stills.map(\.sha256)
        #expect(rig.gate.commit(claim, on: connection, digests: digests) == false)

        let sent = try rig.request(on: connection)
        let after = UUID()
        _ = rig.approve(sent, submission: after)
        let done = try #require(rig.gate.consume(sent.attempt, on: connection))
        #expect(rig.gate.commit(done, on: connection, digests: ["b"]) == false)
        #expect(rig.status(sent) == .failed)
        let again = try rig.request(on: connection)
        let last = UUID()
        _ = rig.approve(again, submission: last)
        let ok = try #require(rig.gate.consume(again.attempt, on: connection))
        #expect(rig.gate.commit(ok, on: connection, digests: ok.stills.map(\.sha256)))
        #expect(rig.gate.revoke(submission: last) == .sending)
        rig.settle(again, .whole, on: connection, at: Date())
        #expect(rig.gate.revoke(submission: last) == .delivered)
        rig.advance(.seconds(600))
        #expect(rig.gate.status(attempt: again.attempt) == nil)
        #expect(rig.gate.revoke(submission: last) == .delivered)
        #expect(rig.approve(try rig.request(on: connection), submission: early) == .alreadyDecided)
    }

    @Test func permissionAndRegistrationAreRequiredAtEveryStep() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        rig.trust.access.update { $0 = nil }
        #expect(rig.reask(on: connection) == nil)
        rig.trust.access.update { $0 = .review }
        #expect(rig.gate.sessions == [connection.recipient])
        let pending = try rig.request(on: connection)
        rig.trust.owners.update { $0[rig.registration] = "claude-code" }
        #expect(!rig.gate.isRegistered(connection))
        #expect(rig.approve(pending) == .unavailable)
        rig.trust.owners.update { $0[rig.registration] = "t3" }
        _ = rig.approve(pending)
        rig.trust.access.update { $0 = nil }
        #expect(rig.gate.consume(pending.attempt, on: connection) == nil)
        #expect(rig.status(pending) == .revoked)
    }

    @Test func aCancelledWaitCancelsItsAttempt() async throws {
        let rig = GateRig(wait: .seconds(30))
        let connection = try rig.connect()
        let pending = try rig.request(on: connection)
        let gate = rig.gate
        let waiting = Task { await gate.decision(pending.attempt, on: connection) }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        #expect(await waiting.value == .ended)
        #expect(rig.status(pending) == .cancelled)
        #expect(rig.approve(pending) == .unavailable)

        let other = try rig.connect()
        let mine = try rig.request(on: connection)
        #expect(await gate.decision(mine.attempt, on: other) == .ended)
        #expect(rig.status(mine) == .awaiting)
    }

    @Test func aCancelledDeliveryKeepsTheApprovalForTheSameConnection() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let pending = try rig.request(on: connection)
        _ = rig.approve(pending)
        let first = try #require(rig.gate.consume(pending.attempt, on: connection))
        rig.gate.release(first)
        #expect(rig.status(pending) == .approved)
        rig.gate.release(first)
        let second = try #require(rig.gate.consume(pending.attempt, on: connection))
        rig.gate.release(first)
        #expect(rig.status(pending) == .delivering)
        let digests = second.stills.map(\.sha256)
        #expect(rig.gate.commit(second, on: connection, digests: digests))
        #expect(rig.gate.decline(attempt: pending.attempt) == .sending)
    }

    @Test func aReleaseReportSettlesACommitExactlyOnce() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let other = try rig.connect()
        let at = Date(timeIntervalSince1970: 1_900_000_000)
        func claimed() throws -> (VisualPending, VisualClaim) {
            let pending = try rig.request(on: connection)
            _ = rig.approve(pending)
            return (pending, try #require(rig.gate.consume(pending.attempt, on: connection)))
        }
        func commit(_ claim: VisualClaim) -> Bool {
            rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256))
        }

        let (early, earlyClaim) = try claimed()
        #expect(rig.settle(early, .whole, on: connection, at: at) == .delivering)
        #expect(commit(earlyClaim))
        #expect(rig.status(early) == .sending)
        #expect(rig.gate.settle(attempt: UUID(), on: connection, release: .whole, at: at) == nil)
        #expect(rig.settle(early, .whole, on: other, at: at) == nil)
        #expect(rig.status(early) == .sending)
        #expect(rig.settle(early, .nothing, on: connection, at: at) == .failed)
        #expect(rig.settle(early, .whole, on: connection, at: at) == .failed)
        #expect(rig.gate.consume(early.attempt, on: connection) == nil)
        #expect(rig.approve(early) == .unavailable)

        let (first, firstClaim) = try claimed()
        #expect(commit(firstClaim))
        let (second, secondClaim) = try claimed()
        #expect(rig.status(first) == .sending)
        #expect(commit(secondClaim))
        #expect(rig.settle(second, .partial, on: connection, at: at) == .interrupted)
        #expect(rig.settle(first, .whole, on: connection, at: at) == .delivered)
        #expect(rig.settle(first, .partial, on: connection, at: at) == .delivered)
        #expect(rig.status(first) == .delivered)
        #expect(rig.status(second) == .interrupted)
        for pending in [first, second] {
            #expect(rig.gate.consume(pending.attempt, on: connection) == nil)
            #expect(rig.gate.decline(attempt: pending.attempt) == rig.status(pending))
        }
    }

    @Test func nothingUndoesAnAttemptAfterItsBytesLeft() throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let pending = try rig.request(on: connection)
        let submission = UUID()
        _ = rig.approve(pending, submission: submission)
        rig.advance(.seconds(40))
        let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
        #expect(rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256)))
        rig.advance(.seconds(25))

        #expect(rig.gate.decline(attempt: pending.attempt) == .sending)
        #expect(rig.gate.revoke(submission: submission) == .sending)
        rig.locked.update { $0 = true }
        #expect(rig.reask(on: connection) == nil)
        rig.locked.update { $0 = false }
        #expect(rig.reask(on: connection) != nil)
        rig.gate.revokeAll()
        rig.gate.revoke(session: connection.recipient.session)
        rig.gate.disconnect(connection)
        #expect(rig.status(pending) == .sending)
        rig.gate.release(claim)
        #expect(rig.status(pending) == .sending)

        let at = Date(timeIntervalSince1970: 1_950_000_000)
        #expect(rig.settle(pending, .whole, on: connection, at: at) == .delivered)
        #expect(rig.gate.revoke(submission: submission) == .delivered)
    }

    @Test func aMissingReportEndsUnconfirmedAtTheDeadline() async throws {
        let wall = Date()
        let rig = GateRig(wall: wall)
        let connection = try rig.connect()
        let pending = try rig.request(on: connection)
        let submission = UUID()
        _ = rig.approve(pending, submission: submission)
        let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
        #expect(rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256)))
        #expect(VisualLimits().settle == .seconds(30))

        rig.advance(.seconds(29))
        #expect(rig.status(pending) == .sending)
        rig.advance(.seconds(3))
        #expect(rig.status(pending) == .unconfirmed)
        #expect(rig.settle(pending, .whole, on: connection, at: Date()) == .unconfirmed)
        #expect(rig.gate.revoke(submission: submission) == .unconfirmed)
        #expect(rig.gate.consume(pending.attempt, on: connection) == nil)
        for _ in 0..<400 where !rig.statuses(of: pending.attempt).contains(.unconfirmed) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let deadline = VisualEvent.changed(
            attempt: pending.attempt,
            status: .unconfirmed,
            at: wall.addingTimeInterval(-2)
        )
        #expect(rig.events.value.contains(deadline))
    }

    @Test func aReportTimeIsKeptBetweenCommitAndNow() async throws {
        let wall = Date()
        let rig = GateRig(wall: wall)
        let connection = try rig.connect()
        var settled: [UUID] = []
        for offset: TimeInterval in [-100, 100] {
            let pending = try rig.request(on: connection)
            _ = rig.approve(pending)
            let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
            #expect(rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256)))
            rig.settle(pending, .nothing, on: connection, at: wall.addingTimeInterval(offset))
            settled.append(pending.attempt)
        }
        for _ in 0..<400 where rig.events.value.count < 10 {
            try await Task.sleep(for: .milliseconds(5))
        }
        for attempt in settled {
            let kept = VisualEvent.changed(attempt: attempt, status: .failed, at: wall)
            #expect(rig.events.value.contains(kept))
        }
    }

    @Test func aMissingReportIsRaisedWithoutAnotherCall() async throws {
        let wall = Date()
        let rig = GateRig(wall: wall, advancing: VisualLimits().settle + .milliseconds(500))
        let connection = try rig.connect()
        let pending = try rig.request(on: connection)
        _ = rig.approve(pending)
        let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
        #expect(rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256)))

        for _ in 0..<400 where !rig.statuses(of: pending.attempt).contains(.unconfirmed) {
            try await Task.sleep(for: .milliseconds(5))
        }

        let path: [VisualAttemptStatus] = [.approved, .delivering, .sending, .unconfirmed]
        #expect(rig.statuses(of: pending.attempt) == path)
        let late = VisualEvent.changed(
            attempt: pending.attempt,
            status: .unconfirmed,
            at: wall.addingTimeInterval(-0.5)
        )
        #expect(rig.events.value.last == late)
    }

    @Test func eventsArriveInOrderWithTheirTimes() async throws {
        let rig = GateRig()
        let connection = try rig.connect()
        let first = try rig.request(on: connection)
        let second = try rig.request(on: connection)
        _ = rig.approve(second)
        let claim = try #require(rig.gate.consume(second.attempt, on: connection))
        #expect(rig.gate.commit(claim, on: connection, digests: claim.stills.map(\.sha256)))
        let released = Date()
        rig.settle(second, .whole, on: connection, at: released)
        for _ in 0..<400 where rig.events.value.count < 7 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let shape = rig.events.value.map { event -> String in
            switch event {
            case .requested(let pending): "requested \(pending.attempt == first.attempt ? 1 : 2)"
            case .changed(let attempt, let status, _):
                "\(attempt == first.attempt ? 1 : 2) \(status)"
            }
        }
        #expect(
            shape == [
                "requested 1", "1 cancelled", "requested 2", "2 approved", "2 delivering",
                "2 sending", "2 delivered",
            ]
        )
        let last = VisualEvent.changed(attempt: second.attempt, status: .delivered, at: released)
        #expect(rig.events.value.last == last)
        #expect(first.attempt != second.attempt)
    }

    @Test func directDeliveryCannotBeClaimedByASecondConnectionOrAChangedGrant() throws {
        let rig = GateRig()
        let grant = UUID()
        rig.trust.access.update { $0 = .full(grant) }
        let asking = try rig.connect()
        let other = try rig.connect()
        let pending = try rig.request(on: asking)
        let still = rig.still()
        #expect(rig.gate.directClaim(pending.attempt, on: other, stills: [still]) == nil)
        #expect(rig.approve(pending) == .unavailable)
        let claim = try #require(rig.gate.directClaim(pending.attempt, on: asking, stills: [still]))
        #expect(rig.gate.commit(claim, on: asking, digests: [still.sha256]))
        #expect(rig.gate.permitsRelease(of: pending.attempt, on: asking))
        #expect(!rig.gate.permitsRelease(of: pending.attempt, on: other))
        rig.trust.access.update { $0 = .full(UUID()) }
        #expect(!rig.gate.permitsRelease(of: pending.attempt, on: asking))
        #expect(rig.settle(pending, .nothing, on: asking) == .failed)
    }

    @Test func aGrantChangeInvalidatesPendingReviewAndAStaleFailureCannotUndoApproval() throws {
        let rig = GateRig()
        let asking = try rig.connect()
        let pending = try rig.request(on: asking)
        #expect(rig.gate.canReview(pending))
        rig.trust.access.update { $0 = .full(UUID()) }
        #expect(!rig.gate.canReview(pending))
        rig.gate.permissionChanged(registration: rig.registration)
        #expect(rig.status(pending) == .revoked)
        rig.trust.access.update { $0 = .review }
        let next = try rig.request(on: asking)
        _ = rig.approve(next)
        rig.gate.previewUnavailable(next.attempt)
        #expect(rig.status(next) == .approved)
    }

    @Test func directGrantIsCheckedAtCommitEvenAfterClaim() throws {
        let rig = GateRig()
        rig.trust.access.update { $0 = .full(UUID()) }
        let asking = try rig.connect()
        let pending = try rig.request(on: asking)
        let still = rig.still()
        let claim = try #require(rig.gate.directClaim(pending.attempt, on: asking, stills: [still]))
        rig.trust.access.update { $0 = .review }
        #expect(!rig.gate.commit(claim, on: asking, digests: [still.sha256]))
        #expect(rig.status(pending) == .revoked)
        #expect(!rig.gate.permitsRelease(of: pending.attempt, on: asking))
    }

    @Test func cancellingADirectClaimCannotCreateAResumableImage() throws {
        let rig = GateRig()
        rig.trust.access.update { $0 = .full(UUID()) }
        let asking = try rig.connect()
        let attempt = try rig.request(on: asking)
        let claim = try #require(
            rig.gate.directClaim(attempt.attempt, on: asking, stills: [rig.still()])
        )
        rig.gate.release(claim)
        #expect(rig.status(attempt) == .cancelled)
        #expect(rig.gate.consume(attempt.attempt, on: asking) == nil)
    }
}

@Test func screenSelectionCannotAcquireAChangedGrantOrReuseItsReservation() throws {
    let rig = GateRig()
    let client = try rig.connect()
    let review = try #require(rig.gate.reserve(on: client))
    rig.trust.access.update { $0 = .full(UUID()) }
    func select(_ ticket: VisualReservation) -> VisualPending? {
        rig.gate.request(.instant(rig.asked), display: nil, candidates: [7], reservation: ticket)
    }
    #expect(select(review) == nil)
    let direct = try #require(rig.gate.reserve(on: client))
    rig.trust.access.update { $0 = .full(UUID()) }
    #expect(select(direct) == nil)
    let changed = try #require(rig.gate.reserve(on: client))
    rig.gate.permissionChanged(registration: rig.registration)
    #expect(select(changed) == nil)
    let current = try #require(rig.gate.reserve(on: client))
    #expect(select(current) != nil)
    #expect(select(current) == nil)
}

@Test func screenLookupHintsCannotSurviveGrantChangesOrMoveBetweenSessions() throws {
    let rig = GateRig()
    let first = try rig.connect()
    let other = try rig.connect()
    let missed = try #require(rig.gate.reserve(on: first))
    rig.gate.noCandidates(for: missed, issue: .unverified)
    #expect(rig.gate.lookupIssues == [first.recipient.session: .unverified])
    let next = try #require(rig.gate.reserve(on: first))
    #expect(rig.gate.lookupIssues.isEmpty)
    rig.gate.noCandidates(for: missed, issue: .severalDisplays)
    #expect(rig.gate.lookupIssues.isEmpty)
    rig.gate.noCandidates(for: next, issue: .noMatch)
    #expect(rig.gate.lookupIssues == [first.recipient.session: .noMatch])
    let stale = try #require(rig.gate.reserve(on: other))
    rig.gate.permissionChanged(registration: rig.registration)
    rig.gate.noCandidates(for: stale, issue: .foreground)
    #expect(rig.gate.lookupIssues.isEmpty)
    let active = try #require(rig.gate.reserve(on: first))
    rig.gate.noCandidates(for: active, issue: .foreground)
    rig.gate.disconnect(first)
    #expect(rig.gate.lookupIssues.isEmpty)
    let latest = try #require(rig.gate.reserve(on: other))
    rig.locked.update { $0 = true }
    rig.gate.noCandidates(for: latest, issue: .foreground)
    rig.locked.update { $0 = false }
    #expect(rig.gate.lookupIssues.isEmpty)
    rig.gate.revokeAll()
    rig.gate.noCandidates(for: latest, issue: .withheld)
    #expect(rig.gate.lookupIssues.isEmpty)
}

@Test func sessionOutcomesReportSendsSeparatelyAndCannotOutliveTheirSession() throws {
    let rig = GateRig()
    let connection = try rig.connect()
    let other = try rig.connect()
    let session = connection.recipient.session
    #expect(rig.gate.outcomes.isEmpty)

    let pending = try rig.request(on: connection)
    guard case .recorded = rig.approve(pending) else {
        Issue.record("not recorded")
        return
    }
    let claim = try #require(rig.gate.consume(pending.attempt, on: connection))
    #expect(rig.gate.commit(claim, on: connection, digests: [rig.still().sha256]))
    #expect(rig.gate.outcomes.isEmpty)
    let sent = Date().addingTimeInterval(-1)
    #expect(rig.settle(pending, .whole, on: connection, at: sent) == .delivered)
    #expect(rig.gate.outcomes[session]?.status == .delivered)
    #expect(rig.gate.outcomes[other.recipient.session] == nil)

    let declined = try rig.request(on: connection)
    rig.gate.decline(attempt: declined.attempt)
    #expect(rig.gate.outcomes[session]?.status == .declined)

    let revoked = try rig.request(on: connection)
    rig.gate.permissionChanged(registration: rig.registration)
    #expect(rig.status(revoked) == .revoked)
    #expect(rig.gate.outcomes[session]?.status == .revoked)

    rig.locked.update { $0 = true }
    #expect(rig.gate.outcomes.isEmpty)
    rig.locked.update { $0 = false }

    _ = try rig.request(on: connection)
    rig.gate.disconnect(connection)
    #expect(rig.gate.outcomes[session] == nil)

    let waiting = try rig.request(on: other)
    rig.gate.revoke(session: other.recipient.session)
    #expect(rig.status(waiting) == .revoked)
    #expect(rig.gate.outcomes.isEmpty)

    let last = try rig.connect()
    let expired = try rig.request(on: last)
    rig.advance(rig.gate.limits.review + .seconds(1))
    #expect(rig.status(expired) == .expired)
    #expect(rig.gate.outcomes[last.recipient.session]?.status == .expired)
    rig.gate.revokeAll()
    #expect(rig.gate.outcomes.isEmpty)
}

@Test func awaitingReviewListsOnlyLiveSessionsWithAnOpenReviewRequest() throws {
    let rig = GateRig()
    let connection = try rig.connect()
    let other = try rig.connect()
    #expect(rig.gate.awaitingReview.isEmpty)
    let pending = try rig.request(on: connection)
    #expect(rig.gate.awaitingReview == [connection.recipient.session])
    rig.locked.update { $0 = true }
    #expect(rig.gate.awaitingReview.isEmpty)
    rig.locked.update { $0 = false }
    guard case .recorded = rig.approve(pending) else {
        Issue.record("not recorded")
        return
    }
    #expect(rig.gate.awaitingReview.isEmpty)
    _ = try rig.request(on: other)
    rig.gate.disconnect(other)
    #expect(rig.gate.awaitingReview.isEmpty)
    rig.trust.access.update { $0 = .full(UUID()) }
    _ = try rig.request(on: connection)
    #expect(rig.gate.awaitingReview.isEmpty)
}
