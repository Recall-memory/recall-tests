import AVFoundation
import ArgumentParser
import CoreVideo
import Foundation
import ImageIO
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct SavedMovie {
    var display: UInt32
    var startedAt: Date
    var isLocal: Bool
    var rows = 0
    var bytes: () throws -> Data
}

struct PictureColors {
    var red = 0
    var magenta = 0
    var blue = 0
    var tiles = 0
    var all = 0

    static let tile = 10

    init(_ buffer: CVPixelBuffer, step: Int = 2) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let columns = CVPixelBufferGetWidth(buffer) / step
        let rows = CVPixelBufferGetHeight(buffer) / step
        let across = columns / Self.tile
        var green = [Int](repeating: 0, count: max(1, across))
        for row in 0..<rows {
            let line = pixels + row * step * stride
            for column in 0..<columns {
                let pixel = line + column * step * 4
                let (b, g, r) = (pixel[0], pixel[1], pixel[2])
                all += 1
                if g < 120, r > 160 {
                    if b > 160 { magenta += 1 } else if b < 110 { red += 1 }
                } else if b > 160, r < 120, g < 120 {
                    blue += 1
                } else if g > 150, r < 120, b < 120, column / Self.tile < across {
                    green[column / Self.tile] += 1
                }
            }
            if row % Self.tile == Self.tile - 1 {
                tiles += green.filter { $0 >= Self.tile * Self.tile * 8 / 10 }.count
                green = [Int](repeating: 0, count: max(1, across))
            }
        }
    }

    func share(_ count: Int) -> Double { all > 0 ? Double(count) * 100 / Double(all) : 0 }
}

struct PictureSquaresCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "picture-squares")

    @Argument var file: String

    func run() throws {
        var made: CVPixelBuffer?
        guard
            let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            CVPixelBufferCreate(
                nil,
                image.width,
                image.height,
                kCVPixelFormatType_32BGRA,
                nil,
                &made
            ) == kCVReturnSuccess,
            let buffer = made
        else { throw ValidationError("The picture can't be read.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        print("SQUARES \(PictureColors(buffer).tiles)")
    }
}

struct PictureColorsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "picture-colors")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double
    @Argument var words: [String]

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
        var movies: [String: SavedMovie] = [:]
        for frame in try database.video.frames(from: start, to: end) {
            guard let segment = try database.video.segment(id: frame.videoSegmentID) else {
                throw ValidationError("A video is gone.")
            }
            let file = segment.file
            var movie =
                movies[file]
                ?? SavedMovie(
                    display: frame.displayID,
                    startedAt: segment.startedAt,
                    isLocal: false
                ) {
                    try files.store().read(file)
                }
            movie.rows += 1
            movies[file] = movie
        }
        for frame in try coverage.localOnlyFrames(from: start, to: end) {
            let (file, sealed) = (frame.movie.file, frame.movie.sealedSHA256)
            var movie =
                movies[file]
                ?? SavedMovie(
                    display: frame.displayID,
                    startedAt: frame.movie.startedAt,
                    isLocal: true
                ) { try coverage.movieStore().read(file, sealedSHA256: sealed) }
            movie.rows += 1
            movies[file] = movie
        }
        for movie in movies.values.sorted(by: { $0.startedAt < $1.startedAt }) {
            let shown = try look(at: movie)
            print(
                "MOVIE \(movie.display) \(movie.isLocal ? "local" : "ordinary") \(movie.rows) \(shown)"
            )
        }
        let moments = try database.moments.moments(from: start, to: end)
        for word in words {
            let count = moments.filter {
                [$0.windowTitle, $0.text, $0.appName, $0.url ?? ""].contains {
                    $0.localizedCaseInsensitiveContains(word)
                }
            }.count
            print("WORD \(word) \(count)")
        }
        print("ALL READ \(movies.count)")
    }

    private func look(at movie: SavedMovie) throws -> Int {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try movie.bytes().write(to: file)
        let began = movie.startedAt.timeIntervalSince1970
        let title = "\(movie.display) \(movie.isLocal ? "local" : "ordinary")"
        return try RunLoopWait.run {
            try await Self.lookThrough(file, began: began, title: title)
        }
    }

    private static func lookThrough(
        _ file: URL,
        began: Double,
        title: String
    ) async throws -> Int {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ValidationError("A video has no track.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )
        reader.add(output)
        guard reader.startReading() else { throw ValidationError("A video can't be read.") }
        var shown = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            shown += 1
            let colors = PictureColors(buffer)
            let at = began + CMSampleBufferGetPresentationTimeStamp(sample).seconds
            print(
                "SEEN \(title) \(at)",
                colors.share(colors.red),
                colors.share(colors.magenta),
                colors.share(colors.blue),
                colors.tiles
            )
        }
        guard reader.status == .completed else { throw ValidationError("A video ends early.") }
        return shown
    }
}
