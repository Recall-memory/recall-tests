import CoreGraphics
import Foundation
import RecallCore
@testable import RecallKit
@testable import RecallScreen
@testable import RecallStorage
import Testing

private let place = WindowPlace(
    processID: 42,
    frame: CGRect(x: 0, y: 0, width: 800, height: 600),
    title: "Board"
)

private func shade(_ gray: CGFloat) -> CGImage {
    let context = CGContext(
        data: nil,
        width: 64,
        height: 64,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    )
    context?.setFillColor(gray: gray, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    // swift-format-ignore: NeverForceUnwrap
    return context!.makeImage()!
}

private final class FakePixels: WindowPixelSource, @unchecked Sendable {
    private let lock = NSLock()
    private var frontID: UInt32? = 9
    private var time: Date?
    private var image = shade(1)
    private var asked: [WindowRequest] = []

    func switchFront(to id: UInt32?) {
        lock.withLock { frontID = id }
    }

    func frontWindowID(for place: WindowPlace) -> UInt32? {
        lock.withLock { frontID }
    }

    func show(_ image: CGImage, at seconds: TimeInterval) {
        lock.withLock {
            self.image = image
            time = Date(timeIntervalSince1970: seconds)
        }
    }

    func clear() {
        lock.withLock { time = nil }
    }

    var requests: [WindowRequest] { lock.withLock { asked } }

    func latestPictureTime(for request: WindowRequest) -> Date? {
        lock.withLock {
            asked.append(request)
            return time.flatMap { $0 > request.notBefore ? $0 : nil }
        }
    }

    func picture(for request: WindowRequest) -> WindowPicture? {
        lock.withLock {
            guard let time, time > request.notBefore else { return nil }
            return WindowPicture(image: image, capturedAt: time)
        }
    }
}

private final class FakeRecognizer: TextRecognizing, @unchecked Sendable {
    private let lock = NSLock()
    private var reply: String
    private var count = 0
    private var hook: (@Sendable () -> Void)?

    init(_ reply: String = "Quarterly plan for the garden club") {
        self.reply = reply
    }

    var calls: Int { lock.withLock { count } }

    func respond(with text: String) {
        lock.withLock { reply = text }
    }

    func whileReading(_ hook: @escaping @Sendable () -> Void) {
        lock.withLock { self.hook = hook }
    }

    func recognize(_ image: CGImage, cancel: RecognitionCancel) throws -> String {
        let (text, hook) = lock.withLock {
            count += 1
            defer { self.hook = nil }
            return (reply, self.hook)
        }
        hook?()
        if cancel.isCancelled { throw CancellationError() }
        return text
    }
}

private final class Jobs: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    let holds: Bool

    init(holds: Bool = false) {
        self.holds = holds
    }

    func run(_ job: @escaping @Sendable () -> Void) {
        guard holds else {
            job()
            return
        }
        lock.withLock { waiting.append(job) }
    }

    func runAll() {
        let all = lock.withLock {
            defer { waiting = [] }
            return waiting
        }
        all.forEach { $0() }
    }

    var count: Int { lock.withLock { waiting.count } }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 100

    var now: Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }

    func set(_ value: TimeInterval) {
        lock.withLock { seconds = value }
    }
}

private struct Rig {
    let pixels = FakePixels()
    let recognizer: FakeRecognizer
    let jobs: Jobs
    let clock = Clock()
    let ocr: OCRFallback

    init(reply: String = "Quarterly plan for the garden club", holdsJobs: Bool = false) {
        recognizer = FakeRecognizer(reply)
        jobs = Jobs(holds: holdsJobs)
        let jobs = jobs
        let clock = clock
        ocr = OCRFallback(
            pixels: pixels,
            recognizer: recognizer,
            now: { clock.now },
            run: { jobs.run($0) }
        )
    }
}

private func snapshot(
    _ text: String = "",
    bundleID: String = "com.example.board",
    title: String = "Board",
    url: String? = nil,
    isBrowser: Bool? = nil,
    window: WindowPlace? = place
) -> ScreenSnapshot {
    ScreenSnapshot(
        appName: "Board",
        bundleID: bundleID,
        windowTitle: title,
        url: url,
        text: text,
        capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
        isBrowser: isBrowser,
        window: window
    )
}

private func pipeline(
    _ snapshots: [ScreenSnapshot],
    rig: Rig,
    exclusions: ExclusionList = .defaults
) throws -> (CapturePipeline, MomentStore) {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-ocr-tests-\(UUID().uuidString)")
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider(snapshots),
        store: store,
        exclusions: exclusions,
        ocr: rig.ocr
    )
    return (pipeline, store)
}

private func allMoments(_ store: MomentStore) throws -> [Moment] {
    try store.moments(from: .distantPast, to: .distantFuture)
}

@Test func tooShortAccessibilityTextIsReadFromThePictureAndSavedAsOCR() throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([snapshot("OK")], rig: rig)

    let outcome = try pipeline.captureOnce()

    guard case .saved(let moment) = outcome else {
        Issue.record("expected a saved moment, got \(outcome)")
        return
    }
    #expect(moment.source == .ocr)
    #expect(moment.text == "Quarterly plan for the garden club")
    #expect(try allMoments(store).map(\.source) == [.ocr])
    #expect(rig.recognizer.calls == 1)
}

