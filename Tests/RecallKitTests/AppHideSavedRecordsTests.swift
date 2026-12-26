import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit

private let vault = "com.example.Vault"
private let notes = "com.apple.Notes"
private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
}()

private struct History {
    let folder = temporaryFolder()
    let database: RecallDatabase
    let steady = ContinuousClock.now
    var elapsed = 0.0
    var clock: AppHideClock

    init() throws {
        database = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore())
        clock = AppHideClock(now: start - 60, steady: steady)
        try moveClock(from: 0, to: 0)
    }

    var filter: ShareFilter {
        get throws { try ConfigFile.load(dataDirectory: folder).claudeHidden }
    }

    func latest(at seconds: Double) throws -> LatestRecord? {
        guard let end = try filter.timerEnd(of: vault, now: start + seconds) else { return nil }
        return clock.latestRecord(before: end, saved: try database.latestScreenTime(before: end))
    }

    @discardableResult
    func hide(_ duration: AppHideDuration?, at seconds: Double) throws -> Double? {
        let now = start + seconds
        return try ConfigFile.setAppHide(
            vault,
            duration: duration,
            dataDirectory: folder,
            latest: latest(at: seconds),
            now: now,
            calendar: calendar,
            replacing: filter.activeAppHides(now: now).first
        )?.timeIntervalSince(start)
    }

    mutating func moveClock(from old: Double, to new: Double) throws {
        let wall = elapsed == 0 ? -60 : last
        elapsed += old - wall
        for time in [old, new] {
            try clock.check(
                dataDirectory: folder,
                now: start + time,
                steady: steady + .seconds(elapsed)
            )
        }
        last = new
    }

    mutating func restart(at seconds: Double) {
        clock = AppHideClock(now: start + seconds, steady: steady + .seconds(elapsed))
        last = seconds
    }

    private var last = 0.0

    func save(_ title: String, at seconds: Double, to end: Double? = nil, app: String = vault)
        throws
    {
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

    func shared() throws -> Set<String> {
        let hits = try database.hiding(filter).moments.search("walrus", limit: 100)
        return Set(hits.map(\.moment.windowTitle))
    }

    func sharedPictures() throws -> [Double] {
        try database.hiding(filter).video.frames(from: .distantPast, to: .distantFuture)
            .map { $0.capturedAt.timeIntervalSince(start) }
    }
}

private func isNear(_ value: Double?, _ expected: Double) -> Bool {
    value.map { abs($0 - expected) < 0.01 } ?? false
}

@Test(arguments: [false, true])
func endingATimerKeepsWhatItAlreadyCovered(restarted: Bool) throws {
    var history = try History()
    try history.hide(.oneHour, at: 0)
    try history.save("late", at: 500, to: 510)
    try history.moveClock(from: 605, to: 305)
    if restarted { history.restart(at: 306) }

    let kept = try history.hide(nil, at: 310)

    #expect(isNear(kept, restarted ? 500 : 605))
    let shown = try history.filter.activeAppHides(now: start + 310)
    #expect(shown.map { isNear($0.until?.timeIntervalSince(start), kept ?? 0) } == [true])
    try history.save("much later", at: 700)
    #expect(try history.shared() == ["much later"])
    let before = try history.filter.hides(bundleID: vault, url: nil, at: start + 604)
    #expect(before == !restarted)
}

@Test(arguments: [false, true])
func endingATimerAfterALongerMoveKeepsWhatItAlreadyCovered(restarted: Bool) throws {
    var history = try History()
    try history.hide(.oneHour, at: 0)
    try history.save("late", at: 500)
    try history.moveClock(from: 605, to: -295)
    if restarted { history.restart(at: -290) }

    try history.hide(nil, at: 60)

    #expect(try history.shared().isEmpty)
}

