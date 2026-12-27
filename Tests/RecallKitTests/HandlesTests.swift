import Foundation
import RecallCore
import Testing

@testable import RecallKit

private func visit(_ url: String?, at seconds: Double) -> Moment {
    Moment(
        timestamp: Date(timeIntervalSince1970: seconds),
        appName: "Safari",
        bundleID: "com.apple.Safari",
        windowTitle: "page",
        url: url,
        text: "",
        source: .accessibility
    )
}

@Test func handlesNamePullRequestsIssuesAndTicketsFromWebAddresses() {
    #expect(Handles.name(of: "https://github.com/acme/app/pull/347/files") == "PR acme/app#347")
    #expect(Handles.name(of: "https://github.com/acme/app/issues/12") == "issue acme/app#12")
    #expect(Handles.name(of: "https://acme.atlassian.net/browse/ENG-123") == "ENG-123")
    #expect(Handles.name(of: "https://linear.app/acme/issue/OPS-7/fix-login") == "OPS-7")
    #expect(Handles.name(of: "https://github.com/acme/app/pulls") == nil)
    #expect(Handles.name(of: "https://GitHub.com/Acme/App/pull/9") == "PR acme/app#9")
    #expect(Handles.name(of: "https://example.com/browse/UTF-8") == nil)
    #expect(Handles.name(of: "https://example.com/posts/hello-world") == nil)
}

@Test func handlesShowWhenAPageWasLastSeen() {
    var open = visit("https://github.com/acme/app/pull/1", at: 100)
    open.updatedAt = Date(timeIntervalSince1970: 2_500)
    let handles = Handles.find(in: [open, visit("https://github.com/acme/app/pull/2", at: 50)])
    #expect(handles.map(\.lastSeen.timeIntervalSince1970) == [2_500, 50])
}

@Test func handlesListEachOnceNewestFirstUpToTheLimit() {
    let moments = [
        visit("https://github.com/acme/app/pull/1", at: 100),
        visit("https://acme.atlassian.net/browse/ENG-9", at: 200),
        visit("https://github.com/acme/app/pull/1/files", at: 300),
        visit(nil, at: 400),
        visit("https://github.com/acme/app/issues/5", at: 50),
    ]

    let handles = Handles.find(in: moments, limit: 2)

    #expect(handles.map(\.name) == ["PR acme/app#1", "ENG-9"])
    #expect(handles.first?.lastSeen == Date(timeIntervalSince1970: 300))
}