@Test func idleCaptureChecksDelayedOCRBeforeBackingOff() async throws {
    let rig = Rig(holdsJobs: true)
    let ordinary = snapshot("Notes about the spring planting schedule", title: "Notes")
    let (pipeline, store) = try pipeline(
        [snapshot(), snapshot(), snapshot(), ordinary, ordinary],
        rig: rig
    )
    let source = ScreenTextSource(
        pipeline: pipeline,
        interval: 2,
        isTrusted: { true },
        secondsSinceInput: { 60 }
    )
    await source.tick()
    rig.pixels.show(shade(0.5), at: 101)
    rig.clock.set(102)
    let unchanged = await source.tick()
    rig.jobs.runAll()
    #expect(await source.waitAfterCapture(unchanged) == 2)
    await source.tick()
    #expect(try allMoments(store).last?.source == .ocr)
    await source.tick()
    let stable = await source.tick()
    #expect(await source.waitAfterCapture(stable) == 10)
}

@Test func enoughAccessibilityTextIsNeverReadFromPixels() throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline(
        [snapshot("Notes about the spring planting schedule")],
        rig: rig
    )

    try pipeline.captureOnce()

    #expect(rig.recognizer.calls == 0)
    #expect(rig.pixels.requests.isEmpty)
    #expect(try allMoments(store).map(\.source) == [.accessibility])
}

@Test func theTooShortRuleCountsLettersNotSpaces() {
    let policy = OCRFallback.Policy()
    #expect(policy.accessibilityTextIsTooShort("a b c d e f g h i j k l m n o p q r s"))
    #expect(!policy.accessibilityTextIsTooShort("abcdefghij klmnopqrst"))
}

private let blocked = ExclusionList(
    bundleIDs: ["com.example.vault"],
    hosts: ["bank.example"],
    privateWindowMarkers: ["Private Browsing"]
)

@Test(arguments: [
    snapshot(bundleID: "com.example.vault"),
    snapshot(
        bundleID: "com.example.browser",
        url: "https://bank.example/accounts",
        isBrowser: true
    ),
    snapshot(bundleID: "com.example.browser", url: nil, isBrowser: true),
    snapshot(
        bundleID: "com.example.browser",
        title: "Board — Private Browsing",
        url: "https://garden.example",
        isBrowser: true
    ),
    snapshot(
        bundleID: "org.torproject.torbrowser",
        url: "https://garden.example",
        isBrowser: true
    ),
])
func aWindowTheTextPathRefusesIsNeverReadFromPixels(refused: ScreenSnapshot) throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([refused], rig: rig, exclusions: blocked)

    let outcome = try pipeline.captureOnce()

    guard case .excluded = outcome else {
        Issue.record("expected the window to be refused, got \(outcome)")
        return
    }
    #expect(rig.pixels.requests.isEmpty)
    #expect(rig.recognizer.calls == 0)
    #expect(try allMoments(store).isEmpty)
}

@Test func recordingPrivateWindowsLetsAPrivateWindowBeRead() throws {
    var allowing = blocked
    allowing.recordsPrivateWindows = true
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline(
        [
            snapshot(
                bundleID: "org.torproject.torbrowser",
                title: "Board — Private Browsing",
                url: "https://garden.example",
                isBrowser: true
            )
        ],
        rig: rig,
        exclusions: allowing
    )

    try pipeline.captureOnce()

    #expect(rig.recognizer.calls == 1)
    #expect(try allMoments(store).map(\.source) == [.ocr])
}

@Test func textReadFromPixelsIsRedactedBeforeItIsStored() throws {
    let rig = Rig(reply: "Wifi login password: hunter2 for the guest room")
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([snapshot()], rig: rig)

    try pipeline.captureOnce()

    let stored = try #require(try allMoments(store).first)
    #expect(stored.source == .ocr)
    #expect(!stored.text.contains("hunter2"))
    #expect(stored.text.contains("[REDACTED:password]"))
}

@Test func changedAccessibilityTextWinsUntilANewPictureConfirmsOCR() throws {
    let rig = Rig(reply: "Invoice status: Pending")
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([snapshot("Pending"), snapshot("Paid")], rig: rig)
    try pipeline.captureOnce()
    #expect(try allMoments(store).first?.source == .ocr)

    rig.clock.set(101)
    try pipeline.captureOnce()
    #expect(try allMoments(store).contains { $0.source == .accessibility && $0.text == "Paid" })

    rig.clock.set(106)
    #expect(rig.ocr.text(for: snapshot("Paid")) == nil)
    rig.pixels.show(shade(0.5), at: 105)
    #expect(rig.ocr.text(for: snapshot("Paid")) == nil)
    #expect(rig.recognizer.calls == 1)

    rig.recognizer.respond(with: "Invoice status: Paid")
    rig.pixels.show(shade(0.2), at: 107)
    rig.clock.set(111)
    #expect(rig.ocr.text(for: snapshot("Paid")) == "Invoice status: Paid")
}

@Test func changedAccessibilityTextCancelsAPendingReadWithoutResettingTheRateLimit() {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 50)
    _ = rig.ocr.text(for: snapshot("Pending"))
    rig.clock.set(101)
    rig.pixels.show(shade(0.2), at: 100.5)
    _ = rig.ocr.text(for: snapshot("Paid"))
    rig.jobs.runAll()
    #expect(rig.recognizer.calls == 0)

    rig.clock.set(102)
    rig.pixels.show(shade(0.3), at: 101.5)
    #expect(rig.ocr.text(for: snapshot("Paid")) == nil)
    #expect(rig.jobs.count == 0)
    rig.clock.set(105)
    _ = rig.ocr.text(for: snapshot("Paid"))
    rig.jobs.runAll()
    #expect(rig.ocr.text(for: snapshot("Paid")) == "Quarterly plan for the garden club")
}

