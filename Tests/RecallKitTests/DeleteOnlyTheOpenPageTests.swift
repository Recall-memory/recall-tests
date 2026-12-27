import Foundation
import RecallCore
import RecallScreen
import RecallTestSupport
import Testing
import os

@testable import RecallKit
@testable import RecallStorage

private let now = DeleteRig.now

private func rigWithTwoPages() throws -> DeleteRig {
    let rig = try DeleteRig()
    try rig.show("walnut recipe", title: "Recipe", at: -3_000)
    try rig.show("walrus diary entry", at: -2_000)
    return rig
}

@Test(arguments: [-1_990.0, -1_000, -940])
func aPageLastSeenBeforeAPauseStays(pausedAt: TimeInterval) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.pause(at: pausedAt)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(!report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func aPageStillInFrontWhenThePeriodBeganGoesEvenIfRecallPausedLater() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.pause(at: -600)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test func aNewPageAfterAPauseDoesNotTakeTheOneBeforeIt() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.pause(at: -1_200)
    try rig.show("violet garden", title: "Garden", at: -300)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test(arguments: [false, true])
func aPageSeenAgainAfterAPauseFollowsTheSwitch(deletes: Bool) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    #expect(rig.database.moments.frontPages.deletesPageSeenAgainAfterABreak)
    rig.database.moments.frontPages.deletesPageSeenAgainAfterABreak = deletes
    try rig.pause(at: -1_200)
    #expect(try rig.show("walrus diary entry", at: -600) == .unchanged)

    #expect(
        try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == (deletes ? 1 : 0)
    )
    #expect(try rig.texts() == ["walnut recipe"] + (deletes ? [] : ["walrus diary entry"]))
}

@Test func aSleepThatWasNoticedOnlyAfterWakingKeepsThePage() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_500)
    rig.isReading = false
    try rig.pause(at: -100)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)
    #expect(report.records.moments == 0)
    #expect(report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts().count == 2)
}

@Test(arguments: [false, true])
func aPageStaysAndTheResultSaysSoWhenReadingGotStuck(answersLater: Bool) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_500)
    rig.isReading = false
    if answersLater { try rig.show("violet garden", title: "Garden", at: -300) }

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == (answersLater ? 1 : 0))
    #expect(report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func aPageSeenAgainAfterReadingGotStuckGoes() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_500)
    rig.isReading = false
    #expect(try rig.show("walrus diary entry", at: -300) == .unchanged)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func theScreenReaderSaysWhenItStopsLooking(paused: Bool) async throws {
    let database = try RecallDatabase.open(in: temporaryFolder(), keyStore: InMemoryKeyStore())
    let opened = now - 1_200
    let provider = FakeSnapshotProvider(
        stride(from: 0.0, through: 600, by: 10).map {
            makeSnapshot("walrus diary entry", at: opened.timeIntervalSince1970 + $0)
        }
    )
    let away = AwayGate()
    let source = ScreenTextSource(
        pipeline: CapturePipeline(
            provider: provider,
            store: database.moments,
            exclusions: .defaults,
            clock: { now - 1_100 }
        ),
        interval: 2,
        isTrusted: { true },
        isAway: { away.isAway }
    )
    for _ in 0...10 { await source.tick() }
    if paused {
        await source.apply(RecordingState(paused: true))
    } else {
        away.set(.screenLocked, active: true)
        await source.tick()
    }

    #expect(database.moments.frontPages.page(at: now - 1_150) != .notLooking)
    #expect(database.moments.frontPages.page(at: now - 1_090) == .notLooking)
    #expect(try database.deleteRecords(from: now - 900, to: .distantFuture).moments == 0)
}

