import CoreGraphics
import Foundation
import ImageIO
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import Testing

@testable import RecallCLI

private let editor = "test.fixture.editor"
private let secret = "test.fixture.secret"
private let other = "test.fixture.other"

private struct Fixture {
    let folder: URL
    let database: RecallDatabase
    let files: EncryptedFileStore
    let frames: [FrameRecord]
    var markDelay: TimeInterval = 0.25

    var store: RecordedFeedbackStore {
        let files = files
        return RecordedFeedbackStore(database: database) { files }
    }

    var policy: FeedbackPolicy {
        FeedbackPolicy(config: RecallConfig(dataDirectory: folder))
    }

    static func make(recordScreen: Bool = false) async throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("feedback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        let files = try EncryptedFileStore(dataDirectory: folder, key: DatabaseKey.random())
        guard recordScreen else {
            return Fixture(folder: folder, database: database, files: files, frames: [])
        }
        let context = CaptureContext(
            config: RecallConfig(
                dataDirectory: folder,
                visualRecord: VisualRecordSettings(enabled: true, maxFramesPerSecond: 1)
            ),
            hardware: .heavy,
            database: database,
            mediaFiles: LazyMediaFiles { files }
        )
        let report = await VisualSpike.runSynthetic(
            context: context,
            minutes: 0.2,
            screen: SyntheticScreen(width: 640, height: 400)
        )
        try #require(report.problem == nil)
        let frames = try database.video.frames(from: .distantPast, to: .distantFuture)
        try #require(frames.count >= 5)
        let recorded = Fixture(folder: folder, database: database, files: files, frames: frames)
        return try recorded.attributed([(editor, -1, recorded.offset(frames.count - 1) + 3)])
    }

    static func recorded() async throws -> Fixture {
        let attributed = try await make(recordScreen: true)
        try attributed.database.moments.delete(from: .distantPast, to: .distantFuture)
        let frames = try attributed.database.video.frames(from: .distantPast, to: .distantFuture)
        return Fixture(
            folder: attributed.folder,
            database: attributed.database,
            files: attributed.files,
            frames: frames
        )
    }

    func offset(_ index: Int) -> TimeInterval {
        frames[index].capturedAt.timeIntervalSince(frames[0].capturedAt)
    }

    func attributed(_ spans: [(bundleID: String, start: TimeInterval, end: TimeInterval)]) throws
        -> Fixture
    {
        let origin = frames[0].capturedAt
        for span in spans {
            try database.moments.insert(
                Moment(
                    timestamp: origin + span.start,
                    appName: span.bundleID == editor ? "Fixture Editor" : "Fixture Other",
                    bundleID: span.bundleID,
                    windowTitle: "Draft",
                    text: "synthetic \(span.bundleID)",
                    source: .accessibility,
                    updatedAt: origin + span.end
                )
            )
        }
        for segment in try database.video.segments(from: .distantPast, to: .distantFuture) {
            let pending = frames.filter { $0.videoSegmentID == segment.id }.map {
                PendingFrame(capturedAt: $0.capturedAt, offsetMilliseconds: $0.offsetMilliseconds)
            }
            guard let id = segment.id, try database.video.deleteSegment(id: id) != nil else {
                continue
            }
            var unsaved = segment
            unsaved.id = nil
            _ = try database.insertVideo(unsaved, frames: pending)
        }
        let relinked = try database.video.frames(from: .distantPast, to: .distantFuture)
        try #require(relinked.map(\.capturedAt) == frames.map(\.capturedAt))
        return Fixture(folder: folder, database: database, files: files, frames: relinked)
    }

    var during: FrameRecord {
        get throws {
            let at = try selection().at
            return try #require(frames.last { $0.capturedAt <= at })
        }
    }

    func selection() throws -> FeedbackSelection {
        let first = frames.first?.capturedAt ?? Date(timeIntervalSince1970: 1_800_000_000)
        let from = first.addingTimeInterval(-0.125)
        let at =
            frames.count > 3 ? frames[3].capturedAt.addingTimeInterval(markDelay) : from + 4.25
        return try FeedbackSelection(from: from, at: at, until: from.addingTimeInterval(9.5))
    }