@Test func returningToTheSamePictureWithChangedAccessibilityTextDoesNotReviveOldOCR() {
    let rig = Rig(reply: "Invoice status: Pending")
    rig.pixels.show(shade(0.5), at: 50)
    #expect(rig.ocr.text(for: snapshot("Pending")) == "Invoice status: Pending")
    rig.clock.set(101)
    rig.ocr.leaveWindow()
    rig.clock.set(106)
    #expect(rig.ocr.text(for: snapshot("Paid")) == nil)
    rig.clock.set(107)
    rig.pixels.show(shade(0.5), at: 106.5)
    #expect(rig.ocr.text(for: snapshot("Paid")) == nil)
    #expect(rig.recognizer.calls == 1)
}

@Test func anUnchangedPictureIsNotRecognisedTwice() {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    #expect(rig.ocr.text(for: snapshot()) == "Quarterly plan for the garden club")

    rig.clock.set(110)
    rig.pixels.show(shade(0.5), at: 108)
    #expect(rig.ocr.text(for: snapshot()) == "Quarterly plan for the garden club")

    #expect(rig.recognizer.calls == 1)
    #expect(rig.ocr.counted().samePicture == 1)
    #expect(rig.ocr.counted().started == 2)
}

@Test func aWindowIsReadAtMostOnceEveryFiveSeconds() {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    _ = rig.ocr.text(for: snapshot())

    rig.clock.set(102)
    rig.pixels.show(shade(0.2), at: 101)
    _ = rig.ocr.text(for: snapshot())
    rig.clock.set(104.9)
    _ = rig.ocr.text(for: snapshot())
    #expect(rig.recognizer.calls == 1)

    rig.clock.set(105)
    _ = rig.ocr.text(for: snapshot())
    #expect(rig.recognizer.calls == 2)
}

@Test func onlyOneReadRunsAtATime() {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 50)
    _ = rig.ocr.text(for: snapshot())
    rig.clock.set(120)
    rig.pixels.show(shade(0.2), at: 119)
    _ = rig.ocr.text(for: snapshot())

    #expect(rig.jobs.count == 1)
    #expect(rig.ocr.counted().started == 1)
}

@Test func aFrontWindowChangeCancelsAWaitingRead() {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 50)
    #expect(rig.ocr.text(for: snapshot()) == nil)

    let other = WindowPlace(processID: 43, frame: place.frame, title: "Mail")
    _ = rig.ocr.text(for: snapshot(bundleID: "com.example.mail", title: "Mail", window: other))
    rig.jobs.runAll()

    #expect(rig.recognizer.calls == 0)
    #expect(rig.ocr.counted().cancelled == 1)
}

@Test func aResultFinishedAfterTheWindowChangedIsDropped() {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let other = WindowPlace(processID: 43, frame: place.frame, title: "Mail")
    let mail = snapshot(bundleID: "com.example.mail", title: "Mail", window: other)
    let ocr = rig.ocr
    rig.recognizer.whileReading { _ = ocr.text(for: mail) }

    #expect(rig.ocr.text(for: snapshot()) == nil)
    #expect(rig.ocr.counted().recognized == 0)
    #expect(rig.ocr.counted().cancelled == 1)

    rig.clock.set(101)
    rig.pixels.clear()
    #expect(rig.ocr.text(for: snapshot()) == nil)
}

@Test(arguments: [true, false])
func sameTitleWindowsAtDifferentPositionsDoNotShareOCR(switchDuringRead: Bool) {
    let rig = Rig(reply: "First board")
    let ocr = rig.ocr
    let second = snapshot(
        window: WindowPlace(
            processID: place.processID,
            frame: place.frame.offsetBy(dx: 900, dy: 0),
            title: place.title
        )
    )
    rig.pixels.show(shade(0.5), at: 99)
    if switchDuringRead {
        rig.recognizer.whileReading { _ = ocr.text(for: second) }
        #expect(ocr.text(for: snapshot()) == nil)
    } else {
        #expect(ocr.text(for: snapshot()) == "First board")
    }

    #expect(ocr.text(for: second) == nil)
    rig.clock.set(102)
    rig.pixels.show(shade(0.2), at: 101)
    rig.recognizer.respond(with: "Second board")
    #expect(ocr.text(for: second) == "Second board")
}

@Test func identicalWindowsWithDifferentIDsNeverShareOCR() {
    let rig = Rig(reply: "First board")
    let pixels = rig.pixels
    pixels.show(shade(0.5), at: 99)
    rig.recognizer.whileReading { pixels.switchFront(to: 10) }
    #expect(rig.ocr.text(for: snapshot()) == nil)
    #expect(rig.ocr.text(for: snapshot()) == nil)

    rig.clock.set(102)
    pixels.show(shade(0.2), at: 101)
    rig.recognizer.respond(with: "Second board")
    #expect(rig.ocr.text(for: snapshot()) == "Second board")
    pixels.switchFront(to: 9)
    #expect(rig.ocr.text(for: snapshot()) == nil)
}

