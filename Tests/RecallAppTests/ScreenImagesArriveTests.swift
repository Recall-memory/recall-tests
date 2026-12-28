import CoreGraphics
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing
import os

@testable import RecallApp
@testable import RecallScreen
@testable import RecallServer

private let sketch = "example.sketch"
private let host = VisualCodeIdentity(team: "HOSTTEAM01", identifier: "example.host")
private let relay = VisualCodeIdentity(team: "RELAYTEAM1", identifier: "recall.relay")

private final class NoFrames: FrameSource {
    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {}
    func stop() async {}
}

private final class Approver: Sendable {
    let queries: RecallQueries
    let origin: any VisualOrigin
    let gate = OSAllocatedUnfairLock<VisualGate?>(initialState: nil)
    let asked = OSAllocatedUnfairLock(initialState: 0)

    init(queries: RecallQueries, origin: any VisualOrigin) {
        self.queries = queries
        self.origin = origin
    }

    func handle(_ event: VisualEvent) {
        guard case .requested(let pending) = event else { return }
        asked.withLock { $0 += 1 }
        guard pending.permission == .review else { return }
        Task { await approveOnce(pending) }
    }

    private func approveOnce(_ pending: VisualPending) async {
        guard let gate = gate.withLock({ $0 }) else { return }
        var stills: [VisualApprovedStill] = []
        for frame in pending.candidates {
            guard
                case .success(let still) = await queries.visualPreview(
                    frameID: frame,
                    origin: origin
                )
            else {
                gate.previewUnavailable(pending.attempt)
                return
            }
            stills.append(VisualApprovedStill(still))
        }
        _ = gate.approve(
            attempt: pending.attempt,
            submission: UUID(),
            recipient: pending.recipient,
            stills: stills
        )
    }
}

private struct Answer {
    let images: Int
    let text: String
}

private struct SavedScreen {
    let folder: URL
    let queries: RecallQueries
    let at: Date

    init() async throws {
        let folder = temporaryFolder("recall-images-arrive")
        let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        let key = DatabaseKey.random()
        let files = LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
        let start = Date(
            timeIntervalSince1970: (Date().timeIntervalSince1970 - 300).rounded(.down)
        )
        try database.moments.insert(
            Moment(
                timestamp: start.addingTimeInterval(-1),
                appName: "Sketch",
                bundleID: sketch,
                windowTitle: "Canvas",
                url: nil,
                text: "layout draft",
                source: .accessibility,
                updatedAt: start.addingTimeInterval(9)
            )
        )
        let recorder = FrameRecorder(
            context: CaptureContext(
                config: RecallConfig(dataDirectory: folder),
                hardware: .heavy,
                database: database,
                mediaFiles: files
            ),
            source: NoFrames(),
            frontWindow: NoFrontWindowCheck()
        )
        for index in 0..<4 {
            let buffer = try #require(
                PixelBuffers.make(width: 320, height: 192) {
                    $0.setFillColor(gray: 0, alpha: 1)
                    $0.fill(CGRect(x: 10 + index * 60, y: 40, width: 50, height: 90))
                }
            )
            let frame = ScreenFrame(
                pixelBuffer: buffer,
                capturedAt: start.addingTimeInterval(Double(index) * 2),
                displayID: 1
            )
            await recorder.handle(CheckedFrame(frame: frame, blockedBy: nil))
        }
        await recorder.saveOpenSegments(endingAt: start.addingTimeInterval(8))
        let end = start.addingTimeInterval(60)
        let saved = try database.video.frames(from: start.addingTimeInterval(-1), to: end)
        let writer = CoverageWriter(database: database, files: files)
        for segment in try database.video.segments(from: start.addingTimeInterval(-1), to: end) {
            let slots = saved.filter { $0.videoSegmentID == segment.id }.map {
                CoverageSlot(
                    start: $0.capturedAt,
                    end: $0.capturedAt.addingTimeInterval(0.001),
                    state: .fresh(offsetMilliseconds: $0.offsetMilliseconds, source: .stream),
                    apps: VisibleApps(bundleIDs: [sketch], browserWindows: 0)
                )
            }
            try writer.attest(
                segment,
                evidence: SegmentEvidence(
                    session: CaptureSessionID(),
                    slots: slots,
                    attribution: .captureFilter,
                    rules: RecordedRules(
                        .defaults,
                        checks: BrowserDetection.checks(RecallConfig(dataDirectory: folder))
                    )
                )
            )
        }
        self.folder = folder
        at = try #require(saved.dropFirst().first).capturedAt
        queries = RecallQueries(
            database: database,
            searcher: KeywordSearch(database: database),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder,
            mediaFiles: files
        )
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    var request: Data {
        get throws {
            try JSONSerialization.data(
                withJSONObject: [
                    "jsonrpc": "2.0", "id": 7, "method": "tools/call",
                    "params": [
                        "name": VisualTool.name, "arguments": ["at": VisualTool.stamp(at)],
                    ],
                ]
            )
        }
    }

    static let patience = Duration.seconds(600)