@Test(arguments: [false, true])
func aShorterTimerKeepsWhatTheLongerOneCovered(restarted: Bool) throws {
    var history = try History()
    try history.hide(.oneHour, at: 0)
    try history.save("late", at: 2_900)
    try history.moveClock(from: 3_000, to: 1_000)
    if restarted { history.restart(at: 1_005) }

    let kept = try history.hide(.fifteenMinutes, at: 1_010)

    #expect(isNear(kept, restarted ? 2_900 : 3_000))
    #expect(try history.shared().isEmpty)
    #expect(isNear(try history.hide(nil, at: 1_020), kept ?? 0))
    #expect(try history.shared().isEmpty)
}

@Test func alwaysThenRemoveKeepsWhatTheTimerCovered() throws {
    var history = try History()
    try history.save("before", at: -10)
    try history.hide(.oneHour, at: 0)
    try history.save("late", at: 900)
    try history.moveClock(from: 1_000, to: 300)

    #expect(try history.hide(.always, at: 310) == nil)
    #expect(try history.shared().isEmpty)
    #expect(isNear(try history.hide(nil, at: 320), 1_000))
    #expect(try history.shared() == ["before"])
    #expect(try history.hide(nil, at: 1_010) == nil)
    #expect(try history.shared() == ["before"])
}

@Test(arguments: [false, true])
func picturesStayWithTheTimerTheyWereTakenUnder(savedLater: Bool) throws {
    var history = try History()
    try history.save("same text", at: -5)
    try history.hide(.oneHour, at: 0)
    if !savedLater { try history.film(at: 500) }
    try history.moveClock(from: 605, to: 305)
    if !savedLater { history.restart(at: 306) }

    try history.hide(nil, at: 310)

    if savedLater { try history.film(at: 500) }
    #expect(try history.database.video.frames(from: start, to: start + 600).count == 1)
    #expect(try history.sharedPictures().isEmpty)
}

@Test func aMoveOfLessThanASecondCountsToo() throws {
    var history = try History()
    try history.save("same text", at: -5)
    try history.hide(.oneHour, at: 0)
    try history.moveClock(from: 100, to: 99.1)

    #expect(isNear(try history.hide(nil, at: 99.2), 100))

    try history.film(at: 99.9)
    #expect(try history.sharedPictures().isEmpty)
}

@Test func aClockChangeAfterTheHistoryWasCheckedNeedsAnotherCheck() throws {
    var history = try History()
    try history.hide(.oneHour, at: 0)
    try history.moveClock(from: 604, to: 604)
    let checked = try history.latest(at: 604)
    try history.moveClock(from: 604, to: 304)
    let before = try history.filter

    #expect(throws: ConfigFile.HistoryNotChecked.self) {
        try ConfigFile.setAppHide(
            vault,
            duration: nil,
            dataDirectory: history.folder,
            latest: checked,
            now: start + 304,
            replacing: history.filter.activeAppHides(now: start + 304).first
        )
    }

    #expect(try history.filter == before)
    #expect(isNear(try history.hide(nil, at: 305), 604))
}

@Test func aClockChangeWhileTheHistoryIsReadCounts() throws {
    var history = try History()
    try history.save("same text", at: -5)
    try history.hide(.oneHour, at: 0)
    let end = start + 3_600
    let saved = try history.database.latestScreenTime(before: end)
    try history.moveClock(from: 540, to: 510)

    let kept = try ConfigFile.setAppHide(
        vault,
        duration: nil,
        dataDirectory: history.folder,
        latest: history.clock.latestRecord(before: end, saved: saved),
        now: start + 510,
        replacing: history.filter.activeAppHides(now: start + 510).first
    )

    #expect(isNear(kept?.timeIntervalSince(start), 540))
    try history.film(at: 535)
    #expect(try history.sharedPictures().isEmpty)
}

@Test func choosingMoreTimeOrAlwaysNeedsNoCheck() throws {
    let history = try History()
    func choose(_ duration: AppHideDuration, at seconds: Double) throws {
        let kept = try ConfigFile.setAppHide(
            vault,
            duration: duration,
            dataDirectory: history.folder,
            now: start + seconds,
            calendar: calendar
        )
        #expect(kept == nil)
    }
    try choose(.fifteenMinutes, at: 0)
    try choose(.oneHour, at: 10)
    let timers = try history.filter.intervals
    try choose(.always, at: 20)

    #expect(try history.filter.bundleIDs == [vault])
    #expect(try history.filter.intervals == timers)
}

