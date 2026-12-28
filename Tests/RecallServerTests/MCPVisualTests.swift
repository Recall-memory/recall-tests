import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

private let imageToolOracle = ["get_screen_image", "check_screen_image_access"]

private func catalogEntry(_ value: JSONValue) throws -> NSDictionary {
    let data = try JSONEncoder().encode(value)
    return try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
}

struct MCPVisualTests {
    @Test func withoutAnAttestedConnectionTheServerKeepsItsTextCatalogAndRefusesImageTools()
        async throws
    {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        try fixture.approve(fixture.frames[1])
        let plain = MCPServer(queries: fixture.queries { fixture.opens.add() })

        let names = try await visualToolNames(plain)
        #expect(names == MCPTools.names)
        #expect(Set(names).isDisjoint(with: imageToolOracle))
        let listed = MCPTools.names.joined(separator: ", ")
        let attempts: [(String, [String: Any])] = [
            (
                "get_screen_image",
                [
                    "at": fixture.at(2), "approved": true,
                    "registration": fixture.registration.uuidString,
                ]
            ),
            ("check_screen_image_access", [:]),
        ]
        for (name, arguments) in attempts {
            let asked = try await visualRPC(
                plain,
                method: "tools/call",
                params: ["name": name, "arguments": arguments]
            )
            let error = try #require(asked.reply["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32_602)
            #expect(error["message"] as? String == "Unknown tool \"\(name)\". Tools: \(listed).")
            #expect(asked.reply["result"] == nil)
        }
        #expect(fixture.opens.value == 0)
        #expect(fixture.user.requests.value.isEmpty)
        #expect(fixture.gate.checkResults.isEmpty)

        let enabled = try fixture.server()
        let before = try await visualRPC(plain, method: "tools/list").reply["result"]
        let after = try await visualRPC(enabled, method: "tools/list").reply["result"]
        let plainTools = try #require((before as? [String: Any])?["tools"] as? [NSDictionary])
        let enabledTools = try #require((after as? [String: Any])?["tools"] as? [NSDictionary])
        #expect(Array(enabledTools.prefix(plainTools.count)) == plainTools)
        let added = Array(enabledTools.dropFirst(plainTools.count))
        #expect(added.compactMap { $0["name"] as? String } == imageToolOracle)
        #expect(
            added == [
                try catalogEntry(VisualTool.definition),
                try catalogEntry(VisualCheckTool.definition),
            ]
        )
        let image = try #require(added.first)
        let hints = try #require(image["annotations"] as? [String: Bool])
        #expect(
            hints == [
                "readOnlyHint": false, "destructiveHint": false, "idempotentHint": false,
                "openWorldHint": false,
            ]
        )
        let schema = try #require(image["inputSchema"] as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect(
            Set((schema["properties"] as? [String: Any] ?? [:]).keys)
                == ["at", "since", "until", "display", "request", "endpoints"]
        )
        let check = try #require(added.last)
        let checkSchema = try #require(check["inputSchema"] as? [String: Any])
        #expect(checkSchema["additionalProperties"] as? Bool == false)
        #expect(Set((checkSchema["properties"] as? [String: Any] ?? [:]).keys) == ["answer"])
        let started = #"{"jsonrpc":"2.0","id":7,"method":"initialize","params":{}}"#
        let plainStart = try #require(await plain.handle(Data(started.utf8)))
        let enabledStart = try #require(await enabled.handle(Data(started.utf8)))
        #expect(plainStart == enabledStart)
    }

    @Test func theLocalHTTPServerKeepsItsTextCatalogAndRefusesImageTools() async throws {
        let test = try await TestServer.start()
        defer { test.stop() }
        func post(_ message: String) async throws -> [String: Any] {
            let reply = try await test.fetch(
                "/mcp",
                method: "POST",
                token: test.token,
                body: Data(message.utf8)
            )
            return try #require(
                try JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
            )
        }

        let list = try await post(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let tools = try #require((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        #expect(names == MCPTools.names)
        #expect(Set(names).isDisjoint(with: imageToolOracle))
        let calls = [
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_screen_image","#
                + #""arguments":{"at":"2026-11-28T14:30:00Z"}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"#
                + #""name":"check_screen_image_access","arguments":{}}}"#,
        ]
        for message in calls {
            let call = try await post(message)
            #expect((call["error"] as? [String: Any])?["code"] as? Int == -32_602)
            #expect(call["result"] == nil)
        }
    }

    @Test func theApprovedPreviewArrivesOnceAsOneImageBlock() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let frame = fixture.frames[1]
        let preview = try await fixture.preview(frame).get()
        try fixture.approve(frame)
        let server = try fixture.server()

        let reply = try await completedScreenImage(server, ["at": fixture.at(2)])

        #expect(!reply.isError)
        #expect(reply.blocks.count == 2)
        let image = try #require(reply.images.first)
        #expect(image == preview.image)
        #expect(visualDigest(image) == preview.sha256)
        let pending = try #require(fixture.user.requests.value.first)
        #expect(fixture.user.requests.value.count == 1)
        #expect(pending.candidates == [try #require(frame.id)])
        #expect(pending.ask == .instant(frame.capturedAt))
        #expect(pending.recipient.client.kind == "t3")
        #expect(pending.recipient.client.launcher == TestTrust.launcherIdentity)
        #expect(pending.permission == .review)
        let note = try #require(reply.note)
        let keys: Set = ["kind", "request", "continuous", "requested", "images", "boundaries"]
        #expect(Set(note.keys) == keys)
        #expect(note["kind"] as? String == "screen_stills")
        #expect(note["request"] as? String == pending.attempt.uuidString)
        #expect(note["continuous"] as? Bool == false)
        #expect(note["boundaries"] as? String == VisualTool.boundaries)
        #expect((note["requested"] as? [String: String]) == ["at": fixture.at(2)])
        let still = try #require(reply.stills.first)
        #expect(
            Set(still.keys) == ["capturedAt", "offsetMs", "display", "mimeType", "width", "height"]
        )
        #expect(still["capturedAt"] as? String == fixture.at(2))
        #expect(still["offsetMs"] as? Int == 0)
        #expect(still["display"] as? Int == 1)
        #expect(await fixture.user.eventually { $0.statuses.value[pending.attempt] == .delivered })
        #expect(fixture.gate.status(attempt: pending.attempt) == .delivered)
        #expect(!fixture.hasPlaintextMedia)
        for leak in [
            fixture.folder.path, "media/", ".enc", "recall-visual", preview.sha256, "Sketch",
            "Canvas", "draw.example.com",
        ] {
            #expect(!reply.raw.contains(leak))
        }

        let fetchedAgain = try await screenImage(server, ["request": pending.attempt.uuidString])
        #expect(fetchedAgain.isUnavailable)
        #expect(fetchedAgain.request == pending.attempt.uuidString)
        let askedAgain = try await screenImage(server, ["at": fixture.at(2)])
        #expect(askedAgain.isUnavailable)
        #expect(askedAgain.blocks.count == 1)
        #expect(fixture.user.requests.value.count == 2)
        #expect(fixture.gate.revoke(submission: UUID()) == .revoked)
    }

    @Test func rendersOfOneFrameRepeatExactly() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }

        var digests: Set<String> = []
        for _ in 0..<4 {
            digests.insert(try await fixture.preview(fixture.frames[2]).get().sha256)
        }

        #expect(digests.count == 1)
        #expect(!fixture.hasPlaintextMedia)
    }

    @Test func aNewSessionCanRequestAReviewWithoutTypingACode() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let connection = try fixture.connect()
        let server = try fixture.server(on: connection)
        fixture.trust.access.update { $0 = nil }
        let blocked = try await screenImage(server, ["at": fixture.at(2)])
        #expect(blocked.isUnavailable)
        #expect(blocked.images.isEmpty)
        #expect(fixture.user.requests.value.isEmpty)
        fixture.trust.access.update { $0 = .review }
        try fixture.approve(fixture.frames[1])
        let shared = try await completedScreenImage(server, ["at": fixture.at(2)])
        #expect(shared.images.count == 1)
        #expect(shared.note?["code"] == nil)
        #expect(fixture.user.requests.value.count == 1)
    }

    @Test func onlyTheAskingConnectionCanFetchItsApprovalAndOnlyOnce() async throws {
        var limits = VisualFixture.limits
        limits.wait = .milliseconds(50)
        let fixture = try await VisualFixture.make(limits: limits)
        defer { fixture.remove() }
        let held = VisualLocks(true)
        fixture.user.before.update {
            $0 = { _ in
                while held.value { try? await Task.sleep(for: .milliseconds(5)) }
            }
        }
        try fixture.approve(fixture.frames[1])
        let asking = try fixture.server()
        let stranger = try fixture.server()

        let waiting = try await screenImage(asking, ["at": fixture.at(2)])
        #expect(waiting.isAwaiting)
        let request = try #require(waiting.request)
        #expect(waiting.note?["code"] == nil)
        #expect(request == fixture.user.requests.value.first?.attempt.uuidString)
        #expect(try await screenImage(stranger, ["request": request]).isUnavailable)
        #expect(await fixture.user.eventually { $0.open.count == 1 })

        held.update { $0 = false }
        let attempt = try #require(UUID(uuidString: request))
        for _ in 0..<2_000 where fixture.gate.status(attempt: attempt) != .approved {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(fixture.gate.status(attempt: attempt) == .approved)
        #expect(try await screenImage(stranger, ["request": request]).isUnavailable)
        let fetches = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    (try? await screenImage(asking, ["request": request]).images.count) ?? -1
                }
            }
            var counts: [Int] = []
            for await count in group { counts.append(count) }
            return counts
        }
        #expect(fetches.sorted() == [0, 0, 0, 0, 0, 0, 0, 1])
        #expect(try await screenImage(asking, ["request": request]).isUnavailable)
        #expect(await fixture.user.eventually { $0.open.isEmpty })
    }

    @Test func aConnectionThatAsksTooOftenReachesNoOne() async throws {
        var limits = VisualFixture.limits
        limits.requests = VisualLimits().requests
        let allowed = limits.requests
        let fixture = try await VisualFixture.make(limits: limits)
        defer { fixture.remove() }
        let server = try fixture.server()

        for _ in 0..<allowed {
            #expect(try await screenImage(server, ["at": fixture.at(2)]).isUnavailable)
        }
        #expect(await fixture.user.eventually { $0.requests.value.count == allowed })
        try fixture.approve(fixture.frames[1])
        let refused = try await screenImage(server, ["at": fixture.at(2)])

        #expect(refused.isUnavailable)
        #expect(refused.request == nil)
        #expect(!(await fixture.user.eventually { $0.requests.value.count > allowed }))
        #expect(fixture.opens.value == 0)
        let other = try await completedScreenImage(try fixture.server(), ["at": fixture.at(2)])
        #expect(other.images.count == 1)
    }

    @Test func onlyAWholeWriteIsRecordedAsDelivered() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let cases: [(VisualRelease?, VisualAttemptStatus)] = [
            (.whole, .delivered), (.partial, .interrupted), (.nothing, .failed), (nil, .sending),
        ]
        for (release, expected) in cases {
            let label = release.map { "\($0)" } ?? "no report"
            try fixture.approve(fixture.frames[1])
            let reply = try await completedScreenImage(
                try fixture.server(release: release),
                ["at": fixture.at(2)]
            )
            #expect(reply.images.count == 1, "\(label)")
            let attempt = try #require(reply.request.flatMap(UUID.init(uuidString:)))
            #expect(fixture.gate.status(attempt: attempt) == expected, "\(label)")
            #expect(fixture.gate.decline(attempt: attempt) == expected, "\(label)")
        }
        let text = try await screenImage(try fixture.server(), ["at": fixture.at(60)])
        #expect(text.isUnavailable)
        #expect(MCPServer.releasedScreenAttempt(in: Data(text.raw.utf8)) == nil)
    }

    @Test func onlyExactUTCTimesAndKnownArgumentsAreAccepted() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let server = try fixture.server()
        let day = fixture.at(2).prefix(10)

        for loose in [
            "2h", "14:05", "today", String(day), "5 minutes ago", "\(day)T10:00:00+05:30",
            "\(day)T10:00:00", "\(day)t10:00:00z", "\(day)T10:00:00Z tomorrow",
            "\(day)T10:00:00.1234Z", "\(day)T10:00:00.\u{665}Z", "\(day)T10:00:0\u{665}Z",
            "\(day) 10:00:00Z",
        ] {
            let reply = try await screenImage(server, ["at": loose])
            #expect(reply.isError, "\(loose)")
            #expect(reply.text.contains("exact UTC time"), "\(loose)")
        }
        let mixed: [[String: Any]] = [
            [:], ["at": fixture.at(2), "since": fixture.at(0)], ["since": fixture.at(0)],
            ["until": fixture.at(4)], ["at": fixture.at(2), "display": "left"],
            ["at": fixture.at(2), "display": -1], ["at": 2], ["at": ["x"]],
            ["at": fixture.at(2), "limit": 3], ["request": "not-a-request"],
            ["request": UUID().uuidString, "at": fixture.at(2)],
            ["since": fixture.at(0), "until": fixture.at(61)],
            ["since": fixture.at(2), "until": fixture.at(2)],
        ]
        for arguments in mixed {
            let reply = try await screenImage(server, arguments)
            #expect(reply.isError, "\(arguments)")
            #expect(reply.images.isEmpty)
        }
        #expect(fixture.user.requests.value.isEmpty)
        #expect(fixture.opens.value == 0)

        let future = VisualTool.stamp(Date().addingTimeInterval(60))
        #expect(try await screenImage(server, ["at": future]).isUnavailable)
        #expect(try await screenImage(server, ["request": UUID().uuidString]).isUnavailable)
        #expect(fixture.user.requests.value.isEmpty)

        try fixture.approve(fixture.frames[1])
        #expect(try await screenImage(server, ["at": fixture.at(2), "display": 2]).isUnavailable)
        #expect(fixture.user.requests.value.isEmpty)
        let shown = try await completedScreenImage(server, ["at": fixture.at(2), "display": 1])
        #expect(shown.images.count == 1)
    }

    @Test(arguments: [false, true])
    func aShortIntervalShowsUpToThreeFramesAndDeliversTheApprovedOnesInOrder(delayed: Bool)
        async throws
    {
        let (fixture, held) = try await reviewFixture(delayed: delayed)
        defer { fixture.remove() }
        let server = try fixture.server()
        try fixture.approve(fixture.frames[0], fixture.frames[1], fixture.frames[3])
        let span = ["since": fixture.at(0), "until": fixture.at(7)]

        let first = try await completedScreenImage(server, span, releasing: held)

        #expect(fixture.user.requests.value.count == 1)
        let shown = try #require(fixture.user.requests.value.first)
        #expect(shown.candidates == [0, 1, 3].compactMap { fixture.frames[$0].id })
        #expect(first.images.count == 3)
        #expect(Set(first.images).count == 3)
        #expect(
            first.stills.compactMap { $0["capturedAt"] as? String }
                == [fixture.at(0), fixture.at(2), fixture.at(6)]
        )
        #expect(first.stills.compactMap { $0["offsetMs"] as? Int } == [0, 2_000, 6_000])
        #expect(first.note?["hasMore"] == nil)
        #expect((first.note?["requested"] as? [String: String]) == span)

        try fixture.approve(fixture.frames[0])
        let edge = try await completedScreenImage(
            server,
            ["since": fixture.at(0), "until": fixture.at(2)]
        )
        #expect(edge.stills.compactMap { $0["capturedAt"] as? String } == [fixture.at(0)])
        #expect(await fixture.user.eventually { $0.open.isEmpty })
    }

    @Test(arguments: [false, true])
    func aSequenceIsAllOrNothing(delayed: Bool) async throws {
        let (fixture, held) = try await reviewFixture(delayed: delayed)
        defer { fixture.remove() }
        let server = try fixture.server()
        try fixture.approve(fixture.frames[0], fixture.frames[1])
        try fixture.approve(fixture.frames[3], as: .forge)

        let reply = try await completedScreenImage(
            server,
            ["since": fixture.at(0), "until": fixture.at(7)],
            releasing: held
        )

        #expect(reply.isUnavailable)
        let attempt = try #require(fixture.user.requests.value.first?.attempt)
        #expect(fixture.gate.status(attempt: attempt) == .failed)
    }

    @Test(arguments: [false, true])
    func onlyFramesThatPassEveryCheckTakeASampleSlot(delayed: Bool) async throws {
        let (fixture, held) = try await reviewFixture(delayed: delayed)
        defer { fixture.remove() }
        let ids = fixture.frames.compactMap(\.id)
        try #require(ids.count == 4)
        let queries = fixture.queries()
        let origin = fixture.origin
        let start = fixture.start
        func picked(_ ask: VisualAsk) throws -> [Int64] {
            try queries.visualCandidates(ask, display: nil, origin: origin)
        }
        func instant(_ seconds: TimeInterval) -> VisualAsk {
            .instant(start.addingTimeInterval(seconds))
        }
        let span = VisualAsk.interval(since: start, until: start.addingTimeInterval(7))

        #expect(try picked(span) == [ids[0], ids[1], ids[3]])
        #expect(try picked(instant(2.5)) == [ids[1]])

        try fixture.configure(#"{"claudeHiddenBundleIDs":["example.vault"]}"#)
        origin.surfaces.update {
            $0[ids[1]] = .witnessed(
                bundleIDs: [VisualFixture.bundleID, "example.vault"],
                browserWindows: 0,
                rules: VisualFixture.standard
            )
        }
        #expect(try picked(span) == [ids[0], ids[2], ids[3]])
        #expect(try picked(instant(2.5)) == [])
        #expect(try picked(instant(4)) == [ids[2]])

        try fixture.approve(fixture.frames[0], fixture.frames[2], fixture.frames[3])
        let reply = try await completedScreenImage(
            try fixture.server(),
            ["since": fixture.at(0), "until": fixture.at(7)],
            releasing: held
        )
        #expect(fixture.user.requests.value.count == 1)
        #expect(fixture.user.requests.value.last?.candidates == [ids[0], ids[2], ids[3]])
        #expect(
            reply.stills.compactMap { $0["capturedAt"] as? String }
                == [fixture.at(0), fixture.at(4), fixture.at(6)]
        )
        #expect(reply.note?["hasMore"] == nil)
    }

    @Test func framesOfAHiddenAppNeverTakeASampleSlot() async throws {
        let fixture = try await VisualFixture.make(spacing: 10) { start in
            [
                VisualFixture.moment(
                    at: start.addingTimeInterval(-1),
                    until: start.addingTimeInterval(5)
                ),
                VisualFixture.moment(
                    at: start.addingTimeInterval(5),
                    until: start.addingTimeInterval(25),
                    bundleID: "example.vault"
                ),
                VisualFixture.moment(
                    at: start.addingTimeInterval(25),
                    until: start.addingTimeInterval(41)
                ),
            ]
        }
        defer { fixture.remove() }
        let ids = fixture.frames.compactMap(\.id)
        try #require(ids.count == 4)
        let queries = fixture.queries()
        let origin = fixture.origin
        let start = fixture.start
        func picked(_ ask: VisualAsk) throws -> [Int64] {
            try queries.visualCandidates(ask, display: nil, origin: origin)
        }
        try fixture.configure(#"{"claudeHiddenBundleIDs":["example.vault"]}"#)

        #expect(
            try picked(.interval(since: start, until: start.addingTimeInterval(35)))
                == [ids[0], ids[3]]
        )
        #expect(try picked(.instant(start.addingTimeInterval(20))) == [])
        #expect(try picked(.instant(start.addingTimeInterval(12))) == [])
        #expect(try picked(.instant(start.addingTimeInterval(30))) == [ids[3]])
        try fixture.approve(fixture.frames[0], fixture.frames[3])
        let reply = try await completedScreenImage(
            try fixture.server(),
            ["since": fixture.at(0), "until": fixture.at(35)]
        )
        #expect(fixture.user.withheld.value == [:])
        #expect(reply.images.count == 2)
        #expect(fixture.user.requests.value.last?.candidates == [ids[0], ids[3]])
    }

    @Test func oneFailedPreviewWithholdsTheWholeSet() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let ids = fixture.frames.compactMap(\.id)
        try #require(ids.count == 4)
        let origin = fixture.origin
        fixture.user.before.update {
            $0 = { _ in origin.surfaces.update { $0[ids[3]] = .unproven } }
        }
        try fixture.approve(fixture.frames[0], fixture.frames[1], fixture.frames[3])

        let reply = try await completedScreenImage(
            try fixture.server(),
            ["since": fixture.at(0), "until": fixture.at(7)]
        )

        #expect(reply.isUnavailable)
        let pending = try #require(fixture.user.requests.value.first)
        #expect(pending.candidates == [ids[0], ids[1], ids[3]])
        #expect(fixture.user.withheld.value == [ids[3]: .unprovenOrigin])
        #expect(fixture.user.submissions.value.isEmpty)
        #expect(fixture.gate.status(attempt: pending.attempt) == .failed)
        #expect(fixture.opens.value == 0)
    }

    @Test func sharingRulesChangedBeforeThePreviewWithholdTheStill() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let later = fixture.start.addingTimeInterval(7).timeIntervalSinceReferenceDate
        let span = #"{"bundleID":"example.sketch","start":\#(later),"end":\#(later + 1)}"#
        let rules = [
            #"{"claudeHiddenBundleIDs":["example.sketch"]}"#,
            #"{"claudeHiddenHosts":["example.com"]}"#,
            #"{"aiHiddenIntervals":[\#(span)]}"#,
            #"{"excludedBundleIDs":["example.sketch"]}"#,
            #"{"excludedHosts":["draw.example.com"]}"#,
            #"{"visualRecord":{"enabled":false}}"#,
        ]
        let folder = fixture.folder

        for rule in rules {
            try fixture.configure("{}")
            fixture.user.before.update {
                $0 = { _ in try? VisualFixture.configure(rule, in: folder) }
            }
            try fixture.approve(fixture.frames[1])
            let reply = try await screenImage(try fixture.server(), ["at": fixture.at(2)])
            #expect(reply.isUnavailable, "\(rule)")
            #expect(await fixture.user.eventually { $0.open.isEmpty }, "\(rule)")
        }
        #expect(fixture.opens.value == 0)

        fixture.user.before.update { $0 = nil }
        try fixture.configure("{}")
        try fixture.approve(fixture.frames[1])
        #expect(
            try await completedScreenImage(try fixture.server(), ["at": fixture.at(2)]).images.count
                == 1
        )
    }

    @Test func revocationAndChangesWhileDecodingWithholdThePixels() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let folder = fixture.folder
        let database = fixture.database
        let start = fixture.start
        let gate = fixture.gate
        let user = fixture.user
        let trust = fixture.trust
        let locked = fixture.locked
        try fixture.configure("{}")

        func decoded(
            on connection: VisualConnection? = nil,
            _ work: @escaping @Sendable () -> Void
        ) async throws -> VisualReply {
            try fixture.approve(fixture.frames[1])
            let opened = fixture.opens.value
            let reply = try await completedScreenImage(
                try fixture.server(on: connection, whileDecoding: work),
                ["at": fixture.at(2)]
            )
            #expect(fixture.opens.value == opened + 1)
            return reply
        }
        func latest() -> UUID? { user.requests.value.last?.attempt }

        let first = try fixture.connect()
        #expect(try await decoded(on: first) { gate.revokeAll() }.isUnavailable)
        #expect(latest().flatMap { gate.status(attempt: $0) } == .revoked)
        #expect(!gate.sessions.contains(first.recipient))

        let leaving = try fixture.connect()
        #expect(try await decoded(on: leaving) { gate.disconnect(leaving) }.isUnavailable)
        #expect(latest().flatMap { gate.status(attempt: $0) } == .disconnected)
        #expect(!gate.sessions.contains(leaving.recipient))
        gate.disconnect(leaving)
        #expect(!gate.sessions.contains(leaving.recipient))

        #expect(try await decoded { locked.update { $0 = true } }.isUnavailable)
        locked.update { $0 = false }

        let noAccess = try fixture.connect()
        #expect(
            try await decoded(on: noAccess) {
                trust.access.update { $0 = nil }
            }.isUnavailable
        )
        trust.access.update { $0 = .review }

        let registration = fixture.registration
        #expect(
            try await decoded { trust.owners.update { $0[registration] = "claude-code" } }
                .isUnavailable
        )
        trust.owners.update { $0[registration] = "t3" }

        let later = start.addingTimeInterval(7).timeIntervalSinceReferenceDate
        let span = #"{"bundleID":"example.sketch","start":\#(later),"end":\#(later + 1)}"#
        for rule in [
            #"{"claudeHiddenBundleIDs":["example.sketch"]}"#,
            #"{"claudeHiddenHosts":["example.com"]}"#,
            #"{"aiHiddenIntervals":[\#(span)]}"#,
            #"{"excludedBundleIDs":["example.sketch"]}"#,
            #"{"excludedHosts":["draw.example.com"]}"#,
            #"{"visualRecord":{"enabled":false}}"#,
        ] {
            #expect(
                try await decoded { _ = try? VisualFixture.configure(rule, in: folder) }
                    .isUnavailable,
                "\(rule)"
            )
            #expect(latest().flatMap { gate.status(attempt: $0) } == .failed, "\(rule)")
            try fixture.configure("{}")
        }

        let origin = fixture.origin
        #expect(
            try await decoded {
                origin.fallback.update {
                    $0 = .witnessed(
                        bundleIDs: ["example.notes", "example.sketch"],
                        browserWindows: 0,
                        rules: VisualFixture.standard
                    )
                }
            }.isUnavailable
        )
        origin.fallback.update { $0 = TestOrigin.witnessed }

        #expect(
            try await decoded {
                _ = try? database.moments.recordAway(
                    from: start.addingTimeInterval(1.5),
                    to: start.addingTimeInterval(2.5)
                )
            }.isUnavailable
        )
        #expect(await user.eventually { $0.open.isEmpty })
        #expect(!fixture.hasPlaintextMedia)

        let clean = try await VisualFixture.make()
        defer { clean.remove() }
        try clean.approve(clean.frames[1])
        #expect(
            try await completedScreenImage(try clean.server(), ["at": clean.at(2)]).images.count
                == 1
        )
    }

    @Test func revokingAfterTheImageLeftIsTooLate() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        try fixture.approve(fixture.frames[1])

        let reply = try await completedScreenImage(try fixture.server(), ["at": fixture.at(2)])

        #expect(reply.images.count == 1)
        let submission = try #require(fixture.user.submissions.value.last)
        #expect(fixture.gate.revoke(submission: submission) == .delivered)
        let attempt = try #require(fixture.user.requests.value.last?.attempt)
        #expect(fixture.gate.status(attempt: attempt) == .delivered)
    }

    @Test func framesWithoutAWitnessedSurfaceOrWithAnUnknownAddressAreWithheld() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let frame = fixture.frames[1]
        let surfaces: [(VisualSurface, VisualWithheld, String)] = [
            (.unproven, .unprovenOrigin, "{}"),
            (.witnessed(bundleIDs: [], browserWindows: 0), .unprovenOrigin, "{}"),
            (.witnessed(bundleIDs: [""], browserWindows: 0), .unprovenOrigin, "{}"),
            (
                .witnessed(bundleIDs: ["example.sketch", "example.vault"], browserWindows: 0),
                .hidden, #"{"claudeHiddenBundleIDs":["example.vault"]}"#
            ),
            (
                .witnessed(
                    bundleIDs: ["example.sketch", "example.vault"],
                    browserWindows: 0,
                    rules: VisualFixture.standard
                ),
                .protected, #"{"excludedBundleIDs":["example.vault"]}"#
            ),
            (
                .witnessed(bundleIDs: ["example.sketch"], browserWindows: 1),
                .hidden, #"{"claudeHiddenHosts":["bank.example.org"]}"#
            ),
            (
                .witnessed(bundleIDs: ["example.sketch", "com.apple.Safari"], browserWindows: 0),
                .hidden, #"{"claudeHiddenHosts":["bank.example.org"]}"#
            ),
        ]

        for (surface, reason, config) in surfaces {
            try fixture.configure(config)
            fixture.origin.fallback.update { $0 = surface }
            #expect(try await fixture.preview(frame) == .failure(reason), "\(surface)")
            try fixture.approve(frame, as: .forge)
            #expect(
                try await screenImage(try fixture.server(), ["at": fixture.at(2)]).isUnavailable
            )
        }
        #expect(fixture.opens.value == 0)

        try fixture.configure("{}")
        fixture.origin.fallback.update { $0 = TestOrigin.witnessed }
        let browser = try await VisualFixture.make { start in
            [
                Moment(
                    timestamp: start.addingTimeInterval(-1),
                    appName: "Safari",
                    bundleID: "com.apple.Safari",
                    windowTitle: "Board",
                    url: nil,
                    text: "board",
                    source: .accessibility,
                    updatedAt: start.addingTimeInterval(9)
                )
            ]
        }
        defer { browser.remove() }
        let rules = try VisualFixture.rules()
        browser.origin.fallback.update {
            $0 = .witnessed(bundleIDs: ["com.apple.Safari"], browserWindows: 1, rules: rules)
        }
        #expect(try await browser.preview(browser.frames[1]) == .failure(.unknownAddress))
    }

    @Test(arguments: [false, true])
    func aSharedStillIsCountedByItsPictureSizeInTheActivityReceipt(delayed: Bool) async throws {
        let (fixture, held) = try await reviewFixture(delayed: delayed)
        defer { fixture.remove() }
        try fixture.approve(fixture.frames[1])
        let channel = VisualChannel(gate: fixture.gate, connection: try fixture.connect())
        let server = MCPServer(
            queries: fixture.queries(),
            activity: MCPActivity(
                dataDirectory: fixture.folder,
                now: { [time = fixture.start] in time }
            ),
            visual: channel
        )

        var pending = ToolTally()
        let reply = try await completedScreenImage(
            VisualRelay(server: server, channel: channel, release: .whole),
            ["at": fixture.at(2)],
            releasing: held
        ) { waiting in
            pending.calls += 1
            pending.bytes += waiting.text.utf8.count
            let status = try #require(try ClaudeStatusFile.read(in: fixture.folder))
            #expect(status.receipt?.tools[VisualTool.name] == pending)
        }

        let image = try #require(reply.images.first)
        let size = try #require(visualPixelSize(image))
        let status = try #require(try ClaudeStatusFile.read(in: fixture.folder))
        let tally = try #require(status.receipt?.tools[VisualTool.name])
        #expect(tally.calls == pending.calls + 1)
        let deliveredBytes = tally.bytes - pending.bytes
        #expect(deliveredBytes == reply.text.utf8.count + size.width * size.height * 4 / 750)
        #expect(deliveredBytes < reply.bytes)
    }
}

private func reviewFixture(
    delayed: Bool
) async throws -> (VisualFixture, VisualLocks<Bool>?) {
    guard delayed else { return (try await VisualFixture.make(), nil) }
    var limits = VisualFixture.limits
    limits.wait = .seconds(3)
    let fixture = try await VisualFixture.make(limits: limits)
    let held = VisualLocks(true)
    fixture.user.held.update { $0 = held }
    fixture.user.before.update { hook in
        hook = { _ in
            for _ in 0..<4_000 where held.value {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }
    return (fixture, held)
}
