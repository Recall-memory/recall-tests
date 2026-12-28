import AVFoundation
import ArgumentParser
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct KeptPicturesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kept-pictures")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double
    @Argument var folder: String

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
        let frames = try coverage.localOnlyFrames(from: start, to: end)
        for frame in frames {
            print("KEPT \(frame.displayID) \(frame.capturedAt.timeIntervalSince1970)")
        }
        print("ORDINARY \(try database.video.frames(from: start, to: end).count)")
        var movies: [String: Data] = [:]
        for (display, all) in Dictionary(grouping: frames, by: \.displayID) {
            let step = max(1, all.count / 12)
            for (index, frame) in all.enumerated() {
                let bytes = try movies[frame.movie.file] ?? read(frame.movie, from: coverage)
                movies[frame.movie.file] = bytes
                let first = Result { try image(of: frame, in: bytes) }
                guard case .success(let picture) = first else {
                    report(frame, index: index, bytes: bytes)
                    continue
                }
                print("OPENED \(display)")
                guard index.isMultiple(of: step), index / step < 14 else { continue }
                let file = URL(fileURLWithPath: folder)
                    .appendingPathComponent("\(display)-\(index).png")
                try FrameReader.writePNG(picture, to: file)
                print("FILE \(display) \(frame.capturedAt.timeIntervalSince1970) \(file.path)")
            }
        }
        print("ALL TRIED")
    }

    private func read(_ movie: LocalOnlyMovie, from coverage: CoverageReader) throws -> Data {
        try coverage.movieStore().read(movie.file, sealedSHA256: movie.sealedSHA256)
    }

    private func image(of frame: LocalOnlyFrame, in bytes: Data) throws -> CGImage {
        try RunLoopWait.run {
            try await MemoryMovieFrame.image(
                movie: bytes,
                offsetMilliseconds: frame.offsetMilliseconds,
                elapsed: frame.capturedAt.timeIntervalSince(frame.movie.startedAt)
            )
        }
    }

    private func report(_ frame: LocalOnlyFrame, index: Int, bytes: Data) {
        let elapsed = frame.capturedAt.timeIntervalSince(frame.movie.startedAt)
        let again = (try? image(of: frame, in: bytes)) != nil
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let fromFile =
            (try? bytes.write(to: file)) != nil
            && (try? RunLoopWait.run {
                try await ExactFrameImage.image(
                    in: AVURLAsset(url: file),
                    milliseconds: frame.offsetMilliseconds,
                    elapsed: elapsed
                )
            }) != nil
        let apart = elapsed * 1000 - Double(frame.offsetMilliseconds)
        print(
            "CLOSED \(frame.displayID) \(frame.capturedAt.timeIntervalSince1970) index \(index)",
            "offset \(frame.offsetMilliseconds) ms apart \(apart) ms",
            "second try \(again) from a file \(fromFile)"
        )
    }
}
