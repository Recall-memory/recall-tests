import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import Testing

@testable import RecallApp

private let length = 1_800

private final class MadeUpPage: ScreenSnapshotProvider {
    var time: Date
    let app: String

    init(app: String, at time: Date) {
        self.app = app
        self.time = time
    }

    func snapshot() -> ScreenSnapshot? {
        ScreenSnapshot(
            appName: app,
            bundleID: "test.\(app)",
            windowTitle: "Synthetic \(app)",
            text: "Synthetic words",
            capturedAt: time
        )
    }
}

private struct Picture {
    let id: Int64
    let display: UInt32
    let taken: TimeInterval
    let until: TimeInterval
}

private struct Shown: CustomStringConvertible {
    var saved = 0
    var linked = 0
    var timeline = 0
    var timelineOlder = 0
    var replay: [Int: Int] = [:]
    var replayOlder: [Int: Int] = [:]

    var description: String {
        let lengths = replay.keys.sorted().map {
            "replay\($0)=\(replay[$0] ?? 0) earlier=\(replayOlder[$0] ?? 0)"
        }
        return "seconds=\(saved) page=\(linked) timeline=\(timeline) earlier=\(timelineOlder) "
            + lengths.joined(separator: " ")
    }
}

private struct HalfHour {
    let fixture: TimelineFixture
    var pictures: [Picture] = []

    init(app: String, taken: [UInt32: [TimeInterval]], speaks: Bool = false) throws {
        fixture = try TimelineFixture()
        let database = fixture.context.database
        let page = MadeUpPage(app: app, at: fixture.start)
        let pipeline = CapturePipeline(
            provider: page,
            store: database.moments,
            exclusions: .defaults,
            clock: { page.time }
        )
        var looked = 0
        for file in Self.files(taken) {
            while looked <= Int(file.until) {
                page.time = fixture.start.addingTimeInterval(TimeInterval(looked))
                _ = try pipeline.captureOnce()
                looked += 2
            }
            let first = try #require(file.taken.first)
            let segment = try database.insertVideo(
                VideoSegment(
                    displayID: file.display,
                    file: "synthetic-\(UUID().uuidString).mp4",
                    startedAt: fixture.start.addingTimeInterval(first),
                    endedAt: fixture.start.addingTimeInterval(file.until),
                    bytes: 0,
                    width: 320,
                    height: 192
                ),
                frames: file.taken.map {
                    PendingFrame(
                        capturedAt: fixture.start.addingTimeInterval($0),
                        offsetMilliseconds: Int((($0 - first) * 1_000).rounded())
                    )
                }
            )
            let rows = try database.video.frames(
                from: fixture.start.addingTimeInterval(first),
                to: fixture.start.addingTimeInterval(file.until)
            )
            .filter { $0.videoSegmentID == segment.id }
            for (index, row) in rows.enumerated() {
                let next = index + 1 < file.taken.count ? file.taken[index + 1] : file.until
                pictures.append(
                    Picture(
                        id: try #require(row.id),
                        display: file.display,
                        taken: file.taken[index],
                        until: next
                    )
                )
            }
        }
        if speaks {
            let sound = try database.audioSegments.insert(
                AudioSegment(
                    stream: .mic,
                    file: "synthetic-\(UUID().uuidString).wav",
                    startedAt: fixture.start,
                    endedAt: fixture.start.addingTimeInterval(TimeInterval(length)),
                    bytes: 0
                )
            )
            for offset in stride(from: 0, to: length, by: 10) {
                _ = try fixture.speech(TimeInterval(offset), length: 10, segment: sound)
            }
        }
    }

    private static func files(_ taken: [UInt32: [TimeInterval]])
        -> [(display: UInt32, taken: [TimeInterval], until: TimeInterval)]
    {
        var files: [(display: UInt32, taken: [TimeInterval], until: TimeInterval)] = []
        for (display, times) in taken {
            var open: [TimeInterval] = []
            for time in times {
                if let first = open.first, time - first >= 300 {
                    files.append((display, open, time))
                    open = []
                }
                open.append(time)
            }
            files.append((display, open, TimeInterval(length)))
        }
        return files.sorted { ($0.until, $0.display) < ($1.until, $1.display) }
    }

    private func newest(on display: UInt32, at time: TimeInterval) -> Picture? {
        pictures.last { $0.display == display && $0.taken <= time && time < $0.until }
    }

