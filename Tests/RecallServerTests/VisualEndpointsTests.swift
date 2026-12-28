import Foundation
import RecallStorage
import Testing

@testable import RecallServer

private struct EndsRemote: VisualEndpoint {
    let port: UInt16
    let token: String
    var session: String?

    func send(_ data: Data) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        let (bytes, response) = try await URLSession.shared.data(for: request)
        return (bytes, try #require(response as? HTTPURLResponse))
    }

    func connected() async throws -> Self {
        let body = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#
                .utf8
        )
        let (_, response) = try await send(body)
        let id = try #require(response.value(forHTTPHeaderField: "Mcp-Session-Id"))
        return Self(port: port, token: token, session: id)
    }

    func handle(_ message: Data) async -> Data? {
        guard let (data, response) = try? await send(message), response.statusCode == 200 else {
            return nil
        }
        return data
    }
}

struct VisualEndpointsTests {
    static let noteKeys: Set<String> = [
        "kind", "request", "continuous", "requested", "images", "boundaries",
    ]

    static func board(
        limits: VisualLimits = VisualFixture.limits,
        displays: [UInt32] = [1]
    ) async throws -> VisualFixture {
        let fixture = try await VisualFixture.make(
            frames: 5,
            spacing: 1,
            width: 384,
            height: 128,
            displays: displays,
            limits: limits
        )
        try #require(
            fixture.frames.count == 5 * displays.count,
            "The generated recording should hold five stored stills for each display."
        )
        return fixture
    }

    static func ids(_ fixture: VisualFixture) throws -> [Int64] {
        let ids = fixture.frames.compactMap(\.id)
        try #require(ids.count == 5, "Each of the five generated stills should have an ID.")
        return ids
    }

    func delivered(
        _ server: any VisualEndpoint,
        _ arguments: [String: Any],
        stills: Int,
        releasing held: VisualLocks<Bool>? = nil,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> VisualReply {
        let reply = try await completedScreenImage(server, arguments, releasing: held)
        try #require(
            !reply.isError,
            "The request was refused: \(reply.text)",
            sourceLocation: location
        )
        try #require(
            !reply.isUnavailable,
            "Nothing was shared where \(stills) stills were expected.",
            sourceLocation: location
        )
        try #require(
            reply.images.count == stills,
            "\(reply.images.count) images came back where \(stills) were expected.",
            sourceLocation: location
        )
        try #require(
            reply.stills.count == stills,
            "\(reply.stills.count) stills were described where \(stills) were expected.",
            sourceLocation: location
        )
        return reply
    }

    func reached(
        _ status: VisualAttemptStatus,
        _ attempt: UUID,
        in fixture: VisualFixture,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        var seen = false
        for _ in 0..<15 where !seen {
            seen = await fixture.user.eventually { $0.statuses.value[attempt] == status }
        }
        try #require(
            seen,
            "The review never reached \(status); it is \(String(describing: fixture.user.statuses.value[attempt])).",
            sourceLocation: location
        )
    }

    func notice(
        of request: String?,
        in fixture: VisualFixture,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> VisualPending {
        let attempt = try #require(
            request.flatMap(UUID.init(uuidString:)),
            "The reply named no request.",
            sourceLocation: location
        )
        var seen = false
        for _ in 0..<15 where !seen {
            seen = await fixture.user.eventually {
                $0.requests.value.contains { $0.attempt == attempt }
            }
        }
        let matching = fixture.user.requests.value.filter { $0.attempt == attempt }
        try #require(
            matching.count == 1,
            "The reviewer was asked \(matching.count) times about request \(attempt).",
            sourceLocation: location
        )
        return matching[0]
    }

    func decided(
        _ count: Int,
        by fixture: VisualFixture,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> VisualApproveOutcome {
        var seen = false
        for _ in 0..<15 where !seen {
            seen = await fixture.user.eventually { $0.outcomes.value.count >= count }
        }
        let outcomes = fixture.user.outcomes.value
        try #require(
            outcomes.count == count,
            "The reviewer recorded \(outcomes.count) decisions where \(count) were expected.",
            sourceLocation: location
        )
        return outcomes[count - 1]
    }

    func withheld(
        _ server: any VisualEndpoint,
        _ arguments: [String: Any],
        releasing held: VisualLocks<Bool>? = nil,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> VisualReply {
        let reply = try await completedScreenImage(server, arguments, releasing: held)
        #expect(reply.isUnavailable, sourceLocation: location)
        #expect(reply.images.isEmpty, sourceLocation: location)
        return reply
    }

    func allow(_ fixture: VisualFixture) throws {
        for frame in fixture.frames { try fixture.approve(frame) }
    }

    func span(_ fixture: VisualFixture, _ since: TimeInterval = 0, _ until: TimeInterval = 5)
        -> [String: Any]
    {
        ["since": fixture.at(since), "until": fixture.at(until)]
    }

    func ends(_ fixture: VisualFixture, _ since: TimeInterval = 0, _ until: TimeInterval = 5)
        -> [String: Any]
    {
        var arguments = span(fixture, since, until)
        arguments["endpoints"] = true
        return arguments
    }

    func positions(_ reply: VisualReply) throws -> [Int] {
        try reply.images.map { image in
            let pixels = try #require(RegionPixels(jpeg: image))
            let dark = (0..<5).filter { index in
                pixels.isDark(left: Double(40 + 64 * index), top: 56, side: 16)
            }
            try #require(dark.count == 1)
            return try #require(dark.first)
        }
    }

    func times(_ reply: VisualReply) -> [String] {
        reply.stills.compactMap { $0["capturedAt"] as? String }
    }

    func plain(_ value: JSONValue) throws -> NSDictionary {
        let data = try JSONEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    @Test func anImageSessionListsTheOptionAndATextSessionRefusesTheTool() async throws {
        for regions in [false, true] {
            var limits = VisualFixture.limits
            limits.regions = regions
            let fixture = try await Self.board(limits: limits)
            defer { fixture.remove() }
            let server = try fixture.server()
            let names = try await visualToolNames(server)
            #expect(names == MCPTools.names + ["get_screen_image", "check_screen_image_access"])
            let listed = try await visualRPC(server, method: "tools/list").reply["result"]
            let tools = try #require((listed as? [String: Any])?["tools"] as? [NSDictionary])
            let tool = try #require(tools.first { $0["name"] as? String == VisualTool.name })
            #expect(tool == (try plain(VisualTool.definition(regions: regions))))
            let schema = try #require(tool["inputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            #expect(schema["additionalProperties"] as? Bool == false)
            #expect(schema["required"] as? [String] == [])
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            var expected: Set<String> = ["at", "since", "until", "display", "request", "endpoints"]
            if regions { expected.insert("region") }
            #expect(Set(properties.keys) == expected)
            for name in ["at", "since", "until", "request"] {
                #expect(properties[name]?["type"] as? String == "string")
            }
            #expect(properties["display"]?["type"] as? String == "integer")
            #expect(properties["display"]?["minimum"] as? Int == 0)
            #expect(Set(properties["endpoints"]?.keys.map { $0 } ?? []) == ["type", "description"])
            #expect(properties["endpoints"]?["type"] as? String == "boolean")
            let guide = try #require(properties["endpoints"]?["description"] as? String)
            for phrase in [
                "Only with since and until", "first and the last", "false or omitted",
                "do not show what happened between", "Refused with at, region or request",
            ] {
                #expect(guide.contains(phrase), "\(phrase)")
            }
            let hints = try #require(tool["annotations"] as? [String: Bool])
            #expect(hints.values.allSatisfy { !$0 } && hints.count == 4)

            let text = MCPServer(queries: fixture.queries { fixture.opens.add() })
            #expect(try await visualToolNames(text) == MCPTools.names)
            let asked = try await visualRPC(
                text,
                method: "tools/call",
                params: ["name": VisualTool.name, "arguments": ends(fixture)]
            )
            let error = try #require(asked.reply["error"] as? [String: Any])
            #expect(error["code"] as? Int == -32_602)
            #expect(asked.reply["result"] == nil)
            #expect(fixture.opens.value == 0)
            #expect(fixture.user.requests.value.isEmpty)
        }
    }

    @Test func leftOutOrFalseKeepsTheUsualStillsAndTrueSharesOnlyTheFirstAndLast() async throws {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let ids = try Self.ids(fixture)
        let server = try fixture.server()

        try allow(fixture)
        let usual = try await delivered(server, span(fixture), stills: 3)
        #expect(fixture.user.requests.value.last?.candidates == [ids[0], ids[2], ids[4]])
        #expect(try positions(usual) == [0, 2, 4])

        try allow(fixture)
        var off = span(fixture)
        off["endpoints"] = false
        let same = try await delivered(server, off, stills: 3)
        #expect(fixture.user.requests.value.last?.candidates == [ids[0], ids[2], ids[4]])
        #expect(same.images == usual.images)
        #expect(same.stills as NSArray == usual.stills as NSArray)
        #expect(
            same.note?["requested"] as? [String: String] == usual.note?["requested"]
                as? [String: String]
        )

        try allow(fixture)
        let pair = try await delivered(server, ends(fixture), stills: 2)
        let pending = try await notice(of: pair.request, in: fixture)
        #expect(pending.candidates == [ids[0], ids[4]])
        #expect(pending.region == nil)
        #expect(fixture.gate.status(attempt: pending.attempt) == .delivered)
        #expect(try positions(pair) == [0, 4])
        #expect(pair.images == [usual.images[0], usual.images[2]])
        #expect(pair.stills as NSArray == [usual.stills[0], usual.stills[2]] as NSArray)
        #expect(times(pair) == [fixture.at(0), fixture.at(4)])
        let note = try #require(pair.note)
        #expect(Set(note.keys) == Self.noteKeys)
        #expect(note["kind"] as? String == "screen_stills")
        #expect(note["continuous"] as? Bool == false)
        #expect(note["boundaries"] as? String == VisualTool.boundaries)
        #expect(
            note["requested"] as? [String: String] == usual.note?["requested"] as? [String: String]
        )
        #expect(pair.request == pending.attempt.uuidString)
        #expect(MCPServer.releasedScreenAttempt(in: Data(pair.raw.utf8)) == pending.attempt)
        #expect(Set([usual, same, pair].compactMap(\.request)).count == 3)
        #expect(fixture.user.requests.value.count == 3)
        #expect(fixture.user.submissions.value.count == 3)

        let again = try await screenImage(server, ["request": try #require(pair.request)])
        #expect(again.isUnavailable)
        #expect(again.images.isEmpty)
        #expect(fixture.user.requests.value.count == 3)

        func shifted(_ unproven: [Int], _ expected: [Int]) async throws {
            fixture.origin.surfaces.update { surfaces in
                surfaces = [:]
                for index in unproven { surfaces[ids[index]] = .unproven }
            }
            try allow(fixture)
            let reply = try await delivered(server, ends(fixture), stills: expected.count)
            #expect(fixture.user.requests.value.last?.candidates == expected.map { ids[$0] })
            #expect(try positions(reply) == expected)
        }
        try await shifted([0], [1, 4])
        try await shifted([4], [0, 3])
        try await shifted([0, 2, 4], [1, 3])
    }

    @Test func aReviewSlowerThanTheWaitIsResumedByItsOwnRequestAndAsksForNothingNew() async throws {
        var limits = VisualFixture.limits
        limits.wait = .milliseconds(50)
        let fixture = try await Self.board(limits: limits)
        let held = VisualLocks(true)
        defer {
            held.update { $0 = false }
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        fixture.user.before.update {
            $0 = { _ in
                while held.value { try? await Task.sleep(for: .milliseconds(5)) }
            }
        }
        let ids = try Self.ids(fixture)
        let server = try fixture.server()
        let stranger = try fixture.server()

        try allow(fixture)
        let waiting = try await screenImage(server, ends(fixture))
        #expect(waiting.isAwaiting)
        #expect(waiting.images.isEmpty)
        #expect(Set(try #require(waiting.note).keys) == ["kind", "status", "note", "request"])
        #expect(waiting.note?["note"] as? String == VisualTool.awaiting)
        let request = try #require(waiting.request)
        let pending = try await notice(of: request, in: fixture)
        #expect(fixture.user.requests.value.count == 1)
        #expect(fixture.user.requests.value.last?.attempt == pending.attempt)
        #expect(pending.candidates == [ids[0], ids[4]])
        #expect(fixture.user.submissions.value.isEmpty)

        for _ in 0..<3 {
            let stuck = try await screenImage(server, ["request": request])
            #expect(stuck.isAwaiting)
            #expect(stuck.images.isEmpty)
            #expect(stuck.request == request)
        }
        let unknown = try await screenImage(server, ["request": UUID().uuidString])
        #expect(unknown.isUnavailable)
        #expect(unknown.images.isEmpty)
        let other = try await screenImage(stranger, ["request": request])
        #expect(other.isUnavailable)
        #expect(other.images.isEmpty)
        #expect(fixture.user.requests.value.count == 1)
        #expect(fixture.gate.status(attempt: pending.attempt) == .awaiting)
        #expect(fixture.opens.value == 0)

        held.update { $0 = false }
        try await reached(.approved, pending.attempt, in: fixture)
        let reply = try await screenImage(server, ["request": request])
        try #require(reply.images.count == 2, "The approved request should share its two stills.")
        #expect(try positions(reply) == [0, 4])
        #expect(times(reply) == [fixture.at(0), fixture.at(4)])
        #expect(reply.request == request)
        #expect(Set(try #require(reply.note).keys) == Self.noteKeys)
        #expect(fixture.gate.status(attempt: pending.attempt) == .delivered)
        #expect(fixture.user.requests.value.count == 1)
        #expect(fixture.user.submissions.value.count == 1)
        let spent = try await screenImage(server, ["request": request])
        #expect(spent.isUnavailable)
        #expect(spent.images.isEmpty)

        held.update { $0 = true }
        fixture.user.plans.update { $0 = [:] }
        try fixture.approve(fixture.frames[4], as: .decline)
        let refused = try await screenImage(server, ends(fixture))
        #expect(refused.isAwaiting)
        #expect(refused.images.isEmpty)
        let second = try await notice(of: refused.request, in: fixture)
        #expect(second.attempt != pending.attempt)
        #expect(second.candidates == [ids[0], ids[4]])
        #expect(fixture.user.requests.value.map(\.attempt) == [pending.attempt, second.attempt])
        held.update { $0 = false }
        try await reached(.declined, second.attempt, in: fixture)
        let ended = try await screenImage(server, ["request": try #require(refused.request)])
        #expect(ended.isUnavailable)
        #expect(ended.images.isEmpty)
        #expect(fixture.user.requests.value.count == 2)
        #expect(fixture.user.submissions.value.count == 1)
    }

    @Test func theSuiteHelperWaitsOnAPendingReviewAndThenFetchesThatSameRequest() async throws {
        let fixture = try await Self.board()
        let held = VisualLocks(true)
        defer {
            held.update { $0 = false }
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        fixture.user.held.update { $0 = held }
        fixture.user.before.update {
            $0 = { _ in
                while held.value { try? await Task.sleep(for: .milliseconds(5)) }
            }
        }
        let ids = try Self.ids(fixture)
        let server = try fixture.server()

        try allow(fixture)
        let usual = try await delivered(server, span(fixture), stills: 3, releasing: held)
        #expect(held.value == false)
        #expect(try positions(usual) == [0, 2, 4])
        #expect(fixture.user.requests.value.count == 1)
        #expect(fixture.user.submissions.value.count == 1)
        let first = try await notice(of: usual.request, in: fixture)
        #expect(first.candidates == [ids[0], ids[2], ids[4]])
        #expect(fixture.user.requests.value.last?.attempt == first.attempt)
        #expect(fixture.gate.status(attempt: first.attempt) == .delivered)

        held.update { $0 = true }
        try allow(fixture)
        let pair = try await delivered(server, ends(fixture), stills: 2, releasing: held)
        #expect(try positions(pair) == [0, 4])
        #expect(pair.images == [usual.images[0], usual.images[2]])
        #expect(fixture.user.requests.value.count == 2)
        #expect(fixture.user.requests.value.last?.candidates == [ids[0], ids[4]])
        #expect(pair.request == fixture.user.requests.value.last?.attempt.uuidString)
        #expect(pair.request != usual.request)

        held.update { $0 = true }
        fixture.user.plans.update { $0 = [:] }
        let none = try await withheld(server, ends(fixture), releasing: held)
        #expect(held.value == false)
        #expect(none.request == fixture.user.requests.value.last?.attempt.uuidString)
        #expect(none.request != pair.request)
        #expect(fixture.user.requests.value.count == 3)
        #expect(fixture.user.submissions.value.count == 2)
    }

    @Test func oneEligibleStillIsSharedOnceAndNoStillIsUnavailable() async throws {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let ids = try Self.ids(fixture)
        let server = try fixture.server()

        try allow(fixture)
        let one = try await delivered(server, ends(fixture, 2, 3), stills: 1)
        #expect(fixture.user.requests.value.last?.candidates == [ids[2]])
        #expect(try positions(one) == [2])
        #expect(one.stills.count == 1)
        #expect(Set(try #require(one.note).keys) == Self.noteKeys)

        try allow(fixture)
        let two = try await delivered(server, ends(fixture, 1, 3), stills: 2)
        #expect(fixture.user.requests.value.last?.candidates == [ids[1], ids[2]])
        #expect(try positions(two) == [1, 2])

        fixture.origin.surfaces.update { surfaces in
            for index in [0, 1, 3, 4] { surfaces[ids[index]] = .unproven }
        }
        try allow(fixture)
        let lone = try await delivered(server, ends(fixture), stills: 1)
        #expect(fixture.user.requests.value.last?.candidates == [ids[2]])
        #expect(try positions(lone) == [2])
        fixture.origin.surfaces.update { $0 = [:] }

        let asked = fixture.user.requests.value.count
        try allow(fixture)
        let none = try await withheld(server, ends(fixture, 2.2, 2.8))
        #expect(none.isUnavailable)
        #expect(none.images.isEmpty)
        #expect(Set(try #require(none.note).keys) == ["kind", "status", "note", "reason"])
        #expect(fixture.user.requests.value.count == asked)

        var other = ends(fixture)
        other["display"] = 2
        let elsewhere = try await withheld(server, other)
        #expect(elsewhere.isUnavailable)
        #expect(fixture.user.requests.value.count == asked)

        #expect(VisualTool.endpoints(of: []) == [])
        #expect(VisualTool.endpoints(of: [4]) == [4])
        #expect(VisualTool.endpoints(of: [4, 9]) == [4, 9])
        #expect(VisualTool.endpoints(of: [4, 9, 11]) == [4, 11])
    }

    @Test func aWrongShapeIsRefusedBeforeAnythingIsLookedUpAndTheCallLimitStillHolds() async throws
    {
        var limits = VisualFixture.limits
        limits.regions = true
        limits.requests = 2
        let fixture = try await Self.board(limits: limits)
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let server = try fixture.server()
        let since = fixture.at(0)
        let until = fixture.at(5)
        let part = "300,300,300,200"
        let bounds = "Pass at, or both since and until."
        let refused: [(arguments: [String: Any], message: String)] = [
            (["at": fixture.at(2), "endpoints": true], VisualTool.endpointsRules),
            (["at": fixture.at(2), "endpoints": false], VisualTool.endpointsRules),
            (
                ["at": fixture.at(2), "display": 1, "region": part, "endpoints": true],
                VisualTool.endpointsRules
            ),
            (["request": UUID().uuidString, "endpoints": true], VisualTool.endpointsRules),
            (["since": since, "until": until, "endpoints": "true"], VisualTool.endpointsRules),
            (["since": since, "until": until, "endpoints": "false"], VisualTool.endpointsRules),
            (["since": since, "until": until, "endpoints": 1], VisualTool.endpointsRules),
            (["since": since, "until": until, "endpoints": NSNull()], VisualTool.endpointsRules),
            (["since": since, "until": until, "endpoints": [true]], VisualTool.endpointsRules),
            (
                ["since": since, "until": until, "region": part, "endpoints": true],
                VisualTool.regionNeeds
            ),
            (["since": since, "endpoints": true], bounds),
            (["until": until, "endpoints": true], bounds),
            (["endpoints": true], bounds),
            (["since": since, "until": until, "at": fixture.at(2), "endpoints": true], bounds),
        ]
        try allow(fixture)
        for (arguments, message) in refused {
            let reply = try await screenImage(server, arguments)
            #expect(reply.isError, "\(arguments)")
            #expect(reply.text == message, "\(arguments)")
            #expect(reply.images.isEmpty)
            var plain = arguments
            plain["endpoints"] = nil
            if message != VisualTool.endpointsRules, !plain.isEmpty {
                #expect(try await screenImage(server, plain).text == message, "\(arguments)")
            }
        }
        let typo = try await screenImage(server, ["since": since, "until": until, "ends": true])
        #expect(typo.isError)
        #expect(typo.text == "Unknown parameter ends. Allowed: at, since, until, display, request.")
        let backwards = try await screenImage(
            server,
            ["since": until, "until": since, "endpoints": true]
        )
        #expect(backwards.isError)
        #expect(backwards.text.hasPrefix("since must be before until"))
        #expect(fixture.user.requests.value.isEmpty)
        #expect(fixture.opens.value == 0)

        for _ in 0..<2 {
            try allow(fixture)
            let reply = try await delivered(server, ends(fixture), stills: 2)
            #expect(try positions(reply) == [0, 4])
        }
        try allow(fixture)
        let third = try await withheld(server, ends(fixture))
        #expect(third.isUnavailable)
        #expect(third.images.isEmpty)
        let usual = try await withheld(server, span(fixture))
        #expect(usual.isUnavailable)
        #expect(fixture.user.requests.value.count == 2)
    }

    @Test func theParserNeverDropsTheFieldAndARegionThatIsNotOfferedKeepsItsOwnError() async throws
    {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let since = JSONValue.string(fixture.at(0))
        let until = JSONValue.string(fixture.at(5))
        let kept: [String: JSONValue] = ["since": since, "until": until]
        var wanted = kept
        wanted["endpoints"] = .bool(true)
        var unwanted = kept
        unwanted["endpoints"] = .bool(false)
        for regions in [false, true] {
            let usual = try VisualTool.asked(kept, regions: regions)
            let on = try VisualTool.asked(wanted, regions: regions)
            let off = try VisualTool.asked(unwanted, regions: regions)
            #expect(usual.endpoints == false && off.endpoints == false && on.endpoints)
            #expect(on.call == usual.call && off.call == usual.call)
            #expect(on.region == nil && off.region == nil && usual.region == nil)
            #expect(usual.call == (try VisualTool.request(kept)))
            let direct = "Unknown parameter endpoints. Allowed: at, since, until, display, request."
            for arguments in [wanted, unwanted] {
                #expect(throws: APIError.badRequest(direct)) {
                    try VisualTool.request(arguments)
                }
                #expect(throws: APIError.badRequest(direct)) {
                    try VisualTool.request(arguments, regions: regions)
                }
            }
        }
        let exact: [String: JSONValue] = ["at": .string(fixture.at(2)), "display": .integer(1)]
        #expect(try VisualTool.asked(exact, regions: true).call == (try VisualTool.request(exact)))
        var part = exact
        part["region"] = .string("300,300,300,200")
        #expect(try VisualTool.asked(part, regions: true).region != nil)

        let server = try fixture.server()
        let unknown = "Unknown parameter region. Allowed: at, since, until, display, request."
        for arguments in [
            ["at": fixture.at(2), "display": 1, "region": "300,300,300,200", "endpoints": true],
            [
                "since": fixture.at(0), "until": fixture.at(5), "region": "300,300,300,200",
                "endpoints": true,
            ],
            ["at": fixture.at(2), "display": 1, "region": "300,300,300,200"],
        ] as [[String: Any]] {
            let reply = try await screenImage(server, arguments)
            #expect(reply.isError)
            #expect(reply.text == unknown, "\(arguments)")
        }
        #expect(fixture.user.requests.value.isEmpty)
        #expect(fixture.opens.value == 0)
    }

    @Test func aDeclineALockARevokedGrantAndADeletionShareNothing() async throws {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let ids = try Self.ids(fixture)
        let server = try fixture.server()

        try fixture.approve(fixture.frames[0])
        try fixture.approve(fixture.frames[4], as: .decline)
        let declined = try await withheld(server, ends(fixture))
        #expect(declined.isUnavailable)
        #expect(declined.images.isEmpty)
        let pending = try await notice(of: declined.request, in: fixture)
        #expect(pending.candidates == [ids[0], ids[4]])
        #expect(fixture.gate.status(attempt: pending.attempt) == .declined)
        #expect(fixture.user.submissions.value.isEmpty)
        let late = try await screenImage(server, ["request": pending.attempt.uuidString])
        #expect(late.isUnavailable)
        #expect(late.images.isEmpty)

        let unanswered = try await withheld(server, ends(fixture))
        #expect(unanswered.isUnavailable)
        #expect(unanswered.images.isEmpty)
        #expect(fixture.user.submissions.value.isEmpty)

        let asked = fixture.user.requests.value.count
        fixture.locked.update { $0 = true }
        try allow(fixture)
        let locked = try await withheld(server, ends(fixture))
        #expect(locked.isUnavailable)
        #expect(locked.images.isEmpty)
        fixture.locked.update { $0 = false }

        fixture.trust.access.update { $0 = nil }
        let revoked = try await withheld(server, ends(fixture))
        #expect(revoked.isUnavailable)
        #expect(revoked.images.isEmpty)
        #expect(fixture.user.requests.value.count == asked)
        fixture.trust.access.update { $0 = .review }

        try allow(fixture)
        let shared = try await delivered(server, ends(fixture), stills: 2)
        #expect(try positions(shared) == [0, 4])

        _ = try fixture.database.deleteRecords(
            from: fixture.start.addingTimeInterval(-5),
            to: fixture.start.addingTimeInterval(60)
        )
        try allow(fixture)
        let gone = try await withheld(server, ends(fixture))
        #expect(gone.isUnavailable)
        #expect(gone.images.isEmpty)
    }

    @Test func aTestReviewerApprovingOneOfTheTwoPreviewedStillsSharesThatOneOnly() async throws {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let ids = try Self.ids(fixture)
        let server = try fixture.server()
        try fixture.approve(fixture.frames[0])
        try fixture.approve(fixture.frames[2])
        let partial = try await delivered(server, ends(fixture), stills: 1)
        let pending = try await notice(of: partial.request, in: fixture)
        #expect(pending.candidates == [ids[0], ids[4]])
        #expect(fixture.user.submissions.value.count == 1)
        #expect(recorded(try await decided(1, by: fixture)))
        #expect(fixture.gate.status(attempt: pending.attempt) == .delivered)
        #expect(partial.images.count == 1)
        #expect(partial.stills.count == 1)
        #expect(try positions(partial) == [0])
        #expect(times(partial) == [fixture.at(0)])
        #expect(partial.images == [try await fixture.preview(fixture.frames[0]).get().image])
        #expect(fixture.user.plans.value.keys.sorted() == [ids[2]])
        let again = try await screenImage(server, ["request": pending.attempt.uuidString])
        #expect(again.isUnavailable)
        #expect(again.images.isEmpty)
    }

    @Test func aRevocationALockOrADeletionAfterThePreviewWithholdsBothStills() async throws {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let ids = try Self.ids(fixture)
        let gate = fixture.gate
        let locked = fixture.locked
        let trust = fixture.trust
        let database = fixture.database
        let start = fixture.start

        func afterApproval(
            _ work: @escaping @Sendable () -> Void
        ) async throws -> (reply: VisualReply, attempt: UUID) {
            try allow(fixture)
            let connection = try fixture.connect()
            let opened = fixture.opens.value
            let submitted = fixture.user.submissions.value.count
            let reply = try await completedScreenImage(
                try fixture.server(on: connection, whileDecoding: work),
                ends(fixture)
            )
            let pending = try await notice(of: reply.request, in: fixture)
            #expect(pending.candidates == [ids[0], ids[4]])
            #expect(fixture.user.submissions.value.count == submitted + 1)
            #expect(recorded(try await decided(submitted + 1, by: fixture)))
            #expect(fixture.opens.value == opened + 1)
            fixture.user.plans.update { $0 = [:] }
            return (reply, pending.attempt)
        }

        let control = try await afterApproval {}
        try #require(
            control.reply.images.count == 2,
            "The undisturbed request should share its two stills: \(control.reply.text)"
        )
        #expect(try positions(control.reply) == [0, 4])
        #expect(gate.status(attempt: control.attempt) == .delivered)

        let revoked = try await afterApproval { gate.revokeAll() }
        #expect(revoked.reply.isUnavailable)
        #expect(revoked.reply.images.isEmpty)
        #expect(gate.status(attempt: revoked.attempt) == .revoked)

        let shut = try await afterApproval { locked.update { $0 = true } }
        #expect(shut.reply.isUnavailable)
        #expect(shut.reply.images.isEmpty)
        locked.update { $0 = false }

        let denied = try await afterApproval { trust.access.update { $0 = nil } }
        #expect(denied.reply.isUnavailable)
        #expect(denied.reply.images.isEmpty)
        trust.access.update { $0 = .review }

        let deleted = try await afterApproval {
            _ = try? database.deleteRecords(
                from: start.addingTimeInterval(3.5),
                to: start.addingTimeInterval(60)
            )
        }
        #expect(deleted.reply.isUnavailable)
        #expect(deleted.reply.images.isEmpty)
        #expect(gate.status(attempt: deleted.attempt) != .delivered)
        let late = try await screenImage(
            try fixture.server(),
            ["request": deleted.attempt.uuidString]
        )
        #expect(late.isUnavailable)
    }

    @Test func oneDisplayIsSharedAndASecondRecordedDisplayWithholdsEveryRequest() async throws {
        let fixture = try await Self.board()
        defer {
            fixture.user.gate.update { $0 = nil }
            fixture.remove()
        }
        let server = try fixture.server()
        try allow(fixture)
        let implicit = try await delivered(server, ends(fixture), stills: 2)
        #expect(try positions(implicit) == [0, 4])
        #expect(implicit.stills.compactMap { $0["display"] as? Int } == [1, 1])
        try allow(fixture)
        var first = ends(fixture)
        first["display"] = 1
        let named = try await delivered(server, first, stills: 2)
        #expect(named.images == implicit.images)
        #expect(named.stills as NSArray == implicit.stills as NSArray)
        let asked = fixture.user.requests.value.count
        try allow(fixture)
        var second = ends(fixture)
        second["display"] = 2
        let absent = try await withheld(server, second)
        #expect(absent.isUnavailable)
        #expect(absent.images.isEmpty)
        #expect(fixture.user.requests.value.count == asked)

        let two = try await Self.board(displays: [1, 2])
        defer {
            two.user.gate.update { $0 = nil }
            two.remove()
        }
        #expect(Set(two.frames.map(\.displayID)) == [1, 2])
        #expect(two.frames.count == 10)
        let both = try two.server()
        for flag in [true, false, nil] as [Bool?] {
            var arguments = span(two)
            arguments["endpoints"] = flag
            let reply = try await screenImage(both, arguments)
            #expect(reply.status == "choose_display", "\(arguments)")
            #expect(reply.note?["displays"] as? [Int] == [1, 2], "\(arguments)")
            #expect(reply.images.isEmpty && reply.request == nil, "\(arguments)")
        }
        #expect(two.user.requests.value.isEmpty)
        #expect(two.opens.value == 0)
        for display in [1, 2] {
            for (flag, count) in [(true, 2), (false, 3)] {
                for frame in two.frames where frame.displayID == UInt32(display) {
                    try two.approve(frame)
                }
                var arguments = span(two)
                arguments["display"] = display
                arguments["endpoints"] = flag
                let reply = try await delivered(both, arguments, stills: count)
                #expect(reply.stills.allSatisfy { $0["display"] as? Int == display })
            }
        }
    }

    @Test func fullAccessAndARemoteSessionShareTheSameTwoStills() async throws {
        var limits = VisualFixture.limits
        limits.regions = true
        let fixture = try await Self.board(limits: limits)
        defer { fixture.remove() }
        let first = try await fixture.preview(fixture.frames[0]).get()
        let last = try await fixture.preview(fixture.frames[4]).get()

        fixture.trust.access.update { $0 = .full(UUID()) }
        let local = try fixture.server()
        let direct = try await delivered(local, ends(fixture), stills: 2)
        #expect(direct.images == [first.image, last.image])
        #expect(try positions(direct) == [0, 4])
        #expect(fixture.user.requests.value.isEmpty)
        let request = try #require(direct.request.flatMap(UUID.init(uuidString:)))
        #expect(fixture.gate.status(attempt: request) == .delivered)
        let wide = try await delivered(local, span(fixture), stills: 3)
        #expect(try positions(wide) == [0, 2, 4])

        let (grant, token) = RemotePairing.create(fullImages: true)
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: grant,
            available: { true },
            origin: fixture.origin,
            imagesAllowed: { true }
        )
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let session = try await EndsRemote(port: port, token: token).connected()
        let decoder = JSONDecoder()
        let here = try decoder.decode(
            JSONValue.self,
            from: try await visualRPC(local, method: "tools/list").raw
        )
        let there = try decoder.decode(
            JSONValue.self,
            from: try await visualRPC(session, method: "tools/list").raw
        )
        #expect(here == there)
        let away = try await delivered(session, ends(fixture), stills: 2)
        #expect(away.images == direct.images)
        #expect(away.stills as NSArray == direct.stills as NSArray)
        #expect(Set(try #require(away.note).keys) == Self.noteKeys)
        #expect(
            away.note?["requested"] as? [String: String] == direct.note?["requested"]
                as? [String: String]
        )
        let usual = try await delivered(session, span(fixture), stills: 3)
        #expect(usual.images == wide.images)
        let refused = try await screenImage(session, ["at": fixture.at(2), "endpoints": true])
        #expect(refused.isError)
        #expect(refused.text == VisualTool.endpointsRules)
        let once = try await screenImage(session, ["request": try #require(away.request)])
        #expect(once.isUnavailable)
    }
}
