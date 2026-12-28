import AVFoundation
import RecallStorage
import Testing
import UniformTypeIdentifiers

@testable import RecallScreen

private final class TestMoviePieces: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func assetWriter(
        _ writer: AVAssetWriter,
        didOutputSegmentData data: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) {
        lock.withLock { bytes.append(data) }
    }

    var movie: Data { lock.withLock { bytes } }
}

private func recordMarkerMovie(
    _ test: VisualTestFolder,
    scale: CMTimeScale?,
    offsets: [TimeInterval]
) async throws -> [FrameRecord] {
    let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
    writer.outputFileTypeProfile = .mpeg4AppleHLS
    writer.preferredOutputSegmentInterval = CMTime(value: 60_000, timescale: 1000)
    writer.initialSegmentStartTime = .zero
    let pieces = TestMoviePieces()
    writer.delegate = pieces
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 320, AVVideoHeightKey: 192,
            AVVideoCompressionPropertiesKey: [
                AVVideoQualityKey: 0.6, AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: 30.0,
            ],
        ]
    )
    if let scale { input.mediaTimeScale = scale }
    input.expectsMediaDataInRealTime = true
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: nil
    )
    writer.add(input)
    try #require(writer.startWriting())
    defer {
        if writer.status == .writing { writer.cancelWriting() }
    }
    writer.startSession(atSourceTime: .zero)
    var frames: [KeptFrame] = []
    for (index, offset) in offsets.enumerated() {
        let frame =
            try scale == nil
            ? ordinalFrame(index, at: offset)
            : squareFrame(x: 100 * (index % 3), at: offset)
        let elapsed = frame.capturedAt.timeIntervalSince(moment(0))
        let legacy = scale == nil || scale == 600
        let milliseconds = legacy ? Int(elapsed * 1000) : Int((elapsed * 1000).rounded())
        let pts =
            legacy
            ? CMTime(seconds: elapsed, preferredTimescale: 1000)
            : CMTime(value: Int64(milliseconds), timescale: 1000)
        for _ in 0..<200 where !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(input.isReadyForMoreMediaData)
        try #require(adaptor.append(frame.pixelBuffer, withPresentationTime: pts))
        frames.append(KeptFrame(capturedAt: frame.capturedAt, offsetMilliseconds: milliseconds))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 14_000, timescale: 1000))
    await writer.finishWriting()
    try #require(writer.status == .completed)
    let database = test.context.database
    let saver = SegmentSaver(database: database, mediaFiles: test.context.mediaFiles)
    try saver.save(
        ClosedSegment(
            displayID: 1,
            startedAt: moment(0),
            endedAt: moment(14),
            width: 320,
            height: 192,
            movie: pieces.movie,
            frames: frames
        )
    )
    let rows = try database.video.frames(from: moment(0), to: moment(14))
    try #require(rows.count == offsets.count)
    return rows
}

private func verifyMarker(_ image: CGImage, index: Int) throws {
    let bitmap = try #require(
        CGContext(
            data: nil,
            width: 320,
            height: 192,
            bitsPerComponent: 8,
            bytesPerRow: 320,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
    )
    bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 192))
    let pixels = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
    withExtendedLifetime(bitmap) {
        for slot in 0..<3 {
            let value = pixels[96 * 320 + slot * 100 + 48]
            #expect(slot == index % 3 ? value < 60 : value > 190)
        }
    }
}

@Test func exactFrameRejectsInconsistentClocks() throws {
    for (ms, seconds, scale) in [
        (-1, 0.0, 600), (Int.max, 1, 600), (100, 0.102, 600),
        (100, 0.0995, 600), (100, 0.1008, 1000), (100, 0.1, 900),
        (0, -0.000_000_119, 1000), (0, -0.000_002, 1000), (0, 0.000_502, 1000),
        (1, -0.000_000_119, 1000),
    ] {
        #expect(throws: FrameReaderError.unverifiedFrame) {
            try ExactFrameImage.position(milliseconds: ms, elapsed: seconds, scale: Int32(scale))
        }
    }
}

