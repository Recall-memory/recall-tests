import Foundation
import RecallCore

@testable import RecallStorage

struct Audit {
    let database: RecallDatabase
    private var momentID: Int64 = 0
    private var frameID: Int64 = 0
    private var videoID: Int64 = 0
    private var audioID: Int64 = 0
    private var wordsID: Int64 = 0
    var moments = 0
    var frames = 0
    var videos = 0
    var videoBytes: Int64 = 0
    var clips = 0
    var clipBytes: Int64 = 0
    var micSeconds = 0.0
    var systemSeconds = 0.0
    var transcripts = 0

    init(_ database: RecallDatabase) { self.database = database }

    private func row(_ sql: String, _ after: Int64) throws -> [Double] {
        let store = database.database
        return try store.locked {
            let statement = try store.prepare(sql)
            try statement.bind(after, at: 1)
            guard try statement.step() else { return [] }
            return (0..<6).map { Double(statement.string(at: $0) ?? "0") ?? 0 }
        }
    }

    mutating func look() throws {
        var seen = try row("SELECT count(*), coalesce(max(rowid),0),0,0,0,0 FROM moments WHERE rowid > ?", momentID)
        moments += Int(seen[0])
        momentID = max(momentID, Int64(seen[1]))
        seen = try row("SELECT count(*), coalesce(max(id),0),0,0,0,0 FROM frames WHERE id > ?", frameID)
        frames += Int(seen[0])
        frameID = max(frameID, Int64(seen[1]))
        seen = try row("SELECT count(*), coalesce(max(id),0), coalesce(sum(bytes),0),0,0,0 FROM video_segments WHERE id > ?", videoID)
        videos += Int(seen[0])
        videoID = max(videoID, Int64(seen[1]))
        videoBytes += Int64(seen[2])
        seen = try row(
            """
            SELECT count(*), coalesce(max(id),0), coalesce(sum(bytes),0),
              coalesce(sum(CASE WHEN stream='mic' THEN ended_at-started_at END),0),
              coalesce(sum(CASE WHEN stream='system' THEN ended_at-started_at END),0),0
            FROM audio_segments WHERE id > ?
            """, audioID)
        clips += Int(seen[0])
        audioID = max(audioID, Int64(seen[1]))
        clipBytes += Int64(seen[2])
        micSeconds += seen[3]
        systemSeconds += seen[4]
        seen = try row("SELECT count(*), coalesce(max(id),0),0,0,0,0 FROM transcript_segments WHERE id > ? AND trim(text) != ''", wordsID)
        transcripts += Int(seen[0])
        wordsID = max(wordsID, Int64(seen[1]))
    }

    func newest() throws -> (screen: Date?, frame: Date?, sound: Date?, words: Date?) {
        func date(_ sql: String) throws -> Date? {
            let store = database.database
            return try store.locked {
                let statement = try store.prepare(sql)
                guard try statement.step(), !statement.isNull(at: 0) else { return nil }
                return statement.date(at: 0)
            }
        }
        return (
            try date("SELECT max(coalesce(updated_at, timestamp)) FROM moments WHERE rowid > (SELECT max(rowid) - 50 FROM moments)"),
            try date("SELECT max(captured_at) FROM frames"),
            try date("SELECT max(ended_at) FROM audio_segments WHERE id > (SELECT max(id) - 50 FROM audio_segments)"),
            try date("SELECT max(ended_at) FROM transcript_segments WHERE id > (SELECT max(id) - 50 FROM transcript_segments)")
        )
    }

    func has(title: String) throws -> Bool {
        let store = database.database
        return try store.locked {
            let statement = try store.prepare("SELECT 1 FROM moments WHERE window_title = ? ORDER BY rowid DESC LIMIT 1")
            try statement.bind(title, at: 1)
            return try statement.step()
        }
    }

    func text(_ sql: String) throws -> String {
        let store = database.database
        return try store.locked {
            let statement = try store.prepare(sql)
            return try statement.step() ? statement.string(at: 0) ?? "null" : "none"
        }
    }

    func tables() throws -> String {
        let store = database.database
        return try store.locked {
            let statement = try store.prepare("SELECT name, sum(pgsize) FROM dbstat GROUP BY name ORDER BY 2 DESC LIMIT 14")
            var parts: [String] = []
            while try statement.step() {
                parts.append("\(statement.string(at: 0) ?? "?")=\(f(Double(statement.int(at: 1)) / 1e6, 2))")
            }
            return parts.joined(separator: " ")
        }
    }

    func files(in folder: URL) throws -> (orphans: Int, missing: Int, all: Int) {
        let media = MediaFolder(dataDirectory: folder)
        let store = database.database
        let rows = try store.locked { () -> Set<String> in
            let statement = try store.prepare("SELECT file FROM video_segments UNION ALL SELECT file FROM audio_segments")
            var found: Set<String> = []
            while try statement.step() { found.insert(statement.string(at: 0) ?? "") }
            return found
        }
        let missing = rows.filter { name in
            guard let url = try? media.url(for: name) else { return true }
            return !FileManager.default.fileExists(atPath: url.path)
        }.count
        var all = 0
        var orphans = 0
        let names = Set(rows.map { ($0 as NSString).lastPathComponent })
        guard let found = FileManager.default.enumerator(at: media.root, includingPropertiesForKeys: [.isRegularFileKey])
        else { return (0, missing, 0) }
        for case let url as URL in found {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            all += 1
            if !names.contains(url.lastPathComponent) { orphans += 1 }
        }
        return (orphans, missing, all)
    }
}

func folderBytes(_ folder: URL) -> (bytes: Int64, files: Int) {
    var bytes: Int64 = 0
    var files = 0
    let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
    guard let found = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return (0, 0) }
    for case let url as URL in found {
        guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
        bytes += Int64(values.fileSize ?? 0)
        files += 1
    }
    return (bytes, files)
}

func fileMB(_ url: URL) -> Double {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
    return (size?.doubleValue ?? 0) / 1e6
}
