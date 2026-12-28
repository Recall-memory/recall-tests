import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private func brightness(of image: CGImage, x: Int, y: Int) throws -> Int {
    var pixel = [UInt8](repeating: 0, count: 1)
    let context = try #require(
        CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
    )
    context.draw(
        image,
        in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height)
    )
    return Int(pixel[0])
}

@Test func aSavedFrameComesBackAsTheSamePicture() async throws {
    let test = try VisualTestFolder()
    defer { try? FileManager.default.removeItem(at: test.folder) }
    let frames = FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow()
    )
    for step in 0..<3 {
        await frames.handle(squareFrame(x: step * 100, at: Double(step) * 2))
    }
    await frames.saveOpenSegments(endingAt: moment(6))

    let reader = FrameReader(database: test.context.database, files: try test.files())
    let frame = try #require(try reader.frame(nearest: moment(2.4)))
    #expect(frame.capturedAt == moment(2))

    let image = try await reader.image(of: frame)
    #expect(image.width == 320 && image.height == 192)
    #expect(try brightness(of: image, x: 150, y: 100) < 60)
    #expect(try brightness(of: image, x: 30, y: 100) > 190)
    #expect(try brightness(of: image, x: 250, y: 100) > 190)

    let playback = try test.files().playbackFolder
    #expect(playback.path.hasPrefix(test.folder.path))
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: playback.path)) ?? []
    #expect(!leftovers.contains { $0.hasSuffix(".mp4") })
}

@Test func aFrameIsWrittenAsAPrivatePNG() throws {
    let test = try VisualTestFolder()
    let context = try #require(
        CGContext(
            data: nil,
            width: 64,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
    )
    let image = try #require(context.makeImage())
    let output = test.folder.appendingPathComponent("frame.png")

    try FrameReader.write(FrameReader.png(image), to: output)

    let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let header = try Data(contentsOf: output).prefix(4)
    #expect(header == Data([0x89, 0x50, 0x4E, 0x47]))
}

@Test func framesInOneSegmentShareOneDecryptedCopy() async throws {
    let test = try VisualTestFolder()
    defer { try? FileManager.default.removeItem(at: test.folder) }
    let frames = FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow()
    )
    for step in 0..<3 {
        await frames.handle(squareFrame(x: step * 100, at: Double(step) * 2))
    }
    await frames.saveOpenSegments(endingAt: moment(6))

    let cache = DecryptedSegmentCache()
    let reader = FrameReader(
        database: test.context.database,
        files: try test.files(),
        cache: cache
    )
    let first = try #require(try reader.frame(nearest: moment(0)))
    let last = try #require(try reader.frame(nearest: moment(4)))
    #expect(first.videoSegmentID == last.videoSegmentID)

    async let one = reader.image(of: first).width
    async let two = reader.image(of: last).width
    let widths = try await [one, two]
    #expect(widths == [320, 320])
    #expect(try await reader.image(of: first).width == 320)

    let playback = try test.files().playbackFolder
    func plaintextFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: playback.path)) ?? []
        return names.filter { $0.hasSuffix(".mp4") }
    }
    #expect(plaintextFiles().count == 1)
    #expect(await cache.plaintextCount == 1)

    await cache.clear()
    #expect(plaintextFiles().isEmpty)
    #expect(await cache.plaintextCount == 0)
}

@Test func aDecryptedSegmentIsDeletedOnceNobodyReadsIt() async throws {
    let test = try VisualTestFolder()
    defer { try? FileManager.default.removeItem(at: test.folder) }
    let frames = FrameRecorder(
        context: test.context,
        source: FakeFrameSource(),
        frontWindow: FakeFrontWindow()
    )
    await frames.handle(squareFrame(x: 0, at: 0))
    await frames.saveOpenSegments(endingAt: moment(2))

    let cache = DecryptedSegmentCache(idleLifetime: .milliseconds(50))
    let reader = FrameReader(
        database: test.context.database,
        files: try test.files(),
        cache: cache
    )
    let frame = try #require(try reader.frame(nearest: moment(0)))
    #expect(try await reader.image(of: frame).width == 320)

    let deadline = Date().addingTimeInterval(10)
    while await cache.plaintextCount > 0, Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await cache.plaintextCount == 0)
}

private struct EncryptedSegments {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-segment-cache-tests-\(UUID().uuidString)")
    let store: EncryptedFileStore

    init() throws {
        store = try EncryptedFileStore(
            dataDirectory: folder,
            key: DatabaseKey.random(),
            playbackFolder: folder.appendingPathComponent("playback")
        )
    }

    func segment(_ name: String) throws -> String {
        let path = "media/video/\(name).mp4.enc"
        try store.write(Data(repeating: 7, count: 10_000), at: path)
        return path
    }

    func plaintextFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: store.playbackFolder.path)) ?? []
    }
}

@Test func goingBackToASegmentStillBeingReadReusesItsDecryptedCopy() async throws {
    let segments = try EncryptedSegments()
    defer { try? FileManager.default.removeItem(at: segments.folder) }
    let first = try segments.segment("first")
    let second = try segments.segment("second")
    let cache = DecryptedSegmentCache()

    let slowRead = await cache.acquire(first, from: segments.store)
    let firstCopy = try await slowRead.plaintext.value
    let other = await cache.acquire(second, from: segments.store)
    _ = try await other.plaintext.value
    let back = await cache.acquire(first, from: segments.store)

    #expect(try await back.plaintext.value == firstCopy)
    #expect(segments.plaintextFiles().count == 2)
    await cache.release(other, failed: false)
    #expect(segments.plaintextFiles() == [firstCopy.lastPathComponent])
    await cache.release(slowRead, failed: false)
    await cache.release(back, failed: false)
    await cache.clear()
    #expect(segments.plaintextFiles().isEmpty)
}

@Test func aSegmentWhoseReadFailedIsDecryptedAgain() async throws {
    let segments = try EncryptedSegments()
    defer { try? FileManager.default.removeItem(at: segments.folder) }
    let first = try segments.segment("first")
    let second = try segments.segment("second")
    let cache = DecryptedSegmentCache()

    let failing = await cache.acquire(first, from: segments.store)
    let stillReading = await cache.acquire(first, from: segments.store)
    let brokenCopy = try await failing.plaintext.value
    await cache.release(failing, failed: true)
    let other = await cache.acquire(second, from: segments.store)
    await cache.release(other, failed: false)
    let retry = await cache.acquire(first, from: segments.store)

    #expect(try await retry.plaintext.value != brokenCopy)
    await cache.release(stillReading, failed: false)
    #expect(!FileManager.default.fileExists(atPath: brokenCopy.path))
    await cache.release(retry, failed: false)
    await cache.clear()
    #expect(segments.plaintextFiles().isEmpty)
}

@Test func deletingAllRemovesSegmentsStillBeingRead() async throws {
    let segments = try EncryptedSegments()
    defer { try? FileManager.default.removeItem(at: segments.folder) }
    let first = try segments.segment("first")
    let second = try segments.segment("second")
    let cache = DecryptedSegmentCache()
    let old = await cache.acquire(first, from: segments.store)
    _ = try await old.plaintext.value
    let current = await cache.acquire(second, from: segments.store)
    _ = try await current.plaintext.value
    #expect(segments.plaintextFiles().count == 2)

    await cache.deleteAll()

    #expect(segments.plaintextFiles().isEmpty)
    #expect(await cache.plaintextCount == 0)
    await cache.release(old, failed: false)
    await cache.release(current, failed: true)
    #expect(await cache.plaintextCount == 0)
}
