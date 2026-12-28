import CoreGraphics
import Foundation
import ImageIO
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen
@testable import RecallServer

struct ShownScene: Equatable, CustomStringConvertible {
    let display: Int
    let scene: Int

    var description: String { "display \(display) scene \(scene)" }
}

struct SpokenLine {
    let text: String
    let query: String
    let from: TimeInterval
    let to: TimeInterval
}

struct SameMoment {
    static let width = 320
    static let height = 192
    static let columns = 5
    static let vault = "example.vault"
    static let sceneStarts: [TimeInterval] = [0, 10.4, 20.4, 30.4]
    static let otherSceneStarts: [TimeInterval] = [0, 15.4]
    static let missing = 32.0..<44.0
    static let covered = 50.0..<60.0
    static let secondHeldBack = 62.0..<66.0
    static let length = 70
    static let screenText = [
        "Invoice total 4310 for the harbor order",
        "Pier nine floor plan scanned upside down",
        "Quarterly chart rising in amber",
        "Packing checklist with twelve boxes",
    ]

    static let invoice = SpokenLine(
        text: "the invoice total looks wrong to me",
        query: "invoice total looks wrong",
        from: 3.25,
        to: 5.9
    )
    static let map = SpokenLine(
        text: "now this map is upside down",
        query: "map is upside",
        from: 10.75,
        to: 12.9
    )
    static let crossing = SpokenLine(
        text: "keep the plan but look at that slope",
        query: "keep the plan",
        from: 18.65,
        to: 21.8
    )
    static let chart = SpokenLine(
        text: "make these bars thicker please",
        query: "bars thicker",
        from: 25.125,
        to: 26.5
    )
    static let unseen = SpokenLine(
        text: "nobody recorded a picture here",
        query: "nobody recorded",
        from: 39.5,
        to: 41.2
    )
    static let hushed = SpokenLine(
        text: "this remark was made over something hidden",
        query: "remark was made",
        from: 54.5,
        to: 56.2
    )
    static let lines = [invoice, map, crossing, chart, unseen, hushed]

    let fixture: VisualFixture

    var start: Date { fixture.start }

    func remove() { fixture.remove() }

    static func scene(_ display: UInt32, at offset: TimeInterval) -> Int {
        let starts = display == 1 ? sceneStarts : otherSceneStarts
        return (starts.lastIndex { $0 <= offset } ?? 0)
    }

    static func make(
        displays: [UInt32] = [1, 2],
        rules: [UInt32: RecordedRules?] = [:]
    ) async throws -> SameMoment {
        let fixture = try await VisualFixture.make(
            displays: [],
            offset: 0.125,
            moments: { start in
                func seen(
                    _ from: TimeInterval,
                    _ to: TimeInterval,
                    _ text: String,
                    source: Moment.Source = .accessibility,
                    bundleID: String = VisualFixture.bundleID
                ) -> Moment {
                    Moment(
                        timestamp: start.addingTimeInterval(from),
                        appName: bundleID == vault ? "Vault" : "Sketch",
                        bundleID: bundleID,
                        windowTitle: bundleID == vault ? "Ledger" : "Canvas",
                        text: text,
                        source: source,
                        updatedAt: start.addingTimeInterval(to)
                    )
                }
                return [
                    seen(-1, 10.3, screenText[0]),
                    seen(10.6, 20.3, screenText[1], source: .ocr),
                    seen(20.6, 30.3, screenText[2]),
                    seen(30.6, 49.9, screenText[3]),
                    seen(50.1, 59.9, "secret ledger balance", bundleID: vault),
                    seen(60.1, 72, screenText[3]),
                ]
            }
        )
        try await record(fixture, displays: displays, rules: rules)
        for line in lines {
            try fixture.database.transcripts.insert(
                TranscriptRecord(
                    stream: .mic,
                    startedAt: fixture.start.addingTimeInterval(line.from),
                    endedAt: fixture.start.addingTimeInterval(line.to),
                    speaker: "Jamie",
                    text: line.text
                )
            )
        }
        return SameMoment(fixture: fixture)
    }

    private static func record(
        _ fixture: VisualFixture,
        displays: [UInt32],
        rules: [UInt32: RecordedRules?]
    ) async throws {
        await VideoTurns.shared.begin()
        defer { VideoTurns.shared.end() }
        let files = VisualFixture.media(fixture.folder, fixture.mediaKey)
        let recorder = FrameRecorder(
            context: CaptureContext(
                config: RecallConfig(dataDirectory: fixture.folder),
                hardware: .heavy,
                database: fixture.database,
                mediaFiles: files
            ),
            source: SilentFrameSource(),
            frontWindow: NoFrontWindowCheck()
        )
        for index in 0..<length {
            let offset = Double(index) + 0.4
            guard !missing.contains(offset) else { continue }
            for display in displays {
                let drawn = PixelBuffers.make(width: width, height: height) { context in
                    draw(display, scene: scene(display, at: offset), tick: index, in: context)
                }
                let frame = ScreenFrame(
                    pixelBuffer: try #require(drawn),
                    capturedAt: fixture.start.addingTimeInterval(
                        offset + (display == 1 ? 0 : 0.05)
                    ),
                    displayID: display
                )
                await recorder.handle(CheckedFrame(frame: frame, blockedBy: nil))
            }
        }
        await recorder.saveOpenSegments(
            endingAt: fixture.start.addingTimeInterval(Double(length) + 0.4)
        )
        try attest(fixture, files: files, rules: rules)
    }

