import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit
@testable import RecallScreen

private let vault = "com.example.Vault"
private let notes = "com.apple.Notes"
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private final class ReadNode: AccessibilityNode {
    let role: String?
    let children: [ReadNode]
    let words: () -> String?

    init(_ role: String, children: [ReadNode] = [], words: @escaping () -> String? = { nil }) {
        self.role = role
        self.children = children
        self.words = words
    }

    var subrole: String? { nil }
    var value: String? { words() }
    var title: String? { nil }
    var label: String? { nil }
    var url: String? { nil }
    var document: String? { nil }
    var placeholder: String? { nil }
    var childrenRead: [ReadNode]? { children }
    var urlRead: AttributeRead { .missing }
    var documentRead: AttributeRead { .missing }
}

private struct Room {
    let folder = temporaryFolder()
    let database: RecallDatabase

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    var filter: ShareFilter {
        get throws { try ConfigFile.load(dataDirectory: folder).claudeHidden }
    }

    func hide(_ duration: AppHideDuration?, at seconds: Double) throws {
        let now = start + seconds
        try ConfigFile.setAppHide(
            vault,
            duration: duration,
            dataDirectory: folder,
            latest: LatestRecord(before: .distantFuture, time: nil),
            now: now,
            replacing: filter.activeAppHides(now: now).first
        )
    }

    func save(
        _ title: String,
        at seconds: Double,
        to end: Double? = nil,
        app: String = vault
    ) throws {
        try database.moments.insert(
            Moment(
                timestamp: start + seconds,
                appName: "App",
                bundleID: app,
                windowTitle: title,
                text: "walrus \(title)",
                source: .accessibility,
                updatedAt: end.map { start + $0 }
            )
        )
    }

    func film(at seconds: Double) throws {
        try database.insertVideo(
            VideoSegment(
                displayID: 1,
                file: "media/video/\(UUID().uuidString).mp4.enc",
                startedAt: start + seconds,
                endedAt: start + seconds + 1,
                bytes: 1,
                width: 10,
                height: 10
            ),
            frames: [PendingFrame(capturedAt: start + seconds, offsetMilliseconds: 0)]
        )
    }

    func titles(shared: Bool) throws -> Set<String> {
        let store = try shared ? database.hiding(filter) : database
        return Set(try store.moments.search("walrus", limit: 100).map(\.moment.windowTitle))
    }

    func pictures(shared: Bool) throws -> [Double] {
        let store = try shared ? database.hiding(filter) : database
        return try store.video.frames(from: .distantPast, to: .distantFuture)
            .map { ($0.capturedAt.timeIntervalSince(start) * 100).rounded() / 100 }
    }
}

@Test(arguments: [0.02, 0.7, 2.9])
func wordsReadAfterAHideBeganStayHidden(clickedAfter seconds: Double) throws {
    let room = try Room()
    defer { room.remove() }
    var failure: (any Error)?
    var hidden = false
    let words = ReadNode("AXStaticText") {
        if !hidden {
            hidden = true
            do { try room.hide(.fifteenMinutes, at: seconds) } catch { failure = error }
        }
        return "heron diary opened just now"
    }
    let page = AccessibilityReader().readContent(
        in: ReadNode("AXWindow", children: [words]),
        snapshot: ScreenSnapshot(
            appName: "Vault",
            bundleID: vault,
            windowTitle: "Diary",
            text: "",
            capturedAt: start
        )
    )
    #expect(failure == nil)
    #expect(hidden)
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider([page]),
        store: room.database.moments,
        exclusions: .defaults
    )
    try pipeline.captureOnce()

    #expect(try room.database.moments.search("heron").count == 1)
    #expect(try room.database.hiding(room.filter).moments.search("heron").isEmpty)
}

@Test func aPictureAskedForJustBeforeAHideStaysHidden() throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("open for a while", at: -5)
    try room.film(at: -4)
    try room.film(at: -0.15)
    #expect(try room.pictures(shared: true) == [-4, -0.15])

    try room.hide(.fifteenMinutes, at: 0)

    #expect(try room.pictures(shared: true) == [-4])
    #expect(try room.pictures(shared: false) == [-4, -0.15])
}

