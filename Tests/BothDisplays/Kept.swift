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
        for (display, all) in Dictionary(grouping: frames, by: \.displayID) {
            let step = max(1, all.count / 12)
            for index in stride(from: 0, to: all.count, by: step).prefix(14) {
                let frame = all[index]
                let movie = frame.movie
                let bytes = try coverage.movieStore().read(
                    movie.file,
                    sealedSHA256: movie.sealedSHA256
                )
                let image = try RunLoopWait.run {
                    try await MemoryMovieFrame.image(
                        movie: bytes,
                        offsetMilliseconds: frame.offsetMilliseconds,
                        elapsed: frame.capturedAt.timeIntervalSince(movie.startedAt)
                    )
                }
                let file = URL(fileURLWithPath: folder)
                    .appendingPathComponent("\(display)-\(index).png")
                try FrameReader.writePNG(image, to: file)
                print("FILE \(display) \(frame.capturedAt.timeIntervalSince1970) \(file.path)")
            }
        }
        print("ORDINARY \(try database.video.frames(from: start, to: end).count)")
    }
}
