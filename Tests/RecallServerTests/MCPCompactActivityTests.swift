import Foundation
import Testing

@testable import RecallServer

@Test func compactActivityKeepsDatesOrderDuplicatesAndDurations() {
    let header =
        "Windows, most recent first, first and last seen, time on screen, times in UTC, no screen text:"
    let first = "Browser: Review #2=wait (example.test) (3 min on screen)"
    let second = "Browser: Review #2=wait (example.test) (<1 min on screen)"
    let original = [
        header,
        "01-02 00:03 to 00:04 \(first)",
        "01-02 00:03 to 00:04 \(first)",
        "01-02 00:01 to 00:02 \(second)",
        "01-01 23:59 to 01-02 00:01 \(first)",
    ]
    let compact = MCPCompactActivity.text(original.joined(separator: "\n"))
    let expected = [
        header,
        "MM-DD then HHMM-HHMM. #N repeats the label defined by #N=.",
        "01-02",
        "0003-0004 #1=\(first)",
        "0003-0004 #1",
        "0001-0002 #2=\(second)",
        "01-01",
        "2359 to 01-02 0001 #1",
    ]
    #expect(compact == expected.joined(separator: "\n"))
}

@Test func compactActivityKeepsDistinctUnicodeSpellings() {
    let labels = ["Café", "Cafe\u{301}", "Café", "Cafe\u{301}"]
    let rows = labels.map { "01-01 12:34 to 12:35 Browser: \($0) (example.test)" }
    let text = MCPCompactActivity.text((["Windows, UTC:"] + rows).joined(separator: "\n"))
    #expect(text.contains("#2=Browser:"))
    #expect(text.hasSuffix("1234-1235 #1\n1234-1235 #2"))
}

@Test func compactActivityLeavesShortOrUnrecognizedRepliesIntact() {
    let single = "Windows, UTC:\n01-01 00:00 to 00:01 Browser: One"
    for text in ["No windows were recorded in that time.", single, single + "\nunknown"] {
        #expect(MCPCompactActivity.text(text) == text)
    }
}
