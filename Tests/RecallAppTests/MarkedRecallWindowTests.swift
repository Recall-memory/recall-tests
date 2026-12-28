import CoreGraphics
import CoreVideo
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallScreen
@testable import RecallServer

private let desk = CGRect(x: 0, y: 0, width: 1_000, height: 800)
private let notesID: Int32 = 10
private let behind = -1

private final class Screen: @unchecked Sendable {
    private let lock = NSLock()
    private var page = behind
    private var drawn: [(page: Int, time: Date)] = []
    private var pictured: Set<Int> = []
    private var handedOver: Set<Int> = []

    var shown: Int { lock.withLock { page } }
    func show(_ page: Int) { lock.withLock { self.page = page } }
    func note(_ page: Int, at time: Date) { lock.withLock { drawn.append((page, time)) } }
    func picture(_ frame: ScreenFrame) {
        guard let page = page(at: frame.capturedAt, ofRecall: true) else { return }
        lock.withLock { _ = pictured.insert(page) }
    }
    func hasPictured(_ page: Int) -> Bool { lock.withLock { pictured.contains(page) } }
    func hasPictured(anyOf pages: Set<Int>) -> Bool {
        lock.withLock { !pictured.isDisjoint(with: pages) }
    }
    func hasHandedOverEveryPicture() -> Bool {
        lock.withLock { handedOver.isSuperset(of: pictured) }
    }
    func handOver(_ frame: ScreenFrame) {
        guard let page = page(at: frame.capturedAt, ofRecall: frame.ownWindow != nil) else {
            return
        }
        lock.withLock { _ = handedOver.insert(page) }
    }
    func hasHandedOver(_ pages: Set<Int>) -> Bool {
        lock.withLock { handedOver.isSuperset(of: pages) }
    }
    func page(at time: Date, ofRecall: Bool) -> Int? {
        lock.withLock {
            drawn.first {
                ($0.page != behind) == ofRecall && abs($0.time.timeIntervalSince(time)) < 0.002
            }?.page
        }
    }
}

private func picture(of page: Int) -> CVPixelBuffer? {
    PixelBuffers.make(width: page == behind ? 320 : 160, height: page == behind ? 192 : 96) {
        $0.setFillColor(gray: 0, alpha: 1)
        $0.fill(CGRect(x: 4 + (page + 1) % 11 * 12, y: 20, width: 24, height: 40))
    }
}

private struct NothingInFront: FrontWindowCheck {
    func block(for frame: ScreenFrame) -> FrontWindowBlock? { nil }
}

private actor SlowMac: FrameSource {
    private let screen: Screen
    private let update: Duration
    private var flow: FrameFlow?
    private var camera: OwnWindowCamera?
    private var tasks: [Task<Void, Never>] = []

    init(screen: Screen, update: Duration) {
        self.screen = screen
        self.update = update
    }

    private static func plan(_ apps: Int) -> CaptureFilterPlan {
        CaptureFilterPlan.make(
            apps: (0..<apps).map {
                ScreenApp(processID: notesID + Int32($0), bundleID: "com.example.App\($0)")
            },
            windows: [ScreenWindow(windowID: 1, processID: notesID, title: "Notes", frame: desk)],
            exclusions: .defaults,
            ownProcessID: 5,
            ownBundleID: OwnApp.bundleID,
            recordingEvidence: true
        )
    }

    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        let (screen, update, arrival) = (screen, update, settings.arrival)
        let flow = FrameFlow(
            maxFramesPerSecond: 1,
            displays: 1,
            exclusions: .defaults,
            ledger: settings.ledger,
            listWindows: {
                [OnScreenWindow(windowID: 1, processID: notesID, title: "Notes", frame: desk)]
            },
            missed: nil
        )
        self.flow = flow
        await flow.started(plan: Self.plan(1), displays: [1])
        let camera = OwnWindowCamera(
            windows: .shared,
            isBlocked: { arrival.isBlocked() },
            take: { _, isCurrent in
                let (page, time) = (screen.shown, Date())
                screen.note(page, at: time)
                guard isCurrent(), let pixels = picture(of: page) else { return nil }
                try? await Task.sleep(for: .milliseconds(20))
                return OwnWindowPicture(pixelBuffer: pixels, displayID: 1, capturedAt: time)
            },
            deliver: {
                screen.picture($0)
                flow.pictured($0)
            }
        )
        self.camera = camera
        OwnWindows.shared.onChange { camera.look() }
        tasks = [
            Task {
                var apps = 1
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    apps = min(apps + 1, 3)
                    let result = await flow.surveyed(
                        startedAt: .now,
                        plan: Self.plan(apps),
                        displays: [1]
                    ) { _ in
                        try? await Task.sleep(for: update)
                        return true
                    }
                    for frame in result.released {
                        onFrame(frame)
                        screen.handOver(frame)
                    }
                }
            },
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let pixels = picture(of: behind) else { continue }
                    let frame = ScreenFrame(pixelBuffer: pixels, capturedAt: Date(), displayID: 1)
                    screen.note(behind, at: frame.capturedAt)
                    _ = flow.arrived(frame, onDisplayAt: desk)
                }
            },
        ]
    }

    func stop() async {
        OwnWindows.shared.onChange(nil)
        camera?.stop()
        for task in tasks { task.cancel() }
        await flow?.stopped()
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.withLock { on } }
    func set(_ on: Bool) { lock.withLock { self.on = on } }
}

