import ArgumentParser
import Foundation
import RecallCore
import RecallKit

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Find and check config.json, where you add your own apps and sites to skip.",
        subcommands: [PathCommand.self, ShowCommand.self]
    )

    struct PathCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "path",
            abstract: "Print the path of config.json."
        )

        @OptionGroup var data: DataOptions

        func run() {
            print(ConfigFile.url(in: data.directory).path)
            if let warning = Self.warning(in: data.directory) {
                FileHandle.standardError.write(Data("\(warning)\n".utf8))
            }
        }

        static func warning(in directory: URL) -> String? {
            do {
                try ConfigFile.requireSettings(in: directory)
                return nil
            } catch {
                return "\(error)"
            }
        }
    }

    struct ShowCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Print the settings in effect, defaults plus config.json."
        )

        @OptionGroup var data: DataOptions

        func run() throws {
            let fileURL = ConfigFile.url(in: data.directory)
            try ConfigFile.requireSettings(in: data.directory)
            let isGone = ConfigFile.isGone(in: data.directory)
            print("Config file:   \(fileURL.path)\(isGone ? " (not found, using defaults)" : "")")

            let config = try ConfigFile.load(dataDirectory: data.directory)
            for line in ConfigSummary.lines(config: config, hardware: HardwareTier.current()) {
                print(line)
            }
            print("Skipped apps:")
            for bundleID in config.exclusions.bundleIDs.sorted() {
                print("  \(bundleID)")
            }
            print("Skipped sites (and their subdomains):")
            for host in config.exclusions.hosts {
                print("  \(host)")
            }
            print(
                PrivateWindowsLine.text(
                    in: data.directory,
                    configured: config.exclusions.recordsPrivateWindows
                )
            )
            print("Private window title words:")
            for marker in config.exclusions.privateWindowMarkers {
                print("  \(marker)")
            }
        }
    }
}
