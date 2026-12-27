import Foundation
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallStorage

private let keepsEverything = """
    {"excludedBundleIDs": ["com.example.Diary"], "claudeHiddenBundleIDs": ["com.example.Vault"],
     "visualRecord": {"retentionDays": 3650}, "audio": {"retentionDays": 3650},
     "storage": {"textRetentionDays": 3650, "budgetGB": 500}}
    """

private struct OlderHome {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-older-folder-\(UUID().uuidString)", isDirectory: true)
    let keyStore = InMemoryKeyStore()
    let now = Date()

    var older: URL { home.appendingPathComponent("Recall", isDirectory: true) }
    var newer: URL {
        home.appendingPathComponent("Library/Application Support/Recall", isDirectory: true)
    }
    var chosen: URL { RecallConfig.defaultDataDirectory(home: home) }
    var settings: URL { ConfigFile.url(in: older) }

    init() throws {
        try FileManager.default.createDirectory(
            at: newer.appendingPathComponent("models"),
            withIntermediateDirectories: true
        )
        let database = try RecallDatabase.open(in: older, keyStore: keyStore)
        try HistoryStart.mark(database.fileURL, at: daysAgo(500))
        for days in [400.0, 100, 1] {
            try database.moments.insert(
                Moment(
                    timestamp: daysAgo(days),
                    appName: "Notes",
                    bundleID: "com.apple.Notes",
                    windowTitle: "Notes",
                    text: "text from \(Int(days)) days ago",
                    source: .accessibility
                )
            )
            let sound = try file(.audio, days)
            _ = try database.audioSegments.insert(
                AudioSegment(
                    stream: .mic,
                    file: sound,
                    startedAt: daysAgo(days),
                    endedAt: daysAgo(days).addingTimeInterval(60),
                    bytes: 1
                )
            )
            let video = try file(.video, days)
            _ = try database.video.insertSegment(
                VideoSegment(
                    displayID: 1,
                    file: video,
                    startedAt: daysAgo(days),
                    endedAt: daysAgo(days).addingTimeInterval(60),
                    bytes: 1,
                    width: 2,
                    height: 2
                )
            )
        }
        try write(keepsEverything)
    }

    func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 24 * 60 * 60) }

    private func file(_ kind: MediaKind, _ days: Double) throws -> String {
        let path = MediaFolder(dataDirectory: older).newRelativePath(
            kind: kind,
            date: daysAgo(days),
            fileExtension: kind == .audio ? "m4a" : "mp4"
        )
        let url = older.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data([7]).write(to: url)
        try FileManager.default.setAttributes(
            [.creationDate: daysAgo(days), .modificationDate: daysAgo(days)],
            ofItemAtPath: url.path
        )
        return path
    }

    func write(_ text: String) throws {
        try Data(text.utf8).write(to: settings, options: .atomic)
    }

    func start() throws -> RetentionReport {
        let folder = chosen
        try SettingsFileMark.keep(in: folder)
        let config = try ConfigFile.load(dataDirectory: folder)
        let database = try RecallDatabase.open(in: folder, keyStore: keyStore)
        var context = CaptureContext(
            config: config,
            hardware: .heavy,
            database: database,
            mediaFiles: LazyMediaFiles { throw CocoaError(.fileNoSuchFile) }
        )
        try ConfigFile.useSaved(in: &context)
        return try RetentionJob(
            database: context.database,
            mediaFolder: MediaFolder(dataDirectory: context.dataDirectory),
            policy: context.retention
        ).run(now: now)
    }

    func history() throws -> [Int] {
        let database = try RecallDatabase.open(in: older, keyStore: keyStore)
        let paths = try database.mediaFilePaths()
        let there = paths.filter {
            FileManager.default.fileExists(atPath: older.appendingPathComponent($0).path)
        }
        return [try database.moments.count(), paths.count, there.count]
    }

    func newerNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: newer.path)
    }

    func hasMarkOnDatabase() -> Bool {
        let file = older.appendingPathComponent(RecallDatabase.fileName)
        return getxattr(file.path, SettingsFileMark.attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

@Test func theOlderFolderKeepsItsHistoryWhenTheSettingsFileGoesAndComesBack() throws {
    let mac = try OlderHome()
    defer { mac.remove() }
    let all = [3, 6, 6]
    #expect(mac.chosen.path == mac.older.path)
    #expect(try mac.history() == all)
    #expect(!SettingsFileMark.isMarked(in: mac.older))

    _ = try mac.start()
    #expect(try mac.history() == all)
    #expect(
        FileManager.default.fileExists(
            atPath: mac.older.appendingPathComponent(SettingsFileMark.fileName).path
        )
    )
    #expect(mac.hasMarkOnDatabase())
    #expect(!SettingsFileMark.settingsAreLost(in: mac.older))
    #expect(try mac.newerNames() == ["models"])

    try FileManager.default.removeItem(at: mac.settings)
    #expect(mac.chosen.path == mac.older.path)
    for _ in 1...2 {
        let error = #expect(throws: ConfigFileError.self) { try mac.start() }
        #expect(error?.isLost == true)
    }
    #expect(try mac.history() == all)
    #expect(!ConfigFile.exists(in: mac.older))
    #expect(try mac.newerNames() == ["models"])

    try mac.write(keepsEverything)
    _ = try mac.start()
    #expect(try mac.history() == all)
    #expect(!SettingsFileMark.settingsAreLost(in: mac.older))
    #expect(
        try ConfigFile.load(dataDirectory: mac.chosen).exclusions.bundleIDs
            .contains("com.example.Diary")
    )
    #expect(try mac.newerNames() == ["models"])
}

@Test func theSameHistoryShrinksWithStandardLimits() throws {
    let mac = try OlderHome()
    defer { mac.remove() }
    try mac.write("{}")
    _ = try mac.start()
    #expect(try mac.history() == [1, 2, 2])
}
