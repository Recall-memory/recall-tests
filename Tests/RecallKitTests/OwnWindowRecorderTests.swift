import Foundation
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallScreen
@testable import RecallStorage

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.withLock { on } }
    func set(_ value: Bool) { lock.withLock { on = value } }
    private var asked: (@Sendable () -> Void)?
    func whenAsked(_ asked: (@Sendable () -> Void)?) { lock.withLock { self.asked = asked } }
    func answer() -> Bool {
        lock.withLock { asked }?()
        return isOn
    }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []
    var values: [Bool] { lock.withLock { seen } }
    func add(_ value: Bool) { lock.withLock { seen.append(value) } }
}

private struct Rig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-own-windows-\(UUID().uuidString)")
    let context: CaptureContext
    let windows = OwnWindows()
    let away = Switch()
    let control: RecordingControl
    let recorder: OwnWindowRecorder
    let old = Date().addingTimeInterval(-86_400)
    let session = CaptureSessionID()

    init(
        config: [String: Any] = [:],
        settle: TimeInterval = 0.02,
        tick: TimeInterval = 0.05,
        clock: @escaping @Sendable () -> Date = Rig.stoppedClock(),
        proves: (@Sendable (OwnWindowView, Date) throws -> Bool)? = nil
    ) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let folder = folder
        let key = DatabaseKey.random()
        context = CaptureContext(
            config: RecallConfig(dataDirectory: folder),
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
        let away = away
        control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        let pause = SavedPause(control: control)
        recorder = OwnWindowRecorder(
            context: context,
            windows: windows,
            isAway: { away.answer() },
            isPaused: { pause.isPaused },
            changes: pause.changes,
            timing: OwnWindowRecorder.Timing(settle: settle, tick: tick),
            now: clock,
            proves: proves
        )
        if !config.isEmpty { try write(config) }
    }

    static func stoppedClock() -> @Sendable () -> Date {
        let now = Date()
        return { now }
    }

    var review: OwnWindowReview { OwnWindowReview(context: context) }
    var database: RecallDatabase { context.database }

    func write(_ config: [String: Any], changedAt: Date? = nil) throws {
        let file = folder.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: config).write(to: file, options: .atomic)
        if let changedAt {
            try FileManager.default.setAttributes(
                [.modificationDate: changedAt],
                ofItemAtPath: file.path
            )
        }
    }

    @discardableResult
    func original(
        _ text: String = "ledger",
        app: String = "Notes",
        bundleID: String = "com.apple.Notes",
        url: String? = nil,
        at offset: TimeInterval = 0
    ) throws -> Moment {
        let moment = Moment(
            timestamp: old.addingTimeInterval(offset),
            appName: app,
            bundleID: bundleID,
            windowTitle: "\(app) window",
            url: url,
            text: text,
            source: .accessibility,
            updatedAt: old.addingTimeInterval(offset + 5)
        )
        try database.moments.insert(moment)
        return moment
    }

    @discardableResult
    func video(
        display: UInt32 = 1,
        daysAgo: Double,
        showing copies: [UUID] = []
    ) throws -> VideoSegment {
        let start = Date().addingTimeInterval(-daysAgo * 86_400)
        let files = try context.mediaFiles.store()
        let path = try files.write(
            Data("movie".utf8),
            kind: .video,
            startedAt: start,
            fileExtension: "mp4"
        )
        return try database.insertVideo(
            VideoSegment(
                displayID: display,
                file: path,
                startedAt: start,
                endedAt: start.addingTimeInterval(4),
                bytes: 5,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)],
            showing: copies
        )
    }

    static let standard = RecordedRules(
        .defaults,
        checks: BrowserDetection.checks(
            RecallConfig(dataDirectory: FileManager.default.temporaryDirectory)
        )
    )

    func picture(
        apps: [String]?,
        browserWindows: Int = 0,
        listsApps: Bool = true,
        isProven: Bool = true,
        showing copies: [UUID] = [],
        rules: RecordedRules? = Rig.standard
    ) throws {
        let files = try context.mediaFiles.store()
        let path = try files.write(
            Data("movie".utf8),
            kind: .video,
            startedAt: old,
            fileExtension: "mp4"
        )
        let saved = try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: old,
                endedAt: old.addingTimeInterval(4),
                bytes: try Data(contentsOf: files.folder.url(for: path)).count,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: old, offsetMilliseconds: 0)],
            showing: copies
        )
        guard let apps else { return }
        let list =
            listsApps ? VisibleApps(bundleIDs: apps, browserWindows: browserWindows) : nil
        try CoverageWriter(database: database, files: context.mediaFiles).attest(
            saved,
            evidence: SegmentEvidence(
                session: session,
                slots: [
                    CoverageSlot(
                        start: old,
                        end: old.addingTimeInterval(4),
                        state: .fresh(offsetMilliseconds: 0, source: .stream),
                        apps: isProven ? list : nil,
                        seenApps: isProven ? nil : list
                    )
                ],
                attribution: .captureFilter,
                rules: rules
            )
        )
    }

    func view(_ moments: [Moment] = [], spans: Bool = false, title: String = "Quick Search")
        throws -> OwnWindowView
    {
        let frames = try database.video.frames(
            from: old.addingTimeInterval(-10),
            to: old.addingTimeInterval(10)
        )
        return OwnWindowView(
            windowID: 9,
            title: title,
            text: "shown words",
            moments: moments,
            spans: spans ? [old.addingTimeInterval(-10)...old.addingTimeInterval(10)] : [],
            frames: spans ? frames : []
        )
    }

    func record(_ mode: OwnWindowRecording, paused: Bool = false) async {
        var state = RecordingState(paused: paused)
        state.ownWindows = mode
        await recorder.apply(state)
    }

    func start(_ mode: OwnWindowRecording) async throws {
        try await recorder.start()
        await record(mode)
    }

    var isRecording: Bool { windows.isApproved(9) }

    func copies() throws -> [Moment] {
        try database.moments.moments(from: .distantPast, to: .distantFuture)
            .filter { $0.bundleID == OwnApp.bundleID }
    }

    func becomes(_ recording: Bool) async throws -> Bool {
        for _ in 0..<4_000 {
            if isRecording == recording { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    func staysOut() async throws -> Bool {
        for _ in 0..<40 {
            if isRecording { return false }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try copies().isEmpty
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test func aRecallWindowOpenedAroundAPauseIsNotSavedFromIt() async throws {
    let rig = try Rig(settle: 0.3, clock: { Date() })
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.control.update { $0.paused = true }
    rig.recorder.show(try rig.view())
    try await Task.sleep(for: .seconds(1))
    #expect(try rig.copies().isEmpty)
    #expect(!rig.isRecording)

    let resumed = Date()
    try rig.control.update { $0.paused = false }
    #expect(try await rig.becomes(true))
    let copies = try rig.copies()
    #expect(copies.count == 1)
    #expect(copies.allSatisfy { $0.timestamp >= resumed })
    await rig.recorder.stop()
}

@Test func aQuickPauseWhileARecallWindowWaitsToBeSavedStartsItAgain() async throws {
    let rig = try Rig(settle: 2, clock: { Date() })
    defer { rig.remove() }
    try await rig.start(.always)
    rig.recorder.show(try rig.view())
    try rig.control.update { $0.paused = true }
    let resumed = Date()
    try rig.control.update { $0.paused = false }
    #expect(try await rig.becomes(true))
    #expect(try rig.copies().allSatisfy { $0.timestamp >= resumed })
    await rig.recorder.stop()
}

@Test func recallWindowsStayOutWhenTheChoiceIsOff() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.off)
    rig.recorder.setMarking(true)
    try rig.recorder.show(rig.view())
    #expect(try await rig.staysOut())
    #expect(await rig.recorder.statusLine() == "off")
}

@Test func anOpenRecallWindowIsSavedAsTextLabelledRecallBeforeItsPictures() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view([try rig.original()]))
    #expect(try rig.copies().isEmpty)
    #expect(try await rig.becomes(true))
    let copy = try #require(try rig.copies().first)
    #expect(copy.appName == "Recall")
    #expect(copy.windowTitle == "Quick Search")
    #expect(copy.text == "shown words")
}

@Test func markingStartsAndStopsRecallWindowsAtOnce() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.whileMarking)
    try rig.recorder.show(rig.view())
    #expect(try await rig.staysOut())
    rig.recorder.setMarking(true)
    #expect(try await rig.becomes(true))
    rig.recorder.setMarking(false)
    #expect(!rig.isRecording)
    await rig.recorder.settled()
    let ended = try #require(try rig.copies().last?.updatedAt)
    try await Task.sleep(for: .milliseconds(150))
    #expect(try rig.copies().last?.updatedAt == ended)
    #expect(try rig.copies().count == 1)
}

@Test func switchingOffPausingAndLockingStopRecallWindowsMidRecording() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    var off = RecordingState()
    off.ownWindows = .off
    rig.recorder.follow(off)
    #expect(!rig.isRecording)

    await rig.record(.always)
    #expect(try await rig.becomes(true))
    await rig.record(.always, paused: true)
    #expect(!rig.isRecording)

    await rig.record(.always)
    #expect(try await rig.becomes(true))
    rig.away.set(true)
    #expect(try await rig.becomes(false))
    let count = try rig.copies().count
    try rig.recorder.show(rig.view(title: "Timeline"))
    try await Task.sleep(for: .milliseconds(150))
    #expect(!rig.isRecording)
    #expect(try rig.copies().count == count)
}

