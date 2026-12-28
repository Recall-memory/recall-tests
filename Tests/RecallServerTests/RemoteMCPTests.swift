import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallServer

struct RemoteClient: VisualEndpoint {
    var port: UInt16
    let token: String
    var session: String?

    func send(_ data: Data, method: String = "POST") async throws -> (Data, HTTPURLResponse) {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = data
        request.timeoutInterval = 300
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

    func connectedForText() async throws -> Self {
        let body = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#
                .utf8
        )
        let (_, response) = try await send(body)
        #expect(response.statusCode == 200)
        #expect(response.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        return self
    }

    func handle(_ message: Data) async -> Data? {
        guard let (data, response) = try? await send(message), response.statusCode == 200 else {
            return nil
        }
        return data
    }
}

extension VisualUser {
    fileprivate func remotePause(
        approvalWait: Duration = .seconds(20)
    ) -> @Sendable (Duration) async throws -> Void {
        var limits = VisualLimits()
        limits.wait = approvalWait
        return { [limits] in try await self.pause($0, limits: limits) }
    }
}

struct RemoteMCPTests {
    @Test func wireParityAndRevocation() async throws {
        var limits = VisualFixture.limits
        limits.regions = true
        let fixture = try await VisualFixture.make(limits: limits)
        defer { fixture.remove() }
        let (grant, token) = RemotePairing.create(fullImages: false)
        let enabled = VisualLocks(true)
        let handshakes = VisualLocks(0)
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: grant,
            available: { enabled.value },
            origin: fixture.origin,
            initialized: { handshakes.update { $0 += 1 } },
            onEvent: fixture.user.handle,
            clock: { fixture.user.now.value },
            pause: fixture.user.remotePause()
        )
        fixture.user.gate.update { $0 = remote.gate }
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let client = RemoteClient(port: port, token: token)
        let wrong = RemoteClient(port: port, token: RemotePairing.create(fullImages: true).1)
        let body = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        let unauthorized = try await wrong.send(body)
        #expect(unauthorized.1.statusCode == 401)
        #expect(try await visualToolNames(client) == MCPTools.names)
        let session = try await client.connected()
        let notify = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        #expect(handshakes.value == 0)
        #expect(try await session.send(notify).1.statusCode == 202)
        #expect(handshakes.value == 1)
        let local = try fixture.server()
        for method in ["tools/list", "resources/list", "resources/templates/list", "prompts/list"] {
            let expected = try await visualRPC(local, method: method).raw
            let actual = try await visualRPC(session, method: method).raw
            let decoder = JSONDecoder()
            let response = try decoder.decode(JSONValue.self, from: actual)
            #expect(try decoder.decode(JSONValue.self, from: expected) == response)
            #expect(response.objectValue?["error"] == nil)
            let result = try #require(response.objectValue?["result"])
            if method == "resources/templates/list" {
                #expect(result == .object(["resourceTemplates": .array([])]))
            }
        }
        let declined = try await screenImage(session, ["at": fixture.at(2)])
        #expect(declined.images.isEmpty)
        try fixture.approve(fixture.frames[1])
        let approved = try await screenImage(session, ["at": fixture.at(2)])
        let preview = try await fixture.preview(fixture.frames[1]).get()
        #expect(approved.images == [preview.image])
        #expect(fixture.user.requests.value.last?.recipient.registration == grant.id)
        enabled.update { $0 = false }
        remote.invalidateSessions()
        #expect(try await session.send(body).1.statusCode == 503)
        enabled.update { $0 = true }
        #expect(try await session.send(body).1.statusCode == 404)
        let previous = try await client.connected()
        let control = RecordingControl(dataDirectory: fixture.folder)
        try control.update { $0.paused = true }
        try control.update { $0.paused = false }
        #expect(try await previous.send(body).1.statusCode == 404)
        let next = try await client.connected()
        #expect(next.session != session.session)
        #expect(try await next.send(Data(), method: "DELETE").1.statusCode == 204)
        #expect(try await next.send(body).1.statusCode == 404)
        remote.revoke()
        #expect(try await client.send(body).1.statusCode == 401)
    }

    @Test func restartAndFullAccess() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let (grant, token) = RemotePairing.create(fullImages: true)
        let saved = try JSONEncoder().encode(grant)
        #expect(!String(decoding: saved, as: UTF8.self).contains(token))
        let restored = try JSONDecoder().decode(RemotePairing.self, from: saved)
        let images = VisualLocks(true)
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: restored,
            available: { true },
            origin: fixture.origin,
            imagesAllowed: { images.value },
            clock: { fixture.user.now.value },
            pause: fixture.user.remotePause()
        )
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let client = RemoteClient(port: port, token: token)
        let session = try await client.connected()
        let result = try await screenImage(session, ["at": fixture.at(2)])
        let preview = try await fixture.preview(fixture.frames[1]).get()
        #expect(result.images == [preview.image])
        images.update { $0 = false }
        remote.invalidateSessions()
        let text = try await client.connected()
        #expect(try await visualToolNames(text) == MCPTools.names)
    }
}

