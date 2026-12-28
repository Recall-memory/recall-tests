import ArgumentParser
import CoreGraphics
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct SavedTimesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "saved-times")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double
    @Flag var open = false
    @Flag var colors = false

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
        var movies: [String: () throws -> Data] = [:]
        var looks: [Look] = []
        for segment in try database.video.segments(from: start, to: end) {
            let until = segment.endedAt.addingTimeInterval(1)
            let isOrdinary = try database.video.frames(from: segment.startedAt, to: until)
                .contains { $0.videoSegmentID == segment.id }
            let isLocal = try coverage.localOnlyFrames(from: segment.startedAt, to: until)
                .contains {
                    $0.displayID == segment.displayID && $0.movie.startedAt == segment.startedAt
                }
            print(
                "VIDEO",
                isOrdinary || isLocal ? "read" : "unread",
                segment.startedAt.timeIntervalSince1970,
                segment.endedAt.timeIntervalSince1970
            )
        }
        for frame in try database.video.frames(from: start, to: end) {
            print("PICTURE ordinary", frame.capturedAt.timeIntervalSince1970)
            guard let segment = try database.video.segment(id: frame.videoSegmentID) else {
                continue
            }
            movies[segment.file] = { try files.store().read(segment.file) }
            looks.append(
                Look(
                    kind: "ordinary",
                    at: frame.capturedAt,
                    file: segment.file,
                    offset: frame.offsetMilliseconds,
                    began: segment.startedAt
                )
            )
        }
        for frame in try coverage.localOnlyFrames(from: start, to: end) {
            print("PICTURE local", frame.capturedAt.timeIntervalSince1970)
            movies[frame.movie.file] = {
                try coverage.movieStore().read(
                    frame.movie.file,
                    sealedSHA256: frame.movie.sealedSHA256
                )
            }
            looks.append(
                Look(
                    kind: "local",
                    at: frame.capturedAt,
                    file: frame.movie.file,
                    offset: frame.offsetMilliseconds,
                    began: frame.movie.startedAt
                )
            )
        }
        for moment in try database.moments.moments(from: start, to: end) {
            let updated = moment.updatedAt ?? moment.timestamp
            print(
                "TEXT",
                moment.timestamp.timeIntervalSince1970,
                updated.timeIntervalSince1970,
                Self.owner(of: moment.bundleID)
            )
        }
        for clip in try database.audioSegments.segments(from: start, to: end) {
            print("SOUND", clip.startedAt.timeIntervalSince1970, clip.endedAt.timeIntervalSince1970)
        }
        if open {
            let opened = movies.values.filter { (try? $0())?.isEmpty == false }.count
            print("OPENED", opened, movies.count)
        }
        if colors {
            var held: (file: String, bytes: Data?)?
            for look in looks.sorted(by: { $0.at < $1.at }) {
                if held?.file != look.file { held = (look.file, try? movies[look.file]?()) }
                let share = held?.bytes.flatMap { try? Self.share(in: look, movie: $0) }
                print(
                    "COLOR",
                    look.kind,
                    look.at.timeIntervalSince1970,
                    share.map { String(format: "%.2f", $0) } ?? "closed"
                )
            }
        }
        print("ALL")
        fflush(nil)
    }

    private static func owner(of bundleID: String) -> String {
        switch bundleID {
        case "com.apple.Terminal": "Terminal"
        case "test.example.recall-crash", "io.github.harsha0912.recall": "Recall"
        case "test.example.secret": "Secret"
        default: "other"
        }
    }

    private static func share(in look: Look, movie: Data) throws -> Double {
        let (offset, elapsed) = (look.offset, look.at.timeIntervalSince(look.began))
        let image = try RunLoopWait.run {
            try await MemoryMovieFrame.image(
                movie: movie,
                offsetMilliseconds: offset,
                elapsed: elapsed
            )
        }
        let (width, height) = (480, 270)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw ExitCode.failure }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { throw ExitCode.failure }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let found = stride(from: 0, to: bytes.count, by: 4).filter {
            bytes[$0] > 180 && bytes[$0 + 1] < 110 && bytes[$0 + 2] > 180
        }
        return Double(found.count) * 100 / Double(width * height)
    }
}

private struct Look {
    var kind: String
    var at: Date
    var file: String
    var offset: Int
    var began: Date
}
