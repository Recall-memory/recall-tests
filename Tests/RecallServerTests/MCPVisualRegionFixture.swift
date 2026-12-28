import CoreGraphics
import Foundation
import ImageIO
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallScreen
@testable import RecallServer

enum PixelFont {
    static let glyphs: [Character: [String]] = [
        "0": ["###", "#.#", "#.#", "#.#", "###"],
        "2": ["###", "..#", "###", "#..", "###"],
        "3": ["###", "..#", "###", "..#", "###"],
        "4": ["#.#", "#.#", "###", "..#", "..#"],
        "5": ["###", "#..", "###", "..#", "###"],
        "7": ["###", "..#", "..#", "..#", "..#"],
        "9": ["###", "#.#", "###", "..#", "###"],
        "A": ["###", "#.#", "###", "#.#", "#.#"],
        "B": ["##.", "#.#", "##.", "#.#", "##."],
        "C": ["###", "#..", "#..", "#..", "###"],
        "E": ["###", "#..", "###", "#..", "###"],
        "F": ["###", "#..", "###", "#..", "#.."],
    ]
    static let columns = 3
    static let rows = 5
    static let advance = 4

    static func cells(_ text: String) -> [(column: Int, row: Int)] {
        var cells: [(column: Int, row: Int)] = []
        for (index, letter) in text.enumerated() {
            for (row, line) in (glyphs[letter] ?? []).enumerated() {
                for (column, mark) in line.enumerated() where mark == "#" {
                    cells.append((index * advance + column, row))
                }
            }
        }
        return cells
    }
}

func recorded(_ outcome: VisualApproveOutcome) -> Bool {
    if case .recorded = outcome { return true }
    return false
}

struct RegionPixels {
    let width: Int
    let height: Int
    let luma: [UInt8]

    init?(jpeg: Data) {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer in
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
        self.width = width
        self.height = height
        luma = bytes
    }

    func isDark(left: Double, top: Double, side: Double) -> Bool {
        let columns = span(from: left, side: side, limit: width)
        let rows = span(from: top, side: side, limit: height)
        var total = 0
        for row in rows {
            for column in columns { total += Int(luma[row * width + column]) }
        }
        return total < 128 * rows.count * columns.count
    }

    private func span(from start: Double, side: Double, limit: Int) -> ClosedRange<Int> {
        let first = Int((start - 0.5).rounded(.up))
        let last = Int((start + side - 0.5).rounded(.up)) - 1
        let centre = Int((start + side / 2).rounded(.down))
        let low = min(max(first <= last ? first : centre, 0), limit - 1)
        let high = min(max(first <= last ? last : centre, low), limit - 1)
        return low...high
    }

    func code(left: Double, top: Double, cell: Double, count: Int) -> String {
        var text = ""
        for index in 0..<count {
            var lines: [String] = []
            for row in 0..<PixelFont.rows {
                var line = ""
                for column in 0..<PixelFont.columns {
                    let x = left + Double(index * PixelFont.advance + column) * cell
                    let y = top + Double(row) * cell
                    line += isDark(left: x, top: y, side: cell) ? "#" : "."
                }
                lines.append(line)
            }
            text.append(PixelFont.glyphs.first { $0.value == lines }?.key ?? "?")
        }
        return text
    }

    func darkBounds(below top: Int) -> CGRect? {
        var left = width
        var right = -1
        var first = height
        var last = -1
        for row in min(top, height)..<height {
            for column in 0..<width where luma[row * width + column] < 128 {
                left = min(left, column)
                right = max(right, column)
                first = min(first, row)
                last = max(last, row)
            }
        }
        guard right >= left, last >= first else { return nil }
        return CGRect(x: left, y: first, width: right - left + 1, height: last - first + 1)
    }
}

struct RegionBoard {
    static let codes = ["E5A2C7", "3F9B40"]
    static let codeLeft = 700
    static let codeTop = 500
    static let cell = 2
    static let region = "350,400,400,300"
    static let spacing: TimeInterval = 2

    let folder: URL
    let registration: UUID
    let database: RecallDatabase
    let mediaKey: Data
    let start: Date
    let frames: [FrameRecord]
    let trust: TestTrust
    let witness: any VisualOrigin
    let locked: VisualLocks<Bool>
    let asked: VisualLocks<[VisualPending]>
    let gate: VisualGate
    let connection: VisualConnection
    let now: VisualLocks<ContinuousClock.Instant>

    static func draw(_ index: Int, in context: CGContext, width: Int, height: Int) {
        func fill(left: Int, top: Int, width: Int, height tall: Int) {
            context.fill(CGRect(x: left, y: height - top - tall, width: width, height: tall))
        }
        context.setFillColor(gray: 0, alpha: 1)
        let block = width / 10
        fill(
            left: width * 5 / 12 + index * block,
            top: height / 2,
            width: block,
            height: height / 12
        )
        guard width > codeLeft * 2, height > codeTop * 2 else { return }
        for mark in PixelFont.cells(codes[index]) {
            fill(
                left: codeLeft + mark.column * cell,
                top: codeTop + mark.row * cell,
                width: cell,
                height: cell
            )
        }
    }

