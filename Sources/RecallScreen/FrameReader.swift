import AVFoundation
import ImageIO
import RecallStorage
import UniformTypeIdentifiers

public struct FrameReader: Sendable {
    private let database: RecallDatabase
    private let files: EncryptedFileStore
    private let cache: DecryptedSegmentCache?

    public init(
        database: RecallDatabase,
        files: EncryptedFileStore,
        cache: DecryptedSegmentCache? = nil
    ) {
        self.database = database
        self.files = files
        self.cache = cache
    }

    public func frame(nearest date: Date, displayID: UInt32? = nil) throws -> FrameRecord? {
        try database.video.frame(nearest: date, displayID: displayID)
    }

    public func image(of frame: FrameRecord) async throws -> CGImage {
        guard let segment = try database.video.segment(id: frame.videoSegmentID) else {
            throw FrameReaderError.segmentMissing(frame.videoSegmentID)
        }
        try ExactFrameImage.validate(frame, segment: segment, database: database)
        guard let cache else {
            let plainURL = try files.decryptToTemporaryFile(segment.file)
            defer { try? FileManager.default.removeItem(at: plainURL) }
            return try await image(of: frame, segment: segment, in: plainURL)
        }
        let lease = await cache.acquire(segment.file, from: files)
        do {
            let plainURL = try await lease.plaintext.value
            let image = try await self.image(of: frame, segment: segment, in: plainURL)
            await cache.release(lease, failed: false)
            return image
        } catch {
            await cache.release(lease, failed: true)
            throw error
        }
    }

    private func image(of frame: FrameRecord, segment: VideoSegment, in url: URL) async throws
        -> CGImage
    {
        let image = try await ExactFrameImage.image(
            in: AVURLAsset(url: url),
            milliseconds: frame.offsetMilliseconds,
            elapsed: frame.capturedAt.timeIntervalSince(segment.startedAt)
        )
        guard try database.video.segment(id: frame.videoSegmentID) == segment else {
            throw FrameReaderError.unverifiedFrame
        }
        try ExactFrameImage.validate(frame, segment: segment, database: database)
        return image
    }

    package static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data as CFMutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else {
            throw FrameReaderError.couldNotEncode
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw FrameReaderError.couldNotEncode
        }
        return data as Data
    }

    package static func write(_ png: Data, to url: URL) throws {
        do {
            try png.write(to: url, options: .atomic)
        } catch {
            throw FrameReaderError.couldNotWrite(url.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum FrameReaderError: Error, Equatable, CustomStringConvertible {
    case segmentMissing(Int64)
    case displayMismatch
    case unverifiedFrame
    case couldNotEncode
    case couldNotWrite(String)

    public var description: String {
        switch self {
        case .segmentMissing(let id): "video segment \(id) is missing"
        case .displayMismatch: "frame and video segment belong to different displays"
        case .unverifiedFrame: "could not verify the exact video frame"
        case .couldNotEncode: "could not make the PNG"
        case .couldNotWrite(let path): "could not write \(path)"
        }
    }
}
