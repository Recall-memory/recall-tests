import ArgumentParser
import Foundation
import RecallKeychain
import RecallKit
import RecallStorage

struct DeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete everything recorded in the last few minutes."
    )

    @OptionGroup var data: DataOptions

    @Option(
        help: "How far back to delete: 5m, 15m, 60m, 1d, or any minutes (m), hours (h) or days (d)."
    )
    var last: String

    @Flag(help: "Really delete. Without it, the command only says what it would do.")
    var yes = false

    func validate() throws {
        _ = try minutes()
    }

    func run() throws {
        let minutes = try minutes()
        guard yes else {
            print(Self.preview(minutes: minutes))
            throw ExitCode.failure
        }
        let found: RecallDatabase?
        do {
            found = try Self.open(
                in: data.directory,
                deletingSince: Date() - Double(minutes) * 60
            )
        } catch StorageError.historyMissing {
            let message =
                "The main database is empty, so its history is missing. Nothing was deleted.\n"
                + "To delete older sound and video, open Recall so it starts a new history, then "
                + "run this again. That also deletes the copies from before an upgrade, and one "
                + "of them may hold the only text you have left.\n"
            FileHandle.standardError.write(Data(message.utf8))
            throw ExitCode.failure
        }
        guard let database = found else {
            if try DatabaseUpgrade.hasBackupFiles(in: data.directory) {
                let message =
                    "The main database is missing. Local backup files remain. Nothing was deleted.\n"
                FileHandle.standardError.write(Data(message.utf8))
                throw ExitCode.failure
            }
            print("No Recall database found. Nothing was deleted.")
            return
        }
        switch try BufferDiscardRequest(dataDirectory: data.directory).send() {
        case .confirmed:
            print("Recall.app dropped the audio and video it held in memory.")
        case .appNotRunning:
            break
        case .noAnswer:
            FileHandle.standardError.write(
                Data(
                    ("Recall.app did not confirm that it dropped what it holds in memory. "
                        + "Run `recall pause` first to be sure.\n").utf8
                )
            )
        }
        let deleter = RecentDeleter(
            database: database,
            mediaFolder: MediaFolder(dataDirectory: data.directory)
        )
        print("Deleting. This can take a while if you keep a long history.")
        let report: DeletionReport
        do {
            report = try deleter.deleteLast(minutes: minutes)
        } catch {
            FileHandle.standardError.write(Data("\(Self.failureNote)\n".utf8))
            throw error
        }
        print(report.summary)
        if report.records.mayHaveKeptOpenPage {
            print("If Recall is running, Delete Recent in its menu may be able to remove it.")
        }
        for failure in report.fileErrors {
            FileHandle.standardError.write(Data("could not delete \(failure)\n".utf8))
        }
        if report.hasFailures {
            throw ExitCode.failure
        }
    }

    static func open(
        in directory: URL,
        keyStore: KeyStore = KeychainKeyStore(),
        upgrade: DatabaseUpgrade = .printing
    ) throws -> RecallDatabase? {
        try RecallDatabase.openExisting(
            in: directory,
            keyStore: keyStore,
            needsHistory: true,
            upgrade: upgrade
        )
    }

    static func open(
        in directory: URL,
        keyStore: KeyStore = KeychainKeyStore(),
        deletingSince start: Date
    ) throws -> RecallDatabase? {
        do {
            return try open(in: directory, keyStore: keyStore)
        } catch StorageError.historyMissing(let path) {
            throw StorageError.historyMissing(path: path)
        } catch {
            _ = try? BufferDiscardRequest(dataDirectory: directory).send()
            PendingMediaRows.discardEach(
                in: MediaFolder(dataDirectory: directory),
                from: start,
                to: .distantFuture,
                readingWith: nil
            )
            FileHandle.standardError.write(Data("\(failureNote)\n".utf8))
            throw error
        }
    }

    static let failureNote =
        "The delete failed, so recordings may remain. Running it again counts back from that new "
        + "moment. To reach just as far back, use a longer --last. That also deletes what was "
        + "recorded since."

    static func preview(minutes: Int) -> String {
        let longer =
            minutes < RecentDuration.maximumMinutes
            ? " To delete those too, use a longer --last. It also deletes everything newer." : ""
        let menu =
            minutes <= RecentDuration.minutesPerDay
            ? "While Recall is running, Delete Recent in its menu can remove that page too.\n" : ""
        return """
            This deletes everything Recall saved in the last \(RecentDuration.phrase(minutes: minutes)), \
            including pins.
            A page already open when that time began is kept, unless it changed since then.
            If it changed, its older pins and very similar pages from just before go too.
            \(menu)Older pages can still show some of the same text.\(longer)
            \(RecentDeleter.olderCopiesNote)
            It cannot be undone. Run again with --yes to delete.
            """
    }

    private func minutes() throws -> Int {
        guard let minutes = RecentDuration.minutes(from: last) else {
            throw ValidationError("Cannot read --last \(last). Try 5m, 15m, 60m or 1d.")
        }
        return minutes
    }
}
