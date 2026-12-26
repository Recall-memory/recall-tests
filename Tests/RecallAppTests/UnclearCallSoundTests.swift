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
        var savesAtOnce = true
        var teams = MeetingPreference.ask
        var isEligible = true
        var events = [String]()
        var log = [String]()
        lazy var controller = MeetingController(
            preferences: [.teams: teams, .webex: .ask, .zoom: .ask, .meet: .ask],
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
                if savesAtOnce { report(true) }
                return { [unowned self] in events.append("withdraw") }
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

        func wait(_ length: Double, for signal: MeetingSignal) throws {
            second += 1
            let check = try #require(controller.beginCheck())
            let finished = second + length
            while second + 1 < finished {
                second += 1
                #expect(controller.beginCheck() == nil)
            }
            second = finished
            controller.complete(check, signal: signal)
        }

        func join(_ call: MeetingEndpoint) throws {
            if teams == .ask {
                try see(.confirmed(call))
                controller.respond(to: try #require(controller.status.offer), accept: true)
            }
            try see(.confirmed(call))
            try see(.confirmed(call))
            #expect(events == ["start", "keep"])
            events = []
        }
    }

    private nonisolated static let mayPass: [MeetingDoubt] = [
        .soundList, .namelessProgram, .otherMicrophone, .callAppLookup, .powerList, .powerEntry,
        .changedPrograms, .changedSign, .slow, .lateLook, .connection, .quiet,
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
        #expect(fixture.events == ["wait", "keep", "wait"])
        try fixture.see(.confirmed(teams))
        #expect(fixture.events == ["wait", "keep", "wait", "keep"])
        #expect(
            fixture.log.last
                == "call sound kept through an unclear moment; Recall looked too late"
        )
    }

    enum Call: CaseIterable, Sendable {
        case teams, teamsAlways, zoom
    }

    private func join(_ call: Call, _ fixture: Fixture) throws -> MeetingEndpoint {
        if call == .teamsAlways { fixture.teams = .always }
        let endpoint =
            call == .zoom ? MeetingEndpoint(app: .zoom, pid: 42, call: 1) : teams
        try fixture.join(endpoint)
        return endpoint
    }

    @Test(arguments: Call.allCases, [1.2, 1.6, 2.5, 3.0, 3.9])
    func aCallGoesOnAfterACheckThatTookLong(_ call: Call, _ length: Double) throws {
        let fixture = Fixture()
        let endpoint = try join(call, fixture)
        try fixture.wait(length, for: .confirmed(endpoint))
        #expect(fixture.events.allSatisfy { $0 == "wait" })
        for _ in 1...8 { try fixture.see(.confirmed(endpoint)) }
        #expect(fixture.events.last == "keep")
        #expect(fixture.events.allSatisfy { $0 == "wait" || $0 == "keep" })
        #expect(fixture.controller.status.active?.app == endpoint.app)
        #expect(fixture.controller.status.offer == nil)
        #expect(
            fixture.log == [
                "call sound kept through an unclear moment; the answer took a second or more"
            ]
        )
    }

    @Test(arguments: Call.allCases, [[6.0], [2.5, 2.5]])
    func aLongerWaitKeepsWhatWasConfirmed(_ call: Call, _ checks: [Double]) throws {
        let fixture = Fixture()
        let endpoint = try join(call, fixture)
        let confirmed = fixture.start.addingTimeInterval(fixture.second)
        for length in checks { try fixture.wait(length, for: .confirmed(endpoint)) }
        #expect(fixture.events.last == "finish")
        #expect(!fixture.events.contains("drop") && !fixture.events.contains("keep"))
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.controller.status.previous?.end == confirmed)
        #expect(fixture.log == ["call sound ended: late"])
        for _ in 1...2 { try fixture.see(.confirmed(endpoint)) }
        #expect((fixture.controller.status.offer == nil) == (call == .teamsAlways))
        #expect(!fixture.events.contains("start"))
    }

    @Test(arguments: [true, false])
    func onlyAPauseTakesBackAnEndThatIsStillBeingSaved(isPaused: Bool) throws {
        let fixture = Fixture()
        fixture.savesAtOnce = false
        let endpoint = try join(.zoom, fixture)
        try fixture.wait(6, for: .confirmed(endpoint))
        #expect(fixture.events.last == "finish")
        #expect(fixture.controller.savingCallEnd)
        if isPaused {
            fixture.controller.suspend()
        } else {
            try fixture.wait(1.5, for: .confirmed(endpoint))
            try fixture.wait(3, for: .confirmed(endpoint))
        }
        #expect(fixture.controller.savingCallEnd != isPaused)
        #expect(fixture.events.contains("withdraw") == isPaused)
    }

    enum Moment: CaseIterable, Sendable {
        case over, anotherZoomCall, refused, paused, stopped
    }

    @Test(arguments: Moment.allCases)
    func aLongCheckKeepsNothingThatIsNotConfirmed(_ moment: Moment) throws {
        let fixture = Fixture()
        _ = try join(.zoom, fixture)
        let confirmed = fixture.start.addingTimeInterval(fixture.second)
        let controller = fixture.controller
        switch moment {
        case .over:
            try fixture.wait(3, for: .none)
        case .anotherZoomCall:
            try fixture.wait(3, for: .confirmed(MeetingEndpoint(app: .zoom, pid: 42, call: 2)))
        case .refused, .paused, .stopped:
            fixture.second += 1
            _ = try #require(controller.beginCheck())
            fixture.second += 1
            #expect(controller.beginCheck() == nil)
            #expect(fixture.events == ["wait"])
            switch moment {
            case .paused:
                fixture.isEligible = false
                controller.refresh()
            case .stopped: controller.stop(try #require(controller.status.episode))
            default:
                fixture.mayWait = false
                for step in [1, 1, 0.5] {
                    fixture.second += step
                    #expect(controller.beginCheck() == nil)
                }
            }
        }
        let saves = moment == .over || moment == .anotherZoomCall
        #expect(fixture.events.last == (saves ? "finish" : "drop"))
        #expect(!fixture.events.contains("keep") && !fixture.events.contains("start"))
        #expect(controller.status.active == nil)
        if saves { #expect(controller.status.previous?.end == confirmed) }
    }

    @Test func aRefusedWaitDuringALongCheckAsksForNothingAfterTheLastConfirmation() throws {
        let fixture = Fixture()
        _ = try join(.zoom, fixture)
        let confirmed = fixture.start.addingTimeInterval(fixture.second)
        let controller = fixture.controller
        fixture.second += 1
        _ = try #require(controller.beginCheck())
        fixture.second += 1
        #expect(controller.beginCheck() == nil)
        fixture.mayWait = false
        for _ in 1...3 {
            fixture.second += 1
            #expect(controller.beginCheck() == nil)
        }
        #expect(fixture.events == ["wait", "finish"])
        #expect(controller.status.active == nil)
        #expect(controller.status.previous?.end == confirmed)
        #expect(fixture.log == ["call sound ended: late"])
    }

    @Test(arguments: Call.allCases, [2.4, 3.0, 4.9])
    func aCallGoesOnWhenRecallLooksLate(_ call: Call, _ gap: Double) throws {
        let fixture = Fixture()
        let endpoint = try join(call, fixture)
        try fixture.see(.confirmed(endpoint), after: gap)
        #expect(fixture.events == ["wait", "keep"])
        for _ in 1...3 { try fixture.see(.confirmed(endpoint)) }
        #expect(fixture.events.allSatisfy { $0 == "wait" || $0 == "keep" })
        #expect(fixture.controller.status.active?.app == endpoint.app)
        #expect(fixture.controller.status.offer == nil)
        #expect(
            fixture.log == [
                "call sound kept through an unclear moment; Recall looked too late"
            ]
        )
    }

    @Test(arguments: Call.allCases, [1.5, 3.0, 3.9])
    func anAnswerThatRecallTakesLateNeedsAnother(_ call: Call, _ gap: Double) throws {
        let fixture = Fixture()
        let endpoint = try join(call, fixture)
        try fixture.see(.confirmed(endpoint), taking: gap)
        #expect(fixture.events == ["wait"])
        try fixture.see(.confirmed(endpoint), after: 0.05)
        #expect(fixture.events == ["wait", "keep"])
        #expect(fixture.controller.status.active?.app == endpoint.app)
    }

    @Test(arguments: Call.allCases, [5.0, 7.0, 60.0])
    func aVeryLateLookSavesOnlyWhatWasConfirmed(_ call: Call, _ gap: Double) throws {
        let fixture = Fixture()
        let endpoint = try join(call, fixture)
        let confirmed = fixture.start.addingTimeInterval(fixture.second)
        fixture.second += gap
        _ = fixture.controller.beginCheck()
        #expect(fixture.events == ["finish"])
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.controller.status.previous?.end == confirmed)
        #expect(fixture.log == ["call sound ended: late"])
    }

    enum LateEnd: CaseIterable, Sendable {
        case over, paused, stopped, settings, refused, meet, refusedAnswer
    }

    @Test(arguments: LateEnd.allCases)
    func aLateLookKeepsNothingAfterAnEnd(_ end: LateEnd) throws {
        let fixture = Fixture()
        let controller = fixture.controller
        try fixture.join(end == .meet ? meet : teams)
        switch end {
        case .over: try fixture.see(.none, after: 3)
        case .paused:
            fixture.second += 3
            fixture.isEligible = false
            #expect(controller.beginCheck() == nil)
        case .stopped:
            fixture.second += 3
            _ = controller.beginCheck()
            controller.stop(try #require(controller.status.episode))
        case .settings:
            fixture.second += 3
            _ = controller.beginCheck()
            controller.set(.off, for: .teams)
        case .refused:
            fixture.mayWait = false
            fixture.second += 3
            _ = controller.beginCheck()
        case .meet:
            fixture.second += 3
            _ = controller.beginCheck()
        case .refusedAnswer:
            fixture.mayWait = false
            try fixture.see(.confirmed(teams), taking: 3)
        }
        #expect(fixture.events.last == (end == .over ? "finish" : "drop"))
        #expect(!fixture.events.contains("keep") && !fixture.events.contains("start"))
        #expect(controller.status.active == nil)
    }

    @Test func aMeetCallStillEndsWhenACheckTakesLong() throws {
        let fixture = Fixture()
        try fixture.join(meet)
        try fixture.wait(3, for: .confirmed(meet))
        #expect(fixture.events == ["drop"])
        #expect(fixture.controller.status.active == nil)
        #expect(fixture.log == ["call sound ended: late"])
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
