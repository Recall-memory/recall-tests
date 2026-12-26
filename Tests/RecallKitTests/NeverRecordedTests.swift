import Foundation
import RecallAudio
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing
import os

@testable import RecallKit

private final class Flag: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: false)
    var isSet: Bool { value.withLock { $0 } }
    func set(_ on: Bool) { value.withLock { $0 = on } }
}

private actor ScreenSource: CaptureSource {
    nonisolated let name: String
    private(set) var calls: [String] = []
    private let log: @Sendable (String) -> Void
    private var hangs = false
    private var failsStart = false
    private var waiting: CheckedContinuation<Void, Never>?
    nonisolated let slow = Flag()

    func hangNext(failingStart: Bool = false) {
        hangs = true
        failsStart = failingStart
    }
    func answer() {
        slow.set(false)
        waiting?.resume()
        waiting = nil
    }
    nonisolated func wait() async throws {
        while !slow.isSet { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
    }
    private func hang() async {
        guard hangs else { return }
        hangs = false
        await withCheckedContinuation {
            waiting = $0
            slow.set(true)
        }
    }

    init(name: String, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.name = name
        self.log = log
    }

    func start() async throws {
        calls.append("start")
        guard failsStart else { return }
        await hang()
        failsStart = false
        throw CancellationError()
    }
    func stop() async { calls.append("stop") }
    func apply(_ state: RecordingState) async {
        let call = state.paused ? "paused" : state.screenAway ? "held" : "recording"
        calls.append(call)
        log("\(name) \(call)")
        if !failsStart { await hang() }
    }
    func statusLine() async -> String { "fine" }
    func discardBuffered() async {}
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

private func folder() throws -> URL {
    let url = temporaryFolder()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeContext() throws -> CaptureContext {
    let folder = try folder()
    return CaptureContext(
        config: RecallConfig(dataDirectory: folder),
        hardware: .heavy,
        database: try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()),
        mediaFiles: LazyMediaFiles {
            try EncryptedFileStore(
                dataDirectory: folder,
                key: DatabaseKey.random(),
                playbackFolder: folder.appendingPathComponent("playback")
            )
        }
    )
}

private func fields(in folder: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: ConfigFile.url(in: folder))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func addingAndRemovingKeepsEverythingElseInTheFile() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let text = """
        {"excludedBundleIDs": ["com.example.Old", "", "odd one"],
         "excludedHosts": ["https://Kept.example/path", "??"],
         "captureIntervalSeconds": 3, "claudeHiddenBundleIDs": ["com.example.Hidden"]}
        """
    try Data(text.utf8).write(to: ConfigFile.url(in: folder))

    let first = try ConfigFile.setExclusion(
        .app("com.example.New"),
        on: true,
        dataDirectory: folder
    )
    let second = try ConfigFile.setExclusion(.site("new.example"), on: true, dataDirectory: folder)

    #expect(first.bundleIDs.isSuperset(of: ["com.example.New", "com.example.Old"]))
    #expect(second.hosts.contains("new.example"))
    #expect(second.bundleIDs.isSuperset(of: ExclusionList.defaults.bundleIDs))
    var saved = try fields(in: folder)
    #expect(
        saved["excludedBundleIDs"] as? [String]
            == ["com.example.Old", "", "odd one", "com.example.New"]
    )
    #expect(
        saved["excludedHosts"] as? [String] == ["https://Kept.example/path", "??", "new.example"]
    )
    #expect(saved["captureIntervalSeconds"] as? Double == 3)
    #expect(saved["claudeHiddenBundleIDs"] as? [String] == ["com.example.Hidden"])

    _ = try ConfigFile.setExclusion(.app("COM.example.old"), on: false, dataDirectory: folder)
    let last = try ConfigFile.setExclusion(.site("kept.example"), on: false, dataDirectory: folder)
    saved = try fields(in: folder)
    #expect(saved["excludedBundleIDs"] as? [String] == ["", "odd one", "com.example.New"])
    #expect(saved["excludedHosts"] as? [String] == ["??", "new.example"])
    #expect(!last.hosts.contains { $0.contains("Kept") })
}

@Test func aBrokenFileIsLeftAloneAndSaysSo() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = ConfigFile.url(in: folder)
    for text in ["{broken", #"{"unknown": 1}"#, #"{"excludedHosts": "a.example"}"#] {
        try Data(text.utf8).write(to: file)
        #expect(throws: (any Error).self) {
            try ConfigFile.setExclusion(.site("b.example"), on: true, dataDirectory: folder)
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
    }
}

@Test func recallsOwnListCannotBeRemoved() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let list = try ConfigFile.setExclusion(.site("chase.com"), on: false, dataDirectory: folder)
    #expect(list == .defaults)
    #expect(!ConfigFile.exists(in: folder))
}