    func addSpeech(around selection: FeedbackSelection) throws {
        let from = selection.from
        let mic = try database.audioSegments.insert(
            AudioSegment(
                stream: .mic,
                file: "mic.m4a.enc",
                startedAt: from - 5,
                endedAt: from + 6,
                bytes: 10
            )
        )
        let system = try database.audioSegments.insert(
            AudioSegment(
                stream: .system,
                file: "system.m4a.enc",
                startedAt: from + 1,
                endedAt: from + 3,
                bytes: 10
            )
        )
        let lines: [(Int64?, AudioStream, TimeInterval, TimeInterval, String)] = [
            (mic.id, .mic, -2, 1, "Edge sentence stays out"),
            (mic.id, .mic, 2, 4, "The list icon <b>vanished</b> & came back"),
            (mic.id, .mic, 4.5, 5, ""),
            (nil, .system, 7, 8, "Unlinked sentence stays out"),
            (system.id, .mic, 1.5, 2.5, "Wrong stream sentence stays out"),
        ]
        for (clip, stream, start, end, text) in lines {
            try database.transcripts.insert(
                TranscriptRecord(
                    audioSegmentID: clip,
                    stream: stream,
                    startedAt: from + start,
                    endedAt: from + end,
                    speaker: "Me",
                    text: text
                )
            )
        }
    }

    func preview(_ arguments: [String] = [], policy: FeedbackPolicy? = nil) async throws
        -> String
    {
        let selection = try selection()
        let command = try FeedbackPreviewCommand.parse(
            [
                "--from", UTCInstant.text(selection.from),
                "--at", UTCInstant.text(selection.at),
                "--until", UTCInstant.text(selection.until),
            ] + arguments
        )
        return try await command.render(store: store, policy: policy ?? self.policy)
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: EncryptedFileStore.playbackFolder(for: folder))
    }
}

private func images(in html: String) -> [Data] {
    html.components(separatedBy: "src=\"data:image/png;base64,").dropFirst().compactMap {
        Data(base64Encoded: String($0.prefix { $0 != "\"" }))
    }
}

private func speechPart(_ html: String) -> String {
    String(html.components(separatedBy: "<h2>Observed screen</h2>")[0])
}

@Test func selectionReadsFractionalUTCAndRefusesWideOrLocalTimes() throws {
    let selection = try FeedbackSelection(
        from: "2026-12-15T20:14:00.125Z",
        at: "2026-12-15T20:14:03.5Z",
        until: "2026-12-15T20:14:15.125Z"
    )
    #expect(selection.until.timeIntervalSince(selection.from) == 15)
    #expect(UTCInstant.text(selection.at) == "2026-12-15T20:14:03.500Z")
    #expect(throws: FeedbackRequestError.self) {
        try FeedbackSelection(
            from: "2026-12-15T20:14:00.125Z",
            at: "2026-12-15T20:14:03Z",
            until: "2026-12-15T20:14:15.126Z"
        )
    }
    for bad in [
        "2026-12-15T20:14:00+01:00", "2026-12-15 20:14:00Z", "2026-02-30T00:00:00Z",
        "2026-12-15T20:14:00.Z", "2026-12-15T20:14:00.1234567890Z", "10m",
    ] {
        #expect(UTCInstant.date(from: bad) == nil, "\(bad)")
    }
    #expect(throws: FeedbackRequestError.self) {
        try FeedbackSelection(
            from: "2026-12-15T20:14:05Z",
            at: "2026-12-15T20:14:04Z",
            until: "2026-12-15T20:14:09Z"
        )
    }
    #expect(throws: FeedbackRequestError.self) {
        try FeedbackSelection(
            from: "2026-12-15T20:14:05Z",
            at: "2026-12-15T20:14:09Z",
            until: "2026-12-15T20:14:09Z"
        )
    }
}

