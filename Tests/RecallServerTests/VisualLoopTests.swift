import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen
@testable import RecallServer

private enum LoopFailure: Error {
    case directory, input, output, aborted, timeout, capture, request(Int), response(Int), fixture
}

private struct ImageExchange {
    let folder: Int32
    let deadline = ContinuousClock.now + .seconds(90)

    init() throws {
        guard let path = ProcessInfo.processInfo.environment["RECALL_GENERATED_IMAGE_LOOP"],
            let match = path.wholeMatch(of: #/(/private/tmp/recall-loop-[0-9a-f]{16})/exchange/#)
        else { throw LoopFailure.directory }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let parent = open(String(match.1), flags)
        guard parent >= 0 else { throw LoopFailure.directory }
        defer { close(parent) }
        guard Self.isPrivate(parent) else { throw LoopFailure.directory }
        let fd = openat(parent, "exchange", flags)
        guard fd >= 0 else { throw LoopFailure.directory }
        guard Self.isPrivate(fd), Self.isFresh(fd) else {
            close(fd)
            throw LoopFailure.directory
        }
        folder = fd
    }

    private static func isPrivate(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o700
    }

    private static func isFresh(_ fd: Int32) -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { return false }
        guard let entries = fdopendir(copy) else {
            close(copy)
            return false
        }
        defer { closedir(entries) }
        var expected: Set<String> = ["first.jpg", "middle.jpg", "last.jpg"]
        errno = 0
        while let entry = readdir(entries) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != "." && name != ".." && expected.remove(name) == nil { return false }
            errno = 0
        }
        return errno == 0 && expected.isEmpty
    }

    func check() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw LoopFailure.timeout }
        var info = stat()
        guard fstatat(folder, "abort", &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT
        else { throw LoopFailure.aborted }
    }

    private func read(_ name: String, limit: Int) throws -> Data? {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw LoopFailure.input
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600, info.st_nlink == 1,
            info.st_size > 0, info.st_size <= off_t(limit)
        else { throw LoopFailure.input }
        var data = Data(count: Int(info.st_size) + 1)
        let count = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return Darwin.read(fd, base, buffer.count)
        }
        guard count == Int(info.st_size) else { throw LoopFailure.input }
        data.removeLast()
        return data
    }

    func image(_ name: String) throws -> CGImage {
        guard let data = try read(name, limit: 4 * 1024 * 1024),
            data.starts(with: [0xff, 0xd8]), data.suffix(2).elementsEqual([0xff, 0xd9]),
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetType(source) as String? == "public.jpeg",
            CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            props[kCGImagePropertyPixelWidth] as? Int == 960,
            props[kCGImagePropertyPixelHeight] as? Int == 600,
            (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            image.width == 960, image.height == 600
        else { throw LoopFailure.input }
        return image
    }

    func request(_ index: Int) async throws -> Data {
        while ContinuousClock.now < deadline {
            try check()
            var info = stat()
            for later in (index + 1)...11 {
                let name = "request-\(later).json"
                guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT
                else { throw LoopFailure.request(index) }
            }
            if let data = try read("request-\(index).json", limit: 4096) { return data }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw LoopFailure.timeout
    }

    func publish(_ data: Data, as name: String) throws {
        try check()
        let temp = ".\(UUID().uuidString)"
        let fd = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LoopFailure.output }
        defer { unlinkat(folder, temp, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        try check()
        let flags = UInt32(RENAME_EXCL) | UInt32(RENAME_NOFOLLOW_ANY)
        guard renameatx_np(folder, temp, folder, name, flags) == 0
        else { throw LoopFailure.output }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RECALL_GENERATED_IMAGE_LOOP"] != nil))
func exerciseGeneratedImageLoop() async throws {
    do {
        let exchange = try ImageExchange()
        defer { close(exchange.folder) }
        let first = try exchange.image("first.jpg")
        let middle = try exchange.image("middle.jpg")
        let last = try exchange.image("last.jpg")
        let fixture = try await VisualFixture.make(frames: 0, client: "codex") { start in
            [VisualFixture.moment(at: start - 1, until: start + 32)]
        }
        defer {
            if fixture.hasPlaintextMedia { Issue.record("Plaintext playback remained") }
            fixture.remove()
            if FileManager.default.fileExists(atPath: fixture.folder.path) {
                Issue.record("Fixture cleanup failed")
            }
        }
        let interval = (fixture.start + 1)...(fixture.start + 27)
        try await recordLoop(fixture, exchange, first, middle, last, interval)
        try await checkStoredVideo(fixture)
        try await serveLoop(fixture, exchange, interval)
        let files = try FileManager.default.subpathsOfDirectory(atPath: fixture.folder.path)
        let plaintext = ["mp4", "mov", "jpg", "jpeg", "png"]
        guard files.contains(where: { $0.hasSuffix(".mp4.enc") }),
            !files.contains(where: {
                plaintext.contains(($0 as NSString).pathExtension.lowercased())
            })
        else { throw LoopFailure.fixture }
    } catch let failure as LoopFailure {
        throw failure
    } catch {
        throw LoopFailure.fixture
    }
}

private func recordLoop(
    _ fixture: VisualFixture,
    _ exchange: ImageExchange,
    _ first: CGImage,
    _ middle: CGImage,
    _ last: CGImage,
    _ interval: ClosedRange<Date>
) async throws {
    let context = CaptureContext(
        config: RecallConfig(dataDirectory: fixture.folder),
        hardware: .heavy,
        database: fixture.database,
        mediaFiles: VisualFixture.media(fixture.folder, fixture.mediaKey)
    )
    let recorder = FrameRecorder(
        context: context,
        source: SilentFrameSource(),
        frontWindow: NoFrontWindowCheck(),
        now: { [start = fixture.start] in start + 31 }
    )
    var state = RecordingState()
    state.visualTrial = VisualTrial(steadySampling: true)
    await recorder.apply(state)
    let screen = CGRect(x: 0, y: 0, width: 960, height: 600)
    let window = OnScreenWindow(windowID: 1, processID: 10, title: "Canvas", frame: screen)
    let plan = CaptureFilterPlan.make(
        apps: [ScreenApp(processID: 10, bundleID: VisualFixture.bundleID)],
        windows: [ScreenWindow(windowID: 1, processID: 10, title: "Canvas", frame: screen)],
        exclusions: .defaults,
        ownProcessID: 11,
        recordingEvidence: true
    )
    let clock = ContinuousClock.now
    let flow = FrameFlow(
        maxFramesPerSecond: 1,
        displays: 1,
        exclusions: .defaults,
        ledger: FrameLedger(),
        listWindows: { [window] in [window] },
        now: { clock + .seconds(30) }
    )
    do {
        try await recorder.start()
        await flow.started(plan: plan, displays: [1])
        for index in 0..<28 {
            try exchange.check()
            guard
                let buffer = PixelBuffers.make(
                    width: 960,
                    height: 600,
                    draw: { canvas in
                        canvas.draw(index < 9 ? first : index < 19 ? middle : last, in: screen)
                    }
                )
            else { throw LoopFailure.capture }
            let frame = ScreenFrame(
                pixelBuffer: buffer,
                capturedAt: fixture.start + Double(index) + 0.1234,
                displayID: 1,
                heldAt: clock + .seconds(index)
            )
            _ = flow.arrived(frame, onDisplayAt: screen)
            let surveyed = await flow.surveyed(
                startedAt: frame.heldAt + .milliseconds(100),
                plan: plan,
                displays: [1]
            ) { _ in true }
            guard let kept = surveyed.released.first else { throw LoopFailure.capture }
            if !(2...7).contains(index) {
                await recorder.handle(CheckedFrame(frame: kept, blockedBy: nil))
            }
        }
        guard let save = await recorder.saveBuffered(capturedIn: [interval]) else {
            throw LoopFailure.capture
        }
        await save.value
        let rows = try fixture.database.video.frames(from: fixture.start, to: fixture.start + 28)
        guard rows.count == 22 else { throw LoopFailure.capture }
    } catch {
        await recorder.stop()
        throw error
    }
    await recorder.stop()
}

private func checkStoredVideo(_ fixture: VisualFixture) async throws {
    let files = try EncryptedFileStore(
        dataDirectory: fixture.folder,
        key: fixture.mediaKey,
        playbackFolder: fixture.folder.appendingPathComponent("inspection")
    )
    let segments = try fixture.database.video.segments(from: fixture.start, to: fixture.start + 32)
    guard segments.count == 1, let segment = segments.first else { throw LoopFailure.capture }
    let url = try files.folder.url(for: segment.file)
    let saved = try Data(contentsOf: url)
    let movie = try files.read(segment.file)
    guard saved.starts(with: Data("RCLM".utf8)),
        movie.dropFirst(4).starts(with: Data("ftyp".utf8)),
        saved.range(of: movie) == nil,
        (try? await AVURLAsset(url: url).loadTracks(withMediaType: .video))?.isEmpty != false
    else { throw LoopFailure.capture }

    let opened = try files.decryptToTemporaryFile(segment.file)
    defer {
        if unlink(opened.path) != 0 || rmdir(files.playbackFolder.path) != 0 {
            Issue.record("Inspection cleanup failed")
        }
    }
    let asset = AVURLAsset(url: opened)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    guard tracks.count == 1, let track = tracks.first else { throw LoopFailure.capture }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    guard reader.canAdd(output) else { throw LoopFailure.capture }
    reader.add(output)
    guard reader.startReading() else { throw LoopFailure.capture }
    var samples = 0
    while let buffer = output.copyNextSampleBuffer() {
        samples += CMSampleBufferGetNumSamples(buffer)
        guard samples <= 22 else { throw LoopFailure.capture }
    }
    guard reader.status == .completed, samples == 22 else { throw LoopFailure.capture }
}

private func serveLoop(
    _ fixture: VisualFixture,
    _ exchange: ImageExchange,
    _ interval: ClosedRange<Date>
) async throws {
    let gate = VisualGate(
        trust: fixture.trust,
        origin: VisualCoverageOrigin(),
        locked: { false },
        limits: VisualLimits()
    )
    fixture.trust.access.update { $0 = .full(UUID()) }
    let connection = try gate.attest(VisualFixture.evidence(registration: fixture.registration))
        .get()
    defer { gate.disconnect(connection) }
    let channel = VisualChannel(gate: gate, connection: connection)
    let relay = VisualRelay(
        server: MCPServer(queries: fixture.queries(), visual: channel),
        channel: channel,
        release: .whole
    )
    let range: JSONValue = .object([
        "since": .string(VisualTool.stamp(interval.lowerBound)),
        "until": .string(VisualTool.stamp(interval.upperBound)),
    ])
    try exchange.publish(JSONEncoder().encode(range), as: "ready.json")
    try await discover(relay, exchange, base: -2)
    var firstLookup: Date?
    var instant = interval.lowerBound - 21_600
    for (index, count) in [0, 3, 1, 0, 1, 0].enumerated() {
        let message = try await exchange.request(index)
        let id = try validateCall(message, index, range, instant)
        switch index {
        case 3:
            try fixture.configure(#"{"claudeHiddenBundleIDs":["\#(VisualFixture.bundleID)"]}"#)
        case 4:
            try fixture.configure("{}")
        case 5:
            fixture.trust.access.update { $0 = nil }
            gate.permissionChanged(registration: fixture.registration)
        default: break
        }
        guard let data = await relay.handle(message),
            let reply = try JSONDecoder().decode(JSONValue.self, from: data).objectValue,
            reply["jsonrpc"] == "2.0", reply["id"] == id,
            let result = reply["result"]?.objectValue, result["isError"] != .bool(true),
            case .array(let blocks)? = result["content"], blocks.count == count + 1,
            blocks.first?.objectValue?["type"] == "text",
            blocks.dropFirst().allSatisfy({ $0.objectValue?["type"] == "image" }),
            let text = blocks.first?.objectValue?["text"]?.stringValue,
            let note = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)).objectValue
        else { throw LoopFailure.response(index) }
        if count == 0 {
            guard
                note == [
                    "kind": "screen_stills_status", "status": "unavailable",
                    "reason": index == 5 ? "not_ready" : "no_shareable_image",
                    "note": .string(index == 5 ? VisualTool.notReady : VisualTool.unavailable),
                ]
            else { throw LoopFailure.response(index) }
        } else {
            guard case .array(let images)? = note["images"], images.count == count,
                let stamp = images.last?.objectValue?["capturedAt"]?.stringValue,
                let time = VisualTool.exactTime(stamp)
            else { throw LoopFailure.response(index) }
            if index == 1 {
                let change = fixture.start + 9
                guard let first = images.first?.objectValue?["capturedAt"]?.stringValue,
                    let start = VisualTool.exactTime(first), interval.contains(start),
                    let mid = images[1].objectValue?["capturedAt"]?.stringValue,
                    let middle = VisualTool.exactTime(mid),
                    start < change, middle >= change, middle < fixture.start + 19,
                    time >= fixture.start + 19, interval.contains(time)
                else { throw LoopFailure.response(index) }
                firstLookup = start
                instant = time
            } else if time != instant {
                throw LoopFailure.response(index)
            }
        }
        try exchange.publish(data, as: "response-\(index).json")
    }
    guard let firstLookup else { throw LoopFailure.fixture }
    fixture.trust.owners.update { $0[fixture.registration] = nil }
    gate.disconnect(connection)
    guard !gate.isRegistered(connection), gate.sessions.isEmpty,
        case .failure(.notRegistered) = gate.attest(
            VisualFixture.evidence(registration: fixture.registration)
        )
    else { throw LoopFailure.fixture }

    let replacement = UUID()
    fixture.trust.owners.update { $0[replacement] = fixture.client }
    fixture.trust.access.update { $0 = .full(UUID()) }
    let fresh = try gate.attest(VisualFixture.evidence(registration: replacement)).get()
    defer { gate.disconnect(fresh) }
    guard !gate.isRegistered(connection), gate.sessions == [fresh.recipient] else {
        throw LoopFailure.fixture
    }
    let second = VisualChannel(gate: gate, connection: fresh)
    let control = VisualRelay(
        server: MCPServer(queries: fixture.queries(), visual: second),
        channel: second,
        release: .whole
    )
    try exchange.publish(Data("{}".utf8), as: "control.json")
    try await discover(control, exchange, base: 6)
    for (index, offset) in [(8, 4.999), (9, 5.001), (10, 4.999)] {
        let message = try await exchange.request(index)
        let at = firstLookup.addingTimeInterval(offset)
        guard let time = VisualTool.exactTime(VisualTool.stamp(at)) else {
            throw LoopFailure.fixture
        }
        let id = try validateCall(message, index, range, time)
        guard let data = await control.handle(message),
            let reply = try JSONDecoder().decode(JSONValue.self, from: data).objectValue,
            reply["id"] == id, let result = reply["result"]?.objectValue,
            result["isError"] != .bool(true),
            case .array(let blocks)? = result["content"], blocks.count == (index == 9 ? 1 : 2),
            (index != 9) == (VisualTool.releasedAttempt(in: data) != nil)
        else { throw LoopFailure.response(index) }
        try exchange.publish(data, as: "response-\(index).json")
    }
}

private func discover(_ relay: VisualRelay, _ exchange: ImageExchange, base: Int) async throws {
    for (index, method) in [(base, "initialize"), (base + 1, "tools/list")] {
        let message = try await exchange.request(index)
        guard let input = try JSONDecoder().decode(JSONValue.self, from: message).objectValue,
            input["method"] == .string(method), let id = input["id"],
            let data = await relay.handle(message),
            let reply = try JSONDecoder().decode(JSONValue.self, from: data).objectValue,
            reply["id"] == id, let result = reply["result"]?.objectValue
        else { throw LoopFailure.response(index) }
        if method == "tools/list" {
            guard case .array(let tools)? = result["tools"],
                tools.filter({ $0.objectValue?["name"] == .string(VisualTool.name) }).count == 1
            else { throw LoopFailure.response(index) }
        }
        try exchange.publish(data, as: "response-\(index).json")
    }
}

private func validateCall(_ data: Data, _ index: Int, _ range: JSONValue, _ at: Date) throws
    -> JSONValue
{
    guard let fields = try JSONDecoder().decode(JSONValue.self, from: data).objectValue,
        fields.count == 4, fields["jsonrpc"] == "2.0", fields["method"] == "tools/call",
        let id = fields["id"], let params = fields["params"]?.objectValue,
        params.keys.allSatisfy({ ["name", "arguments", "_meta"].contains($0) }),
        params["_meta"] == nil || params["_meta"]?.objectValue != nil,
        params["name"] == .string(VisualTool.name), let arguments = params["arguments"]
    else { throw LoopFailure.request(index) }
    switch id {
    case .integer: break
    case .string(let value) where value.utf8.count <= 128: break
    default: throw LoopFailure.request(index)
    }
    if index == 1 {
        guard arguments == range else { throw LoopFailure.request(index) }
    } else {
        guard let fields = arguments.objectValue, fields.count == 1,
            let time = fields["at"]?.stringValue, VisualTool.exactTime(time) == at
        else { throw LoopFailure.request(index) }
    }
    return id
}
