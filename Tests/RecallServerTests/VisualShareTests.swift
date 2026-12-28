import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallServer

private var limits: VisualLimits {
    var limits = VisualFixture.limits
    limits.sharesOpenRange = true
    limits.regions = true
    return limits
}

extension VisualFixture {
    fileprivate func choice(
        from since: TimeInterval = -5,
        to until: TimeInterval = 20
    ) throws -> VisualShareChoice? {
        try queries().visualShareChoice(
            since: start.addingTimeInterval(since),
            until: start.addingTimeInterval(until),
            origin: origin
        )
    }

    @discardableResult
    fileprivate func share(
        _ choice: VisualShareChoice? = nil,
        with id: UUID? = nil,
        launcher: VisualCodeIdentity = TestTrust.launcherIdentity
    ) throws -> Bool {
        let picked = try choice ?? #require(try self.choice())
        return gate.open(
            VisualShare(registration: id ?? registration, launcher: launcher, choice: picked)
        )
    }

    fileprivate func say(_ seconds: ClosedRange<TimeInterval>, _ stream: AudioStream = .mic) throws
    {
        try database.transcripts.insert(
            TranscriptRecord(
                stream: stream,
                startedAt: start.addingTimeInterval(seconds.lowerBound),
                endedAt: start.addingTimeInterval(seconds.upperBound),
                text: "make this blue"
            )
        )
    }
}

@Test func withoutAnOpenRangeEveryQuestionGetsTheSameAnswer() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let server = try fixture.server()
    fixture.trust.access.update { $0 = .full(UUID()) }
    for arguments in [
        ["at": fixture.at(2)], ["at": fixture.at(-86_400)], ["at": fixture.at(86_400)],
        ["since": fixture.at(0), "until": fixture.at(8)],
        ["request": UUID().uuidString],
    ] {
        let reply = try await screenImage(server, arguments)
        #expect(reply.isUnavailable)
        #expect(reply.note?["reason"] as? String == "no_open_range")
        #expect(reply.note?["note"] as? String == VisualTool.noOpenRange)
        #expect(reply.note?.keys.sorted() == ["kind", "note", "reason", "status"])
    }
    #expect(fixture.user.requests.value.isEmpty)
    #expect(fixture.opens.value == 0)
    #expect(fixture.gate.sentPictures.isEmpty)
}

@Test func anOpenRangeSendsChosenPicturesWithTheirRealTimesAndNoReview() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    try fixture.say(0...0.2)
    try fixture.say(5.9...6.1)
    let choice = try #require(try fixture.choice())
    #expect(choice.pictures.map(\.frameID) == [fixture.frames[0].id, fixture.frames[3].id])
    #expect(try fixture.share(choice))
    let server = try fixture.server()
    let reply = try await screenImage(server, ["at": fixture.at(0.5)])
    #expect(reply.images.count == 1)
    #expect(reply.stills.first?["capturedAt"] as? String == fixture.at(0))
    #expect(reply.note?["askedAt"] as? String == fixture.at(0.5))
    let before = "0.500 s before the time you asked for"
    #expect(reply.stills.first?["timing"] as? String == before)
    let later = try await screenImage(server, ["at": fixture.at(5)])
    let after = "1.000 s after the time you asked for"
    #expect(later.stills.first?["timing"] as? String == after)
    #expect((reply.note?["picturesAt"] as? [String]) == [fixture.at(0), fixture.at(6)])
    #expect(fixture.user.requests.value.isEmpty)

    let none = try await screenImage(server, ["at": fixture.at(3)])
    #expect(none.isUnavailable && none.note?["reason"] as? String == "no_picture_then")
    #expect((none.note?["picturesAt"] as? [String]) == [fixture.at(0), fixture.at(6)])

    let both = try await screenImage(server, ["since": fixture.at(0), "until": fixture.at(8)])
    #expect(both.images.count == 2)
    #expect(fixture.gate.sentPictures.map(\.frameID) == choice.pictures.map(\.frameID))
    #expect(both.stills.allSatisfy { $0["timing"] == nil })
    #expect(fixture.gate.sentPictures.map(\.times) == [2, 2])
    #expect(fixture.gate.sentPictures.allSatisfy { $0.kind == fixture.client })
}

@Test func aRangeClosesByItselfAndByHandAndWithTheLock() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let server = try fixture.server()
    let ask = ["at": fixture.at(2)]
    try fixture.share()
    #expect(try await screenImage(server, ask).images.count == 1)
    fixture.user.now.update { $0 += VisualShare.openFor - .seconds(1) }
    #expect(try await screenImage(server, ask).images.count == 1)
    fixture.user.now.update { $0 += .seconds(1) }
    #expect(fixture.gate.openShare == nil)
    #expect(try await screenImage(server, ask).note?["reason"] as? String == "no_open_range")

    try fixture.share()
    #expect(try await screenImage(server, ask).images.count == 1)
    fixture.gate.closeShare()
    #expect(try await screenImage(server, ask).images.isEmpty)

    try fixture.share()
    fixture.locked.update { $0 = true }
    #expect(fixture.gate.openShare == nil)
    fixture.gate.revokeAll()
    fixture.locked.update { $0 = false }
    #expect(fixture.gate.openShare == nil)
}

