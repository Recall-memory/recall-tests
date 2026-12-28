import Darwin
import Foundation
import RecallTestFolders
import Security
import Testing
import os

@testable import RecallKit

private final class EchoSession: PeerSession {
    let id: UUID
    let listed: @Sendable (UUID) -> Bool
    let ends = OSAllocatedUnfairLock(initialState: [Bool]())
    let cancelled = OSAllocatedUnfairLock(initialState: [Int]())
    let releases = OSAllocatedUnfairLock(initialState: [Int: [PeerRelease]]())
    let releasedAt = OSAllocatedUnfairLock(initialState: [Int: ContinuousClock.Instant]())

    init(id: UUID, listed: @escaping @Sendable (UUID) -> Bool) {
        self.id = id
        self.listed = listed
    }

    var endCount: Int { ends.withLock { $0.count } }

    func handle(_ message: Data) async -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
            let id = object["id"] as? Int
        else { return nil }
        let method = object["method"] as? String ?? ""
        if method == "wait" || method == "quiet" {
            try? await Task.sleep(for: .seconds(30))
            if Task.isCancelled {
                cancelled.withLock { $0.append(id) }
                if method == "quiet" { return nil }
                return try? JSONSerialization.data(
                    withJSONObject: ["id": id, "result": "cancelled"],
                    options: .sortedKeys
                )
            }
        }
        let result = method == "big" ? String(repeating: "x", count: 4 << 20) : method
        return try? JSONSerialization.data(
            withJSONObject: ["id": id, "result": result],
            options: .sortedKeys
        )
    }

    func mayRelease(_ request: Data) -> Bool {
        !String(decoding: request, as: UTF8.self).contains("withheld")
    }

    func released(_ request: Data, _ release: PeerRelease) {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
            let id = object["id"] as? Int
        else { return }
        releasedAt.withLock { $0[id] = $0[id] ?? .now }
        releases.withLock { $0[id, default: []].append(release) }
    }

    func ended() {
        let stillListed = listed(id)
        ends.withLock { $0.append(stillListed) }
    }
}

private let answerSeconds = 120.0
private let beforeRelayGivesUp = Duration.seconds(8)

private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

private func readable(_ fd: Int32, within milliseconds: Int32) -> Int32 {
    var watched = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    while true {
        let ready = poll(&watched, 1, milliseconds)
        if ready < 0 && errno == EINTR { continue }
        return ready
    }
}

private func rest(_ duration: Duration) async {
    try? await Task.sleep(for: duration)
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(answerSeconds)
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if condition() { return true }
        await rest(.milliseconds(10))
    }
    return condition()
}

private final class LineReader: @unchecked Sendable {
    private enum Read {
        case line(Data)
        case end
        case timeout
    }

    private let fd: Int32
    private let owned: Bool
    private let lock = NSLock()
    private var buffer = Data()

    init(fd: Int32, owned: Bool = false) {
        self.fd = fd
        self.owned = owned
    }

    deinit {
        if owned { Darwin.close(fd) }
    }

    func next(within limit: Duration = .seconds(answerSeconds)) async -> Data? {
        guard case .line(let line) = await read(within: limit) else { return nil }
        return line
    }

    func closes(within limit: Duration = .seconds(answerSeconds)) async -> Bool {
        guard case .end = await read(within: limit) else { return false }
        return true
    }

    private func read(within limit: Duration) async -> Read {
        await offPool { self.read(until: ContinuousClock.now + limit) }
    }

    private func read(until deadline: ContinuousClock.Instant) -> Read {
        lock.lock()
        defer { lock.unlock() }
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[(end + 1)...])
                return .line(line)
            }
            let left = deadline - ContinuousClock.now
            guard left > .zero else { return .timeout }
            let wait = Int32(min(10_000, (left / .milliseconds(1)).rounded(.up)))
            let ready = readable(fd, within: wait)
            guard ready >= 0 else { return .timeout }
            guard ready > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return .end }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}

private struct Reply: Sendable, Equatable {
    let id: Int?
    let result: String?

    init?(_ line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return nil
        }
        id = object["id"] as? Int
        result = object["result"] as? String
    }
}