extension RemoteMCPTests {
    @Test func recordedSpeechPaginatesAndSearchesWithLocalMasking() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<128 {
            let when = start.addingTimeInterval(Double(i))
            try fixture.database.transcripts.insert(
                TranscriptRecord(
                    stream: i.isMultiple(of: 2) ? .mic : .system,
                    startedAt: when,
                    endedAt: when.addingTimeInterval(0.5),
                    speaker: "Jamie",
                    text: "Orchard delivery number \(i) test card 4111 1111 1111 1111"
                )
            )
        }
        let (grant, token) = RemotePairing.create(fullImages: false)
        let remote = RemoteMCP(queries: fixture.queries(), pairing: grant, available: { true })
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let client = RemoteClient(port: port, token: token)
        let local = MCPServer(queries: fixture.queries())
        let until = start.addingTimeInterval(129).ISO8601Format()
        func call(_ name: String, _ arguments: [String: Any]) async throws -> String {
            let params: [String: Any] = ["name": name, "arguments": arguments]
            let expected = try await visualRPC(local, method: "tools/call", params: params)
            let actual = try await visualRPC(client, method: "tools/call", params: params)
            let result = try #require(actual.reply["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            let value = try #require(content.first?["text"] as? String)
            #expect(!value.contains("4111 1111"))
            let original = try #require(expected.reply["result"] as? [String: Any])
            let blocks = try #require(original["content"] as? [[String: Any]])
            let text = try #require(blocks.first?["text"] as? String)
            let decoder = JSONDecoder()
            #expect(
                try decoder.decode(JSONValue.self, from: Data(value.utf8))
                    == decoder.decode(JSONValue.self, from: Data(text.utf8))
            )
            return value
        }
        var since = start.ISO8601Format()
        var received: [String] = []
        for _ in 0..<12 {
            let value = try await call(
                "get_transcript",
                ["since": since, "until": until, "limit": 13, "speaker": "Jamie"]
            )
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let page = try decoder.decode(RecordPage.self, from: Data(value.utf8))
            received += page.entries.map(\.text)
            if !page.hasMore { break }
            since = try #require(page.nextSince).ISO8601Format()
        }
        #expect(Set(received).count == 128)
        #expect(received.count == 128)
        #expect(received.allSatisfy { $0.contains("[REDACTED:card]") })
        let search = try await call(
            "search",
            [
                "q": "Orchard", "mode": "keyword", "since": start.ISO8601Format(), "until": until,
                "limit": 80,
            ]
        )
        #expect(search.components(separatedBy: "delivery number").count > 6)
    }

    @Test func ownerHostAndInFlightRevocation() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let (grant, token) = RemotePairing.create(fullImages: false)
        let host = VisualLocks<String?>(nil)
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: grant,
            available: { true },
            publicHost: { host.value }
        )
        defer { remote.stop() }
        var request = HTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: [
                "host": "example.invalid:8443", "content-type": "application/json",
                "authorization": "Bearer " + token,
            ],
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        )
        #expect(await remote.respond(request).status == 403)
        host.update { $0 = "example.invalid" }
        request.headers["origin"] = "https://example.invalid"
        #expect(await remote.respond(request).status == 403)
        request.headers["origin"] = nil
        let response = await remote.respond(request)
        #expect(response.status == 200)
        let delivery = try #require(response.delivery)
        #expect(delivery.allowed())
        remote.invalidateSessions()
        #expect(!delivery.allowed())
        request.path = "/v1/control"
        #expect(await remote.respond(request).status == 404)
    }
}