    func count(display: UInt32) async throws -> Shown {
        let context = fixture.context
        let whole = RecentReplayWindow(
            start: fixture.start,
            end: fixture.start.addingTimeInterval(TimeInterval(length))
        )
        let items = try await RecentReplayWindow.items(in: whole, context: context)
        let timeline = try await TimelineEvidence.load(items: items, context: context)
        var replays: [Int: TimelineEvidence] = [:]
        for seconds in [30, 300, length] {
            let window = RecentReplayWindow(
                start: whole.end.addingTimeInterval(-TimeInterval(seconds)),
                end: whole.end
            )
            replays[seconds] = try await TimelineEvidence.load(
                items: try await RecentReplayWindow.items(in: window, context: context),
                context: context,
                window: window
            )
        }
        let linked = Set(
            try context.database.video.frames(from: whole.start, to: whole.end)
                .filter { $0.momentRowID != nil }.compactMap(\.id)
        )
        var shown = Shown()
        for second in 0..<length {
            let offset = TimeInterval(second) + 0.5
            guard let real = newest(on: display, at: offset) else { continue }
            let time = fixture.start.addingTimeInterval(offset)
            shown.saved += 1
            if linked.contains(real.id) { shown.linked += 1 }
            if let frame = Self.frame(in: timeline, at: time), frame.record.displayID == display {
                if frame.record.id == real.id {
                    shown.timeline += 1
                } else {
                    shown.timelineOlder += 1
                }
            }
            for (seconds, replay) in replays where second >= length - seconds {
                guard let frame = Self.frame(in: replay, at: time),
                    frame.record.displayID == display
                else { continue }
                if frame.record.id == real.id {
                    shown.replay[seconds, default: 0] += 1
                } else {
                    shown.replayOlder[seconds, default: 0] += 1
                }
            }
        }
        for seconds in replays.keys { shown.replay[seconds, default: 0] += 0 }
        return shown
    }

    private static func frame(in evidence: TimelineEvidence, at time: Date) -> TimelineFrame? {
        guard
            let index = evidence.selection.stretches.firstIndex(where: {
                $0.start <= time && time <= $0.start.addingTimeInterval($0.length)
            })
        else { return nil }
        return evidence.frame(at: TimelinePlace(stretch: index, time: time))
    }
}

private let everySecond = (0..<length).map(TimeInterval.init)

@Test(.timeLimit(.minutes(5)))
func halfAnHourOfFilm() async throws {
    let film = try HalfHour(app: "Film", taken: [1: everySecond])
    defer { film.fixture.clean() }
    let shown = try await film.count(display: 1)
    print("HALF-HOUR film \(shown)")
    #expect(shown.saved == length)
    #expect(try film.fixture.context.database.moments.count() == 1)
}

@Test(.timeLimit(.minutes(5)))
func halfAnHourOfFilmUntouched() async throws {
    let film = try HalfHour(app: "Film", taken: [1: everySecond])
    defer { film.fixture.clean() }
    try film.fixture.context.database.moments.recordAway(
        from: film.fixture.start.addingTimeInterval(5),
        to: film.fixture.start.addingTimeInterval(TimeInterval(length))
    )
    let shown = try await film.count(display: 1)
    print("HALF-HOUR untouched \(shown)")
    #expect(shown.saved == length)
}

@Test(.timeLimit(.minutes(5)))
func halfAnHourOfCall() async throws {
    let call = try HalfHour(app: "Call", taken: [1: everySecond], speaks: true)
    defer { call.fixture.clean() }
    let shown = try await call.count(display: 1)
    print("HALF-HOUR call \(shown)")
    #expect(shown.saved == length)
}

@Test(.timeLimit(.minutes(5)))
func halfAnHourOfReading() async throws {
    let read = try HalfHour(app: "Read", taken: [1: [0, 400, 1_200]])
    defer { read.fixture.clean() }
    let shown = try await read.count(display: 1)
    print("HALF-HOUR read \(shown)")
    #expect(shown.saved == length)
}

@Test(.timeLimit(.minutes(5)))
func halfAnHourOnTwoDisplays() async throws {
    let beside = stride(from: 0, to: TimeInterval(length), by: 20).map { $0 }
    let film = try HalfHour(app: "Film", taken: [1: beside, 2: everySecond])
    defer { film.fixture.clean() }
    for display in [UInt32(1), 2] {
        let shown = try await film.count(display: display)
        print("HALF-HOUR two-displays display=\(display) \(shown)")
        #expect(shown.saved == length)
    }
}
