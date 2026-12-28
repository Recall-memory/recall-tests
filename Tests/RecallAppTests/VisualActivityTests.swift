import Foundation
import RecallKit
import Testing
import os

@testable import RecallApp
@testable import RecallServer

private final class Held: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?

    var hasEntered: Bool { lock.withLock { entered } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                entered = true
                if opened { return true }
                waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            opened = true
            let current = waiter
            waiter = nil
            return current
        }
        waiting?.resume()
    }
}

private final class BusyListener: VisualListening, @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    var hasActiveRequests: Bool {
        get { lock.withLock { busy } }
        set { lock.withLock { busy = newValue } }
    }

    func close(session: UUID) {}
    func closeAll() {}
    func stop() {}
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private let fetch = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#.utf8)

private func imageReply(_ attempt: UUID) throws -> Data {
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

private func session(
    activity: RequestActivity,
    live: @escaping @Sendable () -> Bool = { true },
    serve: @escaping @Sendable (Data) async -> Data?
) -> VisualPeerSession {
    VisualPeerSession(
        serve: serve,
        live: live,
        close: {},
        end: {},
        releases: VisualReleases(activity: activity),
        settle: { _, _ in },
        activity: activity,
        permitsImage: { _ in true }
    )
}

@Test func aRelayRequestIsBusyWhileItWaitsAndUntilItsReleaseSettles() async throws {
    let activity = RequestActivity()
    let held = Held()
    let reply = try imageReply(UUID())
    let peer = session(activity: activity) { _ in
        await held.wait()
        return reply
    }
    #expect(!activity.isBusy)

    let answer = Task { await peer.handle(fetch) }
    #expect(await eventually { held.hasEntered })
    #expect(activity.isBusy)

    held.open()
    #expect(await answer.value == reply)
    #expect(activity.isBusy)

    peer.released(fetch, .whole)
    #expect(!activity.isBusy)
}

@Test func aTextReplyStopsCountingOnceItIsReturned() async {
    let activity = RequestActivity()
    let text = Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
    let peer = session(activity: activity) { _ in text }

    #expect(await peer.handle(fetch) == text)
    #expect(!activity.isBusy)
}

@Test func aReplyForAGoneSessionIsNotLeftWaiting() async throws {
    let activity = RequestActivity()
    let reply = try imageReply(UUID())
    let live = Flag()
    let peer = session(activity: activity, live: { live.value }) { _ in
        live.value = false
        return reply
    }

    #expect(await peer.handle(fetch) == nil)
    #expect(!activity.isBusy)
}

@Test func anEndedSessionDropsReleasesItStillAwaited() async throws {
    let activity = RequestActivity()
    let reply = try imageReply(UUID())
    let peer = session(activity: activity) { _ in reply }

    _ = await peer.handle(fetch)
    _ = await peer.handle(fetch)
    #expect(activity.count == 2)

    peer.ended()
    #expect(!activity.isBusy)
    peer.released(fetch, .whole)
    #expect(!activity.isBusy)
}

@Test func aReplyThatNeverLeftAnEndedSessionIsStillReported() async throws {
    let attempt = UUID()
    let reply = try imageReply(attempt)
    let settled = OSAllocatedUnfairLock(initialState: [String]())
    let peer = VisualPeerSession(
        serve: { _ in reply },
        live: { true },
        close: {},
        end: {},
        releases: VisualReleases(),
        settle: { found, outcome in settled.withLock { $0.append("\(found) \(outcome)") } },
        permitsImage: { _ in true }
    )
    _ = await peer.handle(fetch)
    peer.ended()
    peer.released(fetch, .none)
    peer.released(fetch, .none)
    #expect(settled.withLock { $0 } == ["\(attempt) nothing"])
}

@Test func aCancelledRelayRequestStopsCounting() async {
    let activity = RequestActivity()
    let peer = session(activity: activity) { _ in
        try? await Task.sleep(for: .seconds(30))
        return nil
    }

    let answer = Task { await peer.handle(fetch) }
    #expect(await eventually { activity.isBusy })
    answer.cancel()

    #expect(await answer.value == nil)
    #expect(!activity.isBusy)
}

@MainActor
@Test func theServiceIsBusyWhileItsListenerIsAndWhileAStoppedOneDrains() throws {
    let listener = BusyListener()
    let service = VisualSharingService(
        make: { _, _ in
            VisualSharingParts(
                gate: VisualTestGate(),
                preview: { _, _ in .failure(.deleted) },
                listener: listener
            )
        },
        present: { _ in },
        dismiss: {}
    )
    #expect(!service.hasActiveRequests)

    service.apply(enabled: true)
    #expect(!service.hasActiveRequests)
    listener.hasActiveRequests = true
    #expect(service.hasActiveRequests)

    service.quit()
    #expect(service.state == .off)
    #expect(service.hasActiveRequests)

    listener.hasActiveRequests = false
    #expect(!service.hasActiveRequests)
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true

    var value: Bool {
        get { lock.withLock { live } }
        set { lock.withLock { live = newValue } }
    }
}