private final class SlowDrawing: @unchecked Sendable {
    private let lock = NSLock()
    private var asks = 0
    private var finished = false
    private var frames: [ScreenFrame] = []

    var asked: Int { lock.withLock { asks } }
    var kept: [ScreenFrame] { lock.withLock { frames } }

    func finish() { lock.withLock { finished = true } }
    func keep(_ frame: ScreenFrame) { lock.withLock { frames.append(frame) } }

    func take() async -> OwnWindowPicture? {
        lock.withLock { asks += 1 }
        guard let buffer = PixelBuffers.make(width: 64, height: 36) else { return nil }
        let picture = OwnWindowPicture(pixelBuffer: buffer, displayID: 1)
        while !Task.isCancelled, !lock.withLock({ finished }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return picture
    }
}

private func reached(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}

@Test(.timeLimit(.minutes(5)), arguments: ["pause", "lock", "delete", "hide rule"])
func aSlowDrawingIsThrownAwayEvenWhenWhatEndedItIsOverAgain(_ ended: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let drawing = SlowDrawing()
    let away = rig.away
    let camera = OwnWindowCamera(
        windows: rig.windows,
        isBlocked: { away.isOn },
        take: { _, _ in await drawing.take() },
        deliver: { drawing.keep($0) }
    )
    rig.windows.onChange { camera.look() }
    defer {
        camera.stop()
        drawing.finish()
    }
    try await rig.start(.always)
    let page = try rig.view([rig.original()])
    rig.recorder.show(page)
    try await reached { drawing.asked >= 1 }
    let first = try #require(rig.windows.approved())

    switch ended {
    case "pause":
        try rig.control.update { $0.paused = true }
        await rig.record(.always, paused: true)
        #expect(!rig.isRecording)
        try rig.control.update { $0.paused = false }
        await rig.record(.always)
    case "delete":
        await rig.recorder.discardBuffered()
        #expect(!rig.isRecording)
        rig.recorder.show(page)
    case "lock":
        away.set(true)
        try await reached { !rig.isRecording }
        away.set(false)
        try rig.recorder.show(rig.view(title: "Timeline"))
    default:
        try rig.write(["claudeHiddenBundleIDs": ["com.apple.Notes"]])
        try await reached { !rig.isRecording }
        try rig.write([:])
        try rig.recorder.show(rig.view(title: "Timeline"))
    }
    try await reached { rig.windows.approved() != nil }
    let second = try #require(rig.windows.approved())
    #expect(second.token != first.token)
    #expect(drawing.kept.isEmpty)
    drawing.finish()
    try await reached { !drawing.kept.isEmpty }
    #expect(drawing.kept.map(\.ownWindow) == [second.token])
    await rig.recorder.stop()
}

private func always(paused: Bool) -> RecordingState {
    var state = RecordingState(paused: paused)
    state.ownWindows = .always
    return state
}

@Test func anAppThatHasNotSeenTheResumeYetNeverKeepsRecallWindowsOff() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    rig.recorder.follow(always(paused: false))
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    try rig.control.update { $0.paused = true }
    await rig.recorder.apply(always(paused: true))
    rig.recorder.follow(always(paused: true))
    #expect(!rig.isRecording)

    try rig.control.update { $0.paused = false }
    await rig.recorder.apply(always(paused: false))
    #expect(try await rig.becomes(true))
    rig.recorder.follow(always(paused: true))
    #expect(rig.isRecording)
    rig.recorder.follow(always(paused: false))
    #expect(rig.isRecording)
    await rig.recorder.stop()
}

@Test func aQuickPauseAndResumeInTheAppRecordsRecallWindowsAgain() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    try rig.control.update { $0.paused = true }
    rig.recorder.follow(always(paused: true))
    #expect(!rig.isRecording)
    #expect(await rig.recorder.statusLine() == "paused")
    try rig.control.update { $0.paused = false }
    rig.recorder.follow(always(paused: false))
    #expect(try await rig.becomes(true))
    #expect(try rig.copies().count == 2)
    await rig.recorder.stop()
}

@Test func aPauseDuringAResumeAlwaysWins() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    try rig.control.update { $0.paused = true }
    rig.recorder.follow(always(paused: true))
    try rig.control.update { $0.paused = false }
    rig.recorder.follow(always(paused: false))
    #expect(try await rig.becomes(true))
    try rig.control.update { $0.paused = true }
    rig.recorder.follow(always(paused: true))
    let count = try rig.copies().count

    await rig.recorder.apply(always(paused: false))
    #expect(await rig.recorder.statusLine() == "paused")
    try rig.recorder.show(rig.view(title: "Timeline"))
    try await staysPaused(rig)
    await rig.recorder.apply(always(paused: true))
    rig.recorder.follow(always(paused: false))
    try await staysPaused(rig)
    #expect(try rig.copies().count == count)
    await rig.recorder.stop()
}

private func staysPaused(_ rig: Rig) async throws {
    for _ in 0..<40 {
        #expect(!rig.isRecording)
        #expect(await rig.recorder.statusLine() == "paused")
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Test(arguments: ["unsaved", "unreadable"])
func aPauseTheFileDoesNotShowStopsRecallWindows(_ reason: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    func allowSaving(_ allowed: Bool) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: allowed ? 0o700 : 0o500],
            ofItemAtPath: rig.folder.path
        )
    }
    defer { try? allowSaving(true) }
    let observation = rig.control.observe { _ in }
    defer { observation.cancel() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    if reason == "unsaved" {
        try allowSaving(false)
        #expect(throws: RecordingControlError.self) {
            try rig.control.update { $0.paused = true }
        }
    } else {
        try Data("not switches".utf8).write(to: rig.control.fileURL)
    }
    rig.recorder.follow(always(paused: true))
    let count = try rig.copies().count
    await rig.recorder.apply(always(paused: false))
    try rig.recorder.show(rig.view(title: "Timeline"))
    try await staysPaused(rig)
    #expect(try rig.copies().count == count)
    await rig.recorder.stop()
}

private final class LatePause: @unchecked Sendable {
    private let lock = NSLock()
    private var arrives: (@Sendable () -> Void)?

    func arriveAtNextRead(_ pause: @escaping @Sendable () -> Void) {
        lock.withLock { arrives = pause }
    }

    func read() -> Bool {
        let pause = lock.withLock {
            defer { arrives = nil }
            return arrives
        }
        pause?()
        return pause == nil
    }
}

@Test func aPauseThatComesWhileAResumeIsReadStays() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let late = LatePause()
    let recorder = OwnWindowRecorder(
        context: rig.context,
        windows: OwnWindows(),
        isPaused: { late.read() }
    )
    try await recorder.start()
    await recorder.apply(always(paused: false))
    #expect(await recorder.statusLine() != "paused")
    late.arriveAtNextRead { recorder.follow(always(paused: true)) }
    await recorder.apply(always(paused: false))
    #expect(await recorder.statusLine() == "paused")
    await recorder.stop()
}

@Test func aRecorderThatCannotReadThePauseObeysTheApp() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let windows = OwnWindows()
    let recorder = OwnWindowRecorder(context: rig.context, windows: windows)
    try await recorder.start()
    await recorder.apply(always(paused: false))
    #expect(await recorder.statusLine() != "paused")
    recorder.follow(always(paused: true))
    #expect(await recorder.statusLine() == "paused")
    await recorder.stop()
}

@Test func contentThatChangesWaitsForItsOwnCheck() async throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view([try rig.original()]))
    #expect(try await rig.becomes(true))
    rig.recorder.hold()
    #expect(!rig.isRecording)
    let secret = try rig.original(app: "Vault", bundleID: "com.example.Vault", at: 60)
    try rig.recorder.show(rig.view([secret]))
    #expect(!rig.isRecording)
    try await Task.sleep(for: .milliseconds(150))
    #expect(!rig.isRecording)
    #expect(try rig.copies().count == 1)
}

