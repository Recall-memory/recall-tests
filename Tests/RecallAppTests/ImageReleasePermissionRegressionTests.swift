import Foundation
import RecallKit
import Testing
import os

@testable import RecallApp
@testable import RecallServer

private func pictureReply(naming attempt: UUID) throws -> Data {
    let note = try JSONSerialization.data(
        withJSONObject: ["kind": "screen_stills", "request": attempt.uuidString]
    )
    return try JSONSerialization.data(
        withJSONObject: [
            "jsonrpc": "2.0", "id": 1,
            "result": [
                "content": [
                    ["type": "text", "text": String(decoding: note, as: UTF8.self)],
                    ["type": "image", "data": "AA==", "mimeType": "image/jpeg"],
                ]
            ],
        ] as [String: Any]
    )
}

@Test func aPictureWhosePermissionEndedBeforeItsReplyLeavesIsHeldBack() async throws {
    let attempt = UUID()
    let picture = try pictureReply(naming: attempt)
    try #require(MCPServer.releasedScreenAttempt(in: picture) == attempt)
    let text = Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
    let asked = OSAllocatedUnfairLock(initialState: [UUID]())
    let settled = OSAllocatedUnfairLock(initialState: [String]())
    let closed = OSAllocatedUnfairLock(initialState: 0)
    func session(answering reply: Data) -> VisualPeerSession {
        VisualPeerSession(
            serve: { _ in reply },
            live: { true },
            close: { closed.withLock { $0 += 1 } },
            end: {},
            releases: VisualReleases(),
            settle: { found, outcome in settled.withLock { $0.append("\(found) \(outcome)") } },
            permitsImage: { found in
                asked.withLock { $0.append(found) }
                return false
            }
        )
    }
    let fetch = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#.utf8)

    #expect(await session(answering: text).handle(fetch) == text)
    #expect(asked.withLock { $0 }.isEmpty && closed.withLock { $0 } == 0)

    let sending = session(answering: picture)
    #expect(await sending.handle(fetch) == nil)
    #expect(asked.withLock { $0 } == [attempt])
    #expect(closed.withLock { $0 } == 1)
    sending.released(fetch, .whole)
    #expect(settled.withLock { $0 } == ["\(attempt) nothing"])
}

@Test func aReplyWaitingToBeWrittenIsHeldBackOnceThePermissionEnds() async throws {
    let attempt = UUID()
    let picture = try pictureReply(naming: attempt)
    let allowed = OSAllocatedUnfairLock(initialState: true)
    let releases = VisualReleases()
    let session = VisualPeerSession(
        serve: { _ in picture },
        live: { true },
        close: {},
        end: {},
        releases: releases,
        settle: { _, _ in },
        permitsImage: { $0 == attempt && allowed.withLock { $0 } }
    )
    let fetch = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#.utf8)
    let other = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
    #expect(await session.handle(fetch) == picture)
    #expect(!releases.isEmpty && session.mayRelease(fetch))
    allowed.withLock { $0 = false }
    #expect(!session.mayRelease(fetch) && session.mayRelease(other))
    session.released(fetch, .none)
    #expect(releases.isEmpty)
}
