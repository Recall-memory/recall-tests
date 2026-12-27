import Foundation
import RecallCore
import RecallKit
import Testing

@testable import RecallApp

private func panelItem(_ name: String) -> SearchItem {
    let moment = Moment(
        timestamp: Date(),
        appName: name,
        bundleID: "test.panel",
        windowTitle: "Brief",
        text: "A new idea",
        source: .accessibility
    )
    return SearchItem(source: .screen(moment), snippet: name, score: 1, foundBy: [.keyword])
}

@MainActor @Test func panelNeverOpensAResultFromAnEarlierQuery() {
    let model = SearchPanelModel()
    let original = model.request
    let old = SearchResponse(items: [panelItem("First")], mode: .keyword)
    let new = SearchResponse(items: [panelItem("Next")], mode: .keyword)
    model.accept(old, for: original)
    model.request.query = "next"
    model.open()
    #expect(model.detail == nil)
    model.accept(new, for: model.request)
    model.accept(old, for: original)
    model.open()
    #expect(model.detail == new.items.first)
}

@MainActor @Test func panelKeepsSelectionAndFocusWhenReturningToResults() {
    let model = SearchPanelModel()
    model.move(1)
    model.open()
    #expect(model.detail == nil)
    let result = SearchResponse(items: [panelItem("One"), panelItem("Two")], mode: .keyword)
    model.accept(result, for: model.request)
    model.move(-1)
    #expect(model.selection == 0)
    model.move(1)
    model.move(1)
    model.open()
    #expect(model.detail == result.items.last)
    model.back()
    #expect(model.selection == 1)
    #expect(model.focus == 1)
    #expect(model.detail == nil)
}

@MainActor @Test func panelFiltersResetWithoutLosingTheSearchText() {
    let model = SearchPanelModel()
    model.request.query = "onboarding"
    model.request.app = "Notes"
    model.request.mode = .keyword
    model.period = .yesterday
    #expect(model.filtered)
    #expect(model.request.until != nil)
    model.resetFilters()
    #expect(!model.filtered)
    #expect(model.request == SearchRequest(query: "onboarding", limit: 40))
}

@Test func panelYesterdayUsesLocalMidnightsAcrossDaylightSaving() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
    let noon = try #require(
        calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12))
    )
    var request = SearchRequest(query: "schedule")
    SearchPeriod.yesterday.apply(to: &request, now: noon, calendar: calendar)
    let start = try #require(request.since)
    let end = try #require(request.until)
    #expect(end.timeIntervalSince(start) == 23 * 3600)
    #expect(calendar.component(.hour, from: start) == 0)
    #expect(calendar.component(.hour, from: end) == 0)
    SearchPeriod.today.apply(to: &request, now: noon, calendar: calendar)
    #expect(request.since == end)
    #expect(request.until == nil)
}

@MainActor @Test(arguments: [SearchPeriod.today, .yesterday])
func panelSearchAfterMidnightUsesTheNewDay(period: SearchPeriod) throws {
    let calendar = Calendar.current
    let evening = try #require(
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 23, minute: 50))
    )
    let night = evening.addingTimeInterval(20 * 60)
    let model = SearchPanelModel()
    model.now = { evening }
    model.period = period
    model.request.query = "invoice"
    var expected = SearchRequest(query: "invoice", limit: 40)
    period.apply(to: &expected, now: evening)
    #expect(model.request == expected)

    model.now = { night }
    model.request.query = "invoice march"
    expected.query = "invoice march"
    #expect(model.request != expected)
    period.apply(to: &expected, now: night)
    #expect(model.request == expected)
}

@MainActor @Test func panelReturnWithNothingShownOpensOnlyThePendingQuery() {
    let model = SearchPanelModel()
    model.request.query = "spr"
    let first = model.request
    let result = SearchResponse(items: [panelItem("Spring")], mode: .keyword)
    model.open()
    model.accept(result, for: first)
    #expect(model.detail == result.items.first)
    model.back()
    model.request.query = "winter"
    model.accept(SearchResponse(items: [], mode: .keyword), for: model.request)
    model.request.query = "spri"
    model.open()
    model.request.query = "spring"
    model.request.query = "spri"
    model.accept(result, for: model.request)
    #expect(model.detail == nil)
}

@MainActor @Test func panelReturnDoesNotAutoOpenRecentsOrRetryAnEmptyResult() {
    let model = SearchPanelModel()
    let result = SearchResponse(items: [panelItem("Spring")], mode: .keyword)
    model.open()
    model.accept(result, for: model.request)
    #expect(model.detail == nil)
    model.request.query = "spring"
    model.open()
    model.accept(SearchResponse(items: [], mode: .keyword), for: model.request)
    model.accept(result, for: model.request)
    #expect(model.detail == nil)
    model.request.query = "spring again"
    model.open()
    model.back()
    model.accept(result, for: model.request)
    #expect(model.detail == nil)
}

@MainActor @Test func panelTitleNamesTheTimeRangeItShows() {
    let model = SearchPanelModel()
    #expect(model.listTitle == "Latest moments · Type to search all of your history")
    model.request.query = "invoice"
    #expect(model.listTitle == "Top matches · Any time")
    model.period = .week
    #expect(model.listTitle == "Top matches · Past week")
    model.request.query = "  "
    #expect(model.listTitle == "Latest moments · Past week")
    model.searchBy = nil
    #expect(model.listTitle == "Phrase matches · Previews may omit words")
}

@MainActor @Test func noMatchAdviceNamesOnlyTheFiltersThatAreOn() {
    let model = SearchPanelModel()
    model.request.query = "budget"
    #expect(model.noMatchAdvice == "Try different or fewer words.")
    model.request.mode = .keyword
    #expect(model.noMatchAdvice == "Try different or fewer words.")
    model.request.app = "Mail"
    #expect(model.noMatchAdvice == "The Mail filter is on. Try without it.")
    model.request.speaker = "Sam"
    #expect(model.noMatchAdvice == "These filters are on: Mail and Sam. Try without them.")
    model.period = .week
    #expect(model.noMatchAdvice.contains("Past week"))
    #expect(model.noMatchAdvice.contains("Mail"))
    model.resetFilters()
    model.searchBy = nil
    #expect(model.noMatchAdvice.contains("Phrase"))
    model.resetFilters()
    #expect(model.noMatchAdvice == "Try different or fewer words.")
}

@MainActor @Test func noMatchAdviceKeepsTheSearchNoteBesideTheFilter() {
    let model = SearchPanelModel()
    let note = "Showing keyword matches. Meaning search is unavailable."
    model.request.query = "budget"
    model.accept(SearchResponse(items: [], mode: .keyword, note: note), for: model.request)
    #expect(model.noMatchAdvice == note)
    model.request.app = "Mail"
    model.accept(SearchResponse(items: [], mode: .keyword, note: note), for: model.request)
    #expect(model.noMatchAdvice.contains("Mail"))
    #expect(model.noMatchAdvice.hasSuffix(note))
}