@Test func feedbackPreviewIsRegisteredAndRefusesAWideRangeAtParse() throws {
    let names = RecallCommand.configuration.subcommands.compactMap {
        $0.configuration.commandName
    }
    #expect(names.contains("feedback"))
    #expect(throws: (any Error).self) {
        try FeedbackPreviewCommand.parse([
            "--from", "2026-12-15T20:14:00Z", "--at", "2026-12-15T20:14:01Z",
            "--until", "2026-12-15T20:14:16Z",
        ])
    }
    #expect(throws: (any Error).self) {
        try FeedbackPreviewCommand.parse([
            "--from", "2026-12-15T20:14:00Z", "--until", "2026-12-15T20:14:10Z",
        ])
    }
}

@Test func textPreviewShowsBoundedSpeechGapsAndSilenceWithoutImages() async throws {
    let fixture = try await Fixture.make()
    defer { fixture.remove() }
    try fixture.addSpeech(around: try fixture.selection())
    let html = try await fixture.preview()

    #expect(html.contains("The list icon &lt;b&gt;vanished&lt;/b&gt; &amp; came back"))
    #expect(html.contains("+2.000–+4.000 s · Me"))
    for hidden in ["Edge sentence", "Unlinked sentence", "Wrong stream sentence", "<b>vanished"] {
        #expect(!html.contains(hidden), "\(hidden)")
    }
    #expect(html.contains("Transcript withheld: crosses the selection edge"))
    #expect(html.contains("Transcript withheld: its source is missing"))
    #expect(html.contains("Transcript withheld: its source is ambiguous"))
    #expect(html.contains("+6.000–+9.500 s · No saved audio"))
    #expect(html.contains("+0.000–+1.000 s · No saved audio"))
    #expect(html.contains("+3.000–+9.500 s · No saved audio"))
    #expect(html.contains("No speech transcribed in this part of the clip"))
    #expect(html.contains("clip offset +5.000 s"))
    #expect(html.contains("Screen samples were not requested. This preview holds no images."))
    #expect(html.contains("default-src 'none'; img-src data:"))
    #expect(!html.contains("<img"))
    #expect(!html.contains("<script"))
    #expect(!html.contains(fixture.folder.path))
}

@Test func silentRangeShowsOnlyGapsForBothTracks() async throws {
    let fixture = try await Fixture.make()
    defer { fixture.remove() }
    let html = try await fixture.preview(["--frames"])
    #expect(html.components(separatedBy: "+0.000–+9.500 s · No saved audio").count == 3)
    #expect(!html.contains("<blockquote>"))
    #expect(html.contains("Incomplete sequence. All images withheld."))
    #expect(html.contains("Latest at or before the mark · no frame is stored"))
    #expect(!html.contains("<img"))
}

@Test func framesOptInShowsThreeRecordedSamplesFromOneDisplay() async throws {
    let fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    try fixture.addSpeech(around: try fixture.selection())
    let html = try await fixture.preview(["--frames"])

    let pngs = images(in: html)
    try #require(pngs.count == 3)
    for png in pngs {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 640 && image.height == 400)
    }
    #expect(Set(pngs).count == 3)
    let selection = try fixture.selection()
    let during = try #require(fixture.frames.last { $0.capturedAt <= selection.at })
    #expect(html.contains("Frame \(during.id!) · Front app Fixture Editor"))
    #expect(html.contains("Display 1"))
    #expect(html.contains("No change between them is claimed."))
    #expect(html.contains("The list icon &lt;b&gt;vanished"))
    #expect(!html.contains("<script"))
}