@Test func ambiguousFrontWindowBlocksQueuedRecognitionAndCachedText() {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 99)
    #expect(rig.ocr.text(for: snapshot()) == nil)
    rig.pixels.switchFront(to: nil)
    rig.jobs.runAll()
    #expect(rig.recognizer.calls == 0)

    rig.clock.set(106)
    rig.pixels.switchFront(to: 9)
    rig.pixels.show(shade(0.2), at: 105)
    #expect(rig.ocr.text(for: snapshot()) == nil)
    rig.jobs.runAll()
    #expect(rig.ocr.text(for: snapshot()) != nil)
    rig.pixels.switchFront(to: nil)
    #expect(rig.ocr.text(for: snapshot()) == nil)
}

@Test func leavingForAnExcludedWindowCancelsTheRead() throws {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline(
        [snapshot(), snapshot(bundleID: "com.example.vault")],
        rig: rig,
        exclusions: blocked
    )
    try pipeline.captureOnce()
    try pipeline.captureOnce()
    rig.jobs.runAll()

    #expect(rig.recognizer.calls == 0)
    #expect(try allMoments(store).allSatisfy { $0.source == .accessibility })
}

@Test func noReleasedFrameOfTheWindowMeansNoRead() throws {
    let rig = Rig()
    let (pipeline, store) = try pipeline([snapshot("OK")], rig: rig)

    try pipeline.captureOnce()

    #expect(rig.recognizer.calls == 0)
    #expect(try allMoments(store).map(\.source) == [.accessibility])
    #expect(rig.ocr.statusNote() == "OCR: 0 reads, no recorded frame of the window yet")
}

@Test func theVisualRecordOffMeansNoRead() throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([snapshot("OK")], rig: rig)
    pipeline.readsPixels = false

    try pipeline.captureOnce()

    #expect(rig.pixels.requests.isEmpty)
    #expect(rig.recognizer.calls == 0)
    #expect(try allMoments(store).map(\.source) == [.accessibility])
}

@Test func theScreenTextSourceStopsReadingWhenTheVisualRecordIsSwitchedOff() async throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, _) = try pipeline([snapshot("OK"), snapshot("OK")], rig: rig)
    let source = ScreenTextSource(pipeline: pipeline, interval: 60, isTrusted: { true })

    await source.apply(RecordingState(visualRecordEnabled: false))
    await source.tick()

    #expect(rig.recognizer.calls == 0)
    #expect(await source.statusDetails() == ["OCR: off while the visual record is off or paused"])
}

@Test func pausedOrAwayNeverReads() async throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let away = Flag()
    let (pipeline, store) = try pipeline([snapshot("OK"), snapshot("OK")], rig: rig)
    let source = ScreenTextSource(
        pipeline: pipeline,
        interval: 60,
        isTrusted: { true },
        isAway: { away.value }
    )

    away.set(true)
    await source.tick()
    away.set(false)
    await source.apply(RecordingState(paused: true))
    await source.tick()

    #expect(rig.pixels.requests.isEmpty)
    #expect(rig.recognizer.calls == 0)
    #expect(try allMoments(store).isEmpty)
}

@Test func goingAwayDropsAReadInProgressAndItsText() async throws {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 50)
    let away = Flag()
    let (pipeline, store) = try pipeline([snapshot("OK"), snapshot("OK")], rig: rig)
    let source = ScreenTextSource(
        pipeline: pipeline,
        interval: 60,
        isTrusted: { true },
        isAway: { away.value }
    )

    await source.tick()
    away.set(true)
    await source.tick()
    rig.jobs.runAll()

    #expect(rig.recognizer.calls == 0)
    #expect(try allMoments(store).allSatisfy { $0.source == .accessibility })
}

@Test func discardingScreenTextRejectsCachedPixelsUntilANewerFrameArrives() async throws {
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([snapshot("OK"), snapshot("OK")], rig: rig)
    let source = ScreenTextSource(pipeline: pipeline, interval: 60, isTrusted: { true })

    await source.discardBuffered()
    await source.tick()

    #expect(rig.recognizer.calls == 0)
    #expect(rig.pixels.requests.last?.notBefore == rig.clock.now)
    #expect(try allMoments(store).map(\.source) == [.accessibility])

    rig.clock.set(101)
    rig.pixels.show(shade(0.2), at: 100.5)
    await source.tick()

    #expect(rig.recognizer.calls == 1)
    #expect(try allMoments(store).contains { $0.source == .ocr })
}

@Test func theStatusSaysHowManyReadsHappened() async throws {
    let rig = Rig()
    let (pipeline, _) = try pipeline([snapshot("OK")], rig: rig)
    let source = ScreenTextSource(pipeline: pipeline, interval: 60, isTrusted: { true })
    #expect(
        await source.statusDetails() == ["OCR: 0 reads, no eligible window yet"]
    )

    rig.pixels.show(shade(0.5), at: 50)
    await source.tick()
    #expect(await source.statusDetails() == ["OCR: 1 read, 1 moment saved"])
}

@Test func withoutAVisualRecordTheStatusSaysOCRIsOff() async throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-ocr-tests-\(UUID().uuidString)")
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider([]),
        store: store,
        exclusions: .defaults
    )
    let source = ScreenTextSource(pipeline: pipeline, interval: 60, isTrusted: { true })
    #expect(await source.statusDetails() == ["OCR: off, the visual record is off"])
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false

    var value: Bool { lock.withLock { on } }

    func set(_ value: Bool) {
        lock.withLock { on = value }
    }
}

