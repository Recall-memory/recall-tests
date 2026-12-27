import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallStorage

struct FillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "fill")

    @OptionGroup var data: DataOptions
    @Argument var count: Int

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let words = [
            "plan", "garden", "budget", "supplier", "delivery", "office", "travel", "repair",
            "contract", "design", "launch", "meeting", "invoice", "survey", "hotel", "training",
            "schedule", "customer", "report", "price",
        ]
        let apps = [
            ("Notes", "com.apple.Notes"), ("Safari", "com.apple.Safari"),
            ("Terminal", "com.apple.Terminal"), ("Mail", "com.apple.mail"),
            ("Chat", "test.example.hidden"), ("Preview", "com.apple.Preview"),
        ]
        var seed: UInt64 = 11
        func next(_ limit: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(limit))
        }
        let end = Date().addingTimeInterval(-1_800)
        let step = 60.0 * 86_400 / Double(count)
        for index in 0..<count {
            let app = apps[(index / 9) % apps.count]
            let lines = (0..<12).map { _ in
                (0..<9).map { _ in words[next(words.count)] }.joined(separator: " ")
            }
            let host = index % 20 == 0 ? "hidden.example" : "site\(next(40)).example"
            let isHidden = app.1 == "test.example.hidden" || app.0 == "Safari" && index % 20 == 0
            let mark = isHidden ? " veilword" : ""
            try database.moments.insert(
                Moment(
                    timestamp: end.addingTimeInterval(-step * Double(count - index)),
                    appName: app.0,
                    bundleID: app.1,
                    windowTitle: "\(words[next(20)]) \(words[next(20)]) \(index / 9)",
                    url: app.0 == "Safari" ? "https://\(host)/page\(next(300))" : nil,
                    text: lines.map { $0 + mark }.joined(separator: "\n") + "\nitem \(index)",
                    source: .accessibility
                )
            )
        }
        print("FILLED \(count)")
    }
}

struct CallSoundCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "call-sound")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let clips = try database.audioSegments.segments(
            from: Date(timeIntervalSince1970: from),
            to: Date(timeIntervalSince1970: to)
        ).filter { $0.stream == .system }
        let last = clips.map(\.endedAt.timeIntervalSince1970).max() ?? 0
        print("CLIPS \(clips.count) LAST \(last)")
    }
}

struct CrashCheckCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "crash-check")

    @OptionGroup var data: DataOptions

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        print(try crashCheck(database))
    }
}

struct MadeUpPagesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "made-up-pages")

    @OptionGroup var data: DataOptions
    @Argument var items: [Int]

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let now = Date()
        let pages = try database.moments.moments(from: now.addingTimeInterval(-3 * 86_400), to: now)
        for item in items {
            for page in pages where page.text.hasSuffix("\nitem \(item)") {
                print("PAGE \(item) \(page.bundleID) \(page.url ?? "none")")
            }
        }
    }
}

struct LocalVideosCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "local-videos")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let folder = CoverageFiles(dataDirectory: directory).folder
        let start = Date(timeIntervalSince1970: from)
        let end = Date(timeIntervalSince1970: to)
        let local = try database.video.segments(from: start, to: end).filter {
            guard let path = CoverageFiles.localPath(forWitness: $0.file),
                let file = try? folder.url(for: path)
            else { return false }
            return FileManager.default.fileExists(atPath: file.path)
        }
        let inside = local.filter { $0.startedAt >= start && $0.endedAt <= end }
        print("LOCAL \(local.count) INSIDE \(inside.count)")
        for video in inside {
            let paths = [
                CoverageFiles.localPath(forWitness: video.file),
                CoverageFiles.pagePath(forWitness: video.file),
            ]
            for path in paths.compactMap({ $0 }) {
                if let file = try? folder.url(for: path) { print("FILE \(file.path)") }
            }
        }
    }
}