private final class App: Sendable {
    let data: URL
    let listener: PeerListener
    let admissions = OSAllocatedUnfairLock(initialState: [PeerAdmission]())
    let sessions = OSAllocatedUnfairLock(initialState: [UUID: EchoSession]())
    let arrived = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    init(data: URL, policy: PeerPolicy, hold: Bool = false) throws {
        self.data = data
        let admissions = admissions
        let sessions = sessions
        let arrived = arrived
        let release = release
        let current = OSAllocatedUnfairLock<PeerListener?>(initialState: nil)
        listener = try PeerListener(dataDirectory: data, policy: policy) { admission in
            let session = EchoSession(id: admission.session) { id in
                current.withLock { $0?.sessions.contains(id) ?? false }
            }
            admissions.withLock { $0.append(admission) }
            sessions.withLock { $0[admission.session] = session }
            if hold {
                arrived.signal()
                _ = release.wait(timeout: .now() + answerSeconds)
            }
            return session
        }
        let listener = listener
        current.withLock { $0 = listener }
    }

    deinit {
        release.signal()
        listener.stop()
    }

    var first: PeerAdmission? {
        admissions.withLock { $0.first }
    }

    func session(_ admission: PeerAdmission) -> EchoSession? {
        sessions.withLock { $0[admission.session] }
    }

    func held() async -> Bool {
        await offPool { [arrived] in arrived.wait(timeout: .now() + answerSeconds) == .success }
    }

    func waitForEnd(_ admission: PeerAdmission) async -> Int {
        _ = await eventually { (session(admission)?.endCount ?? 0) > 0 }
        return session(admission)?.endCount ?? 0
    }

    func waitForRelease(_ admission: PeerAdmission, id: Int) async -> [PeerRelease] {
        let found = await eventually {
            session(admission)?.releases.withLock({ $0[id]?.isEmpty == false }) == true
        }
        if found { await rest(.milliseconds(100)) }
        return session(admission)?.releases.withLock { $0[id] } ?? []
    }

    func released(_ admission: PeerAdmission, id: Int, soonAfter start: ContinuousClock.Instant)
        -> Bool
    {
        guard let at = session(admission)?.releasedAt.withLock({ $0[id] }) else { return false }
        return at - start < beforeRelayGivesUp
    }

    func waitForSessions(_ expected: Set<UUID>) async -> Bool {
        await eventually { listener.sessions == expected }
    }
}

private final class Relay: Sendable {
    let input: Int32
    private let lines: LineReader
    private let result = OSAllocatedUnfairLock<PeerRelayEnd?>(initialState: nil)
    private let finished = DispatchSemaphore(value: 0)
    private let open = OSAllocatedUnfairLock(initialState: true)
    private let took = OSAllocatedUnfairLock(initialState: Duration.zero)