@Test func ocrMasksAnEncodedPasswordInAnAddressBarBeforeIndexing() throws {
    let url = "https://example.com/s?q=password%3A+sunflower789"
    let rig = Rig(reply: "Search page\n\(url)\nResults")
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline(
        [snapshot(url: url, isBrowser: true)],
        rig: rig
    )

    try pipeline.captureOnce()

    let stored = try #require(try allMoments(store).first)
    #expect(stored.source == .ocr)
    #expect(stored.text.contains("[REDACTED:password]"))
    #expect(!stored.text.contains("sunflower789"))
    #expect(stored.url?.contains("sunflower789") == false)
    #expect(try store.search("sunflower789", limit: 1).isEmpty)
}

@Test func ocrPreservesHarmlessEscapesAndArithmetic() throws {
    let text = "Travel guide\nhttps://example.com/tea%20time\n2+2 = 4"
    let rig = Rig(reply: text)
    rig.pixels.show(shade(0.5), at: 50)
    let (pipeline, store) = try pipeline([snapshot()], rig: rig)
    try pipeline.captureOnce()
    #expect(try allMoments(store).first?.text == text)
}

private struct BrowserControlNode: AccessibilityNode {
    let role: String?
    var subrole: String?
    var value: String?
    var title: String?
    var label: String?
    var url: String?
    var document: String?
    var placeholder: String?
    var children: [BrowserControlNode] = []
    var failsChildren = false
    var childrenRead: [Self]? { failsChildren ? nil : children }
    var urlRead: AttributeRead { url.map(AttributeRead.value) ?? .missing }
    var documentRead: AttributeRead { document.map(AttributeRead.value) ?? .missing }
}

private func browserDocument(
    _ content: [BrowserControlNode],
    address: String = "https://garden.example/board/overview",
    bundleID: String = "com.google.Chrome",
    limits: TextWalkLimits = .standard,
    place: WindowPlace? = place,
    edit: (inout BrowserControlNode) -> Void = { _ in }
) -> ScreenSnapshot {
    let bar = BrowserControlNode(
        role: "AXTextField",
        value: address,
        label: "Address and search bar"
    )
    var window = BrowserControlNode(
        role: "AXWindow",
        document: address,
        children: [
            BrowserControlNode(role: "AXToolbar", children: [bar]),
            BrowserControlNode(role: "AXWebArea", url: address, children: content),
        ]
    )
    edit(&window)
    let page = snapshot(bundleID: bundleID, isBrowser: true, window: place)
    let reader = AccessibilityReader(walker: TextWalker(limits: limits))
    return reader.readContent(in: window, snapshot: page)
}

@Test func browserToolbarAloneDoesNotSuppressDocumentOCR() throws {
    let rig = Rig(reply: "Orchard inventory from the released picture")
    rig.pixels.show(shade(0.5), at: 50)
    let page = browserDocument([])
    try #require(page.url == "https://garden.example/board/overview")
    let (pipeline, store) = try pipeline([page, page], rig: rig)
    try pipeline.captureOnce()
    #expect(rig.recognizer.calls == 0)
    rig.pixels.show(shade(0.8), at: 101)
    rig.clock.set(102)
    try pipeline.captureOnce()
    let saved = try #require(try allMoments(store).first { $0.source == .ocr })
    #expect(saved.windowTitle == "Board")
    #expect(saved.source == .ocr)
    #expect(saved.text.contains("Orchard inventory"))
    #expect(rig.recognizer.calls == 1)
}

@Test func browserDocumentTextAvoidsUnnecessaryOCR() throws {
    let rig = Rig(reply: "Unexpected pixel text")
    rig.pixels.show(shade(0.5), at: 50)
    let body = "Orchard inventory from accessible document content"
    let page = browserDocument([BrowserControlNode(role: "AXStaticText", value: body)])
    let (pipeline, store) = try pipeline([page], rig: rig)
    try pipeline.captureOnce()
    let saved = try #require(try allMoments(store).first)
    #expect(saved.source == .accessibility)
    #expect(saved.text.contains(body))
    #expect(rig.pixels.requests.isEmpty)
    #expect(rig.recognizer.calls == 0)
}

@Test(arguments: [true, false])
func browserSecureFieldPreventsAdditionalDocumentOCR(byRole: Bool) throws {
    let rig = Rig(reply: "Forbidden synthetic pixel token")
    rig.pixels.show(shade(0.5), at: 50)
    let secure = BrowserControlNode(
        role: byRole ? "AXSecureTextField" : "AXTextField",
        subrole: byRole ? nil : "AXSecureTextField",
        value: "Forbidden synthetic field token",
        children: [BrowserControlNode(role: "AXStaticText", value: "Forbidden child")]
    )
    let page = browserDocument([secure])
    let (pipeline, store) = try pipeline([page], rig: rig)
    try pipeline.captureOnce()
    #expect(rig.pixels.requests.isEmpty)
    #expect(rig.recognizer.calls == 0)
    let saved = try allMoments(store)
    #expect(saved.allSatisfy { !$0.text.contains("Forbidden") && $0.source != .ocr })
}