@Test(.timeLimit(.minutes(5)))
func typingWithoutAPauseIsStillSavedAboutOnceASecond() async throws {
    let rig = try Rig(settle: 0.25, tick: 2, clock: { Date() })
    defer { rig.remove() }
    try await rig.start(.always)
    let start = ContinuousClock.now
    var typed = 0
    while try rig.copies().count < 3, typed < 300 {
        typed += 1
        rig.recorder.hold()
        try rig.recorder.show(rig.view(title: "typed \(typed)"))
        try await Task.sleep(for: .milliseconds(100))
    }
    let took = ContinuousClock.now - start
    let copies = try rig.copies()
    #expect(copies.count >= 3, "\(copies.count) of \(typed) in \(took)")
    #expect(copies.count <= Int(took / .milliseconds(250)) + 1, "\(copies.count) in \(took)")
    while try !rig.copies().contains(where: { $0.windowTitle == "typed \(typed)" }) {
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Test func thePageAfterARefusedOneWaitsAsLongAsAnyOther() async throws {
    let rig = try Rig(
        config: ["claudeHiddenBundleIDs": ["com.example.Vault"]],
        settle: 0.3,
        clock: { Date() }
    )
    defer { rig.remove() }
    let secret = try rig.original(app: "Vault", bundleID: "com.example.Vault", at: 600)
    try await rig.start(.always)
    try rig.recorder.show(rig.view([secret]))
    try await Task.sleep(for: .milliseconds(1_200))
    #expect(!rig.isRecording)
    let changed = ContinuousClock.now
    rig.recorder.hold()
    try rig.recorder.show(rig.view(title: "allowed"))
    #expect(try await rig.becomes(true))
    #expect(ContinuousClock.now - changed >= .milliseconds(290))
}

@Test func aRefusedPageBetweenLettersIsNeverSavedOrApproved() async throws {
    let rig = try Rig(
        config: ["claudeHiddenBundleIDs": ["com.example.Vault"]],
        settle: 0.05,
        tick: 2,
        clock: { Date() }
    )
    defer { rig.remove() }
    let secret = try rig.original(app: "Vault", bundleID: "com.example.Vault", at: 600)
    try await rig.start(.always)
    for turn in 1...12 {
        rig.recorder.hold()
        try rig.recorder.show(rig.view([secret], title: "secret \(turn)"))
        for _ in 0..<12 {
            #expect(!rig.isRecording)
            try await Task.sleep(for: .milliseconds(8))
        }
        rig.recorder.hold()
        try rig.recorder.show(rig.view(title: "typed \(turn)"))
        try await Task.sleep(for: .milliseconds(90))
    }
    #expect(try rig.copies().allSatisfy { $0.windowTitle.hasPrefix("typed") })
    #expect(try !rig.copies().isEmpty)
}

@Test func aWindowWithUnchangedContentCarriesOnAfterAHold() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    rig.recorder.hold()
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    #expect(try rig.copies().count == 1)
}

@Test func everyApprovalComesAfterACheckOfWhatIsShownNow() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let log = Log()
    let windows = rig.windows
    rig.away.whenAsked { log.add(windows.isApproved(9)) }
    try await rig.start(.always)
    var checks = 0
    for title in ["one", "one", "two", "two", "one"] {
        rig.recorder.hold()
        #expect(!rig.isRecording)
        await rig.recorder.settled()
        checks = log.values.count
        try rig.recorder.show(rig.view(title: title))
        #expect(try await rig.becomes(true))
        let since = log.values.dropFirst(checks)
        #expect(since.first == false, "\(title)")
    }
    try rig.recorder.show(rig.view(title: "three"))
    #expect(!rig.isRecording)
    rig.recorder.show(nil)
    #expect(!rig.isRecording)
}

@Test func nothingButShowingTheWindowAgainEndsAWait() async throws {
    for wasShown in [true, false] {
        let rig = try Rig(settle: 0.005, tick: 0.01)
        defer { rig.remove() }
        try await rig.start(.always)
        if wasShown {
            try rig.recorder.show(rig.view())
            #expect(try await rig.becomes(true))
        }
        let copies = try rig.copies().count
        rig.recorder.hold()
        var always = RecordingState()
        always.ownWindows = .always
        for _ in 0..<2 {
            rig.recorder.follow(always)
            rig.recorder.setMarking(true)
            await rig.record(.whileMarking)
            rig.recorder.setMarking(false)
            await rig.record(.always, paused: true)
            await rig.record(.always)
            await rig.recorder.stop()
            try await rig.recorder.start()
            for _ in 0..<20 {
                #expect(!rig.isRecording)
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        #expect(try rig.copies().count == copies)
        try rig.recorder.show(rig.view())
        #expect(try await rig.becomes(true))
    }
}

@Test func aWindowHeldBeforeItsFirstCheckWaitsForTheNextOne() async throws {
    let rig = try Rig(settle: 0.3, tick: 0.02)
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view(title: "old"))
    rig.recorder.hold()
    for _ in 0..<120 {
        #expect(!rig.isRecording)
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(try rig.copies().isEmpty)
    try rig.recorder.show(rig.view(title: "new"))
    #expect(try await rig.becomes(true))
    #expect(try rig.copies().map(\.windowTitle) == ["new"])
}

@Test func aRuleAddedDuringAWaitKeepsTheSameWindowOut() async throws {
    let rig = try Rig(tick: 30)
    defer { rig.remove() }
    let shown = try rig.original(app: "Vault", bundleID: "com.example.Vault")
    try await rig.start(.always)
    try rig.recorder.show(rig.view([shown]))
    #expect(try await rig.becomes(true))
    rig.recorder.hold()
    try rig.write(["claudeHiddenBundleIDs": ["com.example.Vault"]])
    try rig.recorder.show(rig.view([shown]))
    for _ in 0..<40 {
        #expect(!rig.isRecording)
        try await Task.sleep(for: .milliseconds(3))
    }
}

@Test func hiddenExcludedAndUnknownSourcesKeepAWindowOut() throws {
    let rig = try Rig(config: [
        "claudeHiddenBundleIDs": ["com.example.Vault"], "claudeHiddenHosts": ["bank.example"],
        "excludedBundleIDs": ["com.example.Diary"], "excludedHosts": ["clinic.example"],
    ])
    defer { rig.remove() }
    let safari = "com.apple.Safari"
    let allowed = [
        try rig.original(),
        try rig.original(app: "Safari", bundleID: safari, url: "https://docs.example/a", at: 100),
    ]
    #expect(try rig.review.allows(rig.view(allowed)))
    let refused = [
        try rig.original(app: "Vault", bundleID: "com.example.Vault", at: 200),
        try rig.original(app: "Diary", bundleID: "com.example.Diary", at: 300),
        try rig.original(app: "Safari", bundleID: safari, url: "https://my.bank.example/", at: 400),
        try rig.original(app: "Safari", bundleID: safari, url: "https://clinic.example/", at: 500),
        try rig.original(app: "Safari", bundleID: safari, at: 600),
        try rig.original(app: "Nameless", bundleID: "", at: 700),
        try rig.original(app: "Recall", bundleID: OwnApp.bundleID, at: 800),
    ]
    for moment in refused {
        #expect(try !rig.review.allows(rig.view(allowed + [moment])), "\(moment.appName)")
    }
}

@Test func nearbyHistoryAndDeletedMomentsKeepAWindowOut() throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
    defer { rig.remove() }
    let shown = try rig.original()
    #expect(try rig.review.allows(rig.view([shown], spans: true)))
    try rig.original(app: "Vault", bundleID: "com.example.Vault", at: 6)
    #expect(try !rig.review.allows(rig.view([shown], spans: true)))
    #expect(try rig.review.allows(rig.view([shown])))
    _ = try rig.database.deleteRecords(from: rig.old, to: rig.old.addingTimeInterval(1))
    #expect(try !rig.review.allows(rig.view([shown])))
}

@Test(arguments: [false, true])
func aPageEmptiedByADeleteKeepsAWindowOut(listsApps: Bool) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let page = try rig.original()
    try rig.picture(apps: listsApps ? ["com.apple.Notes"] : nil)
    let timeline = try rig.view(spans: true)
    var picture = timeline
    picture.spans = []
    var span = timeline
    span.frames = []
    let views = [try rig.view([page]), timeline, picture, span]
    for view in views { #expect(try rig.review.allows(view, more: !listsApps)) }

    _ = try rig.database.deleteRecords(
        from: rig.old.addingTimeInterval(4.5),
        to: rig.old.addingTimeInterval(60)
    )

    #expect(try rig.database.video.frameCount() == 1)
    #expect(try rig.database.moments.count() == 1)
    for view in views {
        #expect(try !rig.review.allows(view))
        #expect(try !rig.review.allows(view, more: true))
    }
}

@Test func aWindowShowingAnEarlierCopyIsLeftOutSoReplayCannotLoop() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.original(app: "Recall", bundleID: OwnApp.bundleID, at: 3)
    #expect(try !rig.review.allows(rig.view([shown], spans: true)))
}

@Test func recordingMoreShowsOnlyRecallRecordingsMadeUnderTheRulesInEffect() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    let copy = try rig.original(app: "Recall", bundleID: OwnApp.bundleID, at: 3)
    let views = [try rig.view([shown], spans: true), try rig.view([copy])]
    func shows() throws -> [Bool] { try views.map { try rig.review.allows($0, more: true) } }
    #expect(try shows() == [false, false])
    func note(_ copy: Moment) throws {
        _ = try WindowCopyRules.note(
            copy.id,
            under: ConfigFile.load(dataDirectory: rig.folder),
            in: rig.folder,
            database: rig.database
        )
    }
    try note(copy)
    #expect(try shows() == [true, true])
    #expect(try views.map { try rig.review.allows($0) } == [false, false])
    let file = rig.folder.appendingPathComponent("own-windows.json")
    let old = try Data(contentsOf: file)
    let time = rig.old.timeIntervalSinceReferenceDate
    let timedHide: [String: Any] = [
        "aiHiddenIntervals": [
            ["bundleID": "com.example.Vault", "start": time + 1_000, "end": time + 2_000]
        ]
    ]
    try rig.write(timedHide)
    #expect(try shows() == [false, false])
    try note(try rig.original(app: "Recall", bundleID: OwnApp.bundleID, at: 50))
    try old.write(to: file)
    #expect(try shows() == [false, false])
    for rules in [
        ["excludedBundleIDs": ["com.example.Diary"]], ["excludedHosts": ["clinic.example"]],
        ["claudeHiddenBundleIDs": ["com.example.Vault"]],
    ] {
        try rig.write(rules)
        #expect(try shows() == [false, false], "\(rules)")
        try note(try rig.original(app: "Recall", bundleID: OwnApp.bundleID, at: 100))
        #expect(try shows() == [false, false], "\(rules)")
    }
    for rules in [
        ["excludedBundleIDs": [OwnApp.bundleID]], ["claudeHiddenBundleIDs": [OwnApp.bundleID]],
    ] {
        try rig.write(rules)
        let last = try rig.original(app: "Recall", bundleID: OwnApp.bundleID, at: 200)
        try note(last)
        #expect(try !rig.review.allows(rig.view([last]), more: true), "\(rules)")
    }
}