@Test func aPageHiddenBehindAnExcludedAppStays() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.show("secret", title: "Vault", app: "Vault", at: -1_200)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 0)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func aPageBackInFrontDuringThePeriodGoes() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.show("secret", title: "Vault", app: "Vault", at: -920)
    #expect(try rig.show("walrus diary entry", at: -880) == .unchanged)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test func afterARestartTheLastPageStaysAndTheResultSaysSo() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.restart(at: -600)
    try rig.show("walrus diary entry", at: -590)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 1)
    #expect(report.records.mayHaveKeptOpenPage)
    #expect(report.summary.contains("could not tell whether the last page"))
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func aPeriodThatBeganAfterTheRestartStillTakesTheOpenPage() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.restart(at: -1_500)
    try rig.show("walrus diary entry", at: -1_490)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(!report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test func theCommandKeepsTheLastPageHoweverOftenItRuns() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.show("violet garden", title: "Garden", at: -300)
    try rig.keepReading(until: now)

    #expect(try rig.deleteFromTheCommand().records.moments == 1)
    for _ in 0..<3 {
        let again = try rig.deleteFromTheCommand()
        #expect(again.records.moments == 0)
        #expect(again.records.mayHaveKeptOpenPage)
    }
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test(arguments: ["command first", "menu first"])
func theMenuAndTheCommandTogetherTakeOnlyTheOpenPage(order: String) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now)
    rig.isReading = false
    if order == "command first" {
        #expect(try rig.deleteFromTheCommand().records.moments == 0)
        #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    } else {
        #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
        #expect(try rig.deleteFromTheCommand().records.moments == 0)
    }
    for minute in 0..<5 {
        let later = now + Double(minute) * 60
        #expect(try rig.deleteFromTheCommand(now: later).records.moments == 0)
        #expect(try rig.deleter.deleteLast(minutes: 15, now: later).records.moments == 0)
    }
    try rig.restart(at: 400)
    #expect(try rig.deleter.deleteLast(minutes: 15, now: now + 410).records.moments == 0)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test func thePageTheCommandDeletedUnderneathIsSavedAgain() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.show("violet garden", title: "Garden", at: -300)
    try rig.keepReading(until: now)
    try rig.deleteFromTheCommand()

    try rig.show("violet garden", title: "Garden", at: 10)

    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry", "violet garden"])
}

private let commonPages = [
    "Fit to page", "Page 1 of 1\nThumbnails\nSearch", "Sign in to continue",
    "Name\nDate Modified\nSize\nKind", "", "Untitled\nSave\nCancel",
]

@Test(arguments: commonPages, [false, true])
func filesAndSitesThatShowTheSameWordsStay(words: String, inBrowser: Bool) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    for page in 0..<40 {
        try rig.show(
            words,
            title: inBrowser ? "Sign in" : "File \(page).pdf",
            app: inBrowser ? "Browser" : "Viewer",
            url: inBrowser ? "https://site\(page).example/login" : nil,
            at: -5_000 + Double(page) * 100
        )
    }
    try #require(try rig.texts().count == 40)

    try rig.expectOnlyTheOpenPageGoes()
}

@Test(arguments: ["Fit to page", "Page 1 of 1\nThumbnails\nSearch", "Sign in to continue"])
func aDayOfPagesWithTheSameFewWordsLosesOnlyTheNewest(words: String) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    let isSite = words.hasPrefix("Sign in")
    for page in 0..<40 {
        try rig.show(
            words,
            title: isSite ? "Site \(page)" : "File \(page).pdf",
            app: "Viewer",
            url: isSite ? "https://site\(page).example/" : nil,
            at: -29_000 + Double(page) * 700
        )
    }

    try rig.expectOnlyTheOpenPageGoes()
}

@Test(arguments: [
    ("https://example.com/#/inbox/1", "https://example.com/#/inbox/2"),
    ("https://example.com/a?id=1", "https://example.com/a?id=2"),
    ("https://example.com/#!one", "https://example.com/#!two"),
])
func addressesThatNameDifferentPagesStay(first: String, second: String) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("walrus guide for the sea", title: "Guide", url: first, at: -1_200)
    try rig.show("walrus guide for the sea", title: "Guide", url: second, at: -1_100)

    try rig.expectOnlyTheOpenPageGoes()
}

@Test func aSingleCommonWordInTheSameWindowStays() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("Yes", title: "Chat", at: -1_300)
    try rig.show("Yes\nsee you at the harbour tomorrow", title: "Chat", at: -1_200)

    try rig.expectOnlyTheOpenPageGoes()
}

@Test func copiesGoBackAtMostAnHourBeforeTheOpenPage() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    var page = "walrus diary"
    for edit in 0..<30 {
        page += "\nline number \(edit) of the day"
        try rig.show(page, at: -10_000 + Double(edit) * 300)
    }
    let before = try rig.texts()
    try #require(before.count == 30)

    try rig.deleter.deleteLast(minutes: 15, now: now)

    let left = try rig.database.moments.moments(from: .distantPast, to: .distantFuture)
    #expect(left.map(\.text) == Array(before.prefix(left.count)))
    #expect(left.map(\.timestamp).max() == now - 5_200)
}

@Test func aCopyThatStayedOpenForHoursBeforeAnEditGoes() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("walnut recipe", title: "Recipe", at: -20_000)
    try rig.show("walrus diary entry", at: -15_000)
    try rig.show("walrus diary entry\nand one more line", at: -1_200)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 2)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test(arguments: [
    ("Diary", "Diary (Edited)", true), ("Diary.txt — Edited", "Diary.txt", true),
    ("● main.swift", "main.swift", true), ("Diary", "Diary 2", false),
    ("Inbox (3)", "Inbox (4)", false), ("Diary", "", false),
])
func onlyAnEditedMarkLeavesATitleTheSame(first: String, second: String, same: Bool) {
    #expect((SavedPage.plain(first) == SavedPage.plain(second)) == same)
}

