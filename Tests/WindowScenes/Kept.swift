import AVFoundation
import ArgumentParser
import CoreGraphics
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct KeptPicture {
    var display: UInt32
    var capturedAt: Date
    var offset: Int
    var file: String
    var movieStart: Date
    var local: LocalOnlyFrame?

    var elapsed: TimeInterval { capturedAt.timeIntervalSince(movieStart) }
}

struct LoosePicture: Sendable {
    var image: CGImage
}

struct ColorShares {
    var first = 0.0
    var second = 0.0
    var firstAnywhere = 0.0
}

struct KeptPicturesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kept-pictures")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double
    @Argument var folder: String
    @Argument var firstArea: String
    @Argument var secondArea: String
    @Option var titleFrom = 0.0
    @Option var titleTo = 0.0

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let start = Date(timeIntervalSince1970: from)
        let end = Date(timeIntervalSince1970: to)
        let files = LazyMediaFiles(dataDirectory: directory, keyStore: KeychainKeyStore())
        let coverage = CoverageReader(database: database, files: files)
        var pictures: [KeptPicture] = []
        for frame in try database.video.frames(from: start, to: end) {
            guard let segment = try database.video.segment(id: frame.videoSegmentID) else {
                print("GONE \(frame.capturedAt.timeIntervalSince1970)")
                continue
            }
            pictures.append(
                KeptPicture(
                    display: frame.displayID,
                    capturedAt: frame.capturedAt,
                    offset: frame.offsetMilliseconds,
                    file: segment.file,
                    movieStart: segment.startedAt
                )
            )
        }
        for frame in try coverage.localOnlyFrames(from: start, to: end) {
            pictures.append(
                KeptPicture(
                    display: frame.displayID,
                    capturedAt: frame.capturedAt,
                    offset: frame.offsetMilliseconds,
                    file: frame.movie.file,
                    movieStart: frame.movie.startedAt,
                    local: frame
                )
            )
        }
        pictures.sort { $0.capturedAt < $1.capturedAt }
        let areas = (Self.area(firstArea), Self.area(secondArea))
        var held: (name: String, bytes: Data)?
        var written = 0
        var spare: [(name: String, image: CGImage)] = []
        for (index, picture) in pictures.enumerated() {
            let kind = picture.local == nil ? "ordinary" : "local"
            let line = "SEEN \(picture.display) \(picture.capturedAt.timeIntervalSince1970) \(kind)"
            if held?.name != picture.file {
                if let found = try? bytes(of: picture, files: files, coverage: coverage) {
                    held = (picture.file, found)
                } else {
                    held = nil
                }
            }
            guard let movie = held?.bytes else {
                print(line, "closed 0 0 0")
                continue
            }
            var way = "exact"
            var image = try? fromMemory(picture, movie: movie)
            if image == nil {
                way = "near"
                image = try? near(picture, movie: movie)
            }
            guard let image else {
                print(line, "closed 0 0 0")
                continue
            }
            let shares = Self.shares(of: image, first: areas.0, second: areas.1)
            if (titleFrom..<max(titleFrom, titleTo)).contains(picture.capturedAt.timeIntervalSince1970),
                let title = image.cropping(to: Self.titlePlace(in: image))
            {
                write(title, name: "title-\(index).png")
            }
            print(
                line,
                way,
                String(
                    format: "%.1f %.1f %.2f",
                    shares.first,
                    shares.second,
                    shares.firstAnywhere
                )
            )
            fflush(nil)
            let isOdd = shares.first > 5 || shares.firstAnywhere > 0.3 || shares.second < 50
            let name = "\(kind)-\(index).png"
            if !index.isMultiple(of: 120) {
                guard isOdd, written < 12 else {
                    if spare.count < 12 { spare.append((name, image)) }
                    continue
                }
                written += 1
            }
            write(image, name: name)
        }
        for one in spare.prefix(12 - written) { write(one.image, name: one.name) }
        print("ALL \(pictures.count)")
        fflush(nil)
    }

    private func write(_ image: CGImage, name: String) {
        let file = URL(fileURLWithPath: folder).appendingPathComponent(name)
        try? FrameReader.writePNG(image, to: file)
    }

    private static func titlePlace(in image: CGImage) -> CGRect {
        let (width, height) = (Double(image.width), Double(image.height))
        return CGRect(x: 0, y: height * 0.05, width: width * 0.92, height: height * 0.08).integral
    }

    private static func area(_ text: String) -> CGRect {
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4 else { return .zero }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    private static func shares(
        of image: CGImage,
        first: CGRect,
        second: CGRect
    ) -> ColorShares {
        let (width, height) = (480, 270)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return ColorShares() }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var (firstAll, firstHit, secondAll, secondHit, anywhere) = (0, 0, 0, 0, 0)
        for row in 0..<height {
            for column in 0..<width {
                let at = (row * width + column) * 4
                let (red, green, blue) = (bytes[at], bytes[at + 1], bytes[at + 2])
                let isFirst = red > 180 && green < 110 && blue > 180
                let isSecond = green > 140 && red < 120 && blue < 120
                let point = CGPoint(
                    x: (Double(column) + 0.5) / Double(width),
                    y: (Double(row) + 0.5) / Double(height)
                )
                if isFirst { anywhere += 1 }
                if first.contains(point) {
                    firstAll += 1
                    if isFirst { firstHit += 1 }
                }
                if second.contains(point) {
                    secondAll += 1
                    if isSecond { secondHit += 1 }
                }
            }
        }
        return ColorShares(
            first: Double(firstHit) * 100 / Double(max(1, firstAll)),
            second: Double(secondHit) * 100 / Double(max(1, secondAll)),
            firstAnywhere: Double(anywhere) * 100 / Double(width * height)
        )
    }

    private func bytes(
        of picture: KeptPicture,
        files: LazyMediaFiles,
        coverage: CoverageReader
    ) throws -> Data {
        guard let local = picture.local else { return try files.store().read(picture.file) }
        return try coverage.movieStore().read(
            picture.file,
            sealedSHA256: local.movie.sealedSHA256
        )
    }

    private func fromMemory(_ picture: KeptPicture, movie: Data) throws -> CGImage {
        let (offset, elapsed) = (picture.offset, picture.elapsed)
        return try RunLoopWait.run {
            try await MemoryMovieFrame.image(
                movie: movie,
                offsetMilliseconds: offset,
                elapsed: elapsed
            )
        }
    }

    private func near(_ picture: KeptPicture, movie: Data) throws -> CGImage {
        let offset = picture.offset
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try movie.write(to: file)
        return try RunLoopWait.run { try await MovieLook.near(file, milliseconds: offset) }.image
    }
}

enum MovieLook {
    static func near(_ file: URL, milliseconds: Int) async throws -> LoosePicture {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.requestedTimeToleranceBefore = CMTime(value: 500, timescale: 1000)
        generator.requestedTimeToleranceAfter = CMTime(value: 500, timescale: 1000)
        let time = CMTime(value: Int64(milliseconds), timescale: 1000)
        return LoosePicture(image: try await generator.image(at: time).image)
    }
}