@Test func recordingMoreShowsAPictureOfRecallOnlyThroughItsOwnRecording() throws {
    let recall = ["com.apple.Notes", OwnApp.bundleID]
    for (rules, apps, isCopy, allowed) in [
        ([:], recall, true, true), ([:], recall, false, false),
        (["claudeHiddenBundleIDs": ["com.example.Vault"]], recall, true, true),
        (["claudeHiddenBundleIDs": ["com.example.Vault"]], recall, false, false),
        (
            ["claudeHiddenBundleIDs": ["com.example.Vault"]], ["com.example.Vault"] + recall, true,
            false
        ),
        (["excludedBundleIDs": ["com.apple.Notes"]], recall, true, false),
    ] as [([String: [String]], [String], Bool, Bool)] {
        let rig = try Rig(config: rules)
        defer { rig.remove() }
        let front =
            isCopy
            ? try rig.original(app: "Recall", bundleID: OwnApp.bundleID)
            : try rig.original(app: "Reader", bundleID: "com.example.Reader")
        if isCopy {
            _ = try WindowCopyRules.note(
                front.id,
                under: ConfigFile.load(dataDirectory: rig.folder),
                in: rig.folder,
                database: rig.database
            )
        }
        try rig.picture(apps: apps.sorted(), showing: isCopy ? [front.id] : [])
        let view = try rig.view([front], spans: true)
        #expect(try rig.review.allows(view, more: true) == allowed, "\(rules) \(apps) \(isCopy)")
        #expect(try !rig.review.allows(view))
    }
}

@Test func aRecallWindowShowingItsOwnLatestRecordingKeepsRecording() async throws {
    let clock = StoppedClock()
    let rig = try Rig(clock: { clock.now })
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    let copy = try #require(try rig.copies().last)
    clock.move(by: 1)
    var view = try rig.view([copy], title: "Timeline")
    view.spans = [copy.timestamp.addingTimeInterval(-8)...copy.timestamp.addingTimeInterval(8)]
    rig.recorder.show(view)
    try await Task.sleep(for: .milliseconds(200))
    #expect(!rig.isRecording)
    var state = RecordingState()
    state.ownWindows = .always
    state.ownWindowsMore = true
    rig.recorder.follow(state)
    #expect(try await rig.becomes(true))
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.isRecording)
    _ = try rig.database.deleteRecords(from: copy.timestamp, to: clock.now)
    #expect(try await rig.becomes(false))
    #expect(try rig.copies().isEmpty)
}

@Test func aCopyAlwaysExpiresBeforeTheMemoryItShows() throws {
    let day: TimeInterval = 86_400
    let now = Date()
    for days in [1, 5, 30, 90] {
        let life = OwnWindowReview.copyLife(textDays: days)
        let oldest = OwnWindowReview.oldestShown(textDays: days, now: now)
        #expect(life > 0)
        #expect(oldest.addingTimeInterval(Double(days) * day) >= now.addingTimeInterval(life - 1))
    }
    let rig = try Rig(config: ["storage": ["textRetentionDays": 90]])
    defer { rig.remove() }
    let recent = try rig.original(at: -80 * day)
    let expiring = try rig.original(at: -85 * day)
    #expect(try rig.review.allows(rig.view([recent])))
    #expect(try !rig.review.allows(rig.view([recent, expiring])))
}

@Test func theRetentionJobKeepsFreshCopiesAndDropsOldOnes() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let day: TimeInterval = 86_400
    try rig.original("expired", at: -95 * day)
    for age in [10.0, 2] {
        try rig.original("copy", app: "Recall", bundleID: OwnApp.bundleID, at: -age * day)
    }
    let job = RetentionJob(
        database: rig.database,
        mediaFolder: MediaFolder(dataDirectory: rig.folder),
        policy: rig.context.retention
    )
    _ = try job.run()
    #expect(try rig.copies().count == 1)
}

@Test func picturesNeedAProvenListOfAppsBeforeTheyAreCopied() throws {
    for (apps, allowed) in [
        (nil, false), (["com.apple.Notes"], true),
        (["com.apple.Notes", "com.example.Vault"], false),
        (["com.apple.Notes", OwnApp.bundleID], false),
    ] as [([String]?, Bool)] {
        let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
        defer { rig.remove() }
        let shown = try rig.original()
        try rig.picture(apps: apps)
        #expect(try rig.review.allows(rig.view([shown], spans: true)) == allowed, "\(apps ?? [])")
    }
    let rig = try Rig(config: ["claudeHiddenHosts": ["bank.example"]])
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: ["com.apple.Notes", "com.apple.Safari"], browserWindows: 1)
    #expect(try !rig.review.allows(rig.view([shown], spans: true)))
}

private func rules(_ change: (inout RecallConfig) -> Void) -> RecordedRules? {
    var config = RecallConfig(dataDirectory: FileManager.default.temporaryDirectory)
    change(&config)
    return RecordedRules(config.exclusions, checks: BrowserDetection.checks(config))
}

@Test func aPictureFromBeforeASiteWasExcludedIsNotCopied() throws {
    let notes = ["com.apple.Notes"]
    let safari = notes + ["com.apple.Safari"]
    let site: [String: Any] = ["excludedHosts": ["clinic.example"]]
    let suite: [String: Any] = ["excludedBundleIDs": ["com.example.suite"]]
    let fork = rules { $0.neverBrowserBundleIDs = ["org.example.fork"] }
    let open = rules { $0.exclusions.recordsPrivateWindows = true }
    let cases:
        [(apps: [String], then: RecordedRules?, now: [String: Any], usual: Bool, more: Bool)] = [
            (safari, Rig.standard, [:], true, true), (safari, Rig.standard, site, false, false),
            (safari, nil, [:], false, true), (safari, nil, site, false, true),
            (notes, Rig.standard, site, true, true), (notes, nil, [:], false, true),
            (notes, fork, [:], false, false), (notes, open, [:], false, false),
            (notes + ["com.example.suite.viewer"], Rig.standard, suite, false, false),
        ]
    for one in cases {
        let rig = try Rig(config: one.now)
        defer { rig.remove() }
        let shown = try rig.original()
        try rig.picture(
            apps: one.apps,
            browserWindows: one.apps == safari ? 1 : 0,
            rules: one.then
        )
        let view = try rig.view([shown], spans: true)
        #expect(try rig.review.allows(view) == one.usual, "\(one)")
        #expect(try rig.review.allows(view, more: true) == one.more, "\(one)")
    }
}

@Test func aPartOfAnExcludedAppInFrontIsNotCopiedEvenWithoutAList() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.original(app: "Viewer", bundleID: "com.example.suite.viewer")
    try rig.picture(apps: nil)
    var view = try rig.view(spans: true)
    view.spans = []
    #expect(view.frames.count == 1 && view.frames.allSatisfy { $0.momentRowID != nil })
    #expect(try rig.review.allows(view, more: true))
    try rig.write(["excludedBundleIDs": ["com.example.suite"]])
    #expect(try !rig.review.allows(view, more: true))
}

@Test func aPartOfAnExcludedAppBesideThePictureIsNotCopiedEither() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: nil)
    var view = try rig.view([shown], spans: true)
    view.spans = []
    try rig.original(app: "Viewer", bundleID: "com.example.suite.viewer", at: 1)
    #expect(try rig.review.allows(view, more: true))
    try rig.write(["excludedBundleIDs": ["com.example.suite"]])
    #expect(try !rig.review.allows(view, more: true))
}

@Test func aListWithoutAppsIsStillRefusedByRulesThatFail() throws {
    let open = rules { $0.exclusions.recordsPrivateWindows = true }
    for (then, allowed) in [(nil, true), (Rig.standard, true), (open, false)] {
        let rig = try Rig()
        defer { rig.remove() }
        let shown = try rig.original()
        try rig.picture(apps: ["com.apple.Notes"], listsApps: false, rules: then)
        let view = try rig.view([shown], spans: true)
        #expect(try rig.review.allows(view, more: true) == allowed)
        #expect(try !rig.review.allows(view))
        try rig.write(["excludedHosts": ["clinic.example"]])
        #expect(try rig.review.allows(view, more: true) == (then == nil))
    }
}

@Test func anUnprovenListCountsOnlyWithRecordMoreAndStillKeepsExcludedAppsOut() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: ["com.apple.Notes", "com.example.Vault"], isProven: false)
    let view = try rig.view([shown], spans: true)
    #expect(try !rig.review.allows(view))
    #expect(try rig.review.allows(view, more: true))
    for (key, isAllowed) in [("excludedBundleIDs", false), ("claudeHiddenBundleIDs", true)] {
        try rig.write([key: ["com.example.Vault"]])
        #expect(try rig.review.allows(view, more: true) == isAllowed, "\(key)")
        #expect(try !rig.review.allows(view), "\(key)")
    }
}