@Test func aLongPageOpenAcrossARestartTakesNoUnrelatedPart() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    func lines(_ word: String, _ range: Range<Int>) -> String {
        range.map { "\(word)\($0) " + String(repeating: "x", count: 60) }.joined(separator: "\n")
    }
    try rig.show(lines("contract", 0..<270), title: "book.pdf", at: -1_560)
    try rig.show(lines("letter", 0..<270), title: "book.pdf", at: -1_520)
    try rig.restart(at: -1_500)
    try rig.show(lines("letter", 0..<270), title: "book.pdf", at: -1_490)
    let contract = try #require(try rig.texts().first)

    try rig.deleter.deleteLast(minutes: 15, now: now)
    try rig.deleteFromTheCommand()

    #expect(try rig.texts() == [contract])
}

@Test func theFrontPageListForgetsOldPagesAndThenSaysItDoesNotKnow() {
    let pages = FrontPages()
    for minute in 0..<20_000 { pages.saw(UUID(), at: now + Double(minute) * 60) }

    #expect(pages.page(at: now + 60) == .unknown)
    #expect(pages.page(at: now + 19_999 * 60) != .unknown)
}

private func film(_ rig: DeleteRig, from first: Double, through last: Double, every gap: Double)
    throws
{
    let start = now + first
    try rig.database.insertVideo(
        VideoSegment(
            displayID: 1,
            file: "media/video/day/\(UUID().uuidString).mp4.enc",
            startedAt: start,
            endedAt: now + last,
            bytes: 10,
            width: 64,
            height: 36
        ),
        frames: stride(from: 0, through: last - first - 1, by: gap).map {
            PendingFrame(capturedAt: start + $0, offsetMilliseconds: Int($0 * 1_000))
        }
    )
}

private func linked(_ rig: DeleteRig) throws -> [Date] {
    try rig.database.video.frames(from: .distantPast, to: .distantFuture)
        .filter { $0.momentRowID != nil }.map(\.capturedAt)
}

@Test(arguments: [false, true])
func everyPictureFromBeforeThePeriodStaysInTimeline(growing: Bool) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    try rig.show("garden plan", title: "Other", at: -5_200)
    var text = "walrus diary"
    try rig.show(text, at: -4_500)
    for step in 1..<60 where growing {
        text += "\nline \(step)"
        try rig.show(text, at: -4_500 + Double(step) * 50)
    }
    try rig.keepReading(until: now)
    try film(rig, from: -4_505, through: -1_500, every: 10)
    let before = try linked(rig)
    try #require(before.count > 50)

    for _ in 0..<3 {
        try rig.deleter.deleteLast(minutes: 15, now: now)
        try rig.deleteFromTheCommand()
        #expect(try linked(rig) == before)
    }

    #expect(try rig.database.moments.search("walrus").isEmpty)
    #expect(try rig.database.moments.search("garden").count == 1)
}

@Test(arguments: [false, true])
func theSamePageSavedAsNewAfterSleepTakesTheOldCopy(edited: Bool) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.pause(at: -1_900)
    rig.pipeline.forgetLastSaved()
    try rig.show(
        edited ? "walrus diary entry\nand a new line" : "walrus diary entry",
        title: edited ? "Diary (Edited)" : "Diary",
        at: -300
    )

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 2)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test(arguments: ["pause", "excluded app"])
func aPageSeenAgainAfterAnotherOneGoesTheFirstTime(away: String) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    if away == "pause" {
        try rig.pause(at: -1_200)
    } else {
        try rig.show("secret", title: "Vault", app: "Vault", at: -1_200)
    }
    try rig.show("violet mail", title: "Mail", at: -600)
    try rig.show("walrus diary entry", at: -300)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 3)
    #expect(try rig.texts() == ["walnut recipe"])
    try rig.show("walrus diary entry", at: 10)
    #expect(try rig.deleter.deleteLast(minutes: 15, now: now + 60).records.moments == 1)
    #expect(try rig.texts() == ["walnut recipe"])
}

