import Foundation
import Testing

@testable import RecallApp

@MainActor
struct UnclearCallSoundTests {
    private let teams = MeetingEndpoint(app: .teams, pid: 42)
    private let meet = MeetingEndpoint(app: .meet, pid: 42, call: 7)

    @MainActor
    private final class Fixture {
        let origin = ContinuousClock.Instant.now
        let start = Date(timeIntervalSince1970: 10_000)
        var second = 0.0
        var mayWait = true
        var isEligible = true
        var events = [String]()
        var log = [String]()
        lazy var controller = MeetingController(
            preferences: [.teams: .ask, .webex: .ask, .meet: .ask],
            eligible: { [unowned self] in isEligible },
            save: { _, _ in },
            renew: { [unowned self] _, continuing in
                events.append(continuing ? "keep" : "start")
                return true
            },
            waitUnclear: { [unowned self] _ in
                guard mayWait else { return false }
                events.append("wait")
                return true
            },
            endAudio: { [unowned self] in events.append("drop") },
            finishAudio: { [unowned self] report in
                events.append("finish")
                report(true)
                return {}
            },
            now: { [unowned self] in start.addingTimeInterval(second) },
            clock: { [unowned self] in origin.advanced(by: .seconds(second)) },
            schedulesChecks: false,
            log: { [unowned self] in log.append($0) }
        )

        func see(
            _ signal: MeetingSignal,
            _ doubt: MeetingDoubt? = nil,
            after wait: Double = 1,
            taking length: Double = 0
        ) throws {
            second += wait
            let check = try #require(controller.beginCheck())
            second += length
            controller.complete(check, signal: signal, doubt: doubt)
        }

        func join(_ call: MeetingEndpoint) throws {
            try see(.confirmed(call))
            controller.respond(to: try #require(controller.status.offer), accept: true)
            try see(.confirmed(call))
            try see(.confirmed(call))
            #expect(events == ["start", "keep"])
            events = []
        }
    }

    private nonisolated static let mayPass: [MeetingDoubt] = [
        .soundList, .namelessProgram, .otherMicrophone, .callAppLookup, .powerList, .powerEntry,
        .changedPrograms, .changedSign, .slow, .connection, .quiet,
    ]

    @Test(arguments: mayPass)
    func aCallGoesOnAfterAnUnclearMoment(_ doubt: MeetingDoubt) throws {
        let fixture = Fixture()
        try fixture.join(teams)
        for _ in 1...4 { try fixture.see(.uncertain, doubt) }
        #expect(fixture.controller.status.active == teams)
        #expect(fixture.log.isEmpty)
        try fixture.see(.confirmed(teams))
        #expect(fixture.events == ["wait", "wait", "wait", "wait", "keep"])
        #expect(fixture.log.count == 1)
        #expect(fixture.log.first?.hasPrefix("call sound kept through an unclear moment; ") == true)
        try fixture.see(.none)
        #expect(fixture.events.last == "finish")
        #expect(fixture.log.last == "call sound ended: over")
    }