@Test(arguments: [(0, true), (1, false)])
func anUnprovenListIsJudgedForALaterSiteOnlyIfABrowserMayHaveRun(
    browserWindows: Int,
    isAllowed: Bool
) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(
        apps: ["com.apple.Notes"],
        browserWindows: browserWindows,
        isProven: false
    )
    let view = try rig.view([shown], spans: true)
    #expect(try rig.review.allows(view, more: true))
    try rig.write(["excludedHosts": ["clinic.example"]])
    #expect(try rig.review.allows(view, more: true) == isAllowed)
}

@Test(arguments: [true, false])
func aWindowOnlyRecordMoreAllowsIsNeverProven(isProven: Bool) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: ["com.apple.Notes"], isProven: isProven)
    try await rig.recorder.start()
    var state = RecordingState()
    state.ownWindows = .always
    state.ownWindowsMore = true
    await rig.recorder.apply(state)
    try rig.recorder.show(rig.view([shown], spans: true))
    #expect(try await rig.becomes(true))
    let token = try #require(rig.windows.approvedToken(9))
    #expect(rig.windows.isProven(token) == isProven)
}

@Test func aPageOnlyRecordMoreAllowsIsNeverProven() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    var view = try rig.view(title: "Settings: Hidden Apps")
    #expect(try rig.review.allows(view))
    view.needsMore = true
    #expect(try !rig.review.allows(view))
    #expect(try rig.review.allows(view, more: true))
    try await rig.recorder.start()
    var state = RecordingState()
    state.ownWindows = .always
    state.ownWindowsMore = true
    await rig.recorder.apply(state)
    rig.recorder.show(view)
    #expect(try await rig.becomes(true))
    let token = try #require(rig.windows.approvedToken(9))
    #expect(!rig.windows.isProven(token))
}

private final class ProofAnswers: @unchecked Sendable {
    struct NoAnswer: Error {}
    private let lock = NSLock()
    private let failures: Int
    private var asked = 0
    private var failing: (@Sendable () -> Void)?
    init(failures: Int) { self.failures = failures }
    func whenFailing(_ failing: @escaping @Sendable () -> Void) {
        lock.withLock { self.failing = failing }
    }
    var count: Int { lock.withLock { asked } }
    func answer() throws -> Bool {
        try lock.withLock {
            asked += 1
            if asked <= failures {
                failing?()
                throw NoAnswer()
            }
            return true
        }
    }
}

@Test(arguments: [1, 2])
func aWindowWithoutAnAnswerAboutItsProofIsAskedOnceMoreBeforeTheNextCheck(
    failures: Int
) async throws {
    let answers = ProofAnswers(failures: failures)
    let rig = try Rig(tick: 3_600, proves: { _, _ in try answers.answer() })
    defer { rig.remove() }
    try await rig.recorder.start()
    var state = RecordingState()
    state.ownWindows = .always
    state.ownWindowsMore = true
    await rig.recorder.apply(state)
    try rig.recorder.show(rig.view())
    for _ in 0..<4_000 where answers.count < 2 {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(answers.count == 2)
    if failures == 1 {
        #expect(try await rig.becomes(true))
        let token = try #require(rig.windows.approvedToken(9))
        #expect(rig.windows.isProven(token))
    } else {
        try await Task.sleep(for: .milliseconds(200))
        #expect(!rig.isRecording)
    }
    #expect(answers.count == 2)
}

@Test func aSecondTryThatCannotReadTheSettingsLeavesTheWindowToTheNextCheck() async throws {
    let answers = ProofAnswers(failures: 1)
    let rig = try Rig(tick: 3_600, proves: { _, _ in try answers.answer() })
    defer { rig.remove() }
    let file = rig.folder.appendingPathComponent("config.json")
    answers.whenFailing { try? Data("{".utf8).write(to: file) }
    try await rig.recorder.start()
    var state = RecordingState()
    state.ownWindows = .always
    state.ownWindowsMore = true
    await rig.recorder.apply(state)
    let view = try rig.view()
    rig.recorder.show(view)
    for _ in 0..<4_000 where answers.count < 1 {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(answers.count == 1)
    try await Task.sleep(for: .milliseconds(300))
    #expect(!rig.isRecording)
    #expect(await rig.recorder.statusLine() == "recording")
    try rig.write([:])
    rig.recorder.hold()
    rig.recorder.show(view)
    #expect(try await rig.becomes(true))
    #expect(try rig.copies().count == 1)
}

@Test(arguments: [(["com.apple.Notes"], true), (["com.apple.Notes", "com.apple.Safari"], false)])
func aBrowserWithoutACountedWindowStillKeepsAHiddenSiteOut(
    apps: [String],
    isAllowed: Bool
) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: apps, browserWindows: 0)
    let view = try rig.view([shown], spans: true)
    #expect(try rig.review.allows(view))
    try rig.write(["claudeHiddenHosts": ["bank.example"]])
    #expect(try rig.review.allows(view) == isAllowed)
    #expect(try rig.review.allows(view, more: true) == isAllowed)
}

@Test func aChangedBrowserListHidesEarlierRecordingsOfRecall() throws {
    let folder = FileManager.default.temporaryDirectory
    func print(_ change: (inout RecallConfig) -> Void = { _ in }) throws -> String {
        var config = RecallConfig(dataDirectory: folder)
        change(&config)
        return try WindowCopyRules.fingerprint(config)
    }
    let fork = try print { $0.neverBrowserBundleIDs = ["org.example.fork", "org.example.b"] }
    #expect(try fork != print())
    #expect(
        try fork != print { $0.alwaysBrowserBundleIDs = ["org.example.fork", "org.example.b"] }
    )
    #expect(try fork == print { $0.neverBrowserBundleIDs = ["org.example.B", "org.example.fork"] })
}

@Test func recordingMoreAcceptsAPictureWithNoListButNeverOneItCanTellIsExcluded() throws {
    let rules: [String: Any] = [
        "excludedBundleIDs": ["com.example.Diary"], "excludedHosts": ["clinic.example"],
        "claudeHiddenBundleIDs": ["com.example.Vault"],
    ]
    for (apps, allowed) in [
        (nil, true), (["com.apple.Notes"], true),
        (["com.apple.Notes", "com.example.Diary"], false),
        (["com.apple.Notes", "com.example.Vault"], false),
    ] as [([String]?, Bool)] {
        let rig = try Rig(config: rules)
        defer { rig.remove() }
        let shown = try rig.original()
        try rig.picture(apps: apps)
        let view = try rig.view([shown], spans: true)
        #expect(try rig.review.allows(view, more: true) == allowed, "\(apps ?? [])")
        #expect(try rig.review.allows(view) == (allowed && apps != nil), "\(apps ?? [])")
    }
    let safari = "com.apple.Safari"
    for (app, url) in [
        ("com.example.Diary", nil), ("com.example.Vault", nil),
        (safari, "https://clinic.example/a"), (safari, nil),
    ] as [(String, String?)] {
        let rig = try Rig(config: rules)
        defer { rig.remove() }
        try rig.picture(apps: nil)
        var view = try rig.view(spans: true)
        view.spans = []
        #expect(try rig.review.allows(view, more: true))
        let front = try rig.original(app: "Front", bundleID: app, url: url, at: 1)
        #expect(try !rig.review.allows(view, more: true), "\(app) \(url ?? "")")
        #expect(try !rig.review.allows(rig.view([front]), more: true), "\(app) \(url ?? "")")
    }
}

@Test func anAppHiddenBeforeAPictureWithNoListIsNotNoticedBehindAnotherApp() throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
    defer { rig.remove() }
    try rig.original(app: "Vault", bundleID: "com.example.Vault", at: -60)
    let shown = try rig.original()
    try rig.picture(apps: nil)
    let view = try rig.view([shown], spans: true)
    #expect(try rig.review.allows(view, more: true))
    #expect(try !rig.review.allows(view))
}

@Test(
    arguments: [
        (nil, nil, false, true), (nil, ["com.example.Diary"], false, false),
        (["com.apple.Notes"], ["com.apple.Notes"], false, true),
        (["com.apple.Notes"], ["com.apple.Notes"], true, false),
    ] as [([String]?, [String]?, Bool, Bool)]
)
func aPictureIsJudgedByItsOwnRecordWhenVideosOverlap(
    other: [String]?,
    own: [String]?,
    recordsPrivate: Bool,
    isAllowed: Bool
) throws {
    let open = rules { $0.exclusions.recordsPrivateWindows = true }
    let rig = try Rig(config: ["excludedBundleIDs": ["com.example.Diary"]])
    defer { rig.remove() }
    let store = try rig.context.mediaFiles.store()
    var frames: [FrameRecord] = []
    for (start, apps) in [(-1.0, other), (0, own)] as [(TimeInterval, [String]?)] {
        let from = rig.old.addingTimeInterval(start)
        let end = from.addingTimeInterval(4)
        let path = try store.write(
            Data("movie".utf8),
            kind: .video,
            startedAt: from,
            fileExtension: "mp4"
        )
        let saved = try rig.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: from,
                endedAt: end,
                bytes: try Data(contentsOf: store.folder.url(for: path)).count,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: from, offsetMilliseconds: 0)]
        )
        let slot = CoverageSlot(
            start: from,
            end: end,
            state: .fresh(offsetMilliseconds: 0, source: .stream),
            apps: apps.map { VisibleApps(bundleIDs: $0, browserWindows: 0) }
        )
        try CoverageWriter(database: rig.database, files: rig.context.mediaFiles).attest(
            saved,
            evidence: SegmentEvidence(
                session: rig.session,
                slots: [slot],
                attribution: .captureFilter,
                rules: start == 0 && recordsPrivate ? open : Rig.standard
            )
        )
        frames += try rig.database.video.frames(from: from, to: from.addingTimeInterval(0.001))
    }
    var view = try rig.view()
    view.frames = [try #require(frames.last)]
    #expect(try rig.review.allows(view, more: true) == isAllowed)
}