@Test func screenSamplesAreRefusedAfterExclusionHidingOrDeletion() async throws {
    let fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    let selection = try fixture.selection()

    var excluded = fixture.policy
    excluded.exclusions.bundleIDs.insert(editor)
    var hiddenApp = fixture.policy
    hiddenApp.hiddenFromAI = ShareFilter(bundleIDs: [editor])
    let during = try #require(fixture.frames.last { $0.capturedAt <= selection.at })
    var hiddenWhile = fixture.policy
    hiddenWhile.hiddenFromAI = ShareFilter(
        intervals: [
            AppHideInterval(
                bundleID: editor,
                start: during.capturedAt - 0.01,
                end: during.capturedAt + 0.01
            )
        ]
    )
    var visualOff = fixture.policy
    visualOff.visualRecordOff = true
    let refusals: [(FeedbackPolicy, String)] = [
        (excluded, "the app or site is excluded"),
        (hiddenApp, "the app or site is hidden from AI apps"),
        (visualOff, "the visual record is turned off"),
    ]
    for (policy, reason) in refusals {
        let html = try await fixture.preview(["--frames"], policy: policy)
        #expect(html.contains(reason), "\(reason)")
        #expect(!html.contains("<img"), "\(reason)")
    }
    let windowed = try await fixture.preview(["--frames"], policy: hiddenWhile)
    #expect(
        windowed.contains("Latest at or before the mark · the app or site is hidden from AI apps")
    )
    #expect(windowed.contains("Before · the app or site is hidden from AI apps"))
    #expect(!windowed.contains("<img"))

    let segment = try #require(try fixture.database.video.segment(id: during.videoSegmentID))
    try FileManager.default.removeItem(at: try fixture.files.folder.url(for: segment.file))
    let unreadable = try await fixture.preview(["--frames"])
    #expect(unreadable.contains("the frame could not be read"))
    #expect(!unreadable.contains("<img"))

    try #require(try fixture.database.video.deleteSegment(id: segment.id!) != nil)
    let deleted = try await fixture.preview(["--frames"])
    #expect(deleted.contains("Latest at or before the mark · no frame is stored"))
    #expect(!deleted.contains("<img"))
}

@Test func screenSamplesNeedAnAttributedFrameAndOneChosenDisplay() async throws {
    let fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    let selection = try fixture.selection()
    let other = try fixture.database.video.insertSegment(
        VideoSegment(
            displayID: 2,
            file: "other.mov.enc",
            startedAt: selection.from,
            endedAt: selection.until,
            bytes: 1,
            width: 640,
            height: 400
        )
    )
    try fixture.database.video.insertFrame(
        FrameRecord(
            capturedAt: selection.at - 0.5,
            displayID: 2,
            videoSegmentID: other.id!,
            offsetMilliseconds: 0,
            momentRowID: nil
        )
    )
    let several = try await fixture.preview(["--frames"])
    #expect(several.contains("several displays were recorded (1, 2); pass --display"))
    #expect(!several.contains("<img"))

    let unattributed = try await fixture.preview(["--frames", "--display", "2"])
    #expect(unattributed.contains("Latest at or before the mark · its source is missing"))
    #expect(!unattributed.contains("<img"))

    let concurrent = try await fixture.preview(["--frames", "--display", "1"])
    #expect(
        concurrent.contains(
            "Latest at or before the mark · another display was recorded at the same time"
        )
    )
    #expect(images(in: concurrent).isEmpty)

    try fixture.database.moments.delete(from: .distantPast, to: .distantFuture)
    let unlinked = try await fixture.preview(["--frames", "--display", "1"])
    #expect(unlinked.contains("Latest at or before the mark · its source is missing"))
    #expect(!unlinked.contains("<img"))
}

@Test func previewWritesNothingAndRepeatsExactly() async throws {
    let fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    try fixture.addSpeech(around: try fixture.selection())
    func snapshot() throws -> [String] {
        let walker = FileManager.default.enumerator(atPath: fixture.folder.path)
        let names = (walker?.allObjects as? [String] ?? []).filter { !$0.hasSuffix("-shm") }
        let counts = [
            try fixture.database.video.frameCount(), try fixture.database.transcripts.count(),
            try fixture.database.moments.count(),
        ]
        return names.sorted() + counts.map(String.init)
    }
    let before = try snapshot()
    let plain = try await fixture.preview()
    let first = try await fixture.preview(["--frames"])
    let second = try await fixture.preview(["--frames"])
    #expect(try snapshot() == before)
    #expect(first == second)
    #expect(speechPart(plain) == speechPart(first))
    #expect(images(in: plain).isEmpty)
    #expect(images(in: first).count == 3)
}

