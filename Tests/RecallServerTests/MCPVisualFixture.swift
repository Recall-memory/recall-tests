import CryptoKit
import Foundation
import ImageIO
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallServer

final class VisualLocks<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    func update<Result>(_ change: (inout Value) -> Result) -> Result {
        lock.withLock { change(&stored) }
    }
}

final class TestTrust: VisualTrust, @unchecked Sendable {
    static let relayIdentity = VisualCodeIdentity(team: "RELAYTEAM1", identifier: "recall.relay")
    static let launcherIdentity = VisualCodeIdentity(team: "HOSTTEAM01", identifier: "example.host")

    let owners: VisualLocks<[UUID: String]>
    let access = VisualLocks<VisualPermission?>(.review)
    let relay: VisualCodeIdentity? = TestTrust.relayIdentity

    init(owners: [UUID: String]) {
        self.owners = VisualLocks(owners)
    }

    func owner(of registration: UUID) -> String? { owners.value[registration] }

    func permission(for recipient: VisualRecipient) -> VisualPermission? { access.value }
}

final class TestOrigin: VisualOrigin, @unchecked Sendable {
    static let witnessed = VisualSurface.witnessed(
        bundleIDs: [VisualFixture.bundleID],
        browserWindows: 0,
        rules: VisualFixture.standard
    )

    let surfaces = VisualLocks<[Int64: VisualSurface]>([:])
    let fallback = VisualLocks(TestOrigin.witnessed)

    func surface(
        of frame: FrameRecord,
        database: RecallDatabase,
        files: LazyMediaFiles?
    ) throws -> VisualSurface {
        frame.id.flatMap { surfaces.value[$0] } ?? fallback.value
    }
}

final class VisualUser: @unchecked Sendable {
    enum Plan: Equatable { case approve, forge, decline }

    let queries: RecallQueries
    let origin: any VisualOrigin
    let plans = VisualLocks<[Int64: Plan]>([:])
    let requests = VisualLocks<[VisualPending]>([])
    let statuses = VisualLocks<[UUID: VisualAttemptStatus]>([:])
    let outcomes = VisualLocks<[VisualApproveOutcome]>([])
    let submissions = VisualLocks<[UUID]>([])
    let before = VisualLocks<(@Sendable (VisualPending) async -> Void)?>(nil)
    let gate = VisualLocks<VisualGate?>(nil)
    let now = VisualLocks(ContinuousClock.now)
    let held = VisualLocks<VisualLocks<Bool>?>(nil)
    let withheld = VisualLocks<[Int64: VisualWithheld]>([:])
    private let resting = VisualLocks<Set<UUID>>([])
    private let previewing = VisualLocks(0)
    private let stalled = VisualLocks(Duration.zero)
    private static let longestStall = Duration.seconds(60)
    private static let glance = Duration.milliseconds(5)

    init(queries: RecallQueries, origin: any VisualOrigin) {
        self.queries = queries
        self.origin = origin
    }

    func handle(_ event: VisualEvent) {
        switch event {
        case .requested(let pending):
            requests.update { $0.append(pending) }
            statuses.update { $0[pending.attempt] = .awaiting }
            Task { await self.review(pending) }
        case .changed(let attempt, let status, _):
            statuses.update { $0[attempt] = status }
        }
    }

    func pause(_ duration: Duration, limits: VisualLimits) async throws {
        if duration == limits.poll {
            if held.value?.value == true {
                now.update { $0 += limits.wait }
            } else if isHoldingBack {
                now.update { $0 += duration }
            } else {
                let (before, total) = stalled.update { total in
                    let before = total
                    total += duration
                    return (before, total)
                }
                if total >= Self.longestStall {
                    if before < Self.longestStall {
                        Issue.record("The reviewer never finished.")
                    }
                    now.update { $0 += limits.wait }
                }
            }
        }
        try await Task.sleep(for: duration)
    }