@Test func turningOffRecordingMoreStopsAWindowOnlyItAllowed() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: nil)
    try await rig.start(.always)
    try rig.recorder.show(rig.view([shown], spans: true))
    #expect(try await rig.staysOut())
    var state = RecordingState()
    state.ownWindows = .always
    for held in [false, true] {
        state.ownWindowsMore = true
        rig.recorder.follow(state)
        #expect(try await rig.becomes(true))
        if held { rig.recorder.hold() }
        state.ownWindowsMore = false
        rig.recorder.follow(state)
        #expect(!rig.isRecording)
        if held { try rig.recorder.show(rig.view([shown], spans: true)) }
        for _ in 0..<40 {
            #expect(!rig.isRecording)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@Test func recordingMoreNeverShowsADeletedOrLocalOnlyPicture() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: nil)
    let view = try rig.view([shown], spans: true)
    #expect(try rig.review.allows(view, more: true))
    _ = try rig.database.deleteRecords(from: rig.old, to: rig.old.addingTimeInterval(1))
    #expect(try !rig.review.allows(view, more: true))
    func kept(_ restriction: FrameRestriction, _ apps: VisibleApps?) -> CoverageAnswer {
        .kept(
            KeptEvidence(
                capturedAt: rig.old,
                isFresh: true,
                offsetMilliseconds: 0,
                source: .stream,
                session: rig.session,
                restriction: restriction,
                affectedWindows: [],
                apps: apps,
                rules: nil
            )
        )
    }
    let local = FrameRestriction.localOnly(.addressUnknown)
    let apps = VisibleApps(bundleIDs: ["com.apple.Notes"], browserWindows: 0)
    #expect(OwnWindowReview.lacksOnlyItsApps(nil))
    #expect(OwnWindowReview.lacksOnlyItsApps(.unknown(.noRecord)))
    #expect(OwnWindowReview.lacksOnlyItsApps(kept(.shareable, nil)))
    for answer in [
        kept(local, nil), kept(local, apps), kept(.shareable, apps), .pending,
        .missing(.windowAppeared), .blocked(.blockedApp),
        .unknown(.deleted), .unknown(.hidden), .unknown(.unreadable), .unknown(.mismatch),
    ] {
        #expect(!OwnWindowReview.lacksOnlyItsApps(answer), "\(answer)")
    }
}

@Test func anUnreadableConfigKeepsEveryWindowOut() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try Data("{".utf8).write(to: rig.folder.appendingPathComponent("config.json"))
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.staysOut())
}

@Test func deletingTheOriginalWhileItIsShownEndsTheCopyAndItsPictures() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view([try rig.original()]))
    #expect(try await rig.becomes(true))
    let token = try #require(rig.windows.approvedToken(9))
    let saved = rig.windows.copies(of: token)
    #expect(saved == [try #require(try rig.copies().first).id])
    _ = try rig.database.deleteRecords(from: rig.old, to: rig.old.addingTimeInterval(1))
    #expect(try rig.copies().isEmpty)
    #expect(throws: WindowCopyGone.self) {
        try rig.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: "media/video/day/late.mp4.enc",
                startedAt: Date(),
                endedAt: Date().addingTimeInterval(1),
                bytes: 1,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: Date(), offsetMilliseconds: 0)],
            showing: saved
        )
    }
    #expect(try rig.database.video.frameCount() == 0)
    #expect(try await rig.becomes(false))
    #expect(try rig.copies().isEmpty)
}

@Test func hidingAnAppMidRecordingStopsTheWindowThatShowsIt() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    let shown = try rig.original(app: "Vault", bundleID: "com.example.Vault")
    try rig.recorder.show(rig.view([shown]))
    #expect(try await rig.becomes(true))
    try rig.write(["claudeHiddenBundleIDs": ["com.example.Vault"]])
    #expect(try await rig.becomes(false))
    let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
    let shared = rig.database.hiding(filter).moments
    #expect(try shared.moments(from: .distantPast, to: .distantFuture).isEmpty)
    #expect(try !rig.copies().isEmpty)
}

private final class StoppedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date()
    var now: Date { lock.withLock { time } }
    func move(by seconds: TimeInterval) { lock.withLock { time += seconds } }
}

@Test func aHiddenCopyStaysHiddenThroughClockChangesAndUnrelatedSaves() async throws {
    let clock = StoppedClock()
    let rig = try Rig(clock: { clock.now })
    defer { rig.remove() }
    let vault: [String: Any] = ["claudeHiddenBundleIDs": ["com.example.Vault"]]
    func shared() throws -> [String] {
        let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
        return try rig.database.hiding(filter).moments
            .moments(from: .distantPast, to: .distantFuture).map(\.windowTitle)
    }
    func save(_ title: String) async throws {
        rig.recorder.show(try rig.view(title: title))
        #expect(try await rig.becomes(true))
        rig.recorder.show(nil)
        await rig.recorder.settled()
    }
    try await rig.start(.always)
    try await save("before")
    #expect(try shared() == ["before"])
    let old = try Data(contentsOf: rig.folder.appendingPathComponent("own-windows.json"))
    try rig.write(vault)
    #expect(try shared().isEmpty)

    clock.move(by: -7_200)
    for (index, date) in [-7_200.0, -86_400, 7_200].enumerated() {
        try rig.write(
            vault.merging(["server": ["enabled": index % 2 == 0]]) { $1 },
            changedAt: Date().addingTimeInterval(date)
        )
        #expect(try shared().isEmpty)
    }
    try await save("after")
    #expect(try shared() == ["after"])
    clock.move(by: 14_400)
    try rig.write(
        vault.merging(["server": ["enabled": true]]) { $1 }
    )
    #expect(try shared() == ["after"])

    let file = rig.folder.appendingPathComponent("own-windows.json")
    try old.write(to: file)
    #expect(try shared().isEmpty)
    try Data("{".utf8).write(to: file)
    #expect(try shared().isEmpty)
    try FileManager.default.removeItem(at: file)
    #expect(try shared().isEmpty)
    try await save("last")
    #expect(try shared() == ["last"])
    try rig.write(["claudeHiddenBundleIDs": ["com.example.Vault", "com.example.Diary"]])
    #expect(try shared().isEmpty)
    try rig.write([:])
    #expect(try shared().sorted() == ["after", "before", "last"])
}

private enum RulesFile: CaseIterable {
    case missing, empty, damaged, older, oldFormat, negative, folder
}

@Test(arguments: RulesFile.allCases)
private func aMissingDamagedOrOldRulesFileKeepsCopiesHidden(_ state: RulesFile) async throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Diary"]])
    defer { rig.remove() }
    let file = rig.folder.appendingPathComponent("own-windows.json")
    func shared() throws -> [String] {
        let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
        return try rig.database.hiding(filter).moments
            .moments(from: .distantPast, to: .distantFuture).map(\.windowTitle)
    }
    try await rig.start(.always)
    rig.recorder.show(try rig.view(title: "before"))
    #expect(try await rig.becomes(true))
    #expect(try shared() == ["before"])
    let older = try Data(contentsOf: file)
    rig.recorder.show(nil)
    await rig.recorder.settled()
    try rig.write(["claudeHiddenBundleIDs": ["com.example.Diary", "com.example.Vault"]])
    let config = try ConfigFile.load(dataDirectory: rig.folder)
    let rules = try WindowCopyRules.fingerprint(config)
    let row = try #require(try rig.database.moments.rowID(for: rig.copies()[0].id))
    #expect(try shared().isEmpty)

    try FileManager.default.removeItem(at: file)
    switch state {
    case .missing: break
    case .empty: try Data().write(to: file)
    case .damaged: try Data(#"{"rules": "x", "row":"#.utf8).write(to: file)
    case .older: try older.write(to: file)
    case .oldFormat:
        try JSONSerialization.data(withJSONObject: ["rules": rules, "row": 0]).write(to: file)
    case .negative:
        let copy = try rig.copies()[0].id
        let wrong = WindowCopyRules(rules: rules, row: -1, through: row, newest: copy)
        try JSONEncoder().encode(wrong).write(to: file)
    case .folder:
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    }
    #expect(try shared().isEmpty)
}