extension RemoteMCPTests {
    @Test func approvalBelongsToOneNegotiatedSessionAndCanOnlyBeUsedOnce() async throws {
        let fixture = try await VisualFixture.make()
        defer { fixture.remove() }
        let (grant, token) = RemotePairing.create(fullImages: false)
        let held = VisualLocks(true)
        defer { held.update { $0 = false } }
        fixture.user.before.update {
            $0 = { _ in
                while held.value { try? await Task.sleep(for: .milliseconds(5)) }
            }
        }
        try fixture.approve(fixture.frames[1])
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: grant,
            available: { true },
            origin: fixture.origin,
            approvalWait: .milliseconds(50),
            onEvent: fixture.user.handle,
            clock: { [user = fixture.user] in user.now.value },
            pause: fixture.user.remotePause(approvalWait: .milliseconds(50))
        )
        fixture.user.gate.update { $0 = remote.gate }
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let client = RemoteClient(port: port, token: token)
        let asking = try await client.connected()
        let other = try await client.connected()
        let waiting = try await screenImage(asking, ["at": fixture.at(2)])
        #expect(waiting.isAwaiting)
        let request = try #require(waiting.request)
        #expect(try await screenImage(other, ["request": request]).isUnavailable)
        held.update { $0 = false }
        #expect(await fixture.user.eventually { $0.statuses.value.values.contains(.approved) })
        #expect(try await screenImage(other, ["request": request]).isUnavailable)
        #expect(try await screenImage(asking, ["request": request]).images.count == 1)
        #expect(try await screenImage(asking, ["request": request]).isUnavailable)
    }
}

extension RemoteMCPTests {
    @Test func aRemotePairingGetsTheSameTestCardCheckOnlyWithFullImages() async throws {
        let fixture = try await VisualFixture.make(frames: 1)
        defer { fixture.remove() }
        for full in [true, false] {
            let (grant, token) = RemotePairing.create(fullImages: full)
            let images = VisualLocks(true)
            let remote = RemoteMCP(
                queries: fixture.queries(),
                pairing: grant,
                available: { true },
                origin: fixture.origin,
                imagesAllowed: { images.value },
                clock: { fixture.user.now.value },
                pause: fixture.user.remotePause()
            )
            let port = try await remote.start(port: 0)
            defer { remote.stop() }
            let session = try await RemoteClient(port: port, token: token).connected()
            #expect(try await visualToolNames(session).contains(VisualCheckTool.name))
            let (reply, _) = try await visualRPC(
                session,
                method: "tools/call",
                params: ["name": VisualCheckTool.name, "arguments": [:]]
            )
            let result = try #require(reply["result"] as? [String: Any])
            let blocks = try #require(result["content"] as? [[String: Any]])
            #expect(blocks.count == (full ? 2 : 1))
            #expect(blocks.last?["type"] as? String == (full ? "image" : "text"))
            images.update { $0 = false }
            remote.invalidateSessions()
            let text = try await RemoteClient(port: port, token: token).connected()
            #expect(try await visualToolNames(text) == MCPTools.names)
        }
    }
}