@Test func onlyTheScreenRestartsAndOnlyAfterItStopped() async throws {
    let control = RecordingControl(dataDirectory: temporaryFolder())
    defer { try? FileManager.default.removeItem(at: control.dataDirectory) }
    try control.write(RecordingState(callMode: true))
    let log = Log()
    let text = ScreenSource(name: "Screen text", log: log.add)
    let video = ScreenSource(name: "Visual record", log: log.add)
    let audio = ScreenSource(name: "Audio", log: log.add)
    let live = LiveSources(sources: [text, audio, video])
    await live.start(control: control)
    let audioCalls = await audio.calls
    let before = log.all.count

    #expect(await live.restartScreen { log.add("changed") })

    #expect(
        Array(log.all[before...]) == [
            "Screen text held", "Visual record held", "changed", "Screen text recording",
            "Visual record recording",
        ]
    )
    #expect(await audio.calls == audioCalls)
    #expect(try control.read() == RecordingState(callMode: true))
    await live.stop()
}

@Test func aPauseNeverEndsBecauseTheListChanged() async throws {
    let control = RecordingControl(dataDirectory: temporaryFolder())
    defer { try? FileManager.default.removeItem(at: control.dataDirectory) }
    try control.write(RecordingState(paused: true))
    let video = ScreenSource(name: "Visual record")
    let live = LiveSources(sources: [video])
    await live.start(control: control)
    #expect(await live.restartScreen {})
    let calls = await video.calls
    #expect(!calls.contains("recording") && !calls.contains("held"))
    #expect(try control.read().paused)
    await live.stop()
}

@Test func changingTheListWhileNothingRunsStillFinishes() async {
    let log = Log()
    let live = LiveSources(sources: [ScreenSource(name: "Visual record")])
    #expect(await live.restartScreen { log.add("changed") })
    #expect(log.all == ["changed"])
}

@Test func aHeldScreenStaysHeldWhateverTheGateSays() {
    var held = RecordingState()
    held.screenAway = true
    #expect(AwayGate().adjusted(held).screenAway)
    #expect(!AwayGate().adjusted(RecordingState()).screenAway)
}

@Test func twoQuickChangesKeepTheScreenHeldUntilTheLastOneIsDone() {
    let list = LiveExclusions(.defaults)
    #expect(!list.isChanging)
    list.beginChange()
    list.beginChange()
    list.replace(bundleIDs: ["com.example.A"], hosts: ["a.example"])
    #expect(list.current.bundleIDs == ["com.example.A"] && list.current.hosts == ["a.example"])
    #expect(list.current.privateWindowMarkers == ExclusionList.defaults.privateWindowMarkers)
    list.endChange()
    #expect(list.isChanging)
    list.endChange()
    #expect(!list.isChanging)
}

@Test func aRecorderThatAnswersLateRecordsAgainWithEveryChange() async throws {
    let control = RecordingControl(dataDirectory: temporaryFolder())
    defer { try? FileManager.default.removeItem(at: control.dataDirectory) }
    try control.write(RecordingState())
    let log = Log()
    let list = LiveExclusions(.defaults)
    let video = ScreenSource(name: "Visual record", log: log.add)
    let live = LiveSources(
        sources: [video],
        answerWait: { _ in try await video.wait() }
    )
    await live.start(control: control)
    await video.hangNext()

    for _ in 0..<2 {
        list.beginChange()
        let restarted = await live.restartScreen {
            log.add("changed")
            list.endChange()
        }
        #expect(!restarted && list.isChanging)
    }
    #expect(!log.all.contains("changed"))
    #expect(await live.statusLines() == ["Visual record: not answering after 10 s"])

    await video.answer()
    try await waitFor { !list.isChanging && log.all.last == "Visual record recording" }
    #expect(!list.isChanging)
    #expect(
        Array(log.all.suffix(4)) == [
            "Visual record held", "changed", "changed", "Visual record recording",
        ]
    )
    list.beginChange()
    #expect(await live.restartScreen { list.endChange() })
    #expect(!list.isChanging)
    await live.stop()
}

@Test func stoppingAlsoEndsAChangeThatWaited() async throws {
    let control = RecordingControl(dataDirectory: temporaryFolder())
    defer { try? FileManager.default.removeItem(at: control.dataDirectory) }
    try control.write(RecordingState())
    let list = LiveExclusions(.defaults)
    let video = ScreenSource(name: "Visual record")
    let live = LiveSources(
        sources: [video],
        answerWait: { _ in try await video.wait() }
    )
    await live.start(control: control)
    await video.hangNext()
    list.beginChange()
    #expect(await !live.restartScreen { list.endChange() })
    await live.stop()
    #expect(list.isChanging)
    await video.answer()
    try await waitFor { !list.isChanging }
    #expect(!list.isChanging)
}