@Test func anOlderRulesFileNeverShowsCopiesMadeWhileTheRuleWasOff() async throws {
    let hidden: [String: Any] = ["claudeHiddenBundleIDs": ["com.example.Vault"]]
    let rig = try Rig(config: hidden)
    defer { rig.remove() }
    let file = rig.folder.appendingPathComponent("own-windows.json")
    let secret = try rig.original(app: "Vault", bundleID: "com.example.Vault")
    func shared() throws -> [String] {
        let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
        return try rig.database.hiding(filter).moments
            .moments(from: .distantPast, to: .distantFuture).map(\.windowTitle)
    }
    func save(_ title: String, _ moments: [Moment] = []) async throws {
        try rig.recorder.show(rig.view(moments, title: title))
        #expect(try await rig.becomes(true))
        rig.recorder.show(nil)
        await rig.recorder.settled()
    }
    try await rig.start(.always)
    try await save("first")
    let first = try Data(contentsOf: file)
    try rig.write(["server": ["enabled": true]])
    try await save("secret", [secret])
    try rig.write(hidden)
    #expect(try shared().isEmpty)

    try first.write(to: file)
    #expect(try shared() == ["first"])
    try await save("later")
    #expect(try shared() == ["later"])
    let later = try Data(contentsOf: file)
    try await save("last")
    #expect(try shared() == ["later", "last"])
    try later.write(to: file)
    #expect(try shared() == ["later"])
}

@Test func deletedRowsNeverMakeAHiddenCopyVisible() async throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
    defer { rig.remove() }
    let config = try ConfigFile.load(dataDirectory: rig.folder)
    func shared() throws -> [String] {
        let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
        return try rig.database.hiding(filter).moments
            .moments(from: .distantPast, to: .distantFuture).map(\.text)
    }
    func copy(_ text: String, noted: Bool = true) throws {
        let copy = try rig.original(text, app: "Recall", bundleID: OwnApp.bundleID)
        guard noted else { return }
        _ = try WindowCopyRules.note(
            copy.id,
            under: config,
            in: rig.folder,
            database: rig.database
        )
    }
    for index in 0..<5 { try copy("\(index)") }
    #expect(try shared().count == 5)
    _ = try rig.database.deleteRecords(from: .distantPast, to: .distantFuture)
    for index in 0..<6 { try copy("unknown \(index)", noted: false) }
    #expect(try shared().isEmpty)
    try copy("later")
    #expect(try shared() == ["later"])
}

@Test func nothingIsWrittenBesideTheHistoryUntilAWindowIsSaved() async throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
    defer { rig.remove() }
    let file = rig.folder.appendingPathComponent("own-windows.json").path
    try await rig.start(.off)
    rig.recorder.show(try rig.view())
    #expect(try await rig.staysOut())
    #expect(!FileManager.default.fileExists(atPath: file))
    await rig.record(.always)
    #expect(try await rig.becomes(true))
    #expect(FileManager.default.fileExists(atPath: file))
    let saved = try String(contentsOfFile: file, encoding: .utf8)
    #expect(!saved.contains("Vault"))
}

@Test func movingTheClockBackWhileAWindowIsShownIsSafe() async throws {
    let clock = StoppedClock()
    let rig = try Rig(clock: { clock.now })
    defer { rig.remove() }
    try await rig.start(.always)
    rig.recorder.show(try rig.view())
    #expect(try await rig.becomes(true))
    clock.move(by: -120)
    try rig.write(["claudeHiddenBundleIDs": ["com.example.Vault"]])
    try await Task.sleep(for: .milliseconds(200))
    clock.move(by: 3_600)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await rig.recorder.statusLine() != "off")
}

@Test func aDeleteRequestForgetsTheOpenWindowUntilItIsShownAgain() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    await rig.recorder.discardBuffered()
    #expect(!rig.isRecording)
    await rig.record(.always)
    try await Task.sleep(for: .milliseconds(150))
    #expect(!rig.isRecording)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
}

@Test func theChoiceIsOffByDefaultAndForOlderOrDamagedFiles() throws {
    #expect(RecordingState().ownWindows == .off)
    for json in [
        #"{"paused": false}"#, #"{"ownWindows": "sometimes", "paused": false}"#,
        #"{"ownWindows": 1, "paused": false}"#,
    ] {
        let state = try JSONDecoder().decode(RecordingState.self, from: Data(json.utf8))
        #expect(state.ownWindows == .off)
        #expect(!state.paused)
    }
    var state = RecordingState()
    let before = try JSONEncoder().encode(state).count
    state.ownWindows = .whileMarking
    let saved = try JSONEncoder().encode(state)
    #expect(
        try JSONDecoder().decode(RecordingState.self, from: saved).ownWindows == .whileMarking
    )
    state.ownWindows = .off
    #expect(try JSONEncoder().encode(state).count == before)
}

@Test func recordingMoreIsOffByDefaultAndForOlderOrDamagedFiles() throws {
    #expect(!RecordingState().ownWindowsMore)
    for json in ["{}", #"{"ownWindowsMore": "yes"}"#, #"{"ownWindowsMore": 2, "paused": false}"#] {
        let state = try JSONDecoder().decode(RecordingState.self, from: Data(json.utf8))
        #expect(!state.ownWindowsMore && state.paused == !json.contains("paused"))
    }
    var state = RecordingState()
    let before = try JSONEncoder().encode(state).count
    state.ownWindowsMore = true
    #expect(state.recordsMore(than: RecordingState()))
    #expect(!RecordingState().recordsMore(than: state))
    #expect(state.ownWindows == .off)
    let saved = try JSONEncoder().encode(state)
    #expect(try JSONDecoder().decode(RecordingState.self, from: saved) == state)
    state.ownWindowsMore = false
    #expect(try JSONEncoder().encode(state).count == before)
}

@Test(arguments: [true, false])
func changingWhetherMoreIsRecordedChecksTheWindowAgain(follows: Bool) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    try rig.recorder.show(rig.view())
    #expect(try await rig.becomes(true))
    var state = RecordingState()
    state.ownWindows = .always
    for more in [true, false] {
        let before = rig.windows.approvedToken(9)
        state.ownWindowsMore = more
        if follows { rig.recorder.follow(state) } else { await rig.recorder.apply(state) }
        #expect(rig.windows.approvedToken(9) == nil || rig.windows.approvedToken(9) != before)
        #expect(try await rig.becomes(true))
        #expect(rig.windows.approvedToken(9) != before)
    }
}

@Test func aCopiedPictureNeverOutlivesTheVideoItShows() throws {
    for days in [1, 7, 14] {
        let now = Date()
        let oldest = OwnWindowReview.oldestVideo(videoDays: days, now: now)
        let limit = Double(days) * 86_400
        let copyExpires = now.addingTimeInterval(limit / 2)
        #expect(copyExpires <= oldest.addingTimeInterval(limit).addingTimeInterval(1))
    }
    let rig = try Rig(config: ["visualRecord": ["retentionDays": 1]])
    defer { rig.remove() }
    let shown = try rig.original()
    #expect(try rig.review.allows(rig.view([shown], spans: true)))
    try rig.picture(apps: ["com.apple.Notes"])
    #expect(try !rig.review.allows(rig.view([shown], spans: true)))
    try rig.write(["visualRecord": ["retentionDays": 4]])
    #expect(try rig.review.allows(rig.view([shown], spans: true)))
}

