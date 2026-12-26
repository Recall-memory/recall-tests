import ArgumentParser
import Foundation
import RecallKit
import RecallStorage

struct TranscriptCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcript",
        abstract: "Read or search what was said.",
        subcommands: [TranscriptListCommand.self, TranscriptSearchCommand.self],
        defaultSubcommand: TranscriptListCommand.self
    )
}

struct TranscriptFilters: ParsableArguments {
    @Option(help: "Only speech after: 30m, 2h, 3d, today, yesterday or \"2026-11-28 14:05\".")
    var since: String?

    @Option(
        help: "Match a saved label like \"Speaker 1\" or an existing \"Me\", ignoring case."
    )
    var speaker: String?

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func validate() throws {
        _ = try sinceDate(default: nil)
    }

    func sinceDate(default fallback: String?) throws -> Date? {
        guard let text = since ?? fallback else { return nil }
        guard let date = SinceParser.date(from: text) else {
            throw ValidationError(
                "Cannot read --since \(text). Try 30m, 2h, today or \"yesterday 10:00\"."
            )
        }
        return date
    }
}

struct TranscriptListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "Print the transcript, oldest first. Shows the last 30 minutes by default."
    )

    @OptionGroup var data: DataOptions
    @OptionGroup var filters: TranscriptFilters

    func run() throws {
        let since = try filters.sinceDate(default: "30m") ?? .distantPast
        guard let database = try RecallDatabase.openExisting(in: data.directory) else {
            print(filters.json ? "[]" : MissingHistory.line(in: data.directory))
            return
        }
        let records = try database.transcripts.segments(from: since, to: .distantFuture)
            .filter { !$0.text.isEmpty }
            .filter { record in
                guard let wanted = filters.speaker else { return true }
                return record.speaker?.caseInsensitiveCompare(wanted) == .orderedSame
            }
        print(
            filters.json ? try TranscriptFormatter.json(records) : TranscriptFormatter.text(records)
        )
    }
}

struct TranscriptSearchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Find speech by its words. Every word must match."
    )

    @OptionGroup var data: DataOptions
    @OptionGroup var filters: TranscriptFilters

    @Argument(help: "Words to look for. End a word with * for a prefix.")
    var words: [String]

    @Option(help: "Show at most this many results.")
    var limit = 20

    func validate() throws {
        guard limit > 0 else { throw ValidationError("--limit must be at least 1.") }
    }

    func run() throws {
        let since = try filters.sinceDate(default: nil)
        guard let database = try RecallDatabase.openExisting(in: data.directory) else {
            print(filters.json ? "[]" : MissingHistory.line(in: data.directory))
            return
        }
        let hits = try database.transcripts.search(
            words.joined(separator: " "),
            limit: limit,
            since: since,
            speaker: filters.speaker
        )
        print(filters.json ? try TranscriptFormatter.json(hits) : TranscriptFormatter.text(hits))
    }
}