@Test func aChangeWhileRecallOpensItsHistoryStillCounts() throws {
    var context = try makeContext()
    defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
    let folder = context.dataDirectory
    _ = try ConfigFile.setExclusion(.app("com.example.New"), on: true, dataDirectory: folder)
    _ = try ConfigFile.setExclusion(.site("new.example"), on: true, dataDirectory: folder)
    #expect(!context.exclusions.current.hosts.contains("new.example"))
    try ConfigFile.useSaved(in: &context)
    for list in [context.exclusions.current, context.config.exclusions] {
        #expect(list.bundleIDs.contains("com.example.New") && list.hosts.contains("new.example"))
    }
}

@Test func everySettingChangedWhileRecallOpensItsHistoryCounts() throws {
    let made = try makeContext()
    defer { try? FileManager.default.removeItem(at: made.dataDirectory) }
    let file = ConfigFile.url(in: made.dataDirectory)
    func write(_ settings: String) throws {
        try Data(settings.utf8).write(to: file, options: .atomic)
    }
    func opened() throws -> CaptureContext {
        CaptureContext(
            config: try ConfigFile.load(dataDirectory: made.dataDirectory),
            hardware: made.hardware,
            database: made.database,
            mediaFiles: made.mediaFiles
        )
    }
    try write(
        """
        {"recordPrivateWindows": true, "visualRecord": {"enabled": true},
         "server": {"enabled": true}}
        """
    )
    var context = try opened()
    #expect(context.visualRecord.enabled && context.config.server.isEnabled)
    #expect(context.exclusions.current.recordsPrivateWindows)
    try write(
        """
        {"recordPrivateWindows": false, "visualRecord": {"enabled": false},
         "server": {"enabled": false}, "claudeHiddenBundleIDs": ["com.example.Vault"],
         "excludedHosts": ["new.example"]}
        """
    )
    try ConfigFile.useSaved(in: &context)
    #expect(context.config == (try ConfigFile.load(dataDirectory: made.dataDirectory)))
    #expect(!context.visualRecord.enabled && !context.config.server.isEnabled)
    #expect(!context.exclusions.current.recordsPrivateWindows)
    #expect(context.exclusions.current == context.config.exclusions)
    #expect(context.config.claudeHidden.bundleIDs.contains("com.example.Vault"))
    #expect(context.database === made.database && context.mediaFiles === made.mediaFiles)
}

@Test func aFileThatBreaksWhileRecallOpensItsHistoryStopsTheStart() throws {
    var context = try makeContext()
    defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
    let file = ConfigFile.url(in: context.dataDirectory)
    try Data("{".utf8).write(to: file, options: .atomic)
    #expect(throws: ConfigFileError.self) { try ConfigFile.useSaved(in: &context) }
}

@Test(arguments: [true, false])
func longerLimitsStayWhenTheFileGoesWhileRecallOpensItsHistory(wasSeen: Bool) throws {
    var context = try makeContext()
    defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
    let file = ConfigFile.url(in: context.dataDirectory)
    context.config.storage.textRetentionDays = 3650
    if wasSeen {
        try Data(#"{"storage": {"textRetentionDays": 3650}}"#.utf8).write(to: file)
        #expect(
            try ConfigFile.load(dataDirectory: context.dataDirectory).storage
                == context.config.storage
        )
        try FileManager.default.removeItem(at: file)
    }
    let limits = context.retention
    #expect(throws: ConfigFileError.self) { try ConfigFile.useSaved(in: &context) }
    #expect(context.retention == limits)
}

private final class Windows: WindowEventWatch, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    var isOn: Bool { lock.withLock { running } }
    func start(onEvent: @escaping @Sendable () -> Void) { lock.withLock { running = true } }
    func stop() { lock.withLock { running = false } }
}

@Test func systemSoundIsCheckedAgainAtTheClick() {
    let (list, log, windows) = (LiveExclusions(.defaults), Log(), Windows())
    let events = ListChangeEvents(windows, list: list)
    events.start { log.add("check") }
    #expect(windows.isOn && log.all.isEmpty)
    list.beginChange()
    #expect(log.all.count == 1)
    list.replace(bundleIDs: [], hosts: [])
    #expect(log.all.count == 2)
    events.stop()
    list.beginChange()
    #expect(!windows.isOn && log.all.count == 2)
    list.replace(bundleIDs: ["com.example.New"], hosts: [])
    #expect(log.all.count == 2)
    events.start { log.add("check") }
    #expect(windows.isOn && log.all.count == 3)
}

