import ArgumentParser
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
        }
        for frame in try coverage.localOnlyFrames(from: start, to: end) {
            print("PICTURE local", frame.capturedAt.timeIntervalSince1970)
            movies[frame.movie.file] = {
                try coverage.movieStore().read(
                    frame.movie.file,
                    sealedSHA256: frame.movie.sealedSHA256
                )
            }
        }
        for moment in try database.moments.moments(from: start, to: end) {
            let updated = moment.updatedAt ?? moment.timestamp
            print("TEXT", moment.timestamp.timeIntervalSince1970, updated.timeIntervalSince1970)
        }
        for clip in try database.audioSegments.segments(from: start, to: end) {
            print("SOUND", clip.startedAt.timeIntervalSince1970, clip.endedAt.timeIntervalSince1970)
        }
        if open {
            let opened = movies.values.filter { (try? $0())?.isEmpty == false }.count
            print("OPENED", opened, movies.count)
        }
        print("ALL")
        fflush(nil)
    }
}