@Test func unreadableOrExcludedBrowserNeverUsesDocumentFallback() throws {
    let rig = Rig(reply: "Forbidden synthetic pixel token")
    rig.pixels.show(shade(0.5), at: 50)
    var unreadable = browserDocument([])
    unreadable.url = nil
    var hidden = browserDocument([])
    hidden.windowTitle = "Board — Private Browsing"
    let excluded = browserDocument([], address: "https://bank.example/accounts")
    let pages = [unreadable, hidden, excluded]
    let (pipeline, store) = try pipeline(pages, rig: rig, exclusions: blocked)
    for _ in pages {
        guard case .excluded = try pipeline.captureOnce() else {
            Issue.record("Expected the browser privacy gate to refuse the window")
            return
        }
    }
    #expect(rig.recognizer.calls == 0)
    #expect(rig.pixels.requests.isEmpty)
    #expect(try allMoments(store).isEmpty)
}

@Test func browserDocumentRequiresCompleteUnambiguousRead() {
    var depth = TextWalkLimits.standard
    depth.maxDepth = 1
    var nodes = TextWalkLimits.standard
    nodes.maxNodes = 4
    var characters = TextWalkLimits.standard
    characters.maxCharacters = 8
    var expired = TextWalkLimits.standard
    expired.maxDuration = .zero
    var zero = place
    zero.frame = .zero
    var mismatched = place
    mismatched.title = "Different window"
    let group = BrowserControlNode(role: "AXGroup")
    let pages = [
        browserDocument([group], limits: nodes),
        browserDocument([group], limits: depth),
        browserDocument([], limits: characters),
        browserDocument([], limits: expired),
        browserDocument([], place: nil),
        browserDocument([], place: zero),
        browserDocument([], place: mismatched),
        browserDocument([], bundleID: "com.example.unknown"),
        browserDocument([BrowserControlNode(role: nil)]),
        browserDocument([BrowserControlNode(role: "AXStaticText")]),
        browserDocument([BrowserControlNode(role: "AXGroup", failsChildren: true)]),
        browserDocument([]) { $0.children[1].failsChildren = true },
        browserDocument([]) { $0.children[1].url = nil },
        browserDocument([]) { $0.children[1].url = "https://other.example/" },
        browserDocument([]) { $0.children[0].children[0].value = "https://other.example/" },
        browserDocument([]) { $0.children.removeLast() },
        browserDocument([]) { window in
            let second = window.children[1]
            window.children.append(second)
        },
        browserDocument([]) { $0.children.append(BrowserControlNode(role: "AXSecureTextField")) },
        browserDocument([]) { window in
            window.document = nil
            window.children[1].url = nil
        },
    ]
    for page in pages {
        let rig = Rig()
        rig.pixels.show(shade(0.5), at: 50)
        #expect(rig.ocr.text(for: page) == nil)
        #expect(rig.pixels.requests.isEmpty)
        #expect(rig.recognizer.calls == 0)
    }
}

@Test func browserEmptyDocumentStillRequiresAllowedFrontPixels() throws {
    let page = browserDocument([])
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    rig.pixels.switchFront(to: nil)
    #expect(rig.ocr.text(for: page) == nil)
    rig.pixels.switchFront(to: 9)
    let (pipeline, _) = try pipeline([page], rig: rig)
    pipeline.readsPixels = false
    try pipeline.captureOnce()
    #expect(rig.pixels.requests.isEmpty)
    #expect(rig.recognizer.calls == 0)
}

@Test func nativeToolbarKeepsItsAccessibilityText() {
    let text = "A long document name in a native toolbar"
    let node = BrowserControlNode(
        role: "AXWindow",
        children: [
            BrowserControlNode(
                role: "AXToolbar",
                children: [BrowserControlNode(role: "AXTextField", value: text)]
            )
        ]
    )
    let result = AccessibilityReader().readContent(in: node, snapshot: snapshot(isBrowser: false))
    let rig = Rig()
    rig.pixels.show(shade(0.5), at: 50)
    #expect(result.text == text)
    #expect(rig.ocr.text(for: result) == nil)
    #expect(rig.pixels.requests.isEmpty)
}

@Test func browserSecureFieldCancelsQueuedDocumentOCR() {
    let rig = Rig(holdsJobs: true)
    rig.pixels.show(shade(0.5), at: 50)
    #expect(rig.ocr.text(for: browserDocument([])) == nil)
    #expect(rig.jobs.count == 0)
    rig.pixels.show(shade(0.8), at: 101)
    rig.clock.set(102)
    #expect(rig.ocr.text(for: browserDocument([])) == nil)
    #expect(rig.jobs.count == 1)
    let secure = browserDocument([BrowserControlNode(role: "AXSecureTextField")])
    #expect(rig.ocr.text(for: secure) == nil)
    rig.jobs.runAll()
    #expect(rig.recognizer.calls == 0)
}

