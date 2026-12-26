import Foundation
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit

private let vault = "com.example.Vault"
private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
}()

private struct ClockScenario {
    let folder = temporaryFolder()
    let steady = ContinuousClock.now
    var clock: AppHideClock

    init(config: String = "{}") throws {
        clock = AppHideClock(now: start, steady: steady)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: ConfigFile.url(in: folder))
    }

    var filter: ShareFilter {
        get throws { try ConfigFile.load(dataDirectory: folder).claudeHidden }
    }

    func hide(_ duration: AppHideDuration?, at time: Date) throws {
        let rule = try filter.activeAppHides(now: time).first
        try ConfigFile.setAppHide(
            vault,
            duration: duration,
            dataDirectory: folder,
            latest: LatestRecord(before: .distantFuture, time: nil),
            now: time,
            calendar: calendar,
            replacing: rule
        )
    }

    mutating func check(at time: Date, after seconds: Double) throws {
        try clock.check(dataDirectory: folder, now: time, steady: steady + .seconds(seconds))
    }

    func hides(_ time: Date) throws -> Bool {
        try filter.hides(bundleID: vault, url: nil, at: time)
    }
}

@Test func aTimedRuleCoversTheNewTimeForTheTimeLeft() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.oneHour, at: start)
    try scenario.check(at: start + 600, after: 600)

    try scenario.check(at: start - 295, after: 605)

    let shown = try scenario.filter.activeAppHides(now: start - 295)
    #expect(shown.map(\.until) == [start + 2_700])
    for time in [start - 300, start - 295, start - 1, start, start + 600, start + 3_599] {
        #expect(try scenario.hides(time))
    }
    #expect(try !scenario.hides(start - 302))
    #expect(try !scenario.hides(start + 3_600))
}

@Test func aShortVisitToAnotherDateLeavesOlderHistoryAlone() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.fifteenMinutes, at: start)
    let away = start - 2_592_000

    try scenario.check(at: away, after: 5)
    try scenario.check(at: start + 15, after: 15)

    #expect(try scenario.hides(away))
    #expect(try scenario.hides(start + 15))
    #expect(try !scenario.hides(away + 900))
    #expect(try !scenario.hides(start - 3_600))
}

@Test func choosingATimeAgainKeepsEveryStretch() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.oneHour, at: start)
    try scenario.check(at: start - 115, after: 5)
    try scenario.check(at: start + 545, after: 665)
    try scenario.hide(.oneHour, at: start + 545)
    try scenario.check(at: start - 100, after: 670)

    try scenario.hide(nil, at: start - 60)

    #expect(try scenario.filter.activeAppHides(now: start - 60).isEmpty)
    for time in [start - 100, start, start + 300, start + 540] {
        #expect(try scenario.hides(time))
    }
}

@Test func aRemovedRuleKeepsItsEarlierStretch() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.oneHour, at: start)
    try scenario.check(at: start - 900, after: 100)

    try scenario.hide(nil, at: start - 800)

    #expect(try scenario.filter.activeAppHides(now: start - 799).isEmpty)
    #expect(try scenario.hides(start - 850))
    #expect(try !scenario.hides(start - 700))
    #expect(try scenario.hides(start + 50))
}

@Test func aTimeChosenDuringAnEarlierStretchKeepsItsOwnStart() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.oneHour, at: start)
    try scenario.check(at: start - 53, after: 4)
    try scenario.hide(.untilTomorrow, at: start + 2_981)
    try scenario.check(at: start + 2_981, after: 3_038)
    try scenario.check(at: start + 2_916, after: 3_044)
    try scenario.hide(nil, at: start + 2_916)
    try scenario.check(at: start + 8_292, after: 8_420)
    #expect(try scenario.hides(start + 8_292))
    try scenario.hide(.untilTomorrow, at: start + 8_292)
    #expect(try scenario.hides(start + 8_294))
    try scenario.check(at: start + 8_230, after: 8_423)

    try scenario.hide(nil, at: start + 8_230)

    #expect(try scenario.hides(start + 8_294))
    #expect(try scenario.filter.activeAppHides(now: start + 8_230).isEmpty)
}

@Test func aChangedRuleShowsOnceAndRemovingItEndsAllOfIt() throws {
    let scenario = try ClockScenario()
    let midnight = start + 57_600
    let changes: [(AppHideDuration, Double, Date)] = [
        (.oneHour, 0, start + 3_600), (.fifteenMinutes, 60, start + 960),
        (.untilTomorrow, 120, midnight), (.untilTomorrow, 180, midnight),
        (.oneHour, 240, start + 3_840),
    ]
    for (duration, seconds, end) in changes {
        try scenario.hide(duration, at: start + seconds)
        let shown = try scenario.filter.activeAppHides(now: start + seconds)
        #expect(shown.map(\.until) == [end])
    }

    try scenario.hide(nil, at: start + 300)

    let filter = try scenario.filter
    #expect(filter.activeAppHides(now: start + 300).isEmpty)
    #expect(filter.intervals.allSatisfy { $0.end == start + 300 })
    #expect(try scenario.hides(start) && scenario.hides(start + 299))
    for time in [start - 4, start + 300, start + 3_700, midnight - 1] {
        #expect(try !scenario.hides(time))
    }
}