@Test func theRecorderOfSystemSoundFollowsTheListWhileItRuns() async {
    let (list, log) = (LiveExclusions(.defaults), Log())
    let sound = LiveSources.soundRules(list, windows: Windows()) { rules, _ in
        AudioSilence(bundleIDs: rules.bundleIDs)
    }
    sound.events.start { log.add("check") }
    #expect(await !sound.silencedApps().bundleIDs.contains("com.example.New"))
    list.replace(bundleIDs: ["com.example.New"], hosts: [])
    #expect(await sound.silencedApps().bundleIDs.contains("com.example.New"))
    #expect(log.all.count == 1)
    sound.events.stop()
}

@Test func aBrowserCallChecksWithPrivateWindowsAndKeepsEveryOtherRule() async {
    var exclusions = ExclusionList.defaults
    exclusions.recordsPrivateWindows = false
    let list = LiveExclusions(exclusions)
    list.replace(bundleIDs: ["com.example.New"], hosts: [])
    let sound = LiveSources.soundRules(list, windows: Windows()) {
        AudioSilence(
            bundleIDs: $0.bundleIDs,
            reason:
                "\($0.recordsPrivateWindows) \($0.recordsUnverifiedBrowserAudio) \($1.map { "\($0.bundleID) \($0.processID)" } ?? "every app")"
        )
    }
    #expect(await sound.silencedApps().reason == "false false every app")
    #expect(
        await sound.inBrowserCall("com.example.browser", 30).reason
            == "true true com.example.browser 30"
    )
    #expect(
        await sound.inBrowserCall("com.example.browser", 30).bundleIDs
            == sound.silencedApps().bundleIDs
    )
    #expect(!list.current.recordsPrivateWindows)
    #expect(!list.current.recordsUnverifiedBrowserAudio)
}

@Test func screenTextFollowsTheListBetweenTwoReads() throws {
    let context = try makeContext()
    defer { try? FileManager.default.removeItem(at: context.dataDirectory) }
    let reads = ["first words here", "second words here", "third words here"].enumerated().map {
        makeSnapshot($1, bundleID: "com.example.New", at: 1_800_000_000 + Double($0) * 60)
    }
    let list = LiveExclusions(.defaults)
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider(reads),
        store: context.database.moments,
        live: list
    )
    _ = try pipeline.captureOnce()
    #expect(try context.database.moments.count() == 1)
    list.replace(bundleIDs: ["com.example.New"], hosts: [])
    guard case .excluded = try pipeline.captureOnce() else {
        Issue.record("An app just added was read")
        return
    }
    #expect(try context.database.moments.count() == 1)
    list.replace(bundleIDs: [], hosts: [])
    _ = try pipeline.captureOnce()
    #expect(try context.database.moments.count() == 2)
}

@Test func aMissingFileNeverEmptiesTheListInUse() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = ConfigFile.url(in: folder)
    var app = ExclusionList.defaults
    app.bundleIDs.insert("com.example.Old")
    var site = ExclusionList.defaults
    site.hosts.append("old.example")
    for list in [app, site] {
        #expect(throws: ConfigFileError.self) {
            try ConfigFile.exclusions(in: folder, inUse: list)
        }
        #expect(throws: ConfigFileError.self) {
            try ConfigFile.setExclusion(
                .site("new.example"),
                on: true,
                inUse: list,
                dataDirectory: folder
            )
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    #expect(try ConfigFile.exclusions(in: folder, inUse: .defaults).isEmpty)
    _ = try ConfigFile.setExclusion(
        .app("com.example.Old"),
        on: true,
        inUse: .defaults,
        dataDirectory: folder
    )
    #expect(try ConfigFile.exclusions(in: folder, inUse: app) == [.app("com.example.Old")])
}

@Test func aLateStartThatFailsAlsoEndsTheChange() async throws {
    let control = RecordingControl(dataDirectory: temporaryFolder())
    defer { try? FileManager.default.removeItem(at: control.dataDirectory) }
    try control.write(RecordingState())
    let list = LiveExclusions(.defaults)
    let text = ScreenSource(name: "Screen text")
    await text.hangNext(failingStart: true)
    let live = LiveSources(
        sources: [text],
        startRetryWait: { _ in },
        answerWait: { _ in try await text.wait() }
    )
    await live.start(control: control)
    list.beginChange()
    #expect(await !live.restartScreen { list.endChange() })
    #expect(list.isChanging)
    await text.answer()
    try await waitFor {
        let calls = await text.calls
        return !list.isChanging && calls.filter { $0 == "start" }.count == 2
            && calls.last == "recording"
    }
    #expect(!list.isChanging)
    #expect(await text.calls.filter { $0 == "start" }.count == 2)
    #expect(await text.calls.last == "recording")
    await live.stop()
}
