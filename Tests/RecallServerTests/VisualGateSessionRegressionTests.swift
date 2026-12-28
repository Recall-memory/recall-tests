import Foundation
import Testing

@testable import RecallServer

@Test func aLockDuringAttestationLeavesNoScreenImageSession() {
    let registration = UUID()
    let now = ContinuousClock.now
    let checks = VisualLocks(0)
    let gate = VisualGate(
        trust: TestTrust(owners: [registration: "t3"]),
        origin: TestOrigin(),
        locked: {
            checks.update { (count: inout Int) -> Bool in
                count += 1
                return count > 1
            }
        },
        clock: { now }
    )

    let result = gate.attest(
        VisualFixture.evidence(registration: registration, observedAt: now)
    )

    #expect(result == .failure(.notRegistered))
    #expect(checks.value == 2)
    #expect(gate.sessions.isEmpty)
}

@Test func everyNewOrClearedScreenLookupHintTellsTheOpenPanel() throws {
    let registration = UUID()
    let now = ContinuousClock.now
    let changes = VisualLocks(0)
    let gate = VisualGate(
        trust: TestTrust(owners: [registration: "t3"]),
        origin: TestOrigin(),
        locked: { false },
        sessionsChanged: { changes.update { $0 += 1 } },
        clock: { now }
    )
    let connection = try gate.attest(
        VisualFixture.evidence(registration: registration, observedAt: now)
    ).get()
    #expect(changes.value == 1)

    let missed = try #require(gate.reserve(on: connection))
    #expect(changes.value == 1)
    gate.noCandidates(for: missed, issue: .severalDisplays)
    #expect(gate.lookupIssues == [connection.recipient.session: .severalDisplays])
    #expect(changes.value == 2)
    _ = try #require(gate.reserve(on: connection))
    #expect(gate.lookupIssues.isEmpty)
    #expect(changes.value == 3)
}

@Test func eachWithheldScreenGivesTheHintThatFitsIt() {
    let expected: [(VisualWithheld, VisualLookupIssue)] = [
        (.unprovenOrigin, .unverified),
        (.sourceMissing, .foreground),
        (.unprovenApp, .foreground),
        (.hidden, .withheld),
        (.protected, .withheld),
        (.deleted, .withheld),
    ]
    for (reason, issue) in expected {
        #expect(VisualLookupIssue(reason) == issue, "\(reason)")
    }
    #expect(VisualLookupIssue(CocoaError(.fileReadUnknown)) == .withheld)
}
