import ArgumentParser
import Foundation
import RecallCore
import RecallKit
import RecallServer
import RecallStorage
import Testing

@testable import RecallCLI

private struct Pictures {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database: RecallDatabase

    init(_ times: [(String, UInt32)]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        database = try RecallDatabase(
            databaseURL: folder.appendingPathComponent("test.db"),
            keyStore: InMemoryKeyStore()
        )
        for (time, display) in times {
            let date = try #require(FrameTime.date(from: time))
            let segment = try database.video.insertSegment(
                VideoSegment(
                    displayID: display,
                    file: "\(UUID().uuidString).mov.enc",
                    startedAt: date,
                    endedAt: date.addingTimeInterval(10),
                    bytes: 10,
                    width: 4,
                    height: 3
                )
            )
            _ = try database.video.insertFrame(
                FrameRecord(
                    capturedAt: date,
                    displayID: display,
                    videoSegmentID: try #require(segment.id),
                    offsetMilliseconds: 0
                )
            )
        }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func find(_ arguments: String...) throws -> String? {
        let command = try FrameCommand.parse(arguments + ["--out", "frame.png"])
        return FrameTime.text(for: try command.find(in: saved()).capturedAt)
    }

    var files: LazyMediaFiles {
        let folder = folder
        return LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: Data(repeating: 7, count: 32),
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    }

    func saved() throws -> SavedPictures {
        try SavedPictures(database: database, dataDirectory: folder, files: files)
    }

    func configure(_ settings: String) throws {
        try Data(settings.utf8).write(to: folder.appendingPathComponent(UserSettings.fileName))
    }

    func refusal(_ arguments: String...) -> String {
        do {
            let command = try FrameCommand.parse(arguments + ["--out", "frame.png"])
            return "saved \(try command.find(in: saved()))"
        } catch {
            return "\(error)"
        }
    }
}

@Test func frameRefusesAPictureFromAnotherDayAndNamesTheNearestOne() throws {
    let pictures = try Pictures([("2026-11-28 10:55:00", 1), ("2026-11-29 10:55:00", 1)])
    defer { pictures.remove() }
    #expect(
        pictures.refusal("--at", "2026-11-27 11:10")
            == "No picture to give within 10 minutes of 2026-11-27 11:10:00, so nothing was saved. "
            + "Recall may have none, your own rules may keep it back, or it can’t check it. It doesn’t say which. "
            + "The nearest one it can give is from 2026-11-28 10:55:00. "
            + "To save that one, use --at \"2026-11-28 10:55:00\"."
    )
    #expect(try pictures.find("--at", "2026-11-28 10:55:00") == "2026-11-28 10:55:00")
}

@Test func frameTakesAPictureUpToTenMinutesEitherSide() throws {
    let pictures = try Pictures([("2026-11-28 10:00:00", 1)])
    defer { pictures.remove() }
    #expect(try pictures.find("--at", "2026-11-28 09:50:00") == "2026-11-28 10:00:00")
    #expect(try pictures.find("--at", "2026-11-28 10:10:00") == "2026-11-28 10:00:00")
    #expect(pictures.refusal("--at", "2026-11-28 09:49:59").hasPrefix("No picture to give within"))
    #expect(pictures.refusal("--at", "2026-11-28 10:10:01").hasPrefix("No picture to give within"))
}

@Test func frameMeasuresTheDistanceOnTheChosenDisplay() throws {
    let pictures = try Pictures([("2026-11-28 10:00:00", 1), ("2026-11-28 12:00:00", 2)])
    defer { pictures.remove() }
    #expect(try pictures.find("--at", "2026-11-28 10:00:00") == "2026-11-28 10:00:00")
    let refusal = pictures.refusal("--at", "2026-11-28 10:00:00", "--display", "2")
    #expect(refusal.contains("The nearest one it can give is from 2026-11-28 12:00:00."))
    #expect(refusal.hasSuffix("use --at \"2026-11-28 12:00:00\" --display 2."))
}