@Test(arguments: [true, false])
func browserExcludesConflictingWebAreaBody(second: Bool) throws {
    let rig = Rig()
    let marker = "Forbidden orchard account detail"
    let area = BrowserControlNode(
        role: "AXWebArea",
        url: "https://bank.example/accounts",
        children: [BrowserControlNode(role: "AXStaticText", value: marker)]
    )
    let page = browserDocument([BrowserControlNode(role: "AXStaticText", value: "Allowed board")]) {
        if second {
            $0.children.append(area)
        } else {
            $0.children[1] = area
        }
    }
    #expect(!page.text.contains(marker))
    if second { #expect(page.text.contains("Allowed board")) }
    let (pipeline, store) = try pipeline([page], rig: rig, exclusions: blocked)
    try pipeline.captureOnce()
    let saved = try #require(try allMoments(store).first)
    #expect(!saved.text.contains(marker))
    #expect(rig.pixels.requests.isEmpty)
}

@Test(arguments: [true, false])
func browserDocumentRequiresNewPixelsAfterNavigationOrSecureField(secure: Bool) {
    let rig = Rig(reply: "Stale board")
    let page = browserDocument([])
    let previous =
        secure
        ? browserDocument([BrowserControlNode(role: "AXSecureTextField")])
        : browserDocument([], address: "https://garden.example/board/previous")
    #expect(previous.window == page.window)
    #expect(rig.ocr.text(for: previous) == nil)
    rig.pixels.show(shade(0.2), at: 105)
    rig.clock.set(110)
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.recognizer.calls == 0)
    rig.pixels.show(shade(0.3), at: 110)
    rig.clock.set(111)
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.recognizer.calls == 0)
    rig.recognizer.respond(with: "Fresh board")
    rig.pixels.show(shade(0.8), at: 112)
    rig.clock.set(113)
    #expect(rig.ocr.text(for: page) == "Fresh board")
    #expect(rig.recognizer.calls == 1)
}

@Test(arguments: [true, false])
func browserLoopbackDocumentMatchesExactAddress(withScheme: Bool) {
    let rig = Rig()
    let bare = "127.0.0.1:8123/board?day=2"
    let address = "http://" + bare
    let page = browserDocument([], address: address) {
        $0.children[0].children[0].value = withScheme ? address : bare
    }
    #expect(rig.ocr.text(for: page) == nil)
    rig.pixels.show(shade(0.8), at: 101)
    rig.clock.set(102)
    #expect(rig.ocr.text(for: page) != nil)
    #expect(rig.recognizer.calls == 1)
    for other in ["127.0.0.1:8124/board?day=2", "127.0.0.1:8123/board?day=3", "https://" + bare] {
        let mismatch = browserDocument([], address: address) {
            $0.children[0].children[0].value = other
        }
        let requests = rig.pixels.requests.count
        #expect(rig.ocr.text(for: mismatch) == nil)
        #expect(rig.pixels.requests.count == requests)
    }
}

@Test func browserConflictingToolbarAddressNeverReachesStorage() throws {
    let marker = "https://bank.example/forbidden-account"
    let page = browserDocument([BrowserControlNode(role: "AXStaticText", value: "Allowed board")]) {
        $0.children[0].children[0].value = marker
        $0.children[0].children[0].children = [
            BrowserControlNode(role: "AXStaticText", value: marker)
        ]
    }
    #expect(page.text == "Allowed board")
    let rig = Rig()
    let (pipeline, store) = try pipeline([page], rig: rig, exclusions: blocked)
    try pipeline.captureOnce()
    let saved = try #require(try allMoments(store).first)
    #expect(saved.text == "Allowed board")
    #expect(saved.url == page.url)
    #expect(rig.pixels.requests.isEmpty)
}

@Test func browserQueuedOCRRejectsReplacedPicture() {
    let rig = Rig(reply: "Fresh board", holdsJobs: true)
    let page = browserDocument([])
    #expect(rig.ocr.text(for: page) == nil)
    rig.pixels.show(shade(0.2), at: 101)
    rig.clock.set(102)
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.jobs.count == 1)
    rig.pixels.show(shade(0.8), at: 103)
    rig.clock.set(104)
    rig.jobs.runAll()
    #expect(rig.recognizer.calls == 0)
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.jobs.count == 0)
    rig.clock.set(108)
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.jobs.count == 1)
    rig.jobs.runAll()
    #expect(rig.ocr.text(for: page) == "Fresh board")
    #expect(rig.recognizer.calls == 1)
}

@Test func browserWaitsForVisibleChangeAfterEligibility() {
    var keeper = FrameKeeper(maxFramesPerSecond: 1)
    let rig = Rig(reply: "Changed board")
    let page = browserDocument([])
    func release(_ brightness: UInt8, at seconds: TimeInterval) {
        let date = Date(timeIntervalSince1970: seconds)
        let pixels = [UInt8](
            repeating: brightness,
            count: LumaThumbnail.width * LumaThumbnail.height
        )
        let thumbnail = LumaThumbnail(pixels: pixels)
        guard keeper.shouldKeep(thumbnail, displayID: 1, at: date) else { return }
        keeper.markKept(thumbnail, displayID: 1, at: date)
        rig.pixels.show(shade(CGFloat(brightness) / 255), at: seconds)
    }
    release(40, at: 90)
    #expect(rig.ocr.text(for: page) == nil)
    release(40, at: 110)
    rig.clock.set(111)
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.recognizer.calls == 0)
    release(210, at: 120)
    rig.clock.set(121)
    #expect(rig.ocr.text(for: page) == "Changed board")
    #expect(rig.recognizer.calls == 1)
}

private func directAddressPage(
    _ value: String?,
    label: String? = "Address and search bar",
    content: [BrowserControlNode] = []
) -> ScreenSnapshot {
    browserDocument(content) { root in
        let bar = BrowserControlNode(role: "AXTextField", value: value, label: label)
        let group = BrowserControlNode(role: "AXGroup", children: [root.children[1]])
        root.document = nil
        root.children = [bar, group]
    }
}

