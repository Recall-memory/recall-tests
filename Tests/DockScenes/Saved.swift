import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallStorage

struct SavedTimesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "saved-times")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let start = Date(timeIntervalSince1970: from)
        let end = Date(timeIntervalSince1970: to)
        for segment in try database.video.segments(from: start, to: end) {
            print("VIDEO", segment.startedAt.timeIntervalSince1970, segment.endedAt.timeIntervalSince1970)
        }
        for frame in try database.video.frames(from: start, to: end) {
            print("PICTURE", frame.capturedAt.timeIntervalSince1970)
        }
        print("ALL")
        fflush(nil)
    }
}