private struct TextRestart {
    let fixture: VisualFixture
    let token: String
    let saved: Data
    let open = VisualLocks(true)
    let handshakes = VisualLocks(0)
    static let list = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
    static let notify = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)

    init(fullImages: Bool = false) async throws {
        fixture = try await VisualFixture.make()
        let (pairing, token) = RemotePairing.create(fullImages: fullImages)
        self.token = token
        saved = try JSONEncoder().encode(pairing)
    }

    func launch(
        images: Bool = false,
        host: (@Sendable () -> String?)? = nil
    ) throws -> RemoteMCP {
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: try JSONDecoder().decode(RemotePairing.self, from: saved),
            available: { [open] in open.value },
            origin: images ? fixture.origin : nil,
            publicHost: host,
            initialized: { [handshakes] in handshakes.update { $0 += 1 } },
            approvalWait: .milliseconds(50),
            onEvent: fixture.user.handle
        )
        if images { fixture.user.gate.update { $0 = remote.gate } }
        return remote
    }
}

extension RemoteMCPTests {
    @Test func aTextPairingKeepsWorkingAfterARestartWithoutANewHandshake() async throws {
        let trial = try await TextRestart()
        defer { trial.fixture.remove() }
        let old = try trial.launch()
        let port = try await old.start(port: 0)
        let client = RemoteClient(port: port, token: trial.token)
        var app = try await client.connectedForText()
        #expect(try await app.send(TextRestart.notify).1.statusCode == 202)
        #expect(trial.handshakes.value == 1)
        let before = try await app.send(TextRestart.list)
        #expect(before.1.statusCode == 200)
        old.stop()

        let new = try trial.launch()
        defer { new.stop() }
        app.port = try await new.start(port: 0)
        let after = try await app.send(TextRestart.list)
        #expect(after.1.statusCode == 200)
        let decoder = JSONDecoder()
        #expect(
            try decoder.decode(JSONValue.self, from: after.0)
                == decoder.decode(JSONValue.self, from: before.0)
        )
        #expect(try await visualToolNames(app) == MCPTools.names)