    private static func attest(
        _ fixture: VisualFixture,
        files: LazyMediaFiles,
        rules: [UInt32: RecordedRules?]
    ) throws {
        let writer = CoverageWriter(database: fixture.database, files: files)
        let from = fixture.start.addingTimeInterval(-60)
        let to = fixture.start.addingTimeInterval(120)
        let frames = try fixture.database.video.frames(from: from, to: to)
        for segment in try fixture.database.video.segments(from: from, to: to) {
            let slots = frames.filter { $0.videoSegmentID == segment.id }.map { frame in
                let offset = frame.capturedAt.timeIntervalSince(fixture.start)
                let apps =
                    covered.contains(offset)
                        || (segment.displayID == 2 && secondHeldBack.contains(offset))
                    ? [VisualFixture.bundleID, vault] : [VisualFixture.bundleID]
                return CoverageSlot(
                    start: frame.capturedAt,
                    end: frame.capturedAt.addingTimeInterval(0.001),
                    state: .fresh(offsetMilliseconds: frame.offsetMilliseconds, source: .stream),
                    apps: VisibleApps(bundleIDs: apps, browserWindows: 0)
                )
            }
            try writer.attest(
                segment,
                evidence: SegmentEvidence(
                    session: CaptureSessionID(),
                    slots: slots,
                    attribution: .captureFilter,
                    rules: rules[segment.displayID] ?? VisualFixture.standard
                )
            )
        }
    }

    private static func draw(_ display: UInt32, scene: Int, tick: Int, in context: CGContext) {
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        let cell = width / columns
        context.fill(
            CGRect(
                x: scene * cell + 8,
                y: display == 1 ? height / 2 + 16 : 16,
                width: cell - 16,
                height: height / 2 - 32
            )
        )
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: tick * 37 % 300, y: height / 2 - 8, width: 16, height: 16))
    }

    static func shown(in jpeg: Data) -> ShownScene? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var bright: [ShownScene] = []
        for display in 1...2 {
            for scene in 0..<columns {
                let x = scene * width / columns + width / columns / 2
                let y = display == 1 ? height / 4 : height * 3 / 4
                if pixels[y * width + x] > 180 {
                    bright.append(ShownScene(display: display, scene: scene))
                }
            }
        }
        return bright.count == 1 ? bright.first : nil
    }
}

struct SameMomentAgent: Sendable {
    let connect: @Sendable () async throws -> any VisualEndpoint

    func text(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let reply = try await visualRPC(
            try await connect(),
            method: "tools/call",
            params: ["name": name, "arguments": arguments]
        ).reply
        let result = try #require(reply["result"] as? [String: Any])
        try #require(result["isError"] == nil, "\(result)")
        let content = try #require(result["content"] as? [[String: Any]])
        let text = try #require(content.first?["text"] as? String)
        return try #require(
            try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        )
    }

    func image(_ arguments: [String: Any]) async throws -> VisualReply {
        try await screenImage(try await connect(), arguments)
    }

    func found(_ line: SpokenLine) async throws -> [String: Any] {
        let reply = try await text("search", ["q": line.query, "kind": "audio", "limit": 5])
        let results = try #require(reply["results"] as? [[String: Any]])
        return try #require(results.first)
    }

    func transcript(_ line: SpokenLine, in moment: SameMoment) async throws -> [String: Any] {
        let reply = try await text(
            "get_transcript",
            ["since": moment.fixture.at(-5), "until": moment.fixture.at(80)]
        )
        let entries = try #require(reply["entries"] as? [[String: Any]])
        return try #require(entries.first { $0["text"] as? String == line.text })
    }

    func screenText(from: String, to: String) async throws -> [String] {
        let reply = try await text("get_timeline", ["since": from, "until": to])
        let entries = try #require(reply["entries"] as? [[String: Any]])
        return entries.filter { $0["kind"] as? String == "screen" }
            .compactMap { $0["text"] as? String }
    }
}

enum SameMomentPath: String, CaseIterable, Sendable {
    case local, remote
}

func withSameMoment(
    _ path: SameMomentPath,
    displays: [UInt32] = [1, 2],
    rules: [UInt32: RecordedRules?] = [:],
    _ body: (SameMoment, SameMomentAgent) async throws -> Void
) async throws {
    let moment = try await SameMoment.make(displays: displays, rules: rules)
    defer { moment.remove() }
    let fixture = moment.fixture
    switch path {
    case .local:
        fixture.trust.access.update { $0 = .full(UUID()) }
        let gate = VisualGate(
            trust: fixture.trust,
            origin: VisualCoverageOrigin(),
            locked: { false },
            limits: VisualFixture.limits
        )
        let registration = fixture.registration
        let queries = fixture.queries()
        try await body(
            moment,
            SameMomentAgent {
                let connection = try gate.attest(
                    VisualFixture.evidence(registration: registration)
                ).get()
                let channel = VisualChannel(gate: gate, connection: connection)
                return VisualRelay(
                    server: MCPServer(queries: queries, visual: channel),
                    channel: channel,
                    release: .whole
                )
            }
        )
    case .remote:
        let (grant, token) = RemotePairing.create(fullImages: true)
        let remote = RemoteMCP(
            queries: fixture.queries(),
            pairing: grant,
            available: { true },
            origin: VisualCoverageOrigin()
        )
        let port = try await remote.start(port: 0)
        defer { remote.stop() }
        let stranger = RemoteClient(port: port, token: RemotePairing.create(fullImages: true).1)
        let ping = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        #expect(try await stranger.send(ping).1.statusCode == 401)
        try await body(
            moment,
            SameMomentAgent { try await RemoteClient(port: port, token: token).connected() }
        )
    }
}
