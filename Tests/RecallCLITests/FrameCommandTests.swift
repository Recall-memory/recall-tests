import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallServer
import RecallStorage
import Testing
import os

@testable import RecallCLI

@Test @MainActor func visualSpikeKeepsLiveClipsEncryptedAndDoesNotExportAPreview() throws {
    enum ProbeError: Error { case openedMedia }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = DatabaseKey.random()
    let context = CaptureContext(
        config: RecallConfig(
            dataDirectory: folder,
            visualRecord: VisualRecordSettings(enabled: true, maxFramesPerSecond: 1)
        ),
        hardware: .heavy,
        database: try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()),
        mediaFiles: LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    )
    let report = try RunLoopWait.run {
        await VisualSpike.runSynthetic(
            context: context,
            minutes: 1,
            screen: SyntheticScreen(width: 640, height: 480)
        )
    }
    try #require(report.problem == nil)
    let frames = try context.database.video.frames(from: .distantPast, to: .distantFuture)
    try #require(frames.count >= 6)
    let command = try VisualSpikeCommand.parse(["--keep"])
    try command.readOneFrameBack(context: context, live: false)
    #expect(
        !FileManager.default.fileExists(atPath: folder.appendingPathComponent("frame.png").path)
    )

    var guarded = context
    guarded.mediaFiles = LazyMediaFiles { throw ProbeError.openedMedia }
    for arguments in [[], ["--keep"]] {
        try VisualSpikeCommand.parse(arguments).readOneFrameBack(context: guarded, live: true)
    }
}

@Test @MainActor func visualSpikeReadsAFrameBackWithoutLeavingItsThrowawayFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let command = try VisualSpikeCommand.parse(["--synthetic"])
    let context = try command.makeContext(folder: folder, key: DatabaseKey.random())
    let playback = try context.mediaFiles.store().playbackFolder
    #expect(playback.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/"))

    let report = try RunLoopWait.run {
        await VisualSpike.runSynthetic(
            context: context,
            minutes: 1,
            screen: SyntheticScreen(width: 640, height: 480)
        )
    }
    try #require(report.problem == nil)
    try command.readOneFrameBack(context: context, live: false)

    #expect(FileManager.default.fileExists(atPath: playback.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: playback.path).isEmpty)
}

extension FrameCommand {
    fileprivate func found(in database: RecallDatabase, folder: URL) throws -> FrameRecord? {
        let pictures = try SavedPictures(
            database: database,
            dataDirectory: folder,
            files: LazyMediaFiles {
                try EncryptedFileStore(
                    dataDirectory: folder,
                    key: Data(repeating: 7, count: 32),
                    playbackFolder: folder.appendingPathComponent("playback")
                )
            }
        )
        do { return try find(in: pictures) } catch is NoPicture { return nil }
    }
}

@Test func frameRejectsMalformedMomentID() {
    #expect(throws: (any Error).self) {
        try FrameCommand.parse(["--moment", "123-invalid", "--out", "frame.png"])
    }
}

@Test func frameFindsLinkedDisplayBySearchUUIDOrRowID() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try RecallDatabase(
        databaseURL: directory.appendingPathComponent("test.db"),
        keyStore: InMemoryKeyStore()
    )
    let time = Date(timeIntervalSince1970: 1000)
    let moment = Moment(
        timestamp: time,
        appName: "Notes",
        bundleID: "test.notes",
        windowTitle: "",
        text: "needle",
        source: .accessibility
    )
    try database.moments.insert(moment)
    let rowID = try #require(try database.moments.rowID(atOrBefore: time))
    var other = moment
    other.id = UUID()
    try database.moments.insert(other)
    let segment = try database.video.insertSegment(
        VideoSegment(
            displayID: 2,
            file: "video.mov.enc",
            startedAt: time,
            endedAt: time.addingTimeInterval(10),
            bytes: 10,
            width: 4,
            height: 3
        )
    )
    let frame = try database.video.insertFrame(
        FrameRecord(
            capturedAt: time,
            displayID: 2,
            videoSegmentID: try #require(segment.id),
            offsetMilliseconds: 0,
            momentRowID: rowID
        )
    )

    func find(_ id: String, display: String = "2") throws -> FrameRecord? {
        let command = try FrameCommand.parse([
            "--moment", id, "--display", display, "--out", "frame.png",
        ])
        return try command.found(in: database, folder: directory)
    }

    struct Hit: Decodable { let id: String }
    let item = SearchItem(source: .screen(moment), snippet: "needle", score: 1, foundBy: [.keyword])
    let json = try SearchItemFormatter.json(SearchResponse(items: [item], mode: .keyword))
    let hits = try JSONDecoder().decode([Hit].self, from: Data(json.utf8))
    let searchID = try #require(hits.first?.id)
    #expect(try find(searchID) == frame)
    #expect(try find(String(rowID)) == frame)
    #expect(try find(searchID, display: "1") == nil)
    #expect(try find(other.id.uuidString) == nil)
    #expect(try find(UUID().uuidString) == nil)
}