    @Test func afterFiveSecondsTheSoundEndsAtTheLastConfirmation() throws {
        let fixture = Fixture()
        try fixture.join(teams)
        let confirmed = fixture.start.addingTimeInterval(fixture.second)
        for _ in 1...5 { try fixture.see(.uncertain, .callAppLookup) }
        #expect(fixture.events == ["wait", "wait", "wait", "wait", "finish"])
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.controller.status.previous?.end == confirmed)
        #expect(
            fixture.log == [
                "call sound ended: unclear; the call app was not found by its process"
            ]
        )
    }

    @Test func aSlowAnswerAfterTheWaitKeepsWhatWasConfirmed() throws {
        let fixture = Fixture()
        try fixture.join(teams)
        for _ in 1...4 { try fixture.see(.uncertain, .otherMicrophone) }
        fixture.events = []
        try fixture.see(.confirmed(teams), after: 0.5, taking: 1.3)
        #expect(fixture.events == ["finish"])
        #expect(fixture.log == ["call sound ended: late"])
    }

    @Test(arguments: MeetingDoubt.allCases.map(Optional.some) + [nil])
    func aMeetCallEndsAtTheFirstUnclearAnswer(_ doubt: MeetingDoubt?) throws {
        let fixture = Fixture()
        try fixture.join(meet)
        try fixture.see(.uncertain, doubt)
        #expect(fixture.events == ["finish"])
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.log.count == 1)
        #expect(fixture.log.first?.hasPrefix("call sound ended: unclear") == true)
    }

    @Test func aMeetCallEndsAtTheFirstSlowAnswer() throws {
        let fixture = Fixture()
        try fixture.join(meet)
        try fixture.see(.confirmed(meet), after: 0.5, taking: 1.2)
        #expect(fixture.events == ["finish"])
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.log == ["call sound ended: late"])
    }

    enum End: CaseIterable, Sendable {
        case refusedWait, secondCall, quietCall, missingSign, noReason, otherCall, over, possible
        case slowSecondCall, slowOtherCall, slowOver, slowPossible
        case paused, stopped, settings
    }

    @Test(arguments: End.allCases, [false, true])
    func theseStillEndTheSoundAtOnce(_ end: End, duringAnUnclearMoment: Bool) throws {
        let fixture = Fixture()
        try fixture.join(teams)
        let controller = fixture.controller
        if duringAnUnclearMoment { try fixture.see(.uncertain, .otherMicrophone) }
        fixture.events = []
        switch end {
        case .refusedWait:
            fixture.mayWait = false
            try fixture.see(.uncertain, .otherMicrophone)
        case .secondCall: try fixture.see(.uncertain, .severalCalls)
        case .quietCall: try fixture.see(.uncertain, .callAppQuiet)
        case .missingSign: try fixture.see(.uncertain, .missingSign)
        case .noReason: try fixture.see(.uncertain)
        case .slowSecondCall:
            try fixture.see(.uncertain, .severalCalls, after: 0.5, taking: 1.2)
        case .slowOtherCall:
            let other = MeetingEndpoint(app: .webex, pid: 50)
            try fixture.see(.confirmed(other), after: 0.5, taking: 1.2)
        case .slowOver: try fixture.see(.none, after: 0.5, taking: 1.2)
        case .slowPossible: try fixture.see(.possible(teams), after: 0.5, taking: 1.2)
        case .otherCall: try fixture.see(.confirmed(MeetingEndpoint(app: .teams, pid: 43)))
        case .over: try fixture.see(.none)
        case .possible: try fixture.see(.possible(teams))
        case .paused:
            fixture.isEligible = false
            controller.refresh()
        case .stopped: controller.stop(try #require(controller.status.episode))
        case .settings: controller.set(.off, for: .teams)
        }
        #expect(!fixture.events.contains("wait"))
        #expect(fixture.events.contains("finish") || fixture.events.contains("drop"))
        #expect(controller.status.active == nil)
        #expect(fixture.log.count == 1)
        #expect(fixture.log.first?.hasPrefix("call sound ended: ") == true)
    }

    @Test func aSlowAnswerIsAnUnclearMoment() throws {
        let fixture = Fixture()
        try fixture.join(teams)
        try fixture.see(.confirmed(teams), after: 0.5, taking: 1.2)
        #expect(fixture.events == ["wait"])
        try fixture.see(.confirmed(teams))
        #expect(fixture.events == ["wait", "keep"])
        try fixture.see(.confirmed(teams), after: 1, taking: 1.5)
        #expect(fixture.events == ["wait", "keep", "drop"])
        #expect(fixture.log.last == "call sound ended: late")
    }

    @Test func aNewCallNeverStartsWithAnUnclearMoment() throws {
        let fixture = Fixture()
        try fixture.see(.confirmed(teams))
        fixture.controller.respond(
            to: try #require(fixture.controller.status.offer),
            accept: true
        )
        try fixture.see(.uncertain, .soundList)
        #expect(fixture.events.isEmpty)
        #expect(fixture.controller.status.active == nil)
    }
}