private func ordinalFrame(_ index: Int, at offset: TimeInterval) throws -> ScreenFrame {
    let buffer = PixelBuffers.make(width: 320, height: 192) { context in
        context.setFillColor(gray: 0, alpha: 1)
        for bit in 0..<6 where index & (1 << bit) != 0 {
            context.fill(CGRect(x: 40 + bit * 40, y: 32, width: 40, height: 128))
        }
        context.fill(CGRect(x: 0, y: 32, width: 40, height: 128))
    }
    return ScreenFrame(pixelBuffer: try #require(buffer), capturedAt: moment(offset), displayID: 1)
}

private func verifyOrdinal(_ row: UnsafeRawPointer, index: Int) {
    for column in 0..<8 {
        let dark = column == 0 || (column < 7 && index & (1 << (column - 1)) != 0)
        let value = row.load(fromByteOffset: column * 40 + 20, as: UInt8.self)
        #expect(dark ? value < 60 : value > 190)
    }
}

private func originalSampleTimes(_ url: URL, count: Int) async throws -> [CMTime] {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try #require(tracks.first)
    let scale = try await track.load(.naturalTimeScale)
    try #require(scale == 600)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: PixelFormat.screen]
    )
    output.alwaysCopiesSampleData = false
    try #require(reader.canAdd(output))
    reader.add(output)
    try #require(reader.startReading())
    defer {
        if reader.status == .reading { reader.cancelReading() }
    }
    var times: [CMTime] = []
    func nextTime() throws -> CMTime? {
        guard let sample = output.copyNextSampleBuffer() else { return nil }
        try #require(times.count < count)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        try #require(pts.isNumeric)
        if let last = times.last { try #require(pts > last) }
        let buffer = try #require(CMSampleBufferGetImageBuffer(sample))
        try #require(CVPixelBufferGetPixelFormatType(buffer) == PixelFormat.screen)
        try #require(CVPixelBufferGetWidth(buffer) == 320 && CVPixelBufferGetHeight(buffer) == 192)
        try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        verifyOrdinal(
            y.advanced(by: 96 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)),
            index: times.count
        )
        return pts
    }
    while let pts = try autoreleasepool(invoking: nextTime) {
        times.append(pts)
    }
    let status = reader.status
    let error = reader.error as NSError?
    let domain = error.map { $0.domain == AVFoundationErrorDomain ? "AVFoundation" : "other" }
    let failure = (domain ?? "none") + " code " + String(error?.code ?? 0)
    try #require(
        status == .completed,
        "Reader status \(status.rawValue) after \(times.count)/\(count) frames, error \(failure)"
    )
    try #require(times.count == count)
    return times
}