@Test func aTimedHideReachesBackThreeSecondsForThatAppOnly() throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("earlier", at: -3.5)
    try room.save("just before", at: -2.5)
    try room.save("beside", at: -1, app: notes)
    try room.save("during", at: 10)
    try room.save("after", at: 900)

    try room.hide(.fifteenMinutes, at: 0)

    #expect(try room.titles(shared: true) == ["earlier", "beside", "after"])
    #expect(
        try room.titles(shared: false)
            == ["earlier", "just before", "beside", "during", "after"]
    )
}

@Test func endingAHideEarlyDoesNotReachBack() throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("never hidden", at: -61)
    try room.hide(nil, at: -60)
    #expect(try room.filter.intervals.isEmpty)
    try room.hide(.oneHour, at: 0)
    try room.save("during", at: 99)
    try room.hide(nil, at: 100)
    try room.save("after", at: 100.5)
    #expect(try room.titles(shared: true) == ["never hidden", "after"])

    try room.hide(nil, at: 101)

    #expect(try room.titles(shared: true) == ["never hidden", "after"])
    #expect(try room.filter.activeAppHides(now: start + 101).isEmpty)
}

@Test(arguments: [0.5, 1.5, 10])
func twoHidesRightAfterEachOtherBothHold(gap: Double) throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("before", at: -10)
    try room.hide(.oneHour, at: 0)
    try room.save("first", at: 50)
    try room.hide(nil, at: 100)
    try room.save("between", at: 100 + gap / 2)
    try room.hide(.fifteenMinutes, at: 100 + gap)
    try room.save("second", at: 120)
    let shown = try room.filter.activeAppHides(now: start + 120)
    #expect(shown.map(\.until) == [start + 1_000 + gap])
    try room.save("after", at: 1_000 + gap)

    let shared: Set = gap > 4 ? ["before", "between", "after"] : ["before", "after"]
    #expect(try room.titles(shared: true) == shared)
    #expect(try room.titles(shared: false).count == 5)
}

@Test func alwaysHidesEverythingAndRemovingItLeavesNoStretch() throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("old", at: -5_000)
    try room.save("just before", at: -1)
    try room.hide(.always, at: 0)
    try room.save("new", at: 10)
    #expect(try room.titles(shared: true).isEmpty)
    #expect(try room.filter.intervals.isEmpty)
    #expect(try room.titles(shared: false).count == 3)

    try room.hide(nil, at: 20)

    #expect(try room.filter.isEmpty)
    #expect(try room.titles(shared: true) == ["old", "just before", "new"])
}

@Test func aHideEndedWithinItsFirstSecondsKeepsWhatItCovered() throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("just before", at: -1)
    try room.hide(.oneHour, at: 0)
    try room.save("during", at: 0.5)
    try room.hide(nil, at: 1)
    try room.save("after", at: 1.2)

    #expect(try room.titles(shared: true) == ["after"])
    #expect(try room.filter.activeAppHides(now: start + 1).isEmpty)
}

@Test func aPageThatChangedJustBeforeAHideIsHiddenWhole() throws {
    let room = try Room()
    defer { room.remove() }
    try room.save("still changing", at: -600, to: -1.5)
    try room.save("settled", at: -600, to: -30)

    try room.hide(.fifteenMinutes, at: 0)

    #expect(try room.titles(shared: true) == ["settled"])
    #expect(try room.titles(shared: false) == ["still changing", "settled"])
}

@Test func aMarkMadeJustBeforeAHideStaysHidden() throws {
    let room = try Room()
    defer { room.remove() }
    for (title, seconds) in [("earlier", -10.0), ("just before", -1)] {
        try room.database.pins.insert(
            Pin(time: start + seconds, app: "Vault", bundleID: vault, title: title)
        )
    }

    try room.hide(.fifteenMinutes, at: 0)

    #expect(try room.database.hiding(room.filter).pins.newest().map(\.title) == ["earlier"])
    #expect(try room.database.pins.newest().count == 2)
}
