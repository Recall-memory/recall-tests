import CryptoKit
import Foundation
import RecallCore
import RecallStorage

public struct WindowCopyRules: Codable, Equatable, Sendable {
    static let fileName = "own-windows.json"

    var rules: String
    var row: Int64
    var through: Int64
    var newest: UUID

    package static func mayHaveRecordings(in dataDirectory: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: dataDirectory.appendingPathComponent(fileName).path
        )
    }

    static func fingerprint(_ config: RecallConfig) throws -> String {
        let exclusions = config.exclusions
        let hidden = config.claudeHidden
        var parts: [[String]] = [
            exclusions.bundleIDs.sorted(),
            exclusions.hosts.sorted(),
            exclusions.privateWindowMarkers.sorted(),
            ["\(exclusions.recordsPrivateWindows)"],
            hidden.bundleIDs.sorted(),
            hidden.hosts.sorted(),
            hidden.intervals.map {
                "\($0.bundleID) \($0.start.timeIntervalSince1970) \($0.end.timeIntervalSince1970)"
            }.sorted(),
        ]
        let browsers = [config.alwaysBrowserBundleIDs, config.neverBrowserBundleIDs]
            .map { Set($0.map { $0.lowercased() }).sorted() }
        if browsers != [[], []] { parts += browsers }
        return SHA256.hash(data: try JSONEncoder().encode(parts))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func url(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    static func read(in directory: URL) -> WindowCopyRules? {
        guard let data = try? Data(contentsOf: url(in: directory)) else { return nil }
        return try? JSONDecoder().decode(WindowCopyRules.self, from: data)
    }

    package static func shown(_ config: RecallConfig, in directory: URL) -> WindowCopyRange? {
        guard let saved = read(in: directory), saved.row >= 0, saved.row < saved.through,
            let current = try? fingerprint(config), saved.rules == current
        else { return nil }
        return WindowCopyRange(after: saved.row, through: saved.through, newest: saved.newest)
    }

    static func note(
        _ copy: UUID,
        under config: RecallConfig,
        in directory: URL,
        database: RecallDatabase
    ) throws -> String {
        let current = try fingerprint(config)
        guard let row = try database.moments.rowID(for: copy) else { throw WindowCopyGone() }
        var after = row - 1
        if let saved = read(in: directory), saved.rules == current, saved.row >= 0,
            let last = try database.moments.newestCopy(before: row), last.id == saved.newest,
            last.row == saved.through
        {
            after = min(saved.row, after)
        }
        let file = url(in: directory)
        let rules = WindowCopyRules(rules: current, row: after, through: row, newest: copy)
        try JSONEncoder().encode(rules).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return current
    }
}