@Suite(.serialized) struct LegacyFrameTests {
    @Test func blockingFrameReadsLeaveTheCooperativePoolAvailable() async throws {
        let worker = FrameSampleWorker()
        let key = DispatchSpecificKey<Bool>()
        worker.queue.setSpecific(key: key, value: true)
        let release = DispatchSemaphore(value: 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let read = Task {
            defer { signal.finish() }
            try await worker.read(()) { _ in
                #expect(DispatchQueue.getSpecific(key: key) == true)
                signal.yield()
                #expect(release.wait(timeout: .now() + 5) == .success)
            }
        }
        for await _ in started { break }
        read.cancel()
        release.signal()
        await #expect(throws: CancellationError.self) { try await read.value }
    }

    @Test(.serialized, .timeLimit(.minutes(1)), arguments: [Int32(600), Int32(1000)])
    func exactImageUsesVerifiedSampleTime(scale: Int32) async throws {
        let test = try VisualTestFolder()
        defer { try? FileManager.default.removeItem(at: test.folder) }
        let database = test.context.database
        let rows = try await recordMarkerMovie(
            test,
            scale: scale,
            offsets: [0, 2, 4.00125, 6.00275, 8.003625, 10.004875, 12.125]
        )
        let expected =
            scale == 600
            ? [0, 2000, 4001, 6002, 8003, 10004, 12125]
            : [0, 2000, 4001, 6003, 8004, 10005, 12125]
        #expect(rows.map(\.offsetMilliseconds) == expected)
        let reader = FrameReader(database: database, files: try test.files())
        for (index, row) in rows.enumerated() {
            let id = try #require(row.id)
            let stored = try #require(try database.video.frame(id: id))
            try verifyMarker(try await reader.image(of: stored), index: index)
        }
        #expect(try database.video.frames(from: moment(0), to: moment(14)) == rows)
        var mismatch = rows[1]
        mismatch.displayID = 2
        await #expect(throws: FrameReaderError.displayMismatch) {
            _ = try await reader.image(of: mismatch)
        }
        let absent = try database.video.insertFrame(
            FrameRecord(
                capturedAt: moment(3),
                displayID: 1,
                videoSegmentID: rows[0].videoSegmentID,
                offsetMilliseconds: 3000
            )
        )
        await #expect(throws: FrameReaderError.unverifiedFrame) {
            _ = try await reader.image(of: absent)
        }
        _ = try database.video.insertFrame(rows[2])
        await #expect(throws: FrameReaderError.unverifiedFrame) {
            _ = try await reader.image(of: rows[2])
        }
        _ = try database.video.deleteFrames(from: moment(6), to: moment(7))
        await #expect(throws: FrameReaderError.unverifiedFrame) {
            _ = try await reader.image(of: rows[3])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func legacyFrameRejectsAnAdjacentSampleEvenWithoutItsRow() async throws {
        let test = try VisualTestFolder()
        defer { try? FileManager.default.removeItem(at: test.folder) }
        let database = test.context.database
        let rows = try await recordMarkerMovie(test, scale: 600, offsets: [0, 2, 2.00225])
        let removed = try database.video.deleteFrames(from: moment(2.001), to: moment(3))
        try #require(removed == 1)
        let reader = FrameReader(database: database, files: try test.files())
        await #expect(throws: FrameReaderError.unverifiedFrame) {
            _ = try await reader.image(of: rows[1])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func originalWriterRecoversEachFractionalFrameByOrdinal() async throws {
        let test = try VisualTestFolder()
        defer { try? FileManager.default.removeItem(at: test.folder) }
        var offsets = [0.0, 6.00275, 8.003625]
        var slot = 1
        for fraction in [1, 166, 167, 249, 499, 501, 751, 833, 834, 999] {
            for millisecond in 0..<5 {
                if slot == 24 || slot == 32 { slot += 1 }
                let micros = millisecond * 1000 + fraction
                offsets.append(Double(slot) / 4 + Double(micros) / 1_000_000)
                slot += 1
            }
        }
        offsets.sort()
        let rows = try await recordMarkerMovie(test, scale: nil, offsets: offsets)
        try #require(rows.count == 53)
        let database = test.context.database
        let segment = try #require(try database.video.segment(id: rows[0].videoSegmentID))
        let files = try test.files()
        let movie = try files.decryptToTemporaryFile(segment.file)
        defer { try? FileManager.default.removeItem(at: movie) }
        let times = try await originalSampleTimes(movie, count: rows.count)
        let cache = DecryptedSegmentCache()
        let reader = FrameReader(database: database, files: files, cache: cache)
        do {
            for (index, row) in rows.enumerated() {
                let id = try #require(row.id)
                let stored = try #require(try database.video.frame(id: id))
                let elapsed = stored.capturedAt.timeIntervalSince(segment.startedAt)
                let candidate = try ExactFrameImage.position(
                    milliseconds: stored.offsetMilliseconds,
                    elapsed: elapsed,
                    scale: 600
                )
                let actual = times[index]
                let agrees = CMTimeCompare(candidate, actual) == 0
                #expect(
                    agrees,
                    "Ordinal \(index) expected \(candidate.value), read \(actual.value)"
                )
                if !agrees {
                    await #expect(throws: FrameReaderError.unverifiedFrame) {
                        _ = try await reader.image(of: stored)
                    }
                    continue
                }
                let image = try await reader.image(of: stored)
                let bitmap = try #require(
                    CGContext(
                        data: nil,
                        width: 320,
                        height: 192,
                        bitsPerComponent: 8,
                        bytesPerRow: 320,
                        space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.none.rawValue
                    )
                )
                bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 192))
                let data = try #require(bitmap.data)
                withExtendedLifetime(bitmap) {
                    verifyOrdinal(data.advanced(by: 96 * 320), index: index)
                }
            }
        } catch {
            await cache.deleteAll()
            throw error
        }
        await cache.deleteAll()
    }
}
