import Foundation
import RecallCore
import Testing

@testable import RecallServer

private func ticketLink(from test: TestServer) async throws -> URL {
    let issued = try await test.send("/v1/ui/ticket", method: "POST", token: test.token)
    let path = try #require(issued.json?["path"] as? String)
    return try #require(URL(string: path))
}

@Test func aTicketWorksOnceThenNeverAgain() throws {
    let tickets = SearchPageTickets()
    let ticket = try tickets.issue(for: "current")

    #expect(ticket.count == 64)
    #expect(tickets.redeem(ticket, for: "current"))
    #expect(!tickets.redeem(ticket, for: "current"))
    #expect(!tickets.redeem(String(repeating: "0", count: 64), for: "current"))
}

@Test func aTicketStopsWorkingAfterTwoMinutes() throws {
    let tickets = SearchPageTickets()
    let start = Date()
    let ticket = try tickets.issue(for: "current", now: start)

    #expect(!tickets.redeem(ticket, for: "current", now: start.addingTimeInterval(121)))
}

@Test func onlyTheNewestTwentyTicketsAreKept() throws {
    let tickets = SearchPageTickets()
    let start = Date()
    let first = try tickets.issue(for: "current", now: start)
    for offset in 1...SearchPageTickets.maxWaiting {
        _ = try tickets.issue(for: "current", now: start.addingTimeInterval(Double(offset)))
    }

    #expect(!tickets.redeem(first, for: "current", now: start.addingTimeInterval(30)))
}

@Test func theFullTradeGivesThePageAReadOnlyToken() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let ticket = try await test.send("/v1/ui/ticket", method: "POST", token: test.token)
    let ticketText = try #require(ticket.json?["ticket"] as? String)
    #expect(ticket.json?["path"] as? String == "/ui/#ticket=\(ticketText)")

    let body = try JSONSerialization.data(withJSONObject: ["ticket": ticketText])
    let origin = ["Origin": "http://127.0.0.1:\(test.port)", "Content-Type": "application/json"]
    let session = try await test.fetch(
        "/v1/ui/session",
        method: "POST",
        headers: origin,
        body: body
    )
    let again = try await test.fetch(
        "/v1/ui/session",
        method: "POST",
        headers: origin,
        body: body
    )

    #expect(session.status == 200)
    let json = try JSONSerialization.jsonObject(with: session.body) as? [String: Any]
    let pageToken = try #require(json?["token"] as? String)
    #expect(pageToken.count == 64)
    #expect(pageToken != test.token)
    #expect(again.status == 403)
    #expect(!String(decoding: again.body, as: UTF8.self).contains(test.token))
}

@Test func thePageTokenReadsButCannotChangeAnything() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    try test.queries.recordingControl.write(RecordingState())
    let pageToken = try await tradeTicket(test)

    let (appsStatus, _) = try await test.send("/v1/apps", token: pageToken)
    let (recordingStatus, _) = try await test.send("/v1/recording", token: pageToken)
    let (controlStatus, controlJSON) = try await test.send(
        "/v1/control",
        method: "POST",
        token: pageToken,
        body: Data(#"{"paused": true}"#.utf8)
    )
    let (ticketStatus, ticketJSON) = try await test.send(
        "/v1/ui/ticket",
        method: "POST",
        token: pageToken
    )

    #expect(appsStatus == 200)
    #expect(recordingStatus == 200)
    #expect(controlStatus == 403)
    #expect(errorCode(controlJSON) == "read_only_token")
    #expect(ticketStatus == 403)
    #expect(errorCode(ticketJSON) == "read_only_token")
    #expect(try test.queries.recordingControl.read().paused == false)
}

@Test func theServerTokenStillControlsAfterAPageOpens() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    _ = try await tradeTicket(test)

    let (status, json) = try await test.send(
        "/v1/control",
        method: "POST",
        token: test.token,
        body: Data(#"{"paused": true}"#.utf8)
    )

    #expect(status == 200)
    #expect(json?["paused"] as? Bool == true)
    #expect(try test.queries.recordingControl.read().paused)
}