@Test func frameRefusesPicturesOfAPageThatWasDeleted() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try RecallDatabase.open(in: directory, keyStore: InMemoryKeyStore())
    let time = Date(timeIntervalSince1970: 1_800_000_000)
    let moment = Moment(
        timestamp: time,
        appName: "Notes",
        bundleID: "test.notes",
        windowTitle: "Diary",
        text: "walrus diary entry",
        source: .accessibility,
        updatedAt: time.addingTimeInterval(120)
    )
    try database.moments.insert(moment)
    _ = try database.insertVideo(
        VideoSegment(
            displayID: 2,
            file: "video.mp4.enc",
            startedAt: time,
            endedAt: time.addingTimeInterval(10),
            bytes: 10,
            width: 4,
            height: 3
        ),
        frames: [PendingFrame(capturedAt: time.addingTimeInterval(1), offsetMilliseconds: 1_000)]
    )
    let at = FrameTime.text(for: time)
    let commands = try [["--moment", moment.id.uuidString], ["--at", at]].map {
        try FrameCommand.parse($0 + ["--out", "frame.png"])
    }
    for command in commands {
        #expect(try command.found(in: database, folder: directory) != nil)
    }

    _ = try database.deleteRecords(from: time.addingTimeInterval(60), to: .distantFuture)

    #expect(try database.video.frameCount() == 1)
    for settings in [nil, "{}"] {
        if let settings {
            try Data(settings.utf8).write(
                to: directory.appendingPathComponent(UserSettings.fileName)
            )
        }
        for command in commands {
            #expect(try command.found(in: database, folder: directory) == nil)
        }
    }
}

@Test @MainActor func frameWritesItsFileOnlyWhenNoRuleWasSetMeanwhile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = DatabaseKey.random()
    let context = CaptureContext(
        config: RecallConfig(
            dataDirectory: folder,
            visualRecord: VisualRecordSettings(enabled: true, maxFramesPerSecond: 1)
        ),
        hardware: .heavy,
        database: try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()),
        mediaFiles: LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: key,
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    )
    let report = try RunLoopWait.run {
        await VisualSpike.runSynthetic(
            context: context,
            minutes: 1,
            screen: SyntheticScreen(width: 640, height: 480)
        )
    }
    try #require(report.problem == nil)
    let frame = try #require(
        try context.database.video.frames(from: .distantPast, to: .distantFuture).first
    )
    let settings = folder.appendingPathComponent(UserSettings.fileName)
    try Data("{}".utf8).write(to: settings)
    let output = folder.appendingPathComponent("frame.png")
    let command = try FrameCommand.parse([
        "--at", FrameTime.text(for: frame.capturedAt), "--out", output.path,
        "--data-dir", folder.path,
    ])
    let earlier = Data("earlier".utf8)
    try earlier.write(to: output)
    let opened = OSAllocatedUnfairLock(initialState: false)
    let hiding = LazyMediaFiles {
        opened.withLock { $0 = true }
        try Data(#"{"excludedHosts":["clinic.example"]}"#.utf8).write(to: settings)
        return try context.mediaFiles.store()
    }
    #expect(throws: ExitCode.self) {
        try command.save(to: output, from: context.database, files: hiding)
    }
    #expect(opened.withLock { $0 })
    #expect(try Data(contentsOf: output) == earlier)

    try Data("{}".utf8).write(to: settings)
    let saved = try command.save(to: output, from: context.database, files: context.mediaFiles)
    #expect(abs(saved.capturedAt.timeIntervalSince(frame.capturedAt)) <= 1)
    #expect(try Data(contentsOf: output).prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    let mode = try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions]
    #expect((mode as? NSNumber)?.intValue == 0o600)
}