@Test func frameSaysWhichDisplayAndHowFarFromTheTime() throws {
    let pictures = try Pictures([("2026-11-28 10:00:00", 1), ("2026-11-28 10:00:25", 2)])
    defer { pictures.remove() }
    let wanted = try #require(FrameTime.date(from: "2026-11-28 10:00:20"))
    let saved = try pictures.saved()
    let frame = try #require(try saved.near(wanted, displayID: nil))
    let displays = try saved.displays(near: wanted)
    #expect(displays == [1, 2])
    let line = FrameCommand.place(of: frame, wanted: wanted, displays: displays)
    #expect(line.hasPrefix("It shows display 2, 5.0 s after the time you asked for."))
    #expect(line.contains("Other displays with a picture within 10 minutes: 1."))
    let other = try #require(try saved.near(wanted, displayID: 1))
    let before = FrameCommand.place(of: other, wanted: wanted, displays: [])
    #expect(before == "It shows display 1, 20.0 s before the time you asked for.")
    let exact = FrameCommand.place(of: other, wanted: other.capturedAt, displays: [1])
    #expect(exact == "It shows display 1, at the time you asked for.")
    #expect(FrameCommand.place(of: other, wanted: nil, displays: []) == "It shows display 1.")
    try pictures.configure(#"{"excludedBundleIDs":["com.example.Vault"]}"#)
    #expect(try pictures.saved().displays(near: wanted).isEmpty)
}

@Test func frameFindsNothingInAHistoryWithoutPictures() throws {
    let pictures = try Pictures([])
    defer { pictures.remove() }
    let none = pictures.refusal("--at", "2026-11-28 10:00:00")
    #expect(none.hasSuffix("It doesn’t say which.") && !none.contains("nearest"))
    let moment = "No picture to give for that moment, so nothing was saved. "
    #expect(pictures.refusal("--moment", "4").hasPrefix(moment))
    #expect(pictures.refusal("--moment", UUID().uuidString).hasPrefix(moment))
}

@Test func frameExitsWithAnErrorBeforeSavingAnything() throws {
    let pictures = try Pictures([("2026-11-28 10:00:00", 1)])
    defer { pictures.remove() }
    let empty = pictures.folder.appendingPathComponent("empty")
    let out = pictures.folder.appendingPathComponent("frame.png")
    func save(at time: String) throws {
        let command = try FrameCommand.parse([
            "--at", time, "--out", out.path, "--data-dir", pictures.folder.path,
        ])
        _ = try command.save(to: out, from: pictures.database, files: pictures.files)
    }
    #expect(throws: ExitCode.failure) { try save(at: "2026-11-28 14:00:00") }
    for settings in [#"{"excludedBundleIDs":["com.example.Vault"]}"#, "{"] {
        try pictures.configure(settings)
        #expect(throws: ExitCode.failure) { try save(at: "2026-11-28 10:00:00") }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    let none = try FrameCommand.parse([
        "--at", "10m", "--out", out.path, "--data-dir", empty.path,
    ])
    #expect(throws: ExitCode.failure) { try none.run() }
    #expect(!FileManager.default.fileExists(atPath: out.path))
}

private let repeatedHour = (0..<8_784).lazy
    .map { Date(timeIntervalSince1970: 1_767_225_600 + Double($0) * 3_600) }
    .first { FrameTime.date(from: FrameTime.text(for: $0)) != $0 }

@Test(.enabled(if: repeatedHour != nil))
func frameSuggestsNoTimeThatWouldBeReadAsAnotherHour() throws {
    let nearest = try #require(repeatedHour)
    let error = NoPicture(wanted: nearest.addingTimeInterval(86_400), nearest: nearest)
    #expect(error.description.contains("The nearest one it can give is from"))
    #expect(!error.description.contains("use --at"))
}