private final class MarkedRig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-marked-window-\(UUID().uuidString)")
    let context: CaptureContext
    let screen = Screen()
    let away = Flag()
    let recorder: OwnWindowRecorder
    let frames: FrameRecorder
    let result: Moment
    let begun = Date()
    var state = RecordingState()
    private(set) var page = 0

    init(update: Duration = .milliseconds(100), config: [String: Any] = [:]) async throws {
        let (folder, away) = (folder, away)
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
        let yesterday = Date().addingTimeInterval(-86_400)
        result = Moment(
            timestamp: yesterday,
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "Ledger",
            text: "ledger budget",
            source: .accessibility,
            updatedAt: yesterday.addingTimeInterval(5)
        )
        recorder = OwnWindowRecorder(context: context, isAway: { away.isOn })
        frames = FrameRecorder(
            context: context,
            source: SlowMac(screen: screen, update: update),
            frontWindow: NothingInFront(),
            segmentDuration: 300,
            now: { Date() },
            makeEncoder: nil,
            isAway: { away.isOn }
        )
        try context.database.moments.insert(result)
        if !config.isEmpty { try write(config) }
        state.ownWindows = .always
        state.visualTrial = VisualTrial(steadySampling: true)
        try await recorder.start()
        try await frames.start()
        await apply()
    }

    func write(_ config: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: config)
            .write(to: folder.appendingPathComponent("config.json"), options: .atomic)
    }

    func apply() async {
        await recorder.apply(state)
        await frames.apply(state)
    }

    func stop() async {
        await frames.stop()
        await recorder.stop()
    }

    func clean() { try? FileManager.default.removeItem(at: folder) }

    func show(
        _ title: String,
        _ text: String,
        _ moments: [Moment] = [],
        _ frames: [FrameRecord] = []
    ) {
        page += 1
        recorder.hold()
        screen.show(page)
        recorder.show(
            OwnWindowView(
                windowID: 9,
                title: title,
                text: text,
                moments: moments,
                frames: frames
            )
        )
    }

    func olderPicture(showing apps: [String]?) throws -> FrameRecord {
        let start = result.timestamp
        let files = try context.mediaFiles.store()
        let path = try files.write(
            Data("movie".utf8),
            kind: .video,
            startedAt: start,
            fileExtension: "mp4"
        )
        let saved = try context.database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: path,
                startedAt: start,
                endedAt: start.addingTimeInterval(4),
                bytes: try Data(contentsOf: files.folder.url(for: path)).count,
                width: 64,
                height: 36
            ),
            frames: [PendingFrame(capturedAt: start, offsetMilliseconds: 0)]
        )
        if let apps {
            try CoverageWriter(database: context.database, files: context.mediaFiles).attest(
                saved,
                evidence: SegmentEvidence(
                    session: CaptureSessionID(),
                    slots: [
                        CoverageSlot(
                            start: start,
                            end: start.addingTimeInterval(4),
                            state: .fresh(offsetMilliseconds: 0, source: .stream),
                            apps: VisibleApps(bundleIDs: apps, browserWindows: 0)
                        )
                    ],
                    attribution: .captureFilter,
                    rules: RecordedRules(
                        .defaults,
                        checks: BrowserDetection.checks(context.config)
                    )
                )
            )
        }
        return try #require(try context.database.video.frame(nearest: start))
    }

    func rest(_ milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
    }

    func wait(for what: String, until isDone: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while !isDone(), ContinuousClock.now < end { try await rest(20) }
        let isInTime = isDone()
        if !isInTime { await stop() }
        try #require(isInTime, "Still no \(what) after a minute")
    }

    func typeUntilPictured(_ words: String) async throws -> Set<Int> {
        let end = ContinuousClock.now + .seconds(60)
        var halfTyped: Set<Int> = []
        repeat {
            for index in words.indices {
                let shown = ContinuousClock.now
                show("Quick Search", "Search: \(words[...index])", [result])
                try await rest(words[index] == " " ? 450 : 140)
                let isBrief = ContinuousClock.now - shown < .milliseconds(600)
                if isBrief, words[...index] != words { halfTyped.insert(page) }
            }
        } while try !hasSaved(halfTyped) && ContinuousClock.now < end
        return halfTyped
    }

    private func hasSaved(_ halfTyped: Set<Int>) throws -> Bool {
        guard screen.hasPictured(anyOf: halfTyped) else { return false }
        return try copies().contains {
            $0.text == "Search: ledger " || $0.text == "Search: ledger"
        }
    }

    func copies() throws -> [Moment] {
        try context.database.moments.moments(from: begun.addingTimeInterval(-60), to: Date())
            .filter { $0.bundleID == OwnApp.bundleID }
    }

    func page(of frame: FrameRecord) throws -> Int? {
        let segment = try #require(
            try context.database.video.segment(id: frame.videoSegmentID)
        )
        return screen.page(at: frame.capturedAt, ofRecall: segment.width == 160)
    }

    func pictures() throws -> [Int: FrameRecord] {
        var pages: [Int: FrameRecord] = [:]
        for copy in try copies() {
            guard let row = try context.database.moments.rowID(for: copy.id) else { continue }
            for frame in try context.database.video.frames(forMomentRowID: row) {
                let shown = try #require(try page(of: frame))
                #expect(shown != behind)
                pages[shown] = frame
            }
        }
        return pages
    }

    func everyPagePictured() throws -> Set<Int> {
        let all = try context.database.video.frames(from: begun.addingTimeInterval(-10), to: Date())
        return Set(try all.map { try #require(try page(of: $0)) })
    }

    func behindFrames() throws -> [FrameRecord] {
        try context.database.video.frames(from: begun.addingTimeInterval(-10), to: Date())
            .filter { try #require(try page(of: $0)) == behind }
    }

    func behindPictures() throws -> Int { try behindFrames().count }

    func exists(_ frame: FrameRecord) throws -> Bool {
        let video = context.database.video
        return try video.frame(id: frame.id ?? 0) != nil
            || video.segment(id: frame.videoSegmentID) != nil
    }

    func ordinaryStored() throws -> [Bool] {
        try behindFrames().map { frame in
            FileManager.default.fileExists(atPath: try file(of: frame).path)
        }
    }

    func file(of frame: FrameRecord) throws -> URL {
        let segment = try #require(
            try context.database.video.segment(id: frame.videoSegmentID)
        )
        return try MediaFolder(dataDirectory: folder).url(for: segment.file)
    }

    func still(_ frame: FrameRecord) async throws -> Result<VisualStill, VisualWithheld> {
        let queries = RecallQueries(
            database: context.database,
            searcher: KeywordSearch(database: context.database),
            control: RecordingControl(dataDirectory: folder),
            dataDirectory: folder,
            mediaFiles: context.mediaFiles
        )
        return await queries.visualPreview(
            frameID: try #require(frame.id),
            origin: VisualCoverageOrigin()
        )
    }

    func searched() async throws -> (recall: FrameRecord, ordinary: [FrameRecord]) {
        show("Quick Search", "Search: ledger", [result])
        let end = ContinuousClock.now + .seconds(60)
        var isSaved = false
        while !isSaved, ContinuousClock.now < end {
            try await rest(20)
            let kept = await frames.frameCounts().kept
            isSaved = screen.hasHandedOver([page, behind]) && kept >= 2
        }
        await stop()
        try #require(isSaved)
        let ordinary = try behindFrames()
        try #require(!ordinary.isEmpty)
        return (try #require(try pictures()[page]), ordinary)
    }
}

@Suite(.serialized, .timeLimit(.minutes(3)))
struct MarkedRecallWindowTests {
    @Test func anAIAppFindsWhatWasTypedAndOpenedInRecallDuringAMarkedTime() async throws {
        let rig = try await MarkedRig(update: .seconds(4))
        defer { rig.clean() }
        rig.state.ownWindows = .whileMarking
        await rig.apply()
        let words = "ledger budget review"
        rig.show("Quick Search", "Before marking")
        try await rig.rest(600)
        let marked = Date()
        rig.recorder.setMarking(true)
        let halfTyped = try await rig.typeUntilPictured(words)
        let typed = rig.page
        try await rig.rest(1_100)
        try await rig.wait(for: "picture of the search") { rig.screen.hasPictured(typed) }
        rig.show("Opened memory", "Opened memory ledger budget", [rig.result])
        let opened = rig.page
        try await rig.rest(2_600)
        try await rig.wait(for: "picture of the memory") { rig.screen.hasPictured(opened) }
        rig.recorder.setMarking(false)
        let stopped = Date()
        rig.show("Quick Search", "After marking")
        try await rig.rest(6_000)
        try await rig.wait(for: "hand-over of the pictures") {
            rig.screen.hasHandedOverEveryPicture()
        }
        await rig.stop()

        let copies = try rig.copies()
        #expect(copies.contains { $0.text == "Search: \(words)" })
        #expect(copies.contains { $0.text.contains("Opened memory") })
        #expect(copies.contains { $0.text == "Search: ledger " || $0.text == "Search: ledger" })
        #expect(!copies.contains { $0.text.contains("marking") })
        let pictures = try rig.pictures()
        #expect(pictures[typed] != nil)
        #expect(!halfTyped.isDisjoint(with: pictures.keys))
        #expect(pictures.values.allSatisfy { (marked...stopped).contains($0.capturedAt) })
        #expect(try rig.behindPictures() >= 5)
        let still = try await rig.still(try #require(pictures[opened])).get()
        #expect(still.appName == OwnApp.name && still.width == 160)
    }

    @Test(arguments: ["recent", "older"])
    func deletingRemovesThePictureOfRecallAndItsFile(_ kind: String) async throws {
        let rig = try await MarkedRig()
        defer { rig.clean() }
        let (frame, ordinary) = try await rig.searched()
        let file = try rig.file(of: frame)
        let ordinaryFiles = try ordinary.map { try rig.file(of: $0) }
        #expect(!ordinaryFiles.contains(file))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try rig.ordinaryStored().allSatisfy { $0 })
        let deleter = RecentDeleter(
            database: rig.context.database,
            mediaFolder: MediaFolder(dataDirectory: rig.folder)
        )
        if kind == "recent" {
            try deleter.deleteLast(minutes: 5)
        } else {
            try deleter.delete(
                from: rig.result.timestamp.addingTimeInterval(-1),
                to: rig.result.timestamp.addingTimeInterval(1)
            )
        }
        #expect(try rig.copies().isEmpty)
        #expect(try !rig.exists(frame))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try rig.behindFrames().map(\.id) == (kind == "older" ? ordinary.map(\.id) : []))
        for picture in ordinary { #expect(try rig.exists(picture) == (kind == "older")) }
        for ordinaryFile in ordinaryFiles {
            let isThere = FileManager.default.fileExists(atPath: ordinaryFile.path)
            #expect(isThere == (kind == "older"))
        }
    }

    @Test func thePictureOfRecallGoesAfterHalfTheVideoLimit() async throws {
        let rig = try await MarkedRig(config: ["visualRecord": ["retentionDays": 10]])
        defer { rig.clean() }
        let (frame, ordinary) = try await rig.searched()
        let file = try rig.file(of: frame)
        let job = RetentionJob(
            database: rig.context.database,
            mediaFolder: MediaFolder(dataDirectory: rig.folder),
            policy: RetentionPolicy.resolve(
                config: try ConfigFile.load(dataDirectory: rig.folder),
                hardware: .heavy
            )
        )
        let day: TimeInterval = 86_400
        _ = try job.run(now: Date().addingTimeInterval(4.9 * day))
        #expect(try rig.exists(frame))
        _ = try job.run(now: Date().addingTimeInterval(5.1 * day))
        #expect(try !rig.exists(frame))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try rig.behindFrames().map(\.id) == ordinary.map(\.id))
        #expect(try rig.ordinaryStored().allSatisfy { $0 })
    }

    @Test func hidingAnAppAfterwardsHidesThePictureOfRecall() async throws {
        let rig = try await MarkedRig()
        defer { rig.clean() }
        rig.show("Quick Search", "Search: ledger", [rig.result])
        try await rig.rest(3_400)
        await rig.stop()
        let frame = try #require(try rig.pictures()[rig.page])
        #expect((try? await rig.still(frame).get()) != nil)
        try rig.write(["claudeHiddenBundleIDs": ["com.apple.Notes"]])
        #expect((try? await rig.still(frame).get()) == nil)
    }

    @Test(arguments: ["played", "deleted", "hidden", "expired"])
    func aRecordingOfTheWholeDisplayFromBeforeWorksAsItDid(_ kind: String) async throws {
        let rig = try await MarkedRig(config: ["visualRecord": ["retentionDays": 10]])
        defer { rig.clean() }
        rig.show("Quick Search", "Search: ledger", [rig.result])
        var token: UUID?
        for _ in 0..<200 where token == nil {
            try await rig.rest(10)
            token = OwnWindows.shared.approvedToken(9)
        }
        try await rig.rest(2_200)
        await rig.frames.stop()
        var frame = ScreenFrame(
            pixelBuffer: try #require(picture(of: behind)),
            capturedAt: Date(),
            displayID: 1
        )
        frame.ownWindow = try #require(token)
        let apps = VisibleApps(
            bundleIDs: ["com.apple.Notes", OwnApp.bundleID],
            browserWindows: 0
        )
        frame.shareApps = apps
        let segment = try OpenSegment(
            startingWith: frame,
            session: CaptureSessionID(),
            rules: RecordedRules(
                .defaults,
                checks: BrowserDetection.checks(rig.context.config)
            )
        )
        #expect(try await segment.append(frame))
        let closed = try await segment.finish(at: Date())
        await rig.recorder.stop()
        _ = try SegmentSaver(
            database: rig.context.database,
            mediaFiles: rig.context.mediaFiles
        ).save(closed, evidence: try #require(segment.evidence(endingAt: closed.endedAt)))
        let saved = try #require(
            try rig.context.database.video.frame(nearest: frame.capturedAt)
        )
        #expect(abs(saved.capturedAt.timeIntervalSince(frame.capturedAt)) < 0.01)
        switch kind {
        case "deleted":
            try RecentDeleter(
                database: rig.context.database,
                mediaFolder: MediaFolder(dataDirectory: rig.folder)
            ).delete(
                from: rig.result.timestamp.addingTimeInterval(-1),
                to: rig.result.timestamp.addingTimeInterval(1)
            )
            #expect(try !rig.exists(saved))
        case "hidden":
            try rig.write(["claudeHiddenBundleIDs": ["com.apple.Notes"]])
            #expect((try? await rig.still(saved).get()) == nil)
        case "expired":
            _ = try RetentionJob(
                database: rig.context.database,
                mediaFolder: MediaFolder(dataDirectory: rig.folder),
                policy: RetentionPolicy.resolve(
                    config: try ConfigFile.load(dataDirectory: rig.folder),
                    hardware: .heavy
                )
            ).run(now: Date().addingTimeInterval(5.1 * 86_400))
            #expect(try !rig.exists(saved))
        default:
            #expect(try await rig.still(saved).get().width == 320)
        }
    }

    @Test(arguments: ["allowed", "excluded", "hidden", "no list"])
    func anOlderPictureIsShownInANewOneOnlyWhenEveryAppInItMayBe(_ kind: String) async throws {
        let diary = "com.example.Diary"
        let config: [String: Any] =
            switch kind {
            case "excluded": ["excludedBundleIDs": [diary]]
            case "hidden": ["claudeHiddenBundleIDs": [diary]]
            default: [:]
            }
        let rig = try await MarkedRig(config: config)
        defer { rig.clean() }
        #expect(!rig.state.ownWindowsMore)
        let older = try rig.olderPicture(
            showing: kind == "no list" ? nil : ["com.apple.Notes", diary]
        )
        rig.show("Opened memory", "Opened memory ledger", [rig.result], [older])
        let opened = rig.page
        try await rig.rest(2_600)
        rig.show("Quick Search", "Search: ledger", [rig.result])
        try await rig.rest(1_500)
        await rig.stop()
        let pictures = try rig.pictures()
        #expect((pictures[opened] != nil) == (kind == "allowed"))
        #expect(try rig.everyPagePictured().contains(opened) == (kind == "allowed"))
        #expect(try rig.copies().contains { $0.text.contains("Opened") } == (kind == "allowed"))
        #expect(pictures[rig.page] != nil)
    }

    @Test func excludingAnAppWhileAnOlderPictureShowsItEndsTheNewPictures() async throws {
        let rig = try await MarkedRig()
        defer { rig.clean() }
        let older = try rig.olderPicture(showing: ["com.apple.Notes", "com.example.Diary"])
        rig.show("Opened memory", "Opened memory ledger", [rig.result], [older])
        try await rig.rest(1_500)
        try rig.write(["excludedBundleIDs": ["com.example.Diary"]])
        try await rig.rest(2_600)
        let ended = Date()
        for turn in 1...4 {
            rig.show("Opened memory", "Opened again \(turn)", [rig.result], [older])
            try await rig.rest(700)
        }
        await rig.stop()
        let pictures = try rig.pictures()
        #expect(pictures[1] != nil)
        #expect(pictures.values.allSatisfy { $0.capturedAt < ended })
        #expect(try rig.everyPagePictured().isDisjoint(with: 2...5))
        #expect(try !rig.copies().contains { $0.text.contains("again") })
    }

    @Test(arguments: ["pause", "lock"])
    func nothingIsPicturedDuringAPauseOrALock(_ kind: String) async throws {
        let rig = try await MarkedRig()
        defer { rig.clean() }
        rig.show("Quick Search", "Search: before", [rig.result])
        try await rig.rest(700)
        let from = Date()
        if kind == "pause" {
            rig.state.paused = true
            await rig.apply()
        } else {
            rig.away.set(true)
        }
        let applied = Date()
        for turn in 1...4 {
            rig.show("Quick Search", "Search: secret \(turn)", [rig.result])
            try await rig.rest(400)
        }
        rig.recorder.show(nil)
        let to = Date()
        if kind == "pause" {
            rig.state.paused = false
            await rig.apply()
        } else {
            rig.away.set(false)
        }
        rig.show("Quick Search", "Search: after", [rig.result])
        try await rig.rest(1_800)
        await rig.stop()
        #expect(try !rig.copies().contains { $0.text.contains("secret") })
        let pictures = try rig.pictures()
        #expect(!pictures.values.contains { (applied...to).contains($0.capturedAt) })
        #expect(!pictures.keys.contains { (2...5).contains($0) })
        #expect(pictures[rig.page] != nil)
        #expect(from <= applied)
    }

    @Test func withTheChoiceOffThereIsNoPictureAndTheVideoGoesOn() async throws {
        let rig = try await MarkedRig()
        defer { rig.clean() }
        rig.state.ownWindows = .off
        await rig.apply()
        rig.show("Quick Search", "Search: ledger", [rig.result])
        try await rig.rest(2_500)
        await rig.stop()
        #expect(try rig.copies().isEmpty)
        let all = try rig.context.database.video.frames(from: rig.begun, to: Date())
        #expect(!all.isEmpty)
        #expect(try all.allSatisfy { try rig.page(of: $0) == behind })
    }
}