@Test func aRepeatThatBeginsInAPauseKeepsAnEarlierVisit() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.show("violet mail", title: "Mail", at: -1_000)
    try rig.pause(at: -890)
    try rig.show("walrus diary entry", at: -300)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 2)
    let left = ["walnut recipe", "walrus diary entry"]
    #expect(try rig.texts() == left)
    for minute in 1...4 {
        try rig.show("walrus diary entry", at: Double(minute) * 60 - 30)
        try rig.deleter.deleteLast(minutes: 15, now: now + Double(minute) * 60)
        #expect(try rig.texts() == left)
    }
}

@Test(arguments: [false, true])
func aPageThatChangedDuringThePeriodGoesFromTheCommandToo(withPictures: Bool) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.show("violet mail", title: "Mail", at: -930)
    try rig.database.pins.insert(Pin(time: now - 925, app: "Notes", title: "Mail"))
    try rig.show("violet mail\nand more", title: "Mail", at: -880)
    try rig.keepReading(until: now)
    if withPictures { try film(rig, from: -1_990, through: -910, every: 30) }

    let report = try rig.deleteFromTheCommand()

    #expect(report.records.moments == 1)
    #expect(report.records.pins == 1)
    #expect(!report.records.mayHaveKeptOpenPage)
    let left = ["walnut recipe", "walrus diary entry"] + (withPictures ? [""] : [])
    #expect(try rig.texts() == left)
}

@Test func aWindowThatCouldNotBeReadKeepsThePageAndTheResultSaysSo() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_000)
    rig.screen.current = nil
    #expect(try rig.pipeline.captureOnce() == .nothingOnScreen)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test(arguments: ["pause", "restart"])
func aWindowThatCannotBeReadAfterABreakKeepsThePageAndTheResultSaysSo(after: String) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    if after == "pause" {
        try rig.pause(at: -1_800)
    } else {
        try rig.restart(at: -1_800)
        try rig.show("secret", title: "Vault", app: "Vault", at: -1_700)
    }
    try rig.readNothing(from: -1_600, through: -10)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func recallsOwnWindowInFrontCountsAsAnotherWindow() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    rig.screen.isRecallInFront = true
    try rig.readNothing(from: -1_600, through: -10)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(!report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func timeWithoutAnAnswerIsNeverCalledAPause() {
    let pages = FrontPages()
    let page = UUID()
    pages.saw(page, at: now)
    pages.couldNotSee(at: now + 5)
    pages.stoppedLooking(at: now + 20)
    pages.stoppedLooking(at: now + 300)
    pages.couldNotSee(at: now + 600)
    pages.couldNotSee(at: now + 900)
    pages.saw(page, at: now + 1_000)

    #expect(pages.page(at: now + 4) == .page(page))
    #expect(pages.page(at: now + 10) == .noAnswer)
    #expect(pages.page(at: now + 400) == .notLooking)
    #expect(pages.page(at: now + 700) == .noAnswer)
    #expect(pages.page(at: now + 950) == .noAnswer)
    #expect(pages.page(at: now + 1_001) == .page(page))
}

@Test func readingThatStalledBeforeAPauseIsNotCalledAPause() {
    let pages = FrontPages()
    let page = UUID()
    pages.saw(page, at: now)
    pages.stoppedLooking(at: now + 600)
    pages.stoppedLooking(at: now + 602)

    #expect(pages.page(at: now + 20) == .page(page))
    #expect(pages.page(at: now + 300) == .noAnswer)
    #expect(pages.page(at: now + 700) == .notLooking)
    #expect(pages.lastPage(before: now + 700) == page)
    pages.saw(page, at: now + 800)
    #expect(pages.page(at: now + 805) == .page(page))
}

@Test func aPausedStartKeepsAnUnknownPageAndSaysSoOnlyIfItCameBack() throws {
    for cameBack in [false, true] {
        let rig = try rigWithTwoPages()
        defer { rig.cleanUp() }
        try rig.restart(at: -1_500)
        rig.pipeline.stopLooking()
        try rig.show(cameBack ? "walrus diary entry" : "violet mail", at: -300)

        let report = try rig.deleter.deleteLast(minutes: 15, now: now)

        #expect(report.records.moments == 1)
        #expect(report.records.mayHaveKeptOpenPage == cameBack)
        #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
    }
}

@Test(arguments: ["Other", "Diary 2"])
func anotherPageAfterSleepKeepsTheOldOneEvenWithTheSameWords(title: String) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.pause(at: -1_900)
    rig.pipeline.forgetLastSaved()
    try rig.show("walrus diary entry", title: title, at: -300)

    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func repeatedDeletesWithPicturesTakeNothingMoreAfterARestart() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now)
    try film(rig, from: -2_990, through: -1_500, every: 30)
    rig.isReading = false
    #expect(try rig.deleter.deleteLast(minutes: 15, now: now).records.moments == 1)
    try rig.restart(at: 5)

    for _ in 0..<3 {
        #expect(try rig.deleter.deleteLast(minutes: 15, now: now + 10).records.moments == 0)
        #expect(try rig.deleteFromTheCommand(now: now + 10).records.moments == 0)
    }

    #expect(try rig.texts() == ["walnut recipe", ""])
    #expect(try rig.database.pins.newest().isEmpty)
}