    private var isHoldingBack: Bool {
        guard let gate = gate.value else { return true }
        return resting.value.contains { gate.status(attempt: $0) == .awaiting }
    }

    func eventually(_ condition: (VisualUser) -> Bool) async -> Bool {
        var idle = 0
        let glances = Int(Self.longestStall / Self.glance)
        for _ in 0..<glances where idle < 400 && !condition(self) {
            if previewing.value == 0 { idle += 1 }
            try? await Task.sleep(for: Self.glance)
        }
        return condition(self)
    }

    var open: [UUID] {
        statuses.value.filter { [.awaiting, .approved, .delivering].contains($0.value) }.map(\.key)
    }

    func review(_ pending: VisualPending) async {
        resting.update { _ = $0.insert(pending.attempt) }
        await before.value?(pending)
        resting.update { _ = $0.remove(pending.attempt) }
        previewing.update { $0 += 1 }
        defer {
            resting.update { _ = $0.insert(pending.attempt) }
            previewing.update { $0 -= 1 }
            stalled.update { $0 = .zero }
        }
        guard let gate = gate.value else { return }
        let wanted = plans.update { plans in
            pending.candidates.compactMap { id in plans.removeValue(forKey: id).map { (id, $0) } }
        }
        guard !wanted.isEmpty, !wanted.contains(where: { $0.1 == .decline }) else {
            gate.decline(attempt: pending.attempt)
            return
        }
        var stills: [VisualApprovedStill] = []
        for (id, plan) in wanted {
            if plan == .forge, let frame = try? queries.database.video.frame(id: id) {
                stills.append(
                    VisualApprovedStill(
                        frameID: id,
                        displayID: frame.displayID,
                        capturedAt: frame.capturedAt,
                        sha256: String(repeating: "0", count: 64)
                    )
                )
            } else {
                switch await queries.visualPreview(frameID: id, origin: origin) {
                case .success(let still):
                    stills.append(VisualApprovedStill(still))
                case .failure(let reason):
                    withheld.update { $0[id] = reason }
                    print("Screen preview of frame \(id) withheld: \(reason)")
                    gate.previewUnavailable(pending.attempt)
                    return
                }
            }
        }
        guard !stills.isEmpty else {
            gate.decline(attempt: pending.attempt)
            return
        }
        let submission = UUID()
        submissions.update { $0.append(submission) }
        let outcome = gate.approve(
            attempt: pending.attempt,
            submission: submission,
            recipient: pending.recipient,
            stills: stills
        )
        outcomes.update { $0.append(outcome) }
    }
}

final class MediaOpens: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func add() {
        lock.withLock { count += 1 }
    }
}

struct VisualReply {
    let bytes: Int
    let raw: String
    let isError: Bool
    let text: String
    let note: [String: Any]?
    let images: [Data]
    let blocks: [[String: Any]]

    var stills: [[String: Any]] { note?["images"] as? [[String: Any]] ?? [] }
    var status: String? { note?["status"] as? String }
    var request: String? { note?["request"] as? String }
    var isUnavailable: Bool { !isError && images.isEmpty && status == "unavailable" }
    var isAwaiting: Bool { !isError && images.isEmpty && status == "awaiting_approval" }
}

struct VisualFixture {
    static let bundleID = "example.sketch"

    let folder: URL
    let registration: UUID
    let client: String
    let database: RecallDatabase
    let mediaKey: Data
    let start: Date
    let frames: [FrameRecord]
    let opens = MediaOpens()
    let trust: TestTrust
    let origin: TestOrigin
    let user: VisualUser
    let gate: VisualGate
    let locked: VisualLocks<Bool>

    static func moment(
        at time: Date,
        until seen: Date?,
        bundleID: String = bundleID,
        title: String = "Canvas",
        text: String = "layout draft"
    ) -> Moment {
        Moment(
            timestamp: time,
            appName: "Sketch",
            bundleID: bundleID,
            windowTitle: title,
            url: "https://draw.example.com/board",
            text: text,
            source: .accessibility,
            updatedAt: seen
        )
    }

