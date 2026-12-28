import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallServer
import RecallStorage

struct FrameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "frame",
        abstract: "Save the recorded screen at a time, or for a moment, as a PNG."
    )

    @OptionGroup var data: DataOptions

    @Option(
        help: """
            A time: "2026-11-28 14:03:05" (as search prints it), 10m, 2h or 14:05. \
            Saves the nearest picture within 10 minutes.
            """
    )
    var at: String?

    enum MomentID: ExpressibleByArgument {
        case uuid(UUID)
        case row(Int64)

        init?(argument: String) {
            if let id = UUID(uuidString: argument) {
                self = .uuid(id)
            } else if let rowID = Int64(argument) {
                self = .row(rowID)
            } else {
                return nil
            }
        }
    }

    @Option(
        help:
            "A screen moment UUID from search --json or a numeric row ID. Uses the first linked picture that may be given."
    )
    var moment: MomentID?

    @Option(help: "Only this display (a display ID). Defaults to any display.")
    var display: UInt32?

    @Option(help: "Where to write the PNG.")
    var out: String

    func validate() throws {
        if (at == nil) == (moment == nil) {
            throw ValidationError("Pass either --at <time> or --moment <id>.")
        }
    }

    func run() throws {
        guard let database = try RecallDatabase.openExisting(in: data.directory) else {
            print(MissingHistory.line(in: data.directory))
            throw ExitCode.failure
        }
        let directory = data.directory
        let output = URL(fileURLWithPath: out)
        let files = LazyMediaFiles { try EncryptedFileStore.open(in: directory) }
        let wanted = at == nil ? nil : try wantedTime()
        let saved = try save(to: output, from: database, files: files)
        print("Saved the frame from \(FrameTime.text(for: saved.capturedAt)) to \(output.path)")
        fflush(stdout)
        var displays: Set<UInt32> = []
        if let wanted, display == nil {
            let pictures = try? SavedPictures(
                database: database,
                dataDirectory: directory,
                files: files
            )
            displays = (try? pictures?.displays(near: wanted)) ?? []
        }
        print(Self.place(of: saved, wanted: wanted, displays: displays))
    }

    static func place(of frame: FrameRecord, wanted: Date?, displays: Set<UInt32>) -> String {
        var line = "It shows display \(frame.displayID)"
        if let wanted {
            let seconds = frame.capturedAt.timeIntervalSince(wanted)
            let distance = String(format: "%.1f s", abs(seconds))
            line +=
                abs(seconds) < 0.05
                ? ", at the time you asked for"
                : ", \(distance) \(seconds < 0 ? "before" : "after") the time you asked for"
        }
        line += "."
        let others = displays.subtracting([frame.displayID]).sorted()
        guard !others.isEmpty else { return line }
        let list = others.map(String.init).joined(separator: ", ")
        return line + " Other displays with a picture within 10 minutes: \(list). "
            + "Use --display to choose one."
    }

    func save(to output: URL, from database: RecallDatabase, files: LazyMediaFiles) throws
        -> FrameRecord
    {
        do {
            let pictures = try SavedPictures(
                database: database,
                dataDirectory: data.directory,
                files: files
            )
            let frame = try find(in: pictures)
            guard let png = try RunLoopWait.run({ try await pictures.png(of: frame) }) else {
                throw try refusal(in: pictures)
            }
            try FrameReader.write(png, to: output)
            return frame
        } catch let error as NoPicture {
            print(error)
        } catch let error as APIError {
            print(error.message)
        }
        throw ExitCode.failure
    }

    func find(in pictures: SavedPictures) throws -> FrameRecord {
        let frame: FrameRecord?
        switch moment {
        case .uuid(let id): frame = try pictures.of(.id(id), displayID: display)
        case .row(let row): frame = try pictures.of(.row(row), displayID: display)
        case nil: frame = try pictures.near(try wantedTime(), displayID: display)
        }
        guard let frame else { throw try refusal(in: pictures) }
        return frame
    }

    private func wantedTime() throws -> Date {
        guard let at, let date = FrameTime.date(from: at) else {
            throw ValidationError("Cannot read --at \(at ?? ""). Try \"2026-11-28 14:03:05\".")
        }
        return date
    }

    private func refusal(in pictures: SavedPictures) throws -> NoPicture {
        guard moment == nil else { return NoPicture() }
        let date = try wantedTime()
        return NoPicture(
            wanted: date,
            nearest: try pictures.beyond(date, displayID: display)?.capturedAt,
            display: display
        )
    }
}

struct NoPicture: Error, Equatable, CustomStringConvertible {
    var wanted: Date?
    var nearest: Date?
    var display: UInt32?

    var description: String {
        let place =
            wanted.map { "within 10 minutes of \(FrameTime.text(for: $0))" } ?? "for that moment"
        let refusal =
            "No picture to give \(place), so nothing was saved. Recall may have none, your own "
            + "rules may keep it back, or it can’t check it. It doesn’t say which."
        guard let wanted, let nearest,
            abs(nearest.timeIntervalSince(wanted)) > RecallQueries.nearestFrameWindow
        else { return refusal }
        let time = FrameTime.text(for: nearest)
        let found = refusal + " The nearest one it can give is from \(time)."
        guard let readBack = FrameTime.date(from: time),
            abs(readBack.timeIntervalSince(nearest)) <= RecallQueries.nearestFrameWindow
        else { return found }
        let only = display.map { " --display \($0)" } ?? ""
        return found + " To save that one, use --at \"\(time)\"\(only)."
    }
}

enum FrameTime {
    static func date(from text: String) -> Date? {
        SinceParser.date(from: text)
    }

    static func text(for date: Date) -> String {
        formatter.string(from: date)
    }

    private static var formatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = SinceParser.displayFormat
        return formatter
    }
}