@Test func aRangeIsOnlyForTheAppItWasOpenedFor() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let other = UUID()
    fixture.trust.owners.update { $0[other] = "codex" }
    let server = try fixture.server()
    #expect(try fixture.share(with: other))
    #expect(try await screenImage(server, ["at": fixture.at(2)]).images.isEmpty)
    #expect(try !fixture.share(with: UUID()))
    fixture.trust.access.update { $0 = nil }
    try fixture.share()
    #expect(try await screenImage(server, ["at": fixture.at(2)]).images.isEmpty)
}

@Test func aRangeIsOnlyForTheLauncherItNames() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let server = try fixture.server()
    let other = VisualCodeIdentity(team: "HOSTTEAM02", identifier: "example.other")
    #expect(try fixture.share(launcher: other))
    let reply = try await screenImage(server, ["at": fixture.at(2)])
    #expect(reply.images.isEmpty && reply.note?["reason"] as? String == "no_open_range")
    #expect(try !fixture.share(launcher: VisualCodeIdentity(team: "", identifier: "node")))
    #expect(try fixture.share())
    #expect(try await screenImage(server, ["at": fixture.at(2)]).images.count == 1)
}

@Test func aNumberUsedAgainForAnotherPictureSharesNothing() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let server = try fixture.server()
    let real = try #require(try fixture.choice())
    let first = try #require(real.pictures.first)
    func choice(
        _ capturedAt: Date,
        display: UInt32? = nil
    ) -> VisualShareChoice {
        VisualShareChoice(
            since: real.since,
            until: real.until,
            displayID: display ?? real.displayID,
            pictures: [VisualSharePicture(frameID: first.frameID, capturedAt: capturedAt)]
        )
    }
    let whole = ["since": fixture.at(-1), "until": fixture.at(8)]
    #expect(try fixture.share(choice(first.capturedAt)))
    #expect(try await screenImage(server, whole).images.count == 1)
    #expect(try fixture.share(choice(first.capturedAt.addingTimeInterval(0.5))))
    #expect(try await screenImage(server, whole).images.isEmpty)
    #expect(try fixture.share(choice(first.capturedAt, display: real.displayID + 1)))
    #expect(try await screenImage(server, whole).images.isEmpty)
}

@Test func theDisplayInUseIsChosenIfItHasPictures() async throws {
    let fixture = try await VisualFixture.make(displays: [1, 2], limits: limits)
    defer { fixture.remove() }
    func display(_ preferred: UInt32?) throws -> UInt32? {
        try fixture.queries().visualShareChoice(
            since: fixture.start.addingTimeInterval(-5),
            until: fixture.start.addingTimeInterval(20),
            preferring: preferred,
            origin: fixture.origin
        )?.displayID
    }
    #expect(try display(1) == 1)
    #expect(try display(2) == 2)
    #expect(try display(3) == 1)
    #expect(try display(nil) == 1)
    for frame in fixture.frames where frame.displayID == 2 {
        let id = try #require(frame.id)
        fixture.origin.surfaces.update { $0[id] = .unproven }
    }
    #expect(try display(2) == 1)
}

@Test func turningOffTheSetupClosesItsRange() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    #expect(try fixture.share())
    fixture.gate.permissionChanged(registration: UUID())
    #expect(fixture.gate.openShare != nil)
    fixture.gate.permissionChanged(registration: fixture.registration)
    #expect(fixture.gate.openShare == nil)
    #expect(try fixture.share())
    let owner = fixture.trust.owners.value
    fixture.trust.owners.update { $0 = [:] }
    #expect(fixture.gate.openShare == nil)
    fixture.trust.owners.update { $0 = owner }
    #expect(fixture.gate.openShare == nil)
}

@Test func aWaitingPictureIsJudgedOnceMoreBeforeItLeaves() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let connection = try fixture.connect()
    let server = try fixture.server(on: connection, release: nil)
    #expect(try fixture.share())
    let reply = try await screenImage(server, ["at": fixture.at(2)])
    let attempt = try #require(reply.request.flatMap(UUID.init(uuidString:)))
    let sending = fixture.gate.sending(attempt)
    #expect(sending.map(\.frameID) == [fixture.frames[1].id])
    #expect(fixture.queries().visualPicturesPass(sending, origin: fixture.origin))
    try fixture.configure(#"{"claudeHiddenBundleIDs":["example.sketch"]}"#)
    #expect(!fixture.queries().visualPicturesPass(sending, origin: fixture.origin))
}