    static func make(
        frames count: Int = 4,
        spacing: TimeInterval = 2,
        width: Int = 320,
        height: Int = 192,
        displays: [UInt32] = [1],
        client: String = "t3",
        offset: TimeInterval = 0,
        limits: VisualLimits = VisualFixture.limits,
        moments: ((Date) -> [Moment])? = nil
    ) async throws -> VisualFixture {
        let folder = temporaryFolder("recall-visual")
        let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        let mediaKey = DatabaseKey.random()
        let start = Date(
            timeIntervalSince1970: (Date().timeIntervalSince1970 - 300).rounded(.down) + offset
        )
        let seen = start.addingTimeInterval(Double(count) * spacing + 1)
        let known = moments?(start) ?? [moment(at: start.addingTimeInterval(-1), until: seen)]
        for moment in known {
            try database.moments.insert(moment)
        }
        for display in displays {
            await SyntheticVideo.record(
                database: database,
                mediaFiles: media(folder, mediaKey),
                dataDirectory: folder,
                start: start,
                displayID: display,
                count: count,
                spacing: spacing,
                width: width,
                height: height
            )
        }
        let frames = try database.video.frames(from: start.addingTimeInterval(-1), to: seen)
        let registration = UUID()
        let trust = TestTrust(owners: [registration: client])
        let origin = TestOrigin()
        let user = VisualUser(
            queries: RecallQueries(
                database: database,
                searcher: ServiceSearch(database: database, engine: nil),
                control: RecordingControl(dataDirectory: folder),
                dataDirectory: folder,
                mediaFiles: media(folder, mediaKey)
            ),
            origin: origin
        )
        let locked = VisualLocks(false)
        let gate = VisualGate(
            trust: trust,
            origin: origin,
            locked: { locked.value },
            limits: limits,
            onEvent: { user.handle($0) },
            clock: { user.now.value },
            pause: { try await user.pause($0, limits: limits) }
        )
        user.gate.update { $0 = gate }
        return VisualFixture(
            folder: folder,
            registration: registration,
            client: client,
            database: database,
            mediaKey: mediaKey,
            start: start,
            frames: frames,
            trust: trust,
            origin: origin,
            user: user,
            gate: gate,
            locked: locked
        )
    }

    static var limits: VisualLimits {
        var limits = VisualLimits()
        limits.wait = .seconds(10)
        limits.poll = .milliseconds(5)
        limits.requests = 1_000
        return limits
    }

    static func evidence(
        registration: UUID,
        nonce: Data = Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
        observedAt: ContinuousClock.Instant = .now,
        userID: UInt32 = getuid(),
        relay: VisualCodeIdentity = TestTrust.relayIdentity,
        launcher: VisualCodeIdentity? = TestTrust.launcherIdentity,
        relayProcess: UInt64 = 7 << 32 | 1,
        launcherProcess: UInt64 = 6 << 32 | 1
    ) -> VisualPeerEvidence {
        VisualPeerEvidence(
            transport: .signedRelay,
            nonce: nonce,
            observedAt: observedAt,
            userID: userID,
            relay: relay,
            relayProcess: relayProcess,
            launcher: launcher,
            launcherProcess: launcherProcess,
            registration: registration
        )
    }

    func connect() throws -> VisualConnection {
        try gate.attest(
            Self.evidence(registration: registration, observedAt: user.now.value)
        ).get()
    }