@Test func anEndedTimerStillHidesItsTimeAfterASecondOne() throws {
    let history = try History()
    try history.save("before", at: -500, to: -400)
    try history.save("around the first", at: -300, to: 1_200)
    try history.save("in the first", at: 100, to: 200)
    try history.save("between", at: 2_000, to: 2_100)
    try history.save("around the second", at: 4_900, to: 5_950)
    try history.save("in the second", at: 5_100, to: 5_200)
    try history.save("after", at: 6_000, to: 6_100)

    try history.hide(.fifteenMinutes, at: 0)
    #expect(
        try history.shared() == [
            "before", "between", "around the second", "in the second", "after",
        ]
    )

    try history.hide(.fifteenMinutes, at: 5_000)
    #expect(try history.shared() == ["before", "between", "after"])
}

@Test func pinsAndOtherWindowsKeepTheTimerToo() throws {
    var pins = try History()
    try pins.hide(.oneHour, at: 0)
    try pins.database.pins.insert(
        Pin(time: start + 500, app: "Vault", bundleID: vault, title: "Diary")
    )
    pins.restart(at: 306)
    #expect(isNear(try pins.hide(nil, at: 310), 500))
    #expect(try pins.database.hiding(pins.filter).pins.newest().isEmpty)

    var beside = try History()
    try beside.hide(.oneHour, at: 0)
    try beside.save("in front", at: 500, app: notes)
    beside.restart(at: 306)
    #expect(isNear(try beside.hide(nil, at: 310), 500))
}

@Test func aSteadyClockEndsTheTimerAtOnce() throws {
    let history = try History()
    try history.hide(.oneHour, at: 0)
    try history.save("during", at: 100)
    try history.save("in front", at: 309.9, app: notes)
    try history.film(at: 305)

    #expect(try history.hide(nil, at: 310) == nil)

    #expect(
        try history.filter.intervals
            == [AppHideInterval(bundleID: vault, start: start - 3, end: start + 310)]
    )
    #expect(try history.filter.activeAppHides(now: start + 310).isEmpty)
}

@Test func timesOutsideTheTimerDoNotKeepIt() throws {
    var history = try History()
    try history.save("another year", at: 9_000_000)
    try history.moveClock(from: 10, to: 9_000_000)
    try history.moveClock(from: 9_000_010, to: 20)
    try history.hide(.oneHour, at: 30)

    #expect(try history.hide(nil, at: 40) == nil)
    #expect(try history.filter.activeAppHides(now: start + 40).isEmpty)
}

@Test func theTimeShownAfterAChangeCoversLaterStretchesToo() throws {
    var history = try History()
    try history.hide(.oneHour, at: 0)
    try history.moveClock(from: 605, to: -295)

    #expect(isNear(try history.hide(nil, at: -200), 3_600))
}

@Test func endingATimerEarlyNeedsTheHistory() throws {
    let history = try History()
    func change(_ duration: AppHideDuration?, latest: LatestRecord?, at seconds: Double) throws {
        try ConfigFile.setAppHide(
            vault,
            duration: duration,
            dataDirectory: history.folder,
            latest: latest,
            now: start + seconds,
            calendar: calendar,
            replacing: history.filter.activeAppHides(now: start + seconds).first
        )
    }
    try change(.fifteenMinutes, latest: nil, at: 0)
    try change(.oneHour, latest: nil, at: 10)
    let before = try history.filter
    for duration: AppHideDuration? in [nil, .fifteenMinutes] {
        for latest in [nil, LatestRecord(before: start + 900, time: nil)] {
            #expect(throws: ConfigFile.HistoryNotChecked.self) {
                try change(duration, latest: latest, at: 20)
            }
        }
    }
    #expect(try history.filter == before)
    try history.save("late", at: 500)

    try change(.always, latest: nil, at: 20)
    #expect(try history.filter.bundleIDs == [vault])
    try history.hide(nil, at: 30)
    #expect(try history.shared().isEmpty)
}