@Test func aRuleSavedInOtherLetterCaseIsChangedAndRemoved() throws {
    let interval = AppHideInterval(
        bundleID: vault.uppercased(),
        start: start,
        end: start + 3_600
    )
    var filter = ShareFilter(intervals: [interval])

    filter.setAppHide(vault, duration: .fifteenMinutes, now: start + 60, calendar: calendar)

    #expect(filter.activeAppHides(now: start + 60).map(\.until) == [start + 960])
    filter.setAppHide(vault.lowercased(), duration: nil, now: start + 90, calendar: calendar)
    #expect(filter.activeAppHides(now: start + 90).isEmpty)
    #expect(filter.hides(bundleID: vault, url: nil, at: start + 89))
}

private let moves: [Double] = [-900, 400, -300, 600, -700, -50, 1_200, -20, -1_500, 30, -10, -10]

@Test(arguments: [AppHideDuration.fifteenMinutes, .oneHour, .untilTomorrow], moves.indices)
func timedRulesOnlyEverCoverMore(duration: AppHideDuration, first: Int) throws {
    var scenario = try ClockScenario()
    try scenario.hide(duration, at: start)
    var wall = start
    var elapsed = 0.0
    for move in moves[first...] + moves[..<first] {
        let before = try scenario.filter.intervals
        elapsed += 5
        wall += 5 + move
        try scenario.check(at: wall, after: elapsed)
        let after = try scenario.filter.intervals
        #expect(Array(after.prefix(before.count)) == before)
        #expect(after.count <= before.count + 1)
    }
}

@Test(arguments: [2.0, 1_400])
func movesInsideATimedRuleLeaveTheSettingsFileAlone(back seconds: Double) throws {
    var scenario = try ClockScenario()
    try scenario.hide(.oneHour, at: start)
    try scenario.check(at: start + 3_000, after: 3_000)
    let file = ConfigFile.url(in: scenario.folder)
    let before = try Data(contentsOf: file)

    for round in 1...10 {
        try scenario.check(at: start + 3_000 - seconds, after: 3_000 + Double(round) * 5)
    }

    #expect(try Data(contentsOf: file) == before)
}

@Test func anEndedRuleStaysEnded() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.fifteenMinutes, at: start)
    try scenario.check(at: start + 1_000, after: 1_000)
    let before = try scenario.filter

    try scenario.check(at: start - 300, after: 1_005)

    #expect(try scenario.filter == before)
}

@Test func aSteadyClockLeavesTheSettingsFileAlone() throws {
    var scenario = try ClockScenario(config: #"{ "excludedHosts":["bank.example"] }"#)
    try scenario.hide(.oneHour, at: start)
    let file = ConfigFile.url(in: scenario.folder)
    let before = try Data(contentsOf: file)

    try scenario.check(at: start + 4.8, after: 5)
    try scenario.check(at: start + 600, after: 10)

    #expect(try Data(contentsOf: file) == before)
}

@Test func aTimedRuleIsUpdatedOnceTheSettingsFileCanBeRead() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.oneHour, at: start)
    let file = ConfigFile.url(in: scenario.folder)
    let good = try Data(contentsOf: file)
    try Data("{".utf8).write(to: file)
    #expect(throws: (any Error).self) { try scenario.check(at: start - 295, after: 5) }
    try good.write(to: file)

    try scenario.check(at: start - 290, after: 10)

    #expect(try scenario.hides(start - 299))
    #expect(try scenario.hides(start - 290))
    #expect(try scenario.filter.activeAppHides(now: start - 290).count == 1)
}

@Test func aRuleThatRanOutBeforeTheSettingsFileCouldBeReadIsStillUpdated() throws {
    var scenario = try ClockScenario()
    try scenario.hide(.fifteenMinutes, at: start)
    try scenario.check(at: start + 600, after: 600)
    let file = ConfigFile.url(in: scenario.folder)
    let good = try Data(contentsOf: file)
    try Data("{".utf8).write(to: file)
    #expect(throws: (any Error).self) { try scenario.check(at: start - 295, after: 605) }
    try good.write(to: file)

    try scenario.check(at: start + 100, after: 1_000)

    #expect(try scenario.hides(start - 295))
    #expect(try scenario.hides(start + 899))
}

@Test func textUnderAnUpdatedRuleIsNotShared() throws {
    var scenario = try ClockScenario()
    let database = try RecallDatabase.open(in: scenario.folder, keyStore: InMemoryKeyStore())
    try scenario.hide(.oneHour, at: start)
    try scenario.check(at: start - 240, after: 60)
    for (app, time) in [(vault, start - 200), ("com.apple.Notes", start - 190)] {
        try database.moments.insert(
            Moment(
                timestamp: time,
                appName: app,
                bundleID: app,
                windowTitle: "Window",
                text: "walrus ledger",
                source: .accessibility
            )
        )
    }

    let shared = try database.hiding(scenario.filter).moments.search("walrus")

    #expect(shared.map(\.moment.bundleID) == ["com.apple.Notes"])
    #expect(try database.moments.search("walrus").count == 2)
}