    init(
        data: URL,
        registration: UUID? = nil,
        policy: PeerPolicy,
        cancel: PeerRelayCancel? = nil
    ) {
        var toRelay: [Int32] = [-1, -1]
        var fromRelay: [Int32] = [-1, -1]
        _ = pipe(&toRelay)
        _ = pipe(&fromRelay)
        _ = fcntl(toRelay[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(fromRelay[1], F_SETNOSIGPIPE, 1)
        input = toRelay[1]
        lines = LineReader(fd: fromRelay[0], owned: true)
        let (relayInput, relayOutput) = (toRelay[0], fromRelay[1])
        let result = result
        let finished = finished
        let took = took
        Thread.detachNewThread {
            let started = ContinuousClock.now
            let end = PeerRelay.run(
                dataDirectory: data,
                registration: registration,
                policy: policy,
                input: relayInput,
                output: relayOutput,
                cancel: cancel
            )
            took.withLock { $0 = ContinuousClock.now - started }
            Darwin.close(relayOutput)
            if case .refused = end { Darwin.close(relayInput) }
            result.withLock { $0 = end }
            finished.signal()
        }
    }

    deinit {
        closeInput()
    }

    func send(_ text: String) {
        _ = PeerSocket.send(input, Data((text + "\n").utf8))
    }

    func reply() async -> Reply? {
        await lines.next().flatMap(Reply.init)
    }

    func closesWithoutAnotherReply() async -> Bool {
        await lines.closes()
    }

    func end() async -> PeerRelayEnd? {
        await offPool { [finished, result] in
            finished.wait(timeout: .now() + answerSeconds) == .success
                ? result.withLock { $0 } : nil
        }
    }

    func isRefusedAtOnce() async -> Bool {
        let end = await end()
        return end == .refused(.refused) && took.withLock { $0 } < beforeRelayGivesUp
    }

    func closeInput() {
        let wasOpen = open.withLock { open in
            defer { open = false }
            return open
        }
        if wasOpen { Darwin.close(input) }
    }
}

private func helloSocket(_ data: URL, hello: String) throws -> Int32 {
    let fd = try PeerSocket.stream()
    guard PeerSocket.connect(fd, to: PeerSocket.path(in: data).path) else {
        Darwin.close(fd)
        throw PeerFailure.unavailable
    }
    _ = PeerSocket.send(fd, Data((hello + "\n").utf8))
    return fd
}

private func folder() throws -> URL {
    let url = TestRunFolder.short.resolvingSymlinksInPath()
        .appendingPathComponent("peer-" + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

private func own() throws -> PeerPolicy {
    PeerPolicy(requirement: try PeerPolicy.ownRequirement(), hardened: false, identity: nil)
}

private let stranger = PeerPolicy(
    requirement: "identifier \"invalid.recall.peer\"",
    hardened: false,
    identity: nil
)

private func token(pid: Int32, version: Int32) -> audit_token_t {
    var token = audit_token_t()
    token.val.5 = UInt32(bitPattern: pid)
    token.val.7 = UInt32(bitPattern: version)
    return token
}

private func fakeSignature(
    team: String? = "TEAM123456",
    runtime: Bool = true,
    entitlements: [String: Bool] = [:]
) -> PeerSignature? {
    var fields: [String: Any] = [
        kSecCodeInfoIdentifier as String: "com.example.agent",
        kSecCodeInfoFlags as String: NSNumber(
            value: runtime ? SecCodeSignatureFlags.runtime.rawValue : 0
        ),
        kSecCodeInfoEntitlementsDict as String: entitlements,
    ]
    if let team { fields[kSecCodeInfoTeamIdentifier as String] = team }
    return PeerSignature(fields: fields)
}

enum LineageFault: String, CaseIterable, Sendable {
    case teamless, noRuntime, debuggable, dyldEnvironment, libraryValidation, unsigned
    case launchd, startedLater, restarted, reparented, otherToken
}

private struct Lineage {
    static let relay = PeerProcess(token(pid: 42, version: 3))

    var child = PeerStart(parent: 500, started: 2_000)
    var parent = PeerStart(parent: 1, started: 1_000)
    var parentLater: PeerStart?
    var childLater: PeerStart?
    var tokenPid: Int32 = 500
    var signature = fakeSignature()

    init(_ fault: LineageFault? = nil) {
        switch fault {
        case .teamless: signature = fakeSignature(team: nil)
        case .noRuntime: signature = fakeSignature(runtime: false)
        case .debuggable:
            signature = fakeSignature(entitlements: [
                "com.apple.security.get-task-allow": true
            ])
        case .dyldEnvironment:
            signature = fakeSignature(entitlements: [
                "com.apple.security.cs.allow-dyld-environment-variables": true
            ])
        case .libraryValidation:
            signature = fakeSignature(entitlements: [
                "com.apple.security.cs.disable-library-validation": true
            ])
        case .unsigned: signature = nil
        case .launchd: child = PeerStart(parent: 1, started: 2_000)
        case .startedLater: parent = PeerStart(parent: 1, started: 3_000)
        case .restarted: parentLater = PeerStart(parent: 1, started: 1_500)
        case .reparented: childLater = PeerStart(parent: 1, started: 2_000)
        case .otherToken: tokenPid = 501
        case nil: break
        }
    }

    func reading() -> PeerLineage {
        let calls = OSAllocatedUnfairLock(initialState: [Int32: Int]())
        let (child, parent, tokenPid, signature) = (child, parent, tokenPid, signature)
        let (parentLater, childLater) = (parentLater ?? parent, childLater ?? child)
        return PeerLineage(
            start: { pid in
                let first = calls.withLock { calls -> Bool in
                    calls[pid, default: 0] += 1
                    return calls[pid] == 1
                }
                if pid == Self.relay.pid { return first ? child : childLater }
                if pid == child.parent { return first ? parent : parentLater }
                return nil
            },
            token: { pid in pid == child.parent ? token(pid: tokenPid, version: 7) : nil },
            signature: { _ in signature }
        )
    }
}

@Suite(.timeLimit(.minutes(5)))
struct PeerTransportTests {
    @Test func aRelayReachesTheAppAndCarriesRequestsBothWays() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let registration = UUID()
        let relay = Relay(data: app.data, registration: registration, policy: try own())
        relay.send(#"{"id":1,"jsonrpc":"2.0","method":"initialize"}"#)
        #expect(await relay.reply()?.result == "initialize")
        let admission = try #require(app.first)
        #expect(admission.userID == geteuid())
        #expect(admission.relayProcess.pid == getpid())
        #expect(admission.registration == registration)
        #expect(admission.nonce.count == 32)
        #expect(app.listener.recheck(session: admission.session))
        relay.closeInput()
        #expect(await relay.end() == .clientClosed)
        #expect(await app.waitForEnd(admission) == 1)
        #expect(await app.waitForSessions([]))
        #expect(!app.listener.recheck(session: admission.session))
    }

    @Test func aCancelledRelayClosesItsConnectionAndTheAppEndsTheSession() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let cancel = PeerRelayCancel()
        let relay = Relay(data: app.data, policy: try own(), cancel: cancel)
        relay.send(#"{"id":1,"method":"ping"}"#)
        #expect(await relay.reply()?.result == "ping")
        let admission = try #require(app.first)

        cancel.cancel()

        #expect(await relay.end() == .recallClosed)
        #expect(cancel.isCancelled)
        #expect(await app.waitForEnd(admission) == 1)
        #expect(await app.waitForSessions([]))
    }

    @Test func aRelayCancelledBeforeItIsReadyEndsWithoutCarryingAnything() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let cancel = PeerRelayCancel()
        cancel.cancel()

        let relay = Relay(data: app.data, policy: try own(), cancel: cancel)

        #expect(await relay.end() == .recallClosed)
        #expect(await app.waitForSessions([]))
    }

    @Test func eachConnectionGetsItsOwnSessionAndNonce() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let first = Relay(data: app.data, policy: try own())
        let second = Relay(data: app.data, policy: try own())
        first.send(#"{"id":1,"method":"ping"}"#)
        second.send(#"{"id":1,"method":"ping"}"#)
        #expect(await first.reply() != nil)
        #expect(await second.reply() != nil)
        let admissions = app.admissions.withLock { $0 }
        #expect(admissions.count == 2)
        #expect(Set(admissions.map(\.session)).count == 2)
        #expect(Set(admissions.map(\.nonce)).count == 2)
        #expect(admissions.allSatisfy { $0.registration == nil })
        first.closeInput()
        second.closeInput()
        #expect(await first.end() == .clientClosed)
        #expect(await second.end() == .clientClosed)
    }

    @Test func aRelayThatFailsTheAppsRequirementIsNeverAdmitted() async throws {
        let app = try App(data: try folder(), policy: stranger)
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        #expect(await relay.isRefusedAtOnce())
        #expect(app.admissions.withLock { $0.isEmpty })
    }

    @Test(.enabled(if: PeerSignature.own()?.signature.hardened == false))
    func theProductionPolicyRefusesAPeerWithoutTeamAndHardenedRuntime() async throws {
        #expect(throws: PeerFailure.unsigned) { _ = try PeerPolicy.recall() }
        let hardened = PeerPolicy(
            requirement: try PeerPolicy.ownRequirement(),
            hardened: true,
            identity: nil
        )
        let app = try App(data: try folder(), policy: hardened)
        defer { app.listener.stop() }
        #expect(await Relay(data: app.data, policy: try own()).isRefusedAtOnce())
        #expect(app.admissions.withLock { $0.isEmpty })
        let reverse = try App(data: try folder(), policy: try own())
        defer { reverse.listener.stop() }
        #expect(await Relay(data: reverse.data, policy: hardened).isRefusedAtOnce())
        #expect(reverse.admissions.withLock { $0.isEmpty })
    }

    @Test func aRelayRefusesAnAppThatFailsItsRequirementBeforeSendingAnything() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, registration: UUID(), policy: stranger)
        #expect(await relay.isRefusedAtOnce())
        #expect(app.admissions.withLock { $0.isEmpty })
    }

    @Test(arguments: [
        #"{"recall-relay":1,"registration":"not-a-uuid"}"#,
        #"{"client":"t3","recall-relay":1,"registration":""}"#,
        #"{"recall-relay":2,"registration":""}"#,
        #"{"id":1,"method":"initialize"}"#,
    ])
    func aForgedOrMissingHelloGetsNoAdmission(hello: String) async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let fd = try helloSocket(app.data, hello: hello)
        defer { Darwin.close(fd) }
        #expect(await LineReader(fd: fd).closes())
        #expect(app.admissions.withLock { $0.isEmpty })
    }

    @Test func closingOneSessionEndsOnlyThatRelay() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let first = Relay(data: app.data, policy: try own())
        first.send(#"{"id":1,"method":"ping"}"#)
        #expect(await first.reply() != nil)
        let second = Relay(data: app.data, policy: try own())
        second.send(#"{"id":1,"method":"ping"}"#)
        #expect(await second.reply() != nil)
        let admissions = app.admissions.withLock { $0 }
        #expect(admissions.count == 2)
        let closed = try #require(admissions.first)
        let kept = try #require(admissions.last)
        #expect(app.listener.recheck(session: closed.session))
        app.listener.close(session: closed.session)
        #expect(app.session(closed)?.ends.withLock { $0 } == [false])
        #expect(!app.listener.recheck(session: closed.session))
        #expect(app.listener.recheck(session: kept.session))
        #expect(!app.listener.recheck(session: UUID()))
        #expect(await first.end() == .recallClosed)
        second.send(#"{"id":2,"method":"ping"}"#)
        #expect(await second.reply()?.id == 2)
        #expect(await app.waitForSessions([kept.session]))
        #expect(app.session(kept)?.endCount == 0)
        first.closeInput()
        second.closeInput()
        #expect(await second.end() == .clientClosed)
    }

    @Test func endedRunsOnceAfterTheSessionLeavesTheList() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":1,"method":"ping"}"#)
        #expect(await relay.reply() != nil)
        let admission = try #require(app.first)
        relay.closeInput()
        #expect(await relay.end() == .clientClosed)
        #expect(await app.waitForEnd(admission) == 1)
        await rest(.milliseconds(100))
        #expect(app.session(admission)?.ends.withLock { $0 } == [false])
    }

    @Test(arguments: [false, true])
    func aSessionRevokedWhileItIsAdmittedNeverOpens(all: Bool) async throws {
        let app = try App(data: try folder(), policy: try own(), hold: true)
        defer { app.listener.stop() }
        defer { app.release.signal() }
        let relay = Relay(data: app.data, policy: try own())
        #expect(await app.held())
        let admission = try #require(app.first)
        if all {
            app.listener.closeAll()
        } else {
            app.listener.close(session: admission.session)
        }
        app.release.signal()
        #expect(await relay.end() == .refused(.refused))
        #expect(await app.waitForEnd(admission) == 1)
        #expect(app.listener.sessions.isEmpty)
        #expect(!app.listener.recheck(session: admission.session))
    }

    @Test func aCancelledRequestCancelsItsTaskAndTheSessionDecidesTheReply() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":6,"method":"quiet"}"#)
        relay.send(#"{"id":7,"method":"wait"}"#)
        relay.send(#"{"method":"notifications/cancelled","params":{"requestId":6}}"#)
        relay.send(#"{"method":"notifications/cancelled","params":{"requestId":7}}"#)
        relay.send(#"{"id":8,"method":"ping"}"#)
        var results: [Int: String] = [:]
        for _ in 0..<2 {
            guard let reply = await relay.reply(), let id = reply.id else { continue }
            results[id] = results[id] ?? reply.result ?? ""
        }
        #expect(results == [7: "cancelled", 8: "ping"])
        let admission = try #require(app.first)
        let session = try #require(app.session(admission))
        _ = await eventually { session.cancelled.withLock { $0.count >= 2 } }
        #expect(Set(session.cancelled.withLock { $0 }) == [6, 7])
        await rest(.milliseconds(100))
        relay.send(#"{"id":9,"method":"ping"}"#)
        #expect(await relay.reply()?.id == 9)
        relay.closeInput()
        #expect(await relay.end() == .clientClosed)
    }

    @Test func everyWrittenReplyIsReleasedWholeOnce() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":1,"method":"ping"}"#)
        relay.send(#"{"id":2,"method":"ping"}"#)
        #expect(await relay.reply() != nil)
        #expect(await relay.reply() != nil)
        let admission = try #require(app.first)
        #expect(await app.waitForRelease(admission, id: 1) == [.whole])
        #expect(await app.waitForRelease(admission, id: 2) == [.whole])
        relay.closeInput()
        #expect(await relay.end() == .clientClosed)
        #expect(app.session(admission)?.releases.withLock { $0 } == [1: [.whole], 2: [.whole]])
    }

    @Test func aReplyAfterTheConnectionEndsReachesNobodyAndIsReportedNone() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":1,"method":"ping"}"#)
        #expect(await relay.reply() != nil)
        relay.send(#"{"id":5,"method":"wait"}"#)
        await rest(.milliseconds(100))
        relay.closeInput()
        #expect(await relay.end() == .clientClosed)
        #expect(await relay.closesWithoutAnotherReply())
        let admission = try #require(app.first)
        #expect(await app.waitForRelease(admission, id: 5) == [.none])
        #expect(app.session(admission)?.cancelled.withLock { $0 } == [5])
    }

    @Test func anInterruptedWriteIsReportedPartialAndEndsTheConnection() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let fd = try helloSocket(app.data, hello: #"{"recall-relay":1,"registration":""}"#)
        var connected = true
        defer { if connected { Darwin.close(fd) } }
        let lines = LineReader(fd: fd)
        #expect(await lines.next().map { PeerSocket.isWelcome($0) } == true)
        let admission = try #require(app.first)
        _ = PeerSocket.send(fd, Data(#"{"id":3,"method":"big"}"#.utf8 + [0x0A]))
        #expect(await offPool { readable(fd, within: Int32(answerSeconds * 1_000)) } == 1)
        await rest(.milliseconds(50))
        connected = false
        let closed = ContinuousClock.now
        Darwin.close(fd)
        #expect(await app.waitForRelease(admission, id: 3) == [.partial])
        #expect(app.released(admission, id: 3, soonAfter: closed))
        #expect(await app.waitForEnd(admission) == 1)
    }

    @Test func aReleaseThatMissesItsDeadlineStopsThereWithAPartialCount() async {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { pair.forEach { Darwin.close($0) } }
        let sender = pair[0]
        let reply = Data(repeating: 0x78, count: 4 << 20)
        let timed = OSAllocatedUnfairLock(initialState: Duration.zero)
        let release = await offPool {
            let started = ContinuousClock.now
            defer { timed.withLock { $0 = ContinuousClock.now - started } }
            return PeerSocket.release(sender, reply, within: .milliseconds(200))
        }
        let elapsed = timed.withLock { $0 }
        #expect(release == .partial)
        #expect(elapsed >= .milliseconds(200))
        #expect(elapsed < .seconds(2))
    }

    @Test func aSendThatFailsWithoutProofOfNothingCountsAsPossiblyReleased() async {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]) }
        var on: Int32 = 1
        _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Darwin.close(pair[1])
        let sender = pair[0]
        #expect(
            await offPool { PeerSocket.release(sender, Data(repeating: 0x78, count: 16)) }
                == .partial
        )
    }

    @Test func aReleaseWithNoTimeLeftSendsNothingAndSaysSo() async {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { pair.forEach { Darwin.close($0) } }
        let (sender, receiver) = (pair[0], pair[1])
        #expect(
            PeerSocket.release(sender, Data(repeating: 0x78, count: 16), within: .zero) == .none
        )
        #expect(await offPool { readable(receiver, within: 100) } == 0)
    }

    @Test func revokingAStalledWriteReportsPartialOnce() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let fd = try helloSocket(app.data, hello: #"{"recall-relay":1,"registration":""}"#)
        defer { Darwin.close(fd) }
        let lines = LineReader(fd: fd)
        #expect(await lines.next().map { PeerSocket.isWelcome($0) } == true)
        let admission = try #require(app.first)
        _ = PeerSocket.send(fd, Data(#"{"id":4,"method":"big"}"#.utf8 + [0x0A]))
        #expect(await offPool { readable(fd, within: Int32(answerSeconds * 1_000)) } == 1)
        await rest(.milliseconds(50))
        let revoked = ContinuousClock.now
        app.listener.close(session: admission.session)
        #expect(await app.waitForRelease(admission, id: 4) == [.partial])
        #expect(app.released(admission, id: 4, soonAfter: revoked))
        #expect(app.session(admission)?.endCount == 1)
    }

    @Test func tooManyRequestsInFlightCloseTheConnection() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        for id in 1...PeerConnection.flightLimit + 1 {
            relay.send(#"{"id":\#(id),"method":"wait"}"#)
        }
        #expect(await relay.end() == .recallClosed)
        let admission = try #require(app.first)
        #expect(await app.waitForEnd(admission) == 1)
        relay.closeInput()
    }

    @Test func aReplyThatMayNoLongerLeaveIsNotWrittenAndEndsTheConnection() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":6,"method":"withheld"}"#)
        #expect(await relay.end() == .recallClosed)
        let admission = try #require(app.first)
        #expect(await app.waitForRelease(admission, id: 6) == [.none])
        #expect(await app.waitForEnd(admission) == 1)
        relay.closeInput()
    }

    @Test func aDuplicateRequestIdInFlightClosesTheConnection() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":1,"method":"wait"}"#)
        relay.send(#"{"id":1,"method":"wait"}"#)
        #expect(await relay.end() == .recallClosed)
        relay.closeInput()
    }

    @Test func aFifthSessionIsRefused() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let policy = try own()
        let open = (0..<PeerListener.sessionLimit).map { _ in
            Relay(data: app.data, policy: policy)
        }
        for relay in open {
            relay.send(#"{"id":1,"method":"ping"}"#)
            #expect(await relay.reply() != nil)
        }
        #expect(await Relay(data: app.data, policy: try own()).isRefusedAtOnce())
        #expect(app.admissions.withLock { $0.count } == PeerListener.sessionLimit)
        open.forEach { $0.closeInput() }
        for relay in open {
            #expect(await relay.end() == .clientClosed)
        }
    }

    @Test func anOversizeLineClosesTheConnection() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let fd = try helloSocket(app.data, hello: #"{"recall-relay":1,"registration":""}"#)
        defer { Darwin.close(fd) }
        let lines = LineReader(fd: fd)
        #expect(await lines.next().map { PeerSocket.isWelcome($0) } == true)
        let admission = try #require(app.first)
        _ = await offPool {
            PeerSocket.send(fd, Data(repeating: 0x20, count: PeerSocket.lineLimit + 2))
        }
        #expect(await app.waitForEnd(admission) == 1)
        #expect(await lines.closes())
    }

    @Test func stopEndsLiveSessionsAndRemovesTheSocket() async throws {
        let app = try App(data: try folder(), policy: try own())
        defer { app.listener.stop() }
        let relay = Relay(data: app.data, policy: try own())
        relay.send(#"{"id":1,"method":"ping"}"#)
        #expect(await relay.reply() != nil)
        let admission = try #require(app.first)
        app.listener.stop()
        #expect(app.session(admission)?.endCount == 1)
        #expect(await relay.end() == .recallClosed)
        #expect(PeerSocket.entry(at: PeerSocket.path(in: app.data).path) == nil)
        #expect(await Relay(data: app.data, policy: try own()).end() == .refused(.unavailable))
        relay.closeInput()
    }

    @Test func aSecondListenerIsBusyAndAStaleSocketIsReplaced() async throws {
        let data = try folder()
        let first = try App(data: data, policy: try own())
        defer { first.listener.stop() }
        #expect(throws: PeerFailure.busy) { _ = try App(data: data, policy: try own()) }
        first.listener.stop()
        let path = PeerSocket.path(in: data).path
        #expect(PeerSocket.entry(at: path) == nil)
        let stale = try PeerSocket.stream()
        try PeerSocket.bind(stale, to: path)
        Darwin.close(stale)
        let second = try App(data: data, policy: try own())
        defer { second.listener.stop() }
        let relay = Relay(data: data, policy: try own())
        relay.send(#"{"id":1,"method":"ping"}"#)
        #expect(await relay.reply() != nil)
        relay.closeInput()
        #expect(await relay.end() == .clientClosed)
    }

    @Test func stopLeavesASocketItDidNotCreate() throws {
        let data = try folder()
        let app = try App(data: data, policy: try own())
        defer { app.listener.stop() }
        let path = PeerSocket.path(in: data).path
        #expect(unlink(path) == 0)
        let other = try PeerSocket.stream()
        try PeerSocket.bind(other, to: path)
        defer { Darwin.close(other) }
        app.listener.stop()
        #expect(PeerSocket.entry(at: path) != nil)
    }

    @Test func aFolderOthersCanEnterOrALinkIsRefused() async throws {
        let data = try folder()
        let relayFolder = PeerSocket.folder(in: data)
        try FileManager.default.createDirectory(at: relayFolder, withIntermediateDirectories: false)
        #expect(chmod(relayFolder.path, 0o755) == 0)
        #expect(throws: PeerFailure.unsafeFolder) { _ = try App(data: data, policy: try own()) }
        #expect(await Relay(data: data, policy: try own()).end() == .refused(.unsafeFolder))
        let linked = try folder()
        let target = try folder()
        #expect(chmod(target.path, 0o700) == 0)
        try FileManager.default.createSymbolicLink(
            at: PeerSocket.folder(in: linked),
            withDestinationURL: target
        )
        #expect(throws: PeerFailure.unsafeFolder) { _ = try App(data: linked, policy: try own()) }
    }

    @Test func aRelayWithNoListenerReportsUnavailable() async throws {
        #expect(await Relay(data: try folder(), policy: try own()).end() == .refused(.unavailable))
    }

    @Test func aLiveHardenedTeamSignedParentIsLabelled() {
        let label = PeerLauncher.parent(of: Lineage.relay, reading: Lineage().reading())
        #expect(
            label
                == .signed(
                    PeerIdentity(team: "TEAM123456", identifier: "com.example.agent"),
                    PeerProcess(token(pid: 500, version: 7))
                )
        )
    }

    @Test(arguments: LineageFault.allCases)
    func anyDoubtAboutTheParentLeavesItUnidentified(fault: LineageFault) {
        let label = PeerLauncher.parent(of: Lineage.relay, reading: Lineage(fault).reading())
        #expect(label == .unidentified)
    }

    @Test func theKernelLineageOfARealChildIsReadAndForgottenOnExit() async throws {
        var child: pid_t = 0
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("5"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&child, "/bin/sleep", nil, nil, arguments, nil) == 0)
        let spawned = child
        var reaped = false
        defer {
            if spawned > 0 && !reaped {
                kill(spawned, SIGKILL)
                var status: Int32 = 0
                waitpid(spawned, &status, 0)
            }
        }
        let live = try #require(PeerLauncher.auditToken(pid: spawned))
        let process = PeerProcess(live)
        #expect(process.pid == spawned)
        #expect(PeerStart(pid: spawned)?.parent == getpid())
        let parent = try #require(PeerLauncher.auditToken(pid: getpid()))
        #expect(PeerProcess(parent).pid == getpid())
        let expected = Self.ownIdentity().map { PeerLauncher.signed($0, PeerProcess(parent)) }
        #expect(PeerLauncher.parent(of: process) == expected ?? .unidentified)
        kill(spawned, SIGKILL)
        reaped =
            await offPool {
                var status: Int32 = 0
                var result = waitpid(spawned, &status, 0)
                while result < 0 && errno == EINTR { result = waitpid(spawned, &status, 0) }
                return result
            } == spawned
        #expect(reaped)
        #expect(PeerStart(pid: spawned) == nil)
        #expect(PeerLauncher.parent(of: process) == .unidentified)
    }

    private static func ownIdentity() -> PeerIdentity? {
        guard let own = PeerSignature.own()?.signature, own.hardened, let team = own.team else {
            return nil
        }
        return PeerIdentity(team: team, identifier: own.identifier)
    }
}