@Test func rotatingTheServerTokenLocksOutAnOpenPage() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let pageToken = try await tradeTicket(test)

    try ServerToken(dataDirectory: test.folder).rotate()
    let (oldStatus, oldJSON) = try await test.send("/v1/apps", token: pageToken)
    let newPageToken = try await tradeTicket(test)
    let (newStatus, _) = try await test.send("/v1/apps", token: newPageToken)

    #expect(oldStatus == 401)
    #expect(errorCode(oldJSON) == "unauthorized")
    #expect(newPageToken != pageToken)
    #expect(newStatus == 200)
}

@Test(arguments: [false, true])
func unusedTicketsExpireOnRotationOrRestart(restart: Bool) async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let link = try await ticketLink(from: test)
    let direct = try #require(try test.server.searchPageURL())
    let current: TestServer
    if restart {
        test.server.stop()
        let port = try await test.server.start(port: 0)
        current = TestServer(
            folder: test.folder,
            database: test.database,
            queries: test.queries,
            server: test.server,
            port: port,
            token: test.token,
            mediaKey: test.mediaKey
        )
    } else {
        try ServerToken(dataDirectory: test.folder).rotate()
        current = test
    }

    for url in [link, direct] {
        let fragment = try #require(url.fragment)
        let ticket = String(fragment.dropFirst("ticket=".count))
        let body = try JSONSerialization.data(withJSONObject: ["ticket": ticket])
        let (status, json) = try await current.send("/v1/ui/session", method: "POST", body: body)
        #expect(status == 403)
        #expect(errorCode(json) == "bad_ticket")
    }
    let fresh = try await tradeTicket(current)
    let (status, _) = try await current.send("/v1/apps", token: fresh)
    #expect(status == 200)
}

@Test func aRotationBetweenAuthorizationAndIssueCannotUpgradeATicket() throws {
    let page = SearchPageRoutes(readToken: { "current" }, pageToken: { "page-" + $0 })
    let issue = HTTPRequest(method: "POST", path: "/v1/ui/ticket")
    let response = try #require(try page.respond(to: issue, authorizedToken: "previous"))
    let session = HTTPRequest(method: "POST", path: "/v1/ui/session", body: response.body)
    do {
        _ = try page.respond(to: session, authorizedToken: nil)
        Issue.record("An old authorization issued a new session")
    } catch let error as APIError {
        #expect(error.status == 403)
        #expect(error.code == "bad_ticket")
    }
}

@Test func aFailedReplacementKeepsTheActiveTicketValid() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let link = try await ticketLink(from: test)
    await #expect(throws: ServerStartError.self) {
        _ = try await test.server.start(port: test.port)
    }
    let fragment = try #require(link.fragment)
    let ticket = String(fragment.dropFirst("ticket=".count))
    let body = try JSONSerialization.data(withJSONObject: ["ticket": ticket])
    let (status, _) = try await test.send("/v1/ui/session", method: "POST", body: body)
    #expect(status == 200)
}

@Test func supersededStartsCannotPublishOrRestoreAListener() {
    let state = LockedListener()
    let page = SearchPageRoutes(readToken: { nil }, pageToken: { $0 })
    func install(_ attempt: UUID) -> Bool {
        let http = HTTPListener { _ in HTTPResponse(status: 204) }
        return state.install(http, port: 1, page: page, attempt: attempt)
    }
    let older = state.begin()
    let newer = state.begin()
    #expect(install(newer))
    #expect(!install(older))
    #expect(state.port(for: newer) == 1)
    #expect(state.port(for: older) == nil)
    let pending = state.begin()
    state.stop()
    #expect(!install(pending))
    #expect(state.port(for: newer) == nil)
    #expect(state.current == nil)
}

@Test func aWrongTokenIsUnauthorizedNotReadOnly() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    _ = try await tradeTicket(test)
    let wrong = String(repeating: "0", count: 64)

    let (getStatus, getJSON) = try await test.send("/v1/apps", token: wrong)
    let (postStatus, postJSON) = try await test.send(
        "/v1/control",
        method: "POST",
        token: wrong,
        body: Data(#"{"paused": true}"#.utf8)
    )

    #expect(getStatus == 401)
    #expect(errorCode(getJSON) == "unauthorized")
    #expect(postStatus == 401)
    #expect(errorCode(postJSON) == "unauthorized")
}