@Test func browserDirectAddressConflictNeverReachesStorage() throws {
    let marker = "https://bank.example/forbidden-account"
    let pages = [
        directAddressPage(marker),
        directAddressPage(marker, label: nil),
        directAddressPage(nil),
    ]
    for page in pages {
        let rig = Rig()
        #expect(page.url == "https://garden.example/board/overview")
        #expect(page.text.isEmpty)
        let (pipeline, store) = try pipeline([page], rig: rig, exclusions: blocked)
        try pipeline.captureOnce()
        let saved = try #require(try allMoments(store).first)
        #expect(saved.text.isEmpty)
        #expect(saved.url == page.url)
        #expect(rig.pixels.requests.isEmpty)
    }
}

@Test(arguments: ["Address and search bar", "Smart Search Field", "Search or enter address"])
func browserDirectMatchingAddressKeepsDocumentEligibility(label: String) {
    let address = "https://garden.example/board/overview"
    let page = directAddressPage(address, label: label)
    #expect(page.url == address)
    #expect(page.text == address)
    let rig = Rig(reply: "Visible board")
    #expect(rig.ocr.text(for: page) == nil)
    rig.pixels.show(shade(0.7), at: 101)
    rig.clock.set(102)
    #expect(rig.ocr.text(for: page) == "Visible board")
}

@Test func browserAddressLabelInsideDocumentPreservesFormText() {
    let form = BrowserControlNode(
        role: "AXTextField",
        value: "Orchard form entry",
        label: "Address and search bar"
    )
    let page = directAddressPage("garden.example/board/overview", content: [form])
    #expect(page.url == "https://garden.example/board/overview")
    #expect(page.text.contains("Orchard form entry"))
    let rig = Rig()
    #expect(rig.ocr.text(for: page) == nil)
    #expect(rig.pixels.requests.isEmpty)
}

@Test func browserMissingDirectAddressEvidenceLeavesURLUnavailable() throws {
    let pages = [
        BrowserControlNode(role: "AXTextField", label: "Address and search bar"),
        BrowserControlNode(role: "AXTextField", value: "https://bank.example/account"),
    ].map { field in
        browserDocument([]) { root in
            root.document = nil
            root.children = [field]
        }
    }
    let rig = Rig()
    let (pipeline, store) = try pipeline(pages, rig: rig)
    for page in pages {
        #expect(page.url == nil)
        #expect(page.text.isEmpty)
        try pipeline.captureOnce()
    }
    #expect(try allMoments(store).isEmpty)
    #expect(rig.pixels.requests.isEmpty)
}

@Test func verificationBrowserStatusAddsOnlyAggregateCounts() async throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(
        at: folder,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    defer { try? manager.removeItem(at: folder) }
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let counts = BrowserReadCounts()
    counts.record(.walk)
    counts.record(.eligible)
    let source = ScreenTextSource(
        pipeline: CapturePipeline(
            provider: FakeSnapshotProvider([]),
            store: store,
            exclusions: .defaults,
            ocr: OCRFallback(pixels: RecentFrames(verification: counts))
        ),
        interval: 60,
        isTrusted: { true }
    )
    let details = await source.statusDetails()
    #expect(
        details == [
            "OCR: 0 reads, no eligible window yet", "Verification browser walk=1 eligible=1",
        ]
    )
}

@Test func wordsReadBeforeALockAreNotSavedAfterItWhenTheDatabaseWasBusy() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-ocr-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let keys = InMemoryKeyStore()
    let database = try RecallDatabase.open(in: folder, keyStore: keys)
    let other = try RecallDatabase(
        databaseURL: folder.appendingPathComponent(RecallDatabase.fileName),
        keyStore: keys
    )
    database.database.setBusyTimeout(milliseconds: 0)
    let rig = Rig(holdsJobs: true)
    let provider = FakeSnapshotProvider(Array(repeating: snapshot(), count: 7))
    let pipeline = CapturePipeline(
        provider: provider,
        store: database.moments,
        exclusions: .defaults,
        ocr: rig.ocr,
        shortestUpdateGap: 30
    )
    let locked = Flag()
    pipeline.isAway = { locked.value }

    rig.pixels.show(shade(0.5), at: 50)
    try pipeline.captureOnce()
    rig.jobs.runAll()
    rig.clock.set(102)
    try pipeline.captureOnce()
    rig.clock.set(106)
    rig.pixels.show(shade(0.2), at: 105)
    rig.recognizer.respond(with: "Quarterly plan for the garden club on Monday")
    try pipeline.captureOnce()
    rig.jobs.runAll()
    rig.clock.set(108)
    #expect(try pipeline.captureOnce() == .held)
    rig.clock.set(112)
    rig.pixels.show(shade(0.8), at: 111)
    rig.recognizer.respond(with: "Quarterly plan for the garden club on Monday lantern")
    #expect(try pipeline.captureOnce() == .held)
    rig.jobs.runAll()
    #expect(rig.recognizer.calls == 3)

    locked.set(true)
    rig.clock.set(113)
    let forgotten = provider.forgetCount
    try other.database.execute("BEGIN IMMEDIATE")
    var refused: (any Error)?
    do { try pipeline.captureOnce() } catch { refused = error }
    try other.database.execute("COMMIT")
    #expect(refused.map(BusyRetry.isBusy) == true)
    #expect(provider.forgetCount > forgotten)

    locked.set(false)
    rig.clock.set(200)
    try pipeline.captureOnce()
    try pipeline.finishHeld()

    #expect(try database.moments.search("lantern").isEmpty)
    #expect(try database.moments.search("Monday").count == 1)
}