    static func media(
        _ folder: URL,
        _ key: Data,
        opened: (@Sendable () -> Void)? = nil
    ) -> LazyMediaFiles {
        LazyMediaFiles {
            opened?()
            return try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    }

    func queries(opened: (@Sendable () -> Void)? = nil) -> RecallQueries {
        RecallQueries(
            database: database,
            searcher: ServiceSearch(database: database, engine: nil),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder,
            mediaFiles: Self.media(folder, mediaKey, opened: opened)
        )
    }

    func server(
        on connection: VisualConnection? = nil,
        release: VisualRelease? = .whole,
        whileDecoding work: (@Sendable () -> Void)? = nil
    ) throws -> VisualRelay {
        let opens = opens
        let channel = VisualChannel(gate: gate, connection: try connection ?? connect())
        let server = MCPServer(
            queries: queries {
                opens.add()
                work?()
            },
            visual: channel
        )
        return VisualRelay(server: server, channel: channel, release: release)
    }

    func preview(_ frame: FrameRecord) async throws -> Result<VisualStill, VisualWithheld> {
        await queries().visualPreview(frameID: try #require(frame.id), origin: origin)
    }

    func at(_ seconds: TimeInterval) -> String {
        VisualTool.stamp(start.addingTimeInterval(seconds))
    }

    func approve(_ frames: FrameRecord..., as plan: VisualUser.Plan = .approve) throws {
        for frame in frames {
            let id = try #require(frame.id)
            user.plans.update { $0[id] = plan }
        }
    }

    func configure(_ json: String) throws {
        try Self.configure(json, in: folder)
    }

    static let standard = try? rules()

    static func rules(_ json: String = "{}") throws -> RecordedRules {
        let start = RecallConfig(dataDirectory: FileManager.default.temporaryDirectory)
        let config = try UserSettings.decode(from: Data(json.utf8)).applied(to: start)
        let checks = BrowserDetection.checks(config)
        return try #require(RecordedRules(config.exclusions, checks: checks))
    }

    static func configure(_ json: String, in folder: URL) throws {
        try Data(json.utf8).write(
            to: folder.appendingPathComponent(UserSettings.fileName),
            options: .atomic
        )
    }

    var hasPlaintextMedia: Bool {
        let files = FileManager.default
        return files.fileExists(atPath: folder.appendingPathComponent("playback").path)
            || files.fileExists(atPath: EncryptedFileStore.playbackFolder(for: folder).path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

protocol VisualEndpoint: Sendable {
    func handle(_ message: Data) async -> Data?
}

extension MCPServer: VisualEndpoint {}

struct VisualRelay: VisualEndpoint {
    let server: MCPServer
    let channel: VisualChannel
    let release: VisualRelease?

    func handle(_ message: Data) async -> Data? {
        let reply = await server.handle(message)
        if let release, let reply, let attempt = MCPServer.releasedScreenAttempt(in: reply) {
            channel.gate.settle(
                attempt: attempt,
                on: channel.connection,
                release: release,
                at: Date()
            )
        }
        return reply
    }
}

func visualRPC(_ server: any VisualEndpoint, method: String, params: [String: Any] = [:])
    async throws
    -> (reply: [String: Any], raw: Data)
{
    let message = try JSONSerialization.data(
        withJSONObject: ["jsonrpc": "2.0", "id": 7, "method": method, "params": params]
    )
    let data = try #require(await server.handle(message))
    let reply = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(reply["jsonrpc"] as? String == "2.0")
    #expect(reply["id"] as? Int == 7)
    return (reply, data)
}

func visualToolNames(_ server: any VisualEndpoint) async throws -> [String] {
    let listed = try await visualRPC(server, method: "tools/list").reply
    let tools = try #require((listed["result"] as? [String: Any])?["tools"] as? [[String: Any]])
    return tools.compactMap { $0["name"] as? String }
}

func screenImage(_ server: any VisualEndpoint, _ arguments: [String: Any]) async throws
    -> VisualReply
{
    let (reply, data) = try await visualRPC(
        server,
        method: "tools/call",
        params: ["name": VisualTool.name, "arguments": arguments]
    )
    let result = try #require(reply["result"] as? [String: Any])
    let blocks = try #require(result["content"] as? [[String: Any]])
    let text = try #require(blocks.first?["text"] as? String)
    #expect(blocks.first?["type"] as? String == "text")
    var images: [Data] = []
    for block in blocks.dropFirst() {
        #expect(Set(block.keys) == ["type", "data", "mimeType"])
        #expect(block["type"] as? String == "image")
        #expect(block["mimeType"] as? String == "image/jpeg")
        let encoded = try #require(block["data"] as? String)
        images.append(try #require(Data(base64Encoded: encoded)))
    }
    return VisualReply(
        bytes: data.count,
        raw: String(decoding: data, as: UTF8.self),
        isError: result["isError"] as? Bool == true,
        text: text,
        note: try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
        images: images,
        blocks: blocks
    )
}

func completedScreenImage(
    _ server: any VisualEndpoint,
    _ arguments: [String: Any],
    releasing held: VisualLocks<Bool>? = nil,
    onPending: (VisualReply) throws -> Void = { _ in }
) async throws -> VisualReply {
    var reply = try await screenImage(server, arguments)
    if let held {
        #expect(reply.isAwaiting)
        held.update { $0 = false }
    }
    guard reply.isAwaiting else { return reply }
    let request = try #require(reply.request)
    for _ in 0..<5 {
        guard reply.isAwaiting else { break }
        let note = try #require(reply.note)
        #expect(Set(note.keys) == ["kind", "status", "note", "request"])
        #expect(note["kind"] as? String == "screen_stills_status")
        #expect(note["note"] as? String == VisualTool.awaiting)
        try onPending(reply)
        reply = try await screenImage(server, ["request": request])
        try #require(!reply.isError)
        try #require(reply.request == request)
    }
    try #require(!reply.isAwaiting, "Still awaiting approval after five more waits.")
    return reply
}

func visualDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func visualPixelSize(_ jpeg: Data) -> (width: Int, height: Int)? {
    guard jpeg.starts(with: [0xFF, 0xD8]),
        let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
        CGImageSourceGetCount(source) == 1,
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    return (image.width, image.height)
}

struct StrictJPEG: Equatable {
    let markers: [UInt8]
    let width: Int
    let height: Int

    init?(_ jpeg: Data) {
        let bytes = [UInt8](jpeg)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8,
            bytes.suffix(2) == [0xFF, 0xD9]
        else { return nil }
        var markers: [UInt8] = []
        var frame: (width: Int, height: Int)?
        var index = 2
        var inScan = false
        while index + 4 <= bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            let end = index + 2 + length
            guard length >= 2, end <= bytes.count - 2 else { return nil }
            switch marker {
            case 0xE0:
                guard markers.isEmpty, bytes[(index + 4)..<end].starts(with: Array("JFIF".utf8))
                else { return nil }
            case 0xC0, 0xC1, 0xC2:
                guard frame == nil, !inScan, length >= 7 else { return nil }
                frame = (
                    Int(bytes[index + 7]) << 8 | Int(bytes[index + 8]),
                    Int(bytes[index + 5]) << 8 | Int(bytes[index + 6])
                )
            case 0xDB, 0xC4, 0xDD:
                break
            case 0xDA:
                guard frame != nil else { return nil }
                inScan = true
            default:
                return nil
            }
            markers.append(marker)
            index = end
            guard marker == 0xDA else { continue }
            while index < bytes.count - 2 {
                if bytes[index] != 0xFF {
                    index += 1
                } else if bytes[index + 1] == 0x00 || (0xD0...0xD7).contains(bytes[index + 1]) {
                    index += 2
                } else {
                    break
                }
            }
        }
        guard index == bytes.count - 2, inScan, let frame,
            let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
            CGImageSourceGetType(source) as String? == "public.jpeg",
            CGImageSourceGetCount(source) == 1,
            CGImageSourceGetStatus(source) == .statusComplete,
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            image.width == frame.width, image.height == frame.height
        else { return nil }
        self.markers = markers
        width = frame.width
        height = frame.height
    }
}