@Test func excludedAppAtCaptureIsNotCoveredByALaterPermittedLink() async throws {
    let raw = try await Fixture.recorded()
    defer { raw.remove() }
    let mark = raw.offset(3)
    let last = raw.offset(raw.frames.count - 1)
    let fixture = try raw.attributed([
        (editor, -1, mark - 1), (secret, mark - 0.5, mark + 0.5), (editor, mark + 1, last + 3),
    ])
    let rowID = try #require(try fixture.during.momentRowID)
    #expect(try fixture.database.moments.moments(rowIDs: [rowID])[rowID]?.bundleID == editor)
    var policy = fixture.policy
    policy.exclusions.bundleIDs.insert(secret)
    let html = try await fixture.preview(["--frames"], policy: policy)
    #expect(images(in: html).isEmpty)
    #expect(html.contains("Latest at or before the mark · the app or site is excluded"))
}

@Test func frontAppChangeOrUnobservedGapAtCaptureWithholdsImages() async throws {
    let raw = try await Fixture.recorded()
    defer { raw.remove() }
    let mark = raw.offset(3)
    let last = raw.offset(raw.frames.count - 1)
    let gap = try raw.attributed([(editor, -1, 1), (editor, mark + 1.5, last + 3)])
    let unobserved = try await gap.preview(["--frames"])
    #expect(images(in: unobserved).isEmpty)
    #expect(
        unobserved.contains(
            "Latest at or before the mark · the front app at that instant is not proven"
        )
    )

    try gap.database.moments.delete(from: .distantPast, to: .distantFuture)
    let change = try gap.attributed([(editor, -1, mark - 0.5), (other, mark + 1, last + 3)])
    let changed = try await change.preview(["--frames"])
    #expect(images(in: changed).isEmpty)
    #expect(
        changed.contains(
            "Latest at or before the mark · the front app at that instant is not proven"
        )
    )
}

@Test func hiddenRuleLaterInTheSourceMomentWithholdsImages() async throws {
    let fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    let origin = fixture.frames[0].capturedAt
    let last = fixture.offset(fixture.frames.count - 1)
    var policy = fixture.policy
    policy.hiddenFromAI = ShareFilter(
        intervals: [
            AppHideInterval(bundleID: editor, start: origin + last + 1, end: origin + last + 2)
        ]
    )
    let html = try await fixture.preview(["--frames"], policy: policy)
    #expect(images(in: html).isEmpty)
    #expect(html.contains("Latest at or before the mark · the app or site is hidden from AI apps"))
}

@Test func encryptedFramesDecodeWithoutAPlaintextCopy() async throws {
    let fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    let playback = EncryptedFileStore.playbackFolder(for: fixture.folder)
    #expect(!FileManager.default.fileExists(atPath: playback.path))
    #expect(images(in: try await fixture.preview(["--frames"])).count == 3)
    #expect(!FileManager.default.fileExists(atPath: playback.path))
}

@Test func olderFrameIsLabelledAsLatestBeforeTheMarkWithItsGap() async throws {
    var fixture = try await Fixture.make(recordScreen: true)
    defer { fixture.remove() }
    fixture.markDelay = 1.75
    let during = try fixture.during
    #expect(during.capturedAt < (try fixture.selection().at))
    let html = try await fixture.preview(["--frames"])
    #expect(images(in: html).count == 3)
    #expect(html.contains("<b>Latest at or before the mark · +"))
    #expect(html.contains("1.750 s before the mark"))
    #expect(html.contains("Frame \(during.id ?? 0) ·"))
    #expect(!html.contains("At the mark"))
}