@Test func cleanupRemovesOnlyPicturesOfRecallWindowsEarly() throws {
    let rig = try Rig(config: ["visualRecord": ["retentionDays": 10]])
    defer { rig.remove() }
    let day: TimeInterval = 86_400
    var copies: [Double: UUID] = [:]
    for age in [6.0, 2] {
        try rig.original(at: (1 - age) * day - 60)
        copies[age] = try rig.original(
            "copy",
            app: "Recall",
            bundleID: OwnApp.bundleID,
            at: (1 - age) * day
        ).id
    }
    let old = try rig.video(daysAgo: 6, showing: [try #require(copies[6])])
    let fresh = try rig.video(daysAgo: 2, showing: [try #require(copies[2])])
    let other = try rig.video(display: 2, daysAgo: 6)
    let config = try ConfigFile.load(dataDirectory: rig.folder)
    let folder = MediaFolder(dataDirectory: rig.folder)
    let job = RetentionJob(
        database: rig.database,
        mediaFolder: folder,
        policy: RetentionPolicy.resolve(config: config, hardware: .heavy)
    )
    #expect(try job.run(dryRun: true).videoSegments.map(\.file) == [old.file])
    #expect(try job.run(keepsMedia: true).videoSegments.isEmpty)
    #expect(try job.run().videoSegments.map(\.file) == [old.file])
    let kept = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(Set(kept.map(\.file)) == [fresh.file, other.file])
    #expect(try !FileManager.default.fileExists(atPath: folder.url(for: old.file).path))
    #expect(try FileManager.default.fileExists(atPath: folder.url(for: other.file).path))
    #expect(try rig.copies().count == 2)
}

@Test func withoutCopiesTheCleanupJobRemovesWhatItAlwaysDid() throws {
    let rig = try Rig(config: ["visualRecord": ["retentionDays": 10]])
    defer { rig.remove() }
    let day: TimeInterval = 86_400
    for age in [95.0, 60, 9, 1] { try rig.original("note", at: (1 - age) * day) }
    let gone = try rig.video(daysAgo: 11)
    let kept = [try rig.video(daysAgo: 9), try rig.video(display: 2, daysAgo: 6)]
    let config = try ConfigFile.load(dataDirectory: rig.folder)
    let report = try RetentionJob(
        database: rig.database,
        mediaFolder: MediaFolder(dataDirectory: rig.folder),
        policy: RetentionPolicy.resolve(config: config, hardware: .heavy)
    ).run()
    #expect(report.textRecords == 1)
    #expect(report.videoSegments.map(\.file) == [gone.file])
    let left = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(Set(left.map(\.file)) == Set(kept.map(\.file)))
    #expect(
        try rig.database.moments.moments(from: .distantPast, to: .distantFuture).count == 3
    )
}

@Test func newSpeechWithAReusedNumberNeverStandsInForDeletedSpeech() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    func say(_ text: String, at offset: TimeInterval) throws -> TranscriptRecord {
        let saved = try rig.database.transcripts.insert(
            TranscriptRecord(
                stream: .mic,
                startedAt: rig.old.addingTimeInterval(offset),
                endedAt: rig.old.addingTimeInterval(offset + 1),
                speaker: "Speaker 1",
                text: text
            )
        )
        let id = try #require(saved.id)
        return try #require(try rig.database.transcripts.segments(ids: [id])[id])
    }
    let shown = try rig.original()
    let old = try say("cedar", at: 7)
    var speech = try rig.view()
    speech.transcripts = [old]
    let beside = try rig.view([shown], spans: true)
    #expect(try rig.review.allows(speech))
    let before = try rig.review.sources(of: beside)
    rig.recorder.show(beside)
    #expect(try await rig.becomes(true))
    rig.recorder.show(nil)

    _ = try rig.database.deleteRecords(
        from: rig.old.addingTimeInterval(6.5),
        to: rig.old.addingTimeInterval(8.5)
    )
    let new = try say("violet", at: 8.6)
    try #require(new.id == old.id)

    #expect(try !rig.review.allows(speech))
    #expect(try before.isMissing(from: rig.review.sources(of: beside)))
    rig.recorder.show(beside)
    try await Task.sleep(for: .milliseconds(200))
    #expect(!rig.isRecording)
    speech.transcripts = [new]
    #expect(try rig.review.allows(speech))
    speech.transcripts[0].speaker = "Someone"
    #expect(try rig.review.allows(speech))
}

@Test func deletingSomethingShownBesideAMemoryKeepsTheStaleWindowOut() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.start(.always)
    let shown = try rig.original()
    try rig.original("neighbour", at: 7)
    let view = try rig.view([shown], spans: true)
    rig.recorder.show(view)
    #expect(try await rig.becomes(true))
    rig.recorder.show(nil)
    #expect(!rig.isRecording)
    _ = try rig.database.deleteRecords(
        from: rig.old.addingTimeInterval(8),
        to: rig.old.addingTimeInterval(9)
    )
    #expect(try rig.review.allows(view))
    rig.recorder.show(view)
    try await Task.sleep(for: .milliseconds(200))
    #expect(!rig.isRecording)
    #expect(try rig.copies().isEmpty)
}

@Test func onlyThePictureOnScreenNeedsAProvenListOfApps() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let shown = try rig.original()
    try rig.picture(apps: ["com.apple.Notes"])
    let view = try rig.view([shown], spans: true)
    #expect(view.frames.count == 1)
    try rig.video(daysAgo: 1 - 8.0 / 86_400)
    #expect(try rig.view([shown], spans: true).frames.count == 2)
    #expect(try rig.review.allows(view))
    #expect(try !rig.review.allows(rig.view([shown], spans: true)))
    let id = try #require(view.frames.first?.videoSegmentID)
    try rig.database.video.deleteSegment(id: id)
    #expect(try !rig.review.allows(view))
}

@Test func aPictureOfAHiddenAppIsLeftOutByItsTextToo() throws {
    let rig = try Rig(config: ["claudeHiddenBundleIDs": ["com.example.Vault"]])
    defer { rig.remove() }
    let shown = try rig.original(at: 60)
    try rig.original(app: "Vault", bundleID: "com.example.Vault", at: -1)
    try rig.picture(apps: ["com.apple.Notes"])
    var view = try rig.view([shown])
    #expect(try rig.review.allows(view))
    view.frames = try rig.view([shown], spans: true).frames
    #expect(view.frames.count == 1)
    #expect(try !rig.review.allows(view))
}

@Test func anUnrelatedSettingsWriteNeverMakesCleanupDeleteAnything() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let day: TimeInterval = 86_400
    try rig.original("expired", at: -95 * day)
    try rig.original("note")
    let copy = try rig.original("copy", app: "Recall", bundleID: OwnApp.bundleID, at: 60)
    let kept = [try rig.video(daysAgo: 1, showing: [copy.id]), try rig.video(daysAgo: 1)]
    for changed in [Date(), Date().addingTimeInterval(day), Date().addingTimeInterval(-9 * day)] {
        try rig.write(["server": ["enabled": true]], changedAt: changed)
        let report = try RetentionJob(
            database: rig.database,
            mediaFolder: MediaFolder(dataDirectory: rig.folder),
            policy: rig.context.retention
        ).run()
        #expect(report.videoSegments.isEmpty && report.audioSegments.isEmpty)
        let left = try rig.database.moments.moments(from: .distantPast, to: .distantFuture)
        #expect(left.map(\.text).sorted() == ["copy", "note"])
        try rig.original("expired", at: -95 * day)
    }
    let left = try rig.database.video.segments(from: .distantPast, to: .distantFuture)
    #expect(Set(left.map(\.file)) == Set(kept.map(\.file)))
}

@Test func somethingDatedAfterNowKeepsAWindowOut() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let ahead = try rig.original(at: 90_000)
    #expect(ahead.timestamp > Date())
    #expect(try !rig.review.allows(rig.view([ahead])))
}

private enum SettingsFile: CaseIterable {
    case missing, present, empty, damaged, unreadable
}

@Test(arguments: SettingsFile.allCases)
private func anOpenWindowIsNeverSavedOverAndOver(_ state: SettingsFile) async throws {
    let clock = StoppedClock()
    let asked = Log()
    let rig = try Rig(settle: 0.005, tick: 0.005, clock: { clock.now })
    let file = rig.folder.appendingPathComponent("config.json")
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        rig.remove()
    }
    switch state {
    case .missing: break
    case .present: try rig.write(["server": ["enabled": false]])
    case .empty: try Data().write(to: file)
    case .damaged: try Data(#"{"server": "#.utf8).write(to: file)
    case .unreadable:
        try rig.write(["server": ["enabled": false]])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    }
    rig.away.whenAsked { asked.add(true) }
    func pass(minutes: Double) async throws {
        for _ in 0..<Int(minutes * 30) {
            clock.move(by: 2)
            let next = asked.values.count + 2
            for _ in 0..<2_000 where asked.values.count < next {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(asked.values.count >= next)
        }
    }
    try await rig.start(.always)
    rig.recorder.show(try rig.view())
    guard state == .missing || state == .present else {
        #expect(try await rig.staysOut())
        return
    }
    #expect(try await rig.becomes(true))
    try await pass(minutes: 0.9)
    #expect(rig.isRecording)
    #expect(try rig.copies().count == 1)
    try await pass(minutes: 2)
    #expect(rig.isRecording)
    let copies = try rig.copies()
    #expect(copies.count == 3, "\(copies.count) for three minutes")
    let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
    let row = try #require(try rig.database.moments.rowID(for: copies[0].id))
    #expect(try rig.database.showsWindowCopy(row: row, under: filter))
}

@Test func aTimedHideMovedWithTheClockKeepsEarlierWindowsHidden() async throws {
    let clock = StoppedClock()
    let rig = try Rig(clock: { clock.now })
    defer { rig.remove() }
    let vault = "com.example.Vault"
    let steady = ContinuousClock.now
    let start = clock.now
    func shared() throws -> [String] {
        let filter = try ConfigFile.load(dataDirectory: rig.folder).claudeHidden
        return try rig.database.hiding(filter).moments
            .moments(from: .distantPast, to: .distantFuture)
            .filter { OwnApp.isRecall($0.bundleID) }.map(\.windowTitle)
    }
    func save(_ title: String, _ moments: [Moment] = []) async throws {
        try rig.recorder.show(rig.view(moments, title: title))
        #expect(try await rig.becomes(true))
        rig.recorder.show(nil)
        await rig.recorder.settled()
    }
    let secret = try rig.original(app: "Vault", bundleID: vault)
    try await rig.start(.always)
    try await save("before", [secret])
    #expect(try shared() == ["before"])
    try ConfigFile.setAppHide(
        vault,
        duration: .oneHour,
        dataDirectory: rig.folder,
        now: start
    )
    #expect(try shared().isEmpty)
    try await save("during")
    #expect(try shared() == ["during"])

    let hidden = try Data(contentsOf: rig.folder.appendingPathComponent("config.json"))
    var hideClock = AppHideClock(now: start, steady: steady)
    clock.move(by: -7_200)
    try hideClock.check(
        dataDirectory: rig.folder,
        now: clock.now,
        steady: steady + .seconds(30)
    )
    let moved = try Data(contentsOf: rig.folder.appendingPathComponent("config.json"))
    #expect(moved != hidden)
    #expect(try shared().isEmpty)
    clock.move(by: 86_400)
    #expect(try shared().isEmpty)
    clock.move(by: -79_200)
    try await save("after")
    #expect(try shared() == ["after"])
    let rows = try rig.copies().map(\.windowTitle)
    #expect(Set(rows) == ["before", "during", "after"])
}