@Test func aPageEmptiedUnderneathIsSavedAgainWhileItStaysOpen() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now)
    try film(rig, from: -1_990, through: -1_500, every: 30)
    try rig.appDeleter.deleteLast(minutes: 15, now: now)

    try rig.show("walrus diary entry", at: 10)

    #expect(try rig.texts() == ["walnut recipe", "", "walrus diary entry"])
}

@Test(arguments: [false, true])
func aPageWhoseReadWasDroppedFollowsTheReason(paused: Bool) throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_200)
    rig.isReading = false
    let stamp = OSAllocatedUnfairLock<SwitchStamp?>(
        initialState: SwitchStamp(file: .missing, holdChanges: 0)
    )
    rig.pipeline.changes = SwitchChanges { stamp.withLock { $0 } }
    var isPaused = false
    rig.pipeline.maySave = { !isPaused }
    rig.screen.current?.capturedAt = now - 1_200
    rig.screen.current?.text = "words read while the switch changed"
    rig.screen.whileReading = {
        stamp.withLock { $0 = nil }
        isPaused = paused
    }
    #expect(try rig.pipeline.captureOnce() == .nothingOnScreen)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(report.records.mayHaveKeptOpenPage == !paused)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

@Test func aPauseFoundAtTheNextReadKeepsThePageBeforeIt() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_200)
    rig.isReading = false
    rig.pipeline.maySave = { false }
    rig.screen.current?.capturedAt = now - 1_190
    #expect(try rig.pipeline.captureOnce() == .nothingOnScreen)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(!report.records.mayHaveKeptOpenPage)
}

@Test func aPauseThatUndoesASaveKeepsThePageBeforeIt() throws {
    let rig = try rigWithTwoPages()
    defer { rig.cleanUp() }
    try rig.keepReading(until: now - 1_200)
    rig.isReading = false
    var isPaused = false
    rig.pipeline.maySave = {
        if (try? rig.database.moments.count()) == 3 { isPaused = true }
        return !isPaused
    }
    rig.screen.current?.capturedAt = now - 1_190
    rig.screen.current?.windowTitle = "Garden"
    rig.screen.current?.text = "violet garden"
    #expect(try rig.pipeline.captureOnce() == .nothingOnScreen)
    #expect(isPaused)

    let report = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(report.records.moments == 0)
    #expect(!report.records.mayHaveKeptOpenPage)
    #expect(try rig.texts() == ["walnut recipe", "walrus diary entry"])
}

private let value64 = String(repeating: "Zq8vN3pL", count: 8)

@Test(arguments: [
    ("password=[REDACTED:password]", "password=hunter2"),
    ("password: [REDACTED:password], port 22", "password: \(value64), port 22"),
    ("pwd=[REDACTED:password] region", "pwd=\"\(value64)\(value64)\(value64)\" region"),
    ("Password: [REDACTED:password]", "Password: at least 8 characters with a number"),
])
func anEarlierCopyWithThePasswordMaskFromBeforeStillGoes(saved: String, shown: String) throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    let rows = "\nregion: eu\nsize: 3\ncolor: blue"
    try rig.show("walnut recipe", title: "Recipe", at: -2_400)
    try rig.show(saved + rows, title: "Settings", at: -2_000)
    try rig.show(shown + rows + "\ntheme: dark", title: "Settings", at: -1_200)
    try rig.keepReading(until: now - 100)

    _ = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(try rig.texts() == ["walnut recipe"])
}

@Test func everythingSavedInTheChosenTimeGoesWhateverItsPasswordMask() throws {
    let rig = try DeleteRig()
    defer { rig.cleanUp() }
    let rows = "\nregion: eu\nsize: 3\ncolor: blue"
    try rig.show("walnut recipe", title: "Recipe", at: -2_000)
    try rig.show("password=[REDACTED:password]\(value64)" + rows, title: "Settings", at: -800)
    try rig.show("password=\(value64)\(value64)" + rows, title: "Settings", at: -400)
    #expect(try rig.texts().count == 3)
    try rig.show("violet garden", title: "Garden", at: -200)

    _ = try rig.deleter.deleteLast(minutes: 15, now: now)

    #expect(try rig.texts().allSatisfy { !$0.contains("region: eu") && $0 != "violet garden" })
}