    static func answer(_ data: Data?) throws -> Answer {
        let bytes = try #require(data)
        let reply = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool != true)
        let blocks = try #require(result["content"] as? [[String: Any]])
        return Answer(
            images: blocks.filter { $0["type"] as? String == "image" }.count,
            text: blocks.compactMap { $0["text"] as? String }.joined()
        )
    }

    func ask(
        origin: any VisualOrigin,
        fullAccess: Bool,
        opens: Bool = true
    ) async throws -> (Answer, asked: Int) {
        let store = VisualRegistrations(dataDirectory: folder)
        let entry = try store.register(.claudeCode, now: .now)
        let grant = VisualImageGrant(team: host.team, identifier: host.identifier)
        try store.setFullAccess(fullAccess ? grant : nil, for: entry)
        let approver = Approver(queries: queries, origin: origin)
        var limits = await VisualSharingService.limits
        limits.wait = Self.patience
        let gate = VisualGate(
            trust: VisualRegisteredTrust(
                relay: relay,
                registrations: store,
                ignoresGrants: true
            ),
            origin: origin,
            locked: { false },
            limits: limits,
            onEvent: { approver.handle($0) }
        )
        approver.gate.withLock { $0 = gate }
        let connection = try gate.attest(
            VisualPeerEvidence(
                transport: .signedRelay,
                nonce: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
                observedAt: .now,
                userID: getuid(),
                relay: relay,
                relayProcess: 7 << 32 | 1,
                launcher: host,
                launcherProcess: 6 << 32 | 1,
                registration: entry.id
            )
        ).get()
        if opens {
            let choice = try queries.visualShareChoice(
                since: at.addingTimeInterval(-30),
                until: at.addingTimeInterval(30),
                origin: VisualCoverageOrigin()
            )
            let share = VisualShare(
                registration: entry.id,
                launcher: host,
                choice: try #require(choice)
            )
            #expect(gate.open(share))
        }
        let server = MCPServer(
            queries: queries,
            visual: VisualChannel(gate: gate, connection: connection)
        )
        let answer = try Self.answer(await server.handle(request))
        #expect(try store.registration(for: .claudeCode)?.fullAccess == (fullAccess ? grant : nil))
        return (answer, approver.asked.withLock { $0 })
    }

    func askRemotely(origin: (any VisualOrigin)?, fullAccess: Bool) async throws
        -> (Answer, asked: Int)
    {
        let (pairing, token) = RemotePairing.create(fullImages: fullAccess)
        let approver = Approver(queries: queries, origin: origin ?? VisualUnprovenOrigin())
        let remote = RemoteMCP(
            queries: queries,
            pairing: pairing,
            available: { true },
            origin: origin,
            publicHost: { "example.invalid" },
            approvalWait: Self.patience,
            onEvent: { approver.handle($0) }
        )
        defer { remote.stop() }
        approver.gate.withLock { $0 = remote.gate }
        var headers = [
            "host": "example.invalid", "authorization": "Bearer " + token,
            "content-type": "application/json",
        ]
        let hello = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#
                .utf8
        )
        let opened = await remote.respond(
            HTTPRequest(method: "POST", path: "/mcp", headers: headers, body: hello)
        )
        #expect(opened.status == 200)
        headers["mcp-session-id"] = try #require(
            opened.headers.first { $0.key.lowercased() == "mcp-session-id" }?.value
        )
        let reply = await remote.respond(
            HTTPRequest(method: "POST", path: "/mcp", headers: headers, body: try request)
        )
        #expect(reply.status == 200)
        return (try Self.answer(reply.body), approver.asked.withLock { $0 })
    }
}

@MainActor
@Suite(.serialized)
struct ScreenImagesArriveTests {
    @Test(arguments: [true, false])
    func anAppGetsThePictureOnlyFromAnOpenRangeWhateverItsOldGrant(fullAccess: Bool) async throws {
        let screen = try await SavedScreen()
        defer { screen.remove() }
        let origin = try #require(AppDelegate.screenImageOrigin)
        let (answer, reviewed) = try await screen.ask(origin: origin, fullAccess: fullAccess)
        #expect(answer.images == 1)
        #expect(reviewed == 0)
        let (closed, _) = try await screen.ask(
            origin: origin,
            fullAccess: fullAccess,
            opens: false
        )
        #expect(closed.images == 0)
        #expect(closed.text.contains(VisualTool.noOpenRange))

        let (withheld, asked) = try await screen.ask(
            origin: VisualUnprovenOrigin(),
            fullAccess: fullAccess
        )
        #expect(withheld.images == 0)
        #expect(asked == 0)
        #expect(withheld.text.contains(VisualTool.ended))
    }

    @Test(arguments: [true, false])
    func aRemotePairingGetsNoPictureInThisVersion(fullAccess: Bool) async throws {
        let screen = try await SavedScreen()
        defer { screen.remove() }
        let (withheld, asked) = try await screen.askRemotely(
            origin: VisualUnprovenOrigin(),
            fullAccess: fullAccess
        )
        #expect(withheld.images == 0)
        #expect(asked == 0)
        #expect(withheld.text.contains(VisualTool.unavailable))
    }

    @Test func theTextServerHasNoImageTool() async throws {
        let screen = try await SavedScreen()
        defer { screen.remove() }
        let reply = await MCPServer(queries: screen.queries).handle(try screen.request)
        let text = String(decoding: try #require(reply), as: UTF8.self)
        #expect(!text.contains(#""type":"image""#))
        #expect(!MCPTools.names.contains(VisualTool.name))
    }
}
