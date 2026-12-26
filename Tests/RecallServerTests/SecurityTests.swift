import Foundation
import Network
import RecallCore
import Testing

@testable import RecallServer

@Test func theListenerIsPinnedToLoopback() throws {
    let parameters = HTTPListener.parameters(port: 3939)

    let endpoint = try #require(parameters.requiredLocalEndpoint)
    guard case .hostPort(let host, let port) = endpoint else {
        Issue.record("expected a host and port, got \(endpoint)")
        return
    }
    #expect("\(host)" == "127.0.0.1")
    #expect(port.rawValue == 3939)
    #expect(parameters.acceptLocalOnly)
}

@Test func theLANAddressIsRefused() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    guard let lan = RawHTTP.lanAddress() else {
        return
    }
    let request = "GET /v1/health HTTP/1.1\r\nHost: \(lan):\(test.port)\r\n\r\n"

    await #expect(throws: RawHTTP.ConnectFailed.self) {
        try await RawHTTP.send(request, to: lan, port: test.port)
    }
    let loopback = try await RawHTTP.send(
        "GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(test.port)\r\n\r\n",
        port: test.port
    )
    #expect(loopback.hasPrefix("HTTP/1.1 200"))
}

@Test(arguments: ["evil.example:PORT", "127.0.0.1:1", "192.168.1.5:PORT", ""])
func aForeignHostHeaderIsRefused(host: String) async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let hostLine =
        host.isEmpty
        ? "" : "Host: \(host.replacingOccurrences(of: "PORT", with: "\(test.port)"))\r\n"

    let response = try await RawHTTP.send(
        "GET /v1/search?q=budget HTTP/1.1\r\n\(hostLine)Authorization: Bearer \(test.token)\r\n\r\n",
        port: test.port
    )

    #expect(response.hasPrefix("HTTP/1.1 403"))
    #expect(response.contains("bad_host"))
}

@Test func localhostWorksAsAHostName() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let response = try await RawHTTP.send(
        "GET /v1/health HTTP/1.1\r\nHost: localhost:\(test.port)\r\n\r\n",
        port: test.port
    )

    #expect(response.hasPrefix("HTTP/1.1 200"))
}

@Test func aWebPageOriginIsRefusedAndGetsNoCORSHeaders() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let response = try await RawHTTP.send(
        "GET /v1/search?q=budget HTTP/1.1\r\nHost: 127.0.0.1:\(test.port)\r\n"
            + "Origin: https://evil.example\r\nAuthorization: Bearer \(test.token)\r\n\r\n",
        port: test.port
    )

    #expect(response.hasPrefix("HTTP/1.1 403"))
    #expect(response.contains("origin_not_allowed"))
    #expect(!response.contains("Access-Control-Allow-Origin"))
}

@Test func anAllowedOriginGetsCORSHeadersAndAPreflight() async throws {
    let test = try await TestServer.start(allowedOrigins: ["http://localhost:5173"])
    defer { test.stop() }
    let head = "Host: 127.0.0.1:\(test.port)\r\nOrigin: http://localhost:5173\r\n"

    let preflight = try await RawHTTP.send(
        "OPTIONS /v1/search HTTP/1.1\r\n\(head)\r\n",
        port: test.port
    )
    let search = try await RawHTTP.send(
        "GET /v1/search?q=budget HTTP/1.1\r\n\(head)Authorization: Bearer \(test.token)\r\n\r\n",
        port: test.port
    )

    #expect(preflight.hasPrefix("HTTP/1.1 204"))
    #expect(search.hasPrefix("HTTP/1.1 200"))
    #expect(search.contains("Access-Control-Allow-Origin: http://localhost:5173"))
}

@Test func aBusyPortFailsWithAClearMessage() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }
    let second = HTTPServer(
        queries: test.queries,
        dataDirectory: test.folder,
        claudeHidden: ShareFilter()
    )

    do {
        _ = try await second.start(port: test.port)
        Issue.record("expected the second server to fail")
    } catch let error as ServerStartError {
        #expect(error.description.contains("Port \(test.port) on 127.0.0.1 is already in use"))
        #expect(error.description.contains("unless that command says it is missing"))
    }
}

@Test func rotatingTheTokenLocksOutTheOldOneAtOnce() async throws {
    let test = try await TestServer.start()
    defer { test.stop() }

    let newToken = try ServerToken(dataDirectory: test.folder).rotate()
    let old = try await test.send("/v1/timeline", token: test.token)
    let new = try await test.send("/v1/timeline", token: newToken)

    #expect(old.status == 401)
    #expect(new.status == 200)
}