@Test func aPictureThatNeverLeftIsNotListedAsSent() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    let connection = try fixture.connect()
    let server = try fixture.server(on: connection, release: nil)
    #expect(try fixture.share())
    let ask = ["at": fixture.at(2)]
    func attempt() async throws -> UUID {
        try #require(try await screenImage(server, ask).request.flatMap(UUID.init(uuidString:)))
    }
    let first = try await attempt()
    #expect(fixture.gate.permitsRelease(of: first, on: connection))
    fixture.gate.settle(attempt: first, on: connection, release: .whole, at: Date())
    let second = try await attempt()
    #expect(fixture.gate.sentPictures.map(\.times) == [2])
    fixture.gate.closeShare()
    #expect(!fixture.gate.permitsRelease(of: second, on: connection))
    fixture.gate.settle(attempt: second, on: connection, release: .nothing, at: Date())
    fixture.gate.settle(attempt: second, on: connection, release: .nothing, at: Date())
    #expect(fixture.gate.sentPictures.map(\.times) == [1])

    #expect(try fixture.share())
    let late = try await attempt()
    #expect(fixture.gate.sentPictures.count == 2)
    fixture.user.now.update { $0 += limits.settle + .seconds(1) }
    #expect(fixture.gate.status(attempt: late) == .unconfirmed)
    fixture.gate.settle(attempt: late, on: connection, release: .nothing, at: Date())
    #expect(fixture.gate.sentPictures.count == 1)
}

@Test func aPictureHiddenAfterTheRangeWasOpenedStaysIn() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    try fixture.share()
    let server = try fixture.server()
    #expect(try await screenImage(server, ["at": fixture.at(2)]).images.count == 1)
    try fixture.configure(#"{"claudeHiddenBundleIDs":["example.sketch"]}"#)
    #expect(try await screenImage(server, ["at": fixture.at(2)]).images.isEmpty)
    #expect(try fixture.choice() == nil)
}

@Test func onlyTheMicrophoneAndPicturesWithinTwoSecondsDecideWhatIsChosen() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    try fixture.say(0...0.1, .system)
    try fixture.say(8.5...9)
    #expect(try fixture.choice() == nil)
    try fixture.say(4.2...4.3)
    let chosen = try #require(try fixture.choice())
    #expect(chosen.pictures.map(\.frameID) == [fixture.frames[2].id])
    let blocked = try #require(fixture.frames[2].id)
    fixture.origin.surfaces.update { $0[blocked] = .unproven }
    let next = try #require(try fixture.choice()).pictures.map(\.frameID)
    #expect(next == [fixture.frames[3].id])
}

@Test func aRangeThatIsTooLongTooFullOrFromTheFutureIsNotOpened() async throws {
    let fixture = try await VisualFixture.make(limits: limits)
    defer { fixture.remove() }
    #expect(try fixture.choice(from: -900, to: 20) == nil)
    #expect(try fixture.choice(from: 0, to: 86_400) == nil)
    let first = try #require(fixture.frames.first)
    func made(_ count: Int, since: TimeInterval, until: TimeInterval) -> VisualShareChoice {
        VisualShareChoice(
            since: fixture.start.addingTimeInterval(since),
            until: fixture.start.addingTimeInterval(until),
            displayID: first.displayID,
            pictures: (0..<count).map {
                VisualSharePicture(
                    frameID: Int64($0 + 1),
                    capturedAt: fixture.start.addingTimeInterval(Double($0) / 10)
                )
            }
        )
    }
    #expect(try !fixture.share(made(0, since: 0, until: 10)))
    #expect(try !fixture.share(made(21, since: 0, until: 10)))
    #expect(try !fixture.share(made(2, since: -900, until: 10)))
    #expect(try !fixture.share(made(2, since: 0, until: 86_400)))
    #expect(try !fixture.share(made(20, since: 0, until: 1)))
    #expect(try fixture.share(made(20, since: 0, until: 10)))
}

@Test func theTimesToLookAtCoverLongRemarksAndNeverExceedTwenty() {
    let start = Date(timeIntervalSince1970: 1_000_000)
    let end = start.addingTimeInterval(600)
    func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
    func targets(_ remarks: [ClosedRange<Date>]) -> [Double] {
        VisualShare.targets(remarks: remarks, since: start, until: end)
            .map { $0.timeIntervalSince(start) }
    }
    let end4: [Double] = stride(from: 571.0, through: 599, by: 4).map { $0 }
    #expect(targets([at(5)...at(6)]) == [5] + end4)
    #expect(targets([at(5)...at(28)]) == [5, 15, 25, 28] + end4)
    #expect(targets([at(-5)...at(3)]) == [3] + end4)
    #expect(targets([at(5)...at(6), at(590)...at(591)]) == [5, 590, 595, 599])
    #expect(targets([at(5)...at(6), at(590)...at(599.5)]) == [5, 590, 599.5])
    let remarks: [ClosedRange<Date>] = (0..<100).map { number in
        let second = Double(number) * 5
        return at(second)...at(second + 1)
    }
    let many = targets(remarks)
    #expect(many.count == 20)
    #expect(many.first == 0)
    #expect(many.contains(495))
    #expect(many.last == 599)
    #expect(Set(many).count == 20)
    let quiet = targets([])
    #expect(quiet.count == 20)
    #expect(quiet.first == 23.75)
    #expect(Array(quiet.suffix(8)) == end4)
    let short = VisualShare.targets(remarks: [], since: start, until: at(40))
    let shown: [Double] = short.map { $0.timeIntervalSince(start) }
    let wanted: [Double] = (0..<20).map { Double($0) * 2 + 1 }
    #expect(shown == wanted)
}