    static func make(
        width: Int = 320,
        height: Int = 192,
        displays: [UInt32] = [1],
        regions: Bool = true,
        witness: (any VisualOrigin)? = nil
    ) async throws -> RegionBoard {
        let folder = temporaryFolder("recall-region")
        let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        let mediaKey = DatabaseKey.random()
        let start = Date(
            timeIntervalSince1970: (Date().timeIntervalSince1970 - 300).rounded(.down)
        )
        let ended = start.addingTimeInterval(Double(codes.count) * spacing)
        try database.moments.insert(
            VisualFixture.moment(
                at: start.addingTimeInterval(-1),
                until: ended.addingTimeInterval(1)
            )
        )
        for display in displays {
            let recorder = FrameRecorder(
                context: CaptureContext(
                    config: RecallConfig(dataDirectory: folder),
                    hardware: .heavy,
                    database: database,
                    mediaFiles: VisualFixture.media(folder, mediaKey)
                ),
                source: SilentFrameSource(),
                frontWindow: NoFrontWindowCheck()
            )
            for index in codes.indices {
                let drawn = PixelBuffers.make(width: width, height: height) { context in
                    draw(index, in: context, width: width, height: height)
                }
                let buffer = try #require(drawn)
                let frame = ScreenFrame(
                    pixelBuffer: buffer,
                    capturedAt: start.addingTimeInterval(Double(index) * spacing),
                    displayID: display
                )
                await recorder.handle(CheckedFrame(frame: frame, blockedBy: nil))
            }
            await recorder.saveOpenSegments(endingAt: ended)
        }
        let registration = UUID()
        let trust = TestTrust(owners: [registration: "t3"])
        let witness: any VisualOrigin = witness ?? TestOrigin()
        let locked = VisualLocks(false)
        let asked = VisualLocks<[VisualPending]>([])
        var limits = VisualFixture.limits
        limits.wait = .milliseconds(20)
        limits.regions = regions
        let now = VisualLocks(ContinuousClock.now)
        let poll = limits.poll
        let gate = VisualGate(
            trust: trust,
            origin: witness,
            locked: { locked.value },
            limits: limits,
            onEvent: { event in
                if case .requested(let pending) = event { asked.update { $0.append(pending) } }
            },
            clock: { now.value },
            pause: { duration in
                if duration == poll { now.update { $0 += duration } }
                try await Task.sleep(for: duration)
            }
        )
        return RegionBoard(
            folder: folder,
            registration: registration,
            database: database,
            mediaKey: mediaKey,
            start: start,
            frames: try database.video.frames(
                from: start.addingTimeInterval(-1),
                to: ended.addingTimeInterval(1)
            ),
            trust: trust,
            witness: witness,
            locked: locked,
            asked: asked,
            gate: gate,
            connection: try gate.attest(
                VisualFixture.evidence(registration: registration, observedAt: now.value)
            ).get(),
            now: now
        )
    }

    var origin: TestOrigin {
        get throws { try #require(witness as? TestOrigin) }
    }

    func queries() -> RecallQueries {
        RecallQueries(
            database: database,
            searcher: ServiceSearch(database: database, engine: nil),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder,
            mediaFiles: VisualFixture.media(folder, mediaKey)
        )
    }

    func server(release: VisualRelease? = .whole) -> VisualRelay {
        let channel = VisualChannel(gate: gate, connection: connection)
        return VisualRelay(
            server: MCPServer(queries: queries(), visual: channel),
            channel: channel,
            release: release
        )
    }

    func at(_ seconds: TimeInterval) -> String {
        VisualTool.stamp(start.addingTimeInterval(seconds))
    }

    func expectNoOffer(_ server: any VisualEndpoint, _ arguments: [String: Any]) async throws {
        let reply = try await screenImage(server, arguments)
        #expect(reply.isUnavailable)
        #expect(reply.request == nil)
        #expect(reply.images.isEmpty)
    }

    func emptyAttempt(at seconds: TimeInterval = 2, display: UInt32 = 1) throws -> VisualPending {
        let region = try #require(VisualRegion(Self.region))
        return try #require(
            gate.request(
                .instant(start.addingTimeInterval(seconds)),
                display: display,
                candidates: [],
                region: region,
                reservation: gate.reserve(on: connection)
            )
        )
    }

    func ask(_ server: any VisualEndpoint, _ arguments: [String: Any]) async throws
        -> VisualPending
    {
        let reply = try await screenImage(server, arguments)
        #expect(reply.isAwaiting)
        let request = try #require(reply.request)
        func found() -> VisualPending? {
            asked.value.last { $0.attempt.uuidString == request }
        }
        for _ in 0..<400 where found() == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pending = found()
        return try #require(pending)
    }

    func preview(_ pending: VisualPending, region: VisualRegion?) async throws -> Result<
        VisualStill, VisualWithheld
    > {
        await queries().visualPreview(
            frameID: try #require(pending.candidates.first),
            region: region,
            origin: witness
        )
    }

    func approve(_ pending: VisualPending, _ still: VisualApprovedStill) -> VisualApproveOutcome {
        gate.approve(
            attempt: pending.attempt,
            submission: UUID(),
            recipient: pending.recipient,
            stills: [still]
        )
    }

    func fetch(_ server: any VisualEndpoint, _ pending: VisualPending) async throws
        -> VisualReply
    {
        try await screenImage(server, ["request": pending.attempt.uuidString])
    }

    func part(_ arguments: [String: Any]) async throws -> (
        pending: VisualPending, still: VisualStill, reply: VisualReply
    ) {
        let server = server()
        let pending = try await ask(server, arguments)
        let still = try await preview(pending, region: pending.region).get()
        #expect(recorded(approve(pending, VisualApprovedStill(still))))
        return (pending, still, try await fetch(server, pending))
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
