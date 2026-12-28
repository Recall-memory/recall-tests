import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallStorage

struct SavedCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "saved")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            print("{}")
            return
        }
        let start = Date(timeIntervalSince1970: from), end = Date(timeIntervalSince1970: to)
        let clips = try database.audioSegments.segments(from: start, to: end)
            .map { [$0.startedAt.timeIntervalSince1970, $0.endedAt.timeIntervalSince1970] }
        let words = try database.transcripts.segments(from: start, to: end)
            .map { [$0.startedAt.timeIntervalSince1970, $0.endedAt.timeIntervalSince1970, $0.text] as [Any] }
        let moments = try database.moments.moments(from: start, to: end)
            .map { [$0.timestamp.timeIntervalSince1970, String($0.text.prefix(60)), $0.bundleID] as [Any] }
        let video = try database.video.segments(from: start, to: end)
            .map { [$0.startedAt.timeIntervalSince1970, $0.endedAt.timeIntervalSince1970] }
        let frames = try database.video.frames(from: start, to: end).map { $0.capturedAt.timeIntervalSince1970 }
        let all: [String: Any] = ["clips": clips, "words": words, "moments": moments, "video": video, "frames": frames]
        print(String(decoding: try JSONSerialization.data(withJSONObject: all), as: UTF8.self))
    }
}