@Test func thePageTokenCannotUseMCP() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let pageToken = try await tradeTicket(test)
    let message = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#.utf8)

    let (status, json) = try await test.send(
        "/mcp",
        method: "POST",
        token: pageToken,
        body: message
    )

    #expect(status == 403)
    #expect(errorCode(json) == "read_only_token")
}

private func errorCode(_ json: [String: Any]?) -> String? {
    (json?["error"] as? [String: Any])?["code"] as? String
}

private func tradeTicket(_ test: TestServer) async throws -> String {
    let fragment = try #require(try test.server.searchPageURL()?.fragment)
    let ticket = String(fragment.dropFirst("ticket=".count))
    let body = try JSONSerialization.data(withJSONObject: ["ticket": ticket])
    let (status, json) = try await test.send("/v1/ui/session", method: "POST", body: body)
    #expect(status == 200)
    return try #require(json?["token"] as? String)
}

@Test func aTicketNeedsTheToken() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let (status, _) = try await test.send("/v1/ui/ticket", method: "POST")

    #expect(status == 401)
}

@Test(arguments: [#"{"ticket": "nope"}"#, "not json", ""])
func aBadTicketGetsNoToken(body: String) async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let (status, json) = try await test.send(
        "/v1/ui/session",
        method: "POST",
        body: Data(body.utf8)
    )

    #expect(status == 403)
    #expect((json?["error"] as? [String: Any])?["code"] as? String == "bad_ticket")
}

@Test func anotherSiteCannotTradeATicket() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let fragment = try #require(try test.server.searchPageURL()?.fragment)
    let ticket = fragment.dropFirst("ticket=".count)

    let body = #"{"ticket": "\#(ticket)"}"#
    let response = try await RawHTTP.send(
        "POST /v1/ui/session HTTP/1.1\r\nHost: 127.0.0.1:\(test.port)\r\n"
            + "Origin: https://evil.example\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)",
        port: test.port
    )

    #expect(response.hasPrefix("HTTP/1.1 403"))
    #expect(response.contains("origin_not_allowed"))
    #expect(response.contains("unless that command says it is missing"))
    #expect(!response.contains(test.token))
}

@Test func theOwnOriginMustMatchTheHostExactly() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let mismatched = try await RawHTTP.send(
        "GET /v1/apps HTTP/1.1\r\nHost: 127.0.0.1:\(test.port)\r\n"
            + "Origin: http://localhost:\(test.port)\r\nAuthorization: Bearer \(test.token)\r\n\r\n",
        port: test.port
    )
    let matched = try await RawHTTP.send(
        "GET /v1/apps HTTP/1.1\r\nHost: 127.0.0.1:\(test.port)\r\n"
            + "Origin: http://127.0.0.1:\(test.port)\r\nAuthorization: Bearer \(test.token)\r\n\r\n",
        port: test.port
    )

    #expect(mismatched.hasPrefix("HTTP/1.1 403"))
    #expect(matched.hasPrefix("HTTP/1.1 200"))
}

@Test func theServerMakesLinksOnlyWhileRunning() async throws {
    let test = try await TestServer.start()

    let link = try #require(try test.server.searchPageURL())
    #expect(link.absoluteString.hasPrefix("http://127.0.0.1:\(test.port)/ui/#ticket="))
    #expect(!link.absoluteString.contains(test.token))

    test.stop()
    #expect(try test.server.searchPageURL() == nil)
}

@Test func theCLILinkComesFromTheRunningServer() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let link = try await SearchPageLink.request(port: Int(test.port), token: test.token)

    #expect(link.absoluteString.hasPrefix("http://127.0.0.1:\(test.port)/ui/#ticket="))
    await #expect(throws: SearchPageLink.Failure.self) {
        try await SearchPageLink.request(port: Int(test.port), token: "wrong")
    }
}

@Test func theMomentGoesAfterTheTicket() throws {
    let ticket = try #require(URL(string: "http://127.0.0.1:3939/ui/#ticket=abc"))
    let link = SearchPageLink.adding(at: 1_797_240_600, to: ticket)
    #expect(link.absoluteString == "http://127.0.0.1:3939/ui/#ticket=abc&at=1797240600")
    let bare = try #require(URL(string: "http://127.0.0.1:3939/ui/"))
    #expect(SearchPageLink.adding(at: 5, to: bare).absoluteString.hasSuffix("/ui/#at=5"))
}
