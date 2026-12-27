import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage

struct StatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the data folder, what is saved and what Recall.app is doing."
    )

    @OptionGroup var data: DataOptions

    @Flag(help: "Show which assistant connected to `recall mcp` and what it asked for today.")
    var claude = false

    @Flag(help: "Show bytes per database table and row counts. No saved text is shown.")
    var tables = false

    func run() throws {
        let directory = data.directory
        print("Data folder:   \(directory.path)")
        if claude {
            let status = try ClaudeStatusFile.read(in: directory)
            print(ClaudeStatusLine.text(for: status))
            for line in ClaudeStatusLine.receiptLines(for: status, now: Date()) {
                print(line)
            }
            return
        }

        if let upgrade = DatabaseUpgrade.running(in: directory) {
            print("Database:      \(upgrade.line). Recall starts recording when it finishes.")
            for line in AppStatusLines.lines(in: directory) {
                print(line)
            }
            return
        }
        var purgePending = false
        let database = try RecallDatabase.openExisting(in: directory, upgrade: .printing)
        if tables {
            for line in try database?.tableLines() ?? [MissingHistory.line(in: directory)] {
                print(line)
            }
            return
        }
        if let database {
            print("Moments saved: \(try database.moments.count())")
            print("Transcripts:   \(try database.transcripts.count()) segments")
            purgePending = database.hasPendingPurge
            if try database.hasPendingBackupRemoval() {
                print("Deletion incomplete. An old database copy may contain deleted history.")
                print("Resolve the old copy before updating Recall.")
            }
        } else {
            let missing = MissingHistory(in: directory)
            print("Moments saved: \(missing.moments). \(missing.line)")
        }
        let config = try ConfigFile.load(dataDirectory: directory)
        for line in BrowserDetection(config: config).statusLines() {
            print(TerminalText.clean(line))
        }
        let policy = RetentionPolicy.resolve(
            config: config,
            hardware: HardwareTier.current()
        )
        let usage = try StorageUsage.measure(dataDirectory: directory, database: database)
        let free = DatabaseUpgrade.availableBytes(in: directory).map {
            $0 + BackupSpace(in: directory).total
        }
        let counted =
            try database.map { database in
                try StorageBudget.leavingOutEarlier(
                    usage.sizes,
                    in: database,
                    mediaFolder: MediaFolder(dataDirectory: directory),
                    now: Date()
                )
            } ?? usage.sizes
        let budget = policy.limit(used: counted.total, free: free, added: 0)
        let plan = try database.flatMap { database in
            try budget.map { budget in
                try StorageBudget(
                    database: database,
                    mediaFolder: MediaFolder(dataDirectory: directory),
                    budget: budget,
                    deletesOldText: policy.deletesOldTextWhenFull
                ).plan(now: Date(), sizes: usage.sizes)
            }
        }
        let isHeld = GoogleDriveSwitch.isOn(in: directory)
        for line in usage.lines(budget: isHeld ? nil : budget, plan: isHeld ? nil : plan) {
            print(line)
        }
        if !isHeld, policy.keepsHistory(used: counted.total, free: free) {
            print(
                "Low on space:  Recall stops growing. It deletes only as much old history as it adds."
            )
        }
        for line in StorageNotes.lines(
            in: directory,
            purgePending: purgePending,
            database: database
        ) {
            print(line)
        }

        let control = RecordingControl(dataDirectory: directory)
        do {
            let lines = ControlLine.lines(in: directory, state: try control.read())
            print("Switches:      \(lines.joined(separator: "\n  "))")
        } catch {
            print("Switches:      \(error)")
        }

        let configured = try? ConfigFile.load(dataDirectory: directory).exclusions
        if let configured {
            print(
                PrivateWindowsLine.text(
                    in: directory,
                    configured: configured.recordsPrivateWindows
                )
            )
        }
        for line in AppStatusLines.lines(
            in: directory,
            configuredPrivateWindows: configured?.recordsPrivateWindows
        ) {
            print(line)
        }

        let trusted = AccessibilityReader.isTrusted
        print("This terminal: Accessibility \(trusted ? "yes" : "no")")
        if !trusted {
            print("Run `recall permissions` to see how to turn it on for `recall capture`.")
        }
    }
}
