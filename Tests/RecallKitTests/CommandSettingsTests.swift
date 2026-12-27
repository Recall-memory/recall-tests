import Foundation
import RecallCore
import RecallScreen
import RecallStorage
import Testing
import os

@testable import RecallAudio
@testable import RecallKit

private let newApp = "com.example.New"

private final class ChangingScreen: ScreenSnapshotProvider {
    var duringRead: () throws -> Void = {}
    private var reads = 0

    func snapshot() throws -> ScreenSnapshot? {
        reads += 1
        try duringRead()
        return makeSnapshot("page \(reads)", app: "New", bundleID: newApp, title: "Page \(reads)")
    }

    func forgetLastRead() {}
}

private final class SilentInput: AudioInput, Sendable {
    func permission() -> AudioPermission { .granted }
    func start(
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {}
    func stop() async {}
}

private struct IgnoringHandler: AudioChunkHandler {
    func handle(_ chunk: AudioChunk) async throws {}
}

private struct TooManyLooks: Error {}

private struct Folder: Sendable {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-command-settings-\(UUID().uuidString)")
    let key = DatabaseKey.random()

    var config: URL { ConfigFile.url(in: url) }

    func exclude(_ bundleID: String) throws {
        _ = try ConfigFile.setExclusion(.app(bundleID), on: true, dataDirectory: url)
    }

    var mediaFiles: LazyMediaFiles {
        LazyMediaFiles { [url, key] in
            try EncryptedFileStore(
                dataDirectory: url,
                key: key,
                playbackFolder: url.appendingPathComponent("playback")
            )
        }
    }

    func open() throws -> RecallDatabase {
        try RecallDatabase.open(in: url, keyStore: InMemoryKeyStore(key: key))
    }

    func context() throws -> CaptureContext {
        try CaptureContext.forCommand(in: url, mediaFiles: mediaFiles, opening: open)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

private struct ScreenRig {
    let folder = Folder()
    let screen = ChangingScreen()
    let settings: CommandSettings
    let pipeline: CapturePipeline

    init() throws {
        let context = try folder.context()
        settings = CommandSettings(directory: folder.url, list: context.exclusions)
        pipeline = CapturePipeline(
            provider: screen,
            store: context.database.moments,
            live: context.exclusions
        )
        pipeline.follow(
            CommandSwitches(
                control: RecordingControl(dataDirectory: folder.url),
                session: { .unlocked },
                display: { .unlocked }
            ),
            settings: settings
        )
    }

    func capture() throws -> CaptureOutcome { try pipeline.captureOnce(with: settings) }

    func saves() throws -> Bool {
        if case .saved = try capture() { true } else { false }
    }
}

@Suite(.timeLimit(.minutes(4))) struct CommandSettingsTests {
    @Test func anAppLeftOutWhileTheHistoryOpensCounts() throws {
        let folder = Folder()
        defer { folder.remove() }
        let context = try CaptureContext.forCommand(
            in: folder.url,
            mediaFiles: folder.mediaFiles
        ) {
            let database = try folder.open()
            try folder.exclude(newApp)
            return database
        }
        #expect(context.config.exclusions.bundleIDs.contains(newApp))
        #expect(context.exclusions.current.bundleIDs.contains(newApp))
    }

    @Test func settingsLostWhileTheHistoryOpensStopTheCommand() throws {
        let folder = Folder()
        defer { folder.remove() }
        _ = try folder.open()
        try folder.exclude(newApp)
        #expect(throws: ConfigFileError.self) {
            _ = try CaptureContext.forCommand(
                in: folder.url,
                mediaFiles: folder.mediaFiles
            ) {
                let database = try folder.open()
                try FileManager.default.removeItem(at: folder.config)
                return database
            }
        }
    }

    @Test func anAppLeftOutBetweenTwoPicturesIsNotSavedAgain() throws {
        let rig = try ScreenRig()
        defer { rig.folder.remove() }
        #expect(try rig.saves())
        try rig.folder.exclude(newApp)
        let outcome = try rig.capture()
        guard case .excluded = outcome else {
            Issue.record("The page was not skipped: \(outcome)")
            return
        }
    }

    @Test func anAppLeftOutWhileItIsReadIsNotSaved() throws {
        let rig = try ScreenRig()
        defer { rig.folder.remove() }
        rig.screen.duringRead = { try rig.folder.exclude(newApp) }
        #expect(try rig.capture() == .nothingOnScreen)
    }

    @Test func settingsThatVanishOrBreakSaveNothing() throws {
        let rig = try ScreenRig()
        defer { rig.folder.remove() }
        try rig.folder.exclude("com.example.Other")
        #expect(try rig.saves())

        let saved = try Data(contentsOf: rig.folder.config)
        try FileManager.default.removeItem(at: rig.folder.config)
        #expect(throws: ConfigFileError.self) { try rig.saves() }

        try Data("{".utf8).write(to: rig.folder.config)
        #expect(throws: ConfigFileError.self) { try rig.saves() }

        try saved.write(to: rig.folder.config, options: .atomic)
        #expect(try rig.saves())
    }

    @Test func theSoundCheckReadsTheListFirstAndMutesAllWithoutIt() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let list = try folder.context().exclusions
        let rules = CommandSettings(directory: folder.url, list: list).checking {
            AudioSilence(bundleIDs: list.current.bundleIDs)
        }
        try folder.exclude(newApp)
        let silence = await rules()
        #expect(silence.bundleIDs.contains(newApp))
        #expect(!silence.everything)
        try Data("{".utf8).write(to: folder.config)
        #expect(await rules().everything)
    }

    @Test(arguments: [false, true])
    func aSoundRecordingFollowsTheListAndEndsOnlyWhenItStaysUnreadable(recovers: Bool)
        async throws
    {
        let folder = Folder()
        defer { folder.remove() }
        let context = try folder.context()
        let list = context.exclusions
        let recorder = AudioRecorder(
            context: context,
            chunkHandler: IgnoringHandler(),
            inputs: [.system: SilentInput()],
            options: AudioRecorderOptions(streams: [.system]),
            workFolder: folder.url.appendingPathComponent("work"),
            watchesSleep: false
        )
        let switches = CommandSwitches(
            control: RecordingControl(dataDirectory: folder.url),
            session: { .unlocked }
        )
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let followed = OSAllocatedUnfairLock(initialState: false)
        let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let saved = OSAllocatedUnfairLock(initialState: Data())
        let settings = CommandSettings(directory: folder.url, list: list)
        let work = {
            try await switches.record(
                with: recorder,
                streams: [.system],
                settings: settings,
                for: .seconds(60),
                now: { time.withLock { $0 } },
                wait: { _ in
                    let look = looks.withLock { looks in
                        looks += 1
                        return looks
                    }
                    switch look {
                    case 1:
                        try folder.exclude(newApp)
                    case 2:
                        followed.withLock { $0 = list.current.bundleIDs.contains(newApp) }
                        let content = try Data(contentsOf: folder.config)
                        saved.withLock { $0 = content }
                        try Data("{".utf8).write(to: folder.config)
                    case 3:
                        if recovers {
                            try saved.withLock { $0 }.write(to: folder.config, options: .atomic)
                        }
                    case 4:
                        time.withLock { $0 += .seconds(60) }
                    default:
                        throw TooManyLooks()
                    }
                }
            )
        }

        if recovers {
            #expect(try await work().stop == nil)
            #expect(looks.withLock { $0 } == 4)
        } else {
            await #expect(throws: ConfigFileError.self) { _ = try await work() }
            #expect(looks.withLock { $0 } == 3)
        }
        #expect(followed.withLock { $0 })
    }
}
