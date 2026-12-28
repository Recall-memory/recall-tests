import Foundation
import RecallCore
import Testing

@testable import RecallServer
@testable import RecallStorage

private let hideVault = #"{"claudeHiddenBundleIDs":["example.vault"]}"#

private func expectNothing(_ reply: VisualReply, _ label: String) {
    #expect(reply.isUnavailable, "\(label)")
    #expect(reply.note?["reason"] as? String == "no_shareable_image", "\(label)")
    #expect(reply.request == nil, "\(label)")
}

private func expectExact(_ shown: String, _ recorded: Date) throws {
    let date = try #require(VisualTool.exactTime(shown))
    #expect((-0.000_01...0.001_1).contains(date.timeIntervalSince(recorded)), "\(shown)")
}

private final class ReplacingOrigin: VisualOrigin, @unchecked Sendable {
    let replace = VisualLocks<@Sendable () -> Void>({})

    func surface(
        of frame: FrameRecord,
        database: RecallDatabase,
        files: LazyMediaFiles?
    ) throws -> VisualSurface {
        replace.value()
        return TestOrigin.witnessed
    }
}

struct SameMomentTests {
    @Test(arguments: SameMomentPath.allCases)
    func aRemarkLeadsToTheTextAndPictureOfItsOwnMoment(path: SameMomentPath) async throws {
        try await withSameMoment(path) { moment, agent in
            let cases = [(SameMoment.invoice, 0), (SameMoment.map, 1), (SameMoment.chart, 2)]
            for (line, text) in cases {
                let entry = try await agent.transcript(line, in: moment)
                let hit = try await agent.found(line)
                let from = try #require(entry["startedAt"] as? String)
                let to = try #require(entry["endedAt"] as? String)
                try expectExact(from, moment.start.addingTimeInterval(line.from))
                try expectExact(to, moment.start.addingTimeInterval(line.to))
                #expect(hit["startedAt"] as? String == from)
                let texts = try await agent.screenText(from: from, to: to)
                #expect(texts == [SameMoment.screenText[text]], "\(line.query)")

                let choice = try await agent.image(["at": from])
                #expect(choice.status == "choose_display")
                #expect(choice.images.isEmpty && choice.request == nil)
                #expect(choice.note?["displays"] as? [Int] == [1, 2])

                for display in [1, 2] {
                    let reply = try await agent.image(["at": from, "display": display])
                    let scene = SameMoment.scene(UInt32(display), at: line.from)
                    let shown = try #require(reply.images.first)
                    #expect(reply.images.count == 1)
                    #expect(
                        SameMoment.shown(in: shown) == ShownScene(display: display, scene: scene),
                        "\(line.query)"
                    )
                    let still = try #require(reply.stills.first)
                    let offset = try #require(still["offsetMs"] as? Int)
                    #expect(still["display"] as? Int == display)
                    #expect((-1_000...0).contains(offset))
                    #expect(still["stale"] == nil)
                }
            }
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func aRemarkAcrossAScreenChangeReachesBothScreens(path: SameMomentPath) async throws {
        try await withSameMoment(path) { moment, agent in
            let entry = try await agent.transcript(SameMoment.crossing, in: moment)
            let from = try #require(entry["startedAt"] as? String)
            let to = try #require(entry["endedAt"] as? String)
            func scenes(_ arguments: [String: Any]) async throws -> [Int?] {
                try await agent.image(arguments).images.map { SameMoment.shown(in: $0)?.scene }
            }
            #expect(try await scenes(["at": from, "display": 1]) == [1])
            #expect(try await scenes(["at": to, "display": 1]) == [2])
            #expect(try await scenes(["since": from, "until": to, "display": 1]) == [1, 2, 2])
            #expect(
                Set(try await agent.screenText(from: from, to: to))
                    == Set(SameMoment.screenText[1...2])
            )
            let choice = try await agent.image(["since": from, "until": to])
            #expect(choice.status == "choose_display" && choice.images.isEmpty)
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func oneDisplayNeedsNoChoice(path: SameMomentPath) async throws {
        try await withSameMoment(path, displays: [1]) { moment, agent in
            let entry = try await agent.transcript(SameMoment.map, in: moment)
            let from = try #require(entry["startedAt"] as? String)
            let reply = try await agent.image(["at": from])
            #expect(
                reply.images.map { SameMoment.shown(in: $0) } == [ShownScene(display: 1, scene: 1)]
            )
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func missingHiddenAndDeletedPicturesGetTheSameAnswer(path: SameMomentPath) async throws {
        try await withSameMoment(path) { moment, agent in
            let unseen = try await agent.transcript(SameMoment.unseen, in: moment)
            let hushed = try await agent.transcript(SameMoment.hushed, in: moment)
            let nowhere = try #require(unseen["startedAt"] as? String)
            let covered = try #require(hushed["startedAt"] as? String)
            let coveredEnd = try #require(hushed["endedAt"] as? String)

            let control = try await agent.image(["at": covered, "display": 1])
            #expect(control.images.count == 1)
            #expect(
                try await agent.screenText(from: covered, to: coveredEnd)
                    == ["secret ledger balance"]
            )

            try moment.fixture.configure(hideVault)
            let missing = try await agent.image(["at": nowhere])
            expectNothing(missing, "missing")
            for arguments in [
                ["at": covered], ["at": covered, "display": 1], ["at": covered, "display": 2],
                ["at": covered, "display": 7], ["since": covered, "until": coveredEnd],
            ] as [[String: Any]] {
                let hidden = try await agent.image(arguments)
                expectNothing(hidden, "\(arguments)")
                #expect(hidden.text == missing.text, "\(arguments)")
            }
            #expect(try await agent.screenText(from: covered, to: coveredEnd).isEmpty)

            let start = try await agent.transcript(SameMoment.invoice, in: moment)
            let at = try #require(start["startedAt"] as? String)
            #expect(try await agent.image(["at": at, "display": 1]).images.count == 1)
            let video = moment.fixture.database.video
            for segment in try video.segments(from: .distantPast, to: .distantFuture) {
                try video.deleteSegment(id: try #require(segment.id))
            }
            let deleted = try await agent.image(["at": at, "display": 1])
            expectNothing(deleted, "deleted")
            #expect(deleted.text == missing.text)
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func aDisplayHeldBackIsNeverMentioned(path: SameMomentPath) async throws {
        try await withSameMoment(path) { moment, agent in
            let at = moment.fixture.at(SameMoment.secondHeldBack.lowerBound + 1.5)
            let open = try await agent.image(["at": at])
            #expect(open.note?["displays"] as? [Int] == [1, 2])

            try moment.fixture.configure(hideVault)
            let reply = try await agent.image(["at": at])
            #expect(
                reply.images.map { SameMoment.shown(in: $0) } == [ShownScene(display: 1, scene: 3)]
            )
            #expect(reply.note?["displays"] == nil)
            let held = try await agent.image(["at": at, "display": 2])
            let absent = try await agent.image(["at": at, "display": 7])
            expectNothing(held, "held back")
            #expect(held.text == absent.text)

            let video = moment.fixture.database.video
            for segment in try video.segments(from: .distantPast, to: .distantFuture)
            where segment.displayID == 2 {
                try video.deleteSegment(id: try #require(segment.id))
            }
            let alone = try await agent.image(["at": at])
            #expect(alone.images == reply.images)
            let boundaries = try #require(alone.note?["boundaries"] as? String)
            #expect(boundaries == reply.note?["boundaries"] as? String)
            #expect(boundaries.contains("does not know which display the user meant"))
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func eachDisplayAnswersForItsOwnRecording(path: SameMomentPath) async throws {
        let recorded = try VisualFixture.rules(#"{"recordPrivateWindows":true}"#)
        for second in [recorded, nil] as [RecordedRules?] {
            try await withSameMoment(path, rules: [2: second]) { moment, agent in
                let at = moment.fixture.at(SameMoment.invoice.from)
                let missing = try await agent.image(["at": moment.fixture.at(39)])
                let open = try await agent.image(["at": at])
                #expect(
                    open.images.map { SameMoment.shown(in: $0) }
                        == [ShownScene(display: 1, scene: 0)]
                )
                #expect(open.note?["displays"] == nil)
                let held = try await agent.image(["at": at, "display": 2])
                expectNothing(held, "the second display")
                #expect(held.text == missing.text)
            }
            try await withSameMoment(path, rules: [1: second, 2: second]) {
                moment,
                agent in
                let at = moment.fixture.at(SameMoment.invoice.from)
                for arguments in [["at": at], ["at": at, "display": 1], ["at": at, "display": 2]]
                    as [[String: Any]]
                {
                    expectNothing(try await agent.image(arguments), "\(arguments)")
                }
            }
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func recordingPrivateWindowsFromNowOnKeepsEarlierPictures(path: SameMomentPath) async throws {
        try await withSameMoment(path) { moment, agent in
            try moment.fixture.configure(#"{"recordPrivateWindows":true}"#)
            let at = moment.fixture.at(SameMoment.invoice.from)
            #expect(try await agent.image(["at": at]).note?["displays"] as? [Int] == [1, 2])
            for display in [1, 2] {
                #expect(try await agent.image(["at": at, "display": display]).images.count == 1)
            }
        }
    }

    @Test(arguments: SameMomentPath.allCases)
    func pagingReadsEveryLineOnce(path: SameMomentPath) async throws {
        try await withSameMoment(path, displays: [1]) { moment, agent in
            var since = moment.fixture.at(-5)
            var read: [String] = []
            for _ in 0..<SameMoment.lines.count {
                let page = try await agent.text(
                    "get_transcript",
                    ["since": since, "until": moment.fixture.at(80), "limit": 1]
                )
                let entries = try #require(page["entries"] as? [[String: Any]])
                read += entries.compactMap { $0["text"] as? String }
                guard page["hasMore"] as? Bool == true else { break }
                since = try #require(page["nextSince"] as? String)
            }
            #expect(read == SameMoment.lines.map(\.text))
        }
    }

    @Test func aWaitingReviewNeverRevealsWhetherAnotherPictureExists() async throws {
        let board = try await RegionBoard.make()
        defer { board.remove() }
        let first = board.server()
        let waiting = try await screenImage(first, ["at": board.at(2)])
        #expect(waiting.isAwaiting)
        let connection = try board.gate.attest(
            VisualFixture.evidence(
                registration: board.registration,
                observedAt: board.now.value
            )
        ).get()
        let channel = VisualChannel(gate: board.gate, connection: connection)
        let second = VisualRelay(
            server: MCPServer(queries: board.queries(), visual: channel),
            channel: channel,
            release: .whole
        )
        let present = try await screenImage(second, ["at": board.at(2)])
        let absent = try await screenImage(second, ["at": board.at(-60)])
        #expect(present.isUnavailable && present.request == nil)
        #expect(present.note?["reason"] as? String == "not_ready")
        #expect(present.text == absent.text)

        let request = try #require(waiting.request)
        board.gate.decline(attempt: try #require(UUID(uuidString: request)))
        let ended = try await screenImage(first, ["request": request])
        #expect(ended.isUnavailable)
        #expect(ended.note?["reason"] as? String == "request_ended")
        #expect(try await screenImage(second, ["at": board.at(2)]).isAwaiting)
    }

    @Test func aRequestReplacedDuringItsLookupLooksLikeAMissingPicture() async throws {
        let origin = ReplacingOrigin()
        let board = try await RegionBoard.make(witness: origin)
        defer { board.remove() }
        let gate = board.gate
        let connection = board.connection
        origin.replace.update { $0 = { _ = gate.reserve(on: connection) } }
        let replaced = try await screenImage(board.server(), ["at": board.at(2)])
        origin.replace.update { $0 = {} }
        let missing = try await screenImage(board.server(), ["at": board.at(-60)])
        expectNothing(replaced, "replaced")
        #expect(replaced.text == missing.text)
        #expect(try await screenImage(board.server(), ["at": board.at(2)]).isAwaiting)
    }

    @Test func aReviewThatStartsDuringALookupRevealsNothing() async throws {
        let origin = ReplacingOrigin()
        let board = try await RegionBoard.make(witness: origin)
        defer { board.remove() }
        let gate = board.gate
        let other = try gate.attest(
            VisualFixture.evidence(
                registration: board.registration,
                observedAt: board.now.value
            )
        ).get()
        let frame = try #require(board.frames.first?.id)
        let ask = VisualAsk.instant(board.start)
        origin.replace.update {
            $0 = {
                _ = gate.request(
                    ask,
                    display: nil,
                    candidates: [frame],
                    reservation: gate.reserve(on: other)
                )
            }
        }
        let present = try await screenImage(board.server(), ["at": board.at(2)])
        origin.replace.update { $0 = {} }
        gate.disconnect(other)
        let missing = try await screenImage(board.server(), ["at": board.at(-60)])
        expectNothing(present, "a review started")
        #expect(present.text == missing.text)
    }

    @Test func losingAccessDuringALookupHidesTheDisplays() async throws {
        let origin = ReplacingOrigin()
        let board = try await RegionBoard.make(displays: [1, 2], witness: origin)
        defer { board.remove() }
        let gate = board.gate
        let connection = board.connection
        let missing = try await screenImage(board.server(), ["at": board.at(-60)])
        expectNothing(missing, "missing")
        let locked = board.locked
        let access = board.trust.access
        let changes: [(String, @Sendable () -> Void, @Sendable () -> Void)] = [
            ("locked", { locked.update { $0 = true } }, { locked.update { $0 = false } }),
            ("access removed", { access.update { $0 = nil } }, { access.update { $0 = .review } }),
            ("replaced", { _ = gate.reserve(on: connection) }, {}),
        ]
        for (label, change, restore) in changes {
            origin.replace.update { $0 = change }
            let reply = try await screenImage(board.server(), ["at": board.at(2)])
            origin.replace.update { $0 = {} }
            restore()
            #expect(reply.text == missing.text, "\(label)")
        }
        let choice = try await screenImage(board.server(), ["at": board.at(2)])
        #expect(choice.status == "choose_display")
    }

    @Test func choosingADisplayAsksNobodyToReview() async throws {
        let board = try await RegionBoard.make(displays: [1, 2])
        defer { board.remove() }
        let server = board.server()
        let choice = try await screenImage(server, ["at": board.at(2)])
        #expect(choice.status == "choose_display" && choice.request == nil)
        #expect(board.asked.value.isEmpty)
        let pending = try await board.ask(server, ["at": board.at(2), "display": 2])
        #expect(pending.display == 2)
        #expect(board.asked.value.count == 1)
    }

    @Test(arguments: SameMomentPath.allCases)
    func anEarlierPictureIsMarkedAndAnUncertainOneIsRefused(path: SameMomentPath) async throws {
        try await withSameMoment(path) { moment, agent in
            let late = try await agent.image(["at": moment.fixture.at(34), "display": 1])
            #expect(late.images.count == 1)
            #expect(late.stills.first?["stale"] as? Bool == true)
            let offset = try #require(late.stills.first?["offsetMs"] as? Int)
            #expect((-2_600 ... -2_599).contains(offset))
            expectNothing(
                try await agent.image(["at": moment.fixture.at(36.5), "display": 1]),
                "older than five seconds"
            )
            expectNothing(
                try await agent.image(["at": moment.fixture.at(50.5), "display": 1]),
                "the app in front was changing"
            )
            let ahead = try await agent.image(["at": moment.fixture.at(3_600)])
            #expect(ahead.isUnavailable)
            #expect(ahead.note?["reason"] as? String == "time_in_future")
        }
    }

    @Test func exactTimesNeverPointBeforeTheRecordedOne() {
        let second = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ServerJSON.exactStamp(second) == second.ISO8601Format())
        let stamp = second.ISO8601Format().dropLast()
        #expect(ServerJSON.exactStamp(second.addingTimeInterval(0.25)) == stamp + ".250Z")
        #expect(ServerJSON.exactStamp(second.addingTimeInterval(0.2501)) == stamp + ".251Z")
        #expect(
            ServerJSON.exactStamp(second.addingTimeInterval(-0.0001)) == second.ISO8601Format()
        )
    }
}