        let stale = RemoteClient(port: app.port, token: trial.token, session: UUID().uuidString)
        #expect(try await stale.send(TextRestart.list).1.statusCode == 404)
        #expect(try await stale.send(Data(), method: "DELETE").1.statusCode == 404)
        let again = try await app.connectedForText()
        #expect(try await again.send(TextRestart.list).1.statusCode == 200)
    }

    @Test func aTextPairingStillRefusesTheWrongKeyAndARevokedOneAfterARestart() async throws {
        let trial = try await TextRestart()
        defer { trial.fixture.remove() }
        let old = try trial.launch()
        let port = try await old.start(port: 0)
        var app = try await RemoteClient(port: port, token: trial.token).connectedForText()
        old.stop()

        let new = try trial.launch()
        defer { new.stop() }
        app.port = try await new.start(port: 0)
        let other = RemoteClient(port: app.port, token: RemotePairing.create(fullImages: true).1)
        let initialize = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8
        )
        for body in [TextRestart.list, TextRestart.notify, initialize] {
            #expect(try await other.send(body).1.statusCode == 401)
        }
        #expect(trial.handshakes.value == 0)
        #expect(try await app.send(TextRestart.list).1.statusCode == 200)
        new.revoke()
        for body in [TextRestart.list, TextRestart.notify, initialize] {
            #expect(try await app.send(body).1.statusCode == 401)
        }
        #expect(trial.handshakes.value == 0)
    }

    @Test func aPausedTextPairingAnswersNothingUntilItResumes() async throws {
        let trial = try await TextRestart()
        defer { trial.fixture.remove() }
        let remote = try trial.launch()
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let app = try await RemoteClient(port: port, token: trial.token).connectedForText()
        let ready = await remote.respond(
            HTTPRequest(
                method: "POST",
                path: "/mcp",
                headers: [
                    "host": "127.0.0.1:\(port)", "content-type": "application/json",
                    "authorization": "Bearer " + trial.token,
                ],
                body: TextRestart.list
            )
        )
        let held = try #require(ready.delivery)
        #expect(held.allowed())
        trial.open.update { $0 = false }
        remote.invalidateSessions()
        #expect(!held.allowed())
        #expect(try await app.send(TextRestart.list).1.statusCode == 503)
        #expect(try await app.send(TextRestart.notify).1.statusCode == 503)
        #expect(trial.handshakes.value == 0)
        trial.open.update { $0 = true }
        #expect(!held.allowed())
        #expect(try await app.send(TextRestart.list).1.statusCode == 200)
        let control = RecordingControl(dataDirectory: trial.fixture.folder)
        try control.update { $0.paused = true }
        try control.update { $0.paused = false }
        #expect(try await app.send(TextRestart.list).1.statusCode == 200)
    }

    @Test func aTextPairingStillAnswersOnlyAtItsOwnHost() async throws {
        let trial = try await TextRestart()
        defer { trial.fixture.remove() }
        let host = VisualLocks<String?>("desk.example")
        let remote = try trial.launch(host: { host.value })
        defer { remote.stop() }
        var request = HTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: [
                "host": "desk.example:8443", "content-type": "application/json",
                "authorization": "Bearer " + trial.token,
            ],
            body: TextRestart.list
        )
        let reply = await remote.respond(request)
        #expect(reply.status == 200)
        let held = try #require(reply.delivery)
        host.update { $0 = "other.example" }
        #expect(!held.allowed())
        #expect(await remote.respond(request).status == 403)
        host.update { $0 = nil }
        #expect(await remote.respond(request).status == 403)
        host.update { $0 = "desk.example" }
        request.headers["origin"] = "https://desk.example"
        #expect(await remote.respond(request).status == 403)
    }

    @Test(arguments: [false, true])
    func anImagePairingStillNeedsANewSessionAfterARestart(_ full: Bool) async throws {
        let trial = try await TextRestart(fullImages: full)
        defer { trial.fixture.remove() }
        let old = try trial.launch(images: true)
        let port = try await old.start(port: 0)
        var client = RemoteClient(port: port, token: trial.token)
        #expect(try await client.send(TextRestart.notify).1.statusCode == 202)
        #expect(trial.handshakes.value == 0)
        var app = try await client.connected()
        let held = VisualLocks(true)
        defer { held.update { $0 = false } }
        if !full {
            trial.fixture.user.before.update {
                $0 = { _ in
                    while held.value { try? await Task.sleep(for: .milliseconds(5)) }
                }
            }
        }
        let first = try await screenImage(app, ["at": trial.fixture.at(2)])
        #expect(full ? first.images.count == 1 : first.isAwaiting)
        old.stop()

        let new = try trial.launch(images: true)
        defer { new.stop() }
        client.port = try await new.start(port: 0)
        app.port = client.port
        #expect(try await app.send(TextRestart.list).1.statusCode == 404)
        #expect(try await visualToolNames(client) == MCPTools.names)
        let next = try await client.connected()
        #expect(next.session != app.session)
        if let request = first.request {
            #expect(try await screenImage(next, ["request": request]).isUnavailable)
        }
    }

    @Test func aTextClientGetsNoImagesWhenItsPairingLaterAllowsThem() async throws {
        let trial = try await TextRestart(fullImages: true)
        defer { trial.fixture.remove() }
        let old = try trial.launch()
        let port = try await old.start(port: 0)
        var app = try await RemoteClient(port: port, token: trial.token).connectedForText()
        old.stop()

        let new = try trial.launch(images: true)
        defer { new.stop() }
        app.port = try await new.start(port: 0)
        #expect(try await visualToolNames(app) == MCPTools.names)
        let refused = try await visualRPC(
            app,
            method: "tools/call",
            params: ["name": VisualTool.name, "arguments": ["at": trial.fixture.at(2)]]
        ).reply
        #expect(refused["result"] == nil)
        let problem = try #require(refused["error"] as? [String: Any])
        #expect(problem["code"] as? Int == -32_602)
        let session = try await app.connected()
        #expect(try await screenImage(session, ["at": trial.fixture.at(2)]).images.count == 1)
    }
}
