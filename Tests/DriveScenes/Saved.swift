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
            let since = segment.startedAt.addingTimeInterval(-1)
            let until = segment.endedAt.addingTimeInterval(1)
            let ordinary = try database.video.frames(from: since, to: until)
                .filter { $0.videoSegmentID == segment.id }
                .map(\.capturedAt)
            let localFile = CoverageFiles.localPath(forWitness: segment.file)
            let local = try coverage.localOnlyFrames(from: since, to: until)
                .filter { $0.movie.file == localFile }
                .map(\.capturedAt)
            let pictures = (ordinary + local).sorted()
            print(
                "VIDEO",
                local.isEmpty ? (ordinary.isEmpty ? "none" : "ordinary") : "local",
                segment.startedAt.timeIntervalSince1970,
                segment.endedAt.timeIntervalSince1970,
                pictures.count,
                pictures.first.map { Self.apart($0, segment.startedAt) } ?? "none",
                pictures.last.map { Self.apart($0, segment.endedAt) } ?? "none",
                Self.onPage(of: segment.file, in: coverage)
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
            var held: (file: String, bytes: Result<Data, any Error>)?
            for look in looks.sorted(by: { $0.at < $1.at }) {
                guard let read = movies[look.file] else { continue }
                let bytes: Result<Data, any Error>
                if let held, held.file == look.file {
                    bytes = held.bytes
                } else {
                    bytes = Result { try read() }
                    held = (look.file, bytes)
                }
                let share = bytes.flatMap { movie in
                    Result { try Self.share(in: look, movie: movie) }
                }
                let start = Self.apart(look.at, look.began)
                let time = look.at.timeIntervalSince1970
                switch share {
                case .success(let share):
                    print("COLOR", look.kind, time, String(format: "%.2f", share), start)
                case .failure(let error):
                    let file = (try? bytes.get()) == nil ? "unread" : "read"
                    print("COLOR", look.kind, time, "closed", start, file, Self.oneWord(error))
                }
            }
        }
        print("ALL")
        fflush(nil)
    }

    private static func apart(_ time: Date, _ other: Date) -> String {
        String(format: "%.3f", time.timeIntervalSince(other) * 1_000_000)
    }

    private static func oneWord(_ error: any Error) -> String {
        let words = String(reflecting: error).split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? "unnamed" : String(words.joined(separator: "_").prefix(200))
    }

    private static func onPage(of file: String, in coverage: CoverageReader) -> String {
        guard let path = CoverageFiles.pagePath(forWitness: file) else { return "no-page" }
        do {
            let data = try coverage.movieStore().read(path)
            let page = try JSONDecoder().decode(CoveragePage.self, from: data)
            let pictures = page.slots.filter {
                if case .fresh = $0.state { true } else { false }
            }
            return String(pictures.count)
        } catch {
            return "no-page"
        }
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
