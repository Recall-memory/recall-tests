import Foundation
import Testing

@testable import RecallScreen

private func snapshot(
    bundleID: String = "com.apple.Notes",
    title: String = "Groceries",
    url: String? = nil,
    text: String = "milk\neggs",
    at seconds: TimeInterval = 0
) -> ScreenSnapshot {
    ScreenSnapshot(
        appName: "Notes",
        bundleID: bundleID,
        windowTitle: title,
        url: url,
        text: text,
        capturedAt: Date(timeIntervalSince1970: seconds)
    )
}

@Test func firstSnapshotIsAlwaysNew() {
    #expect(ChangeDetector().hasChanged(snapshot()))
}

@Test func sameSnapshotLaterIsNotNew() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot(at: 0))
    #expect(!detector.hasChanged(snapshot(at: 30)))
}

@Test func whitespaceChangesDoNotCount() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot(text: "milk\neggs"))
    #expect(!detector.hasChanged(snapshot(text: "  milk   eggs \n")))
}

@Test func eachFieldChangeCounts() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot())
    #expect(detector.hasChanged(snapshot(bundleID: "com.apple.TextEdit")))
    #expect(detector.hasChanged(snapshot(title: "Todo")))
    #expect(detector.hasChanged(snapshot(url: "https://example.com")))
    #expect(detector.hasChanged(snapshot(text: "milk\neggs\nbread")))
}

@Test func checkingDoesNotRemember() {
    let detector = ChangeDetector()
    _ = detector.hasChanged(snapshot())
    #expect(detector.lastFingerprint == nil)
}

@Test func fieldBoundariesMatter() {
    let first = snapshot(title: "ab", text: "c")
    let second = snapshot(title: "a", text: "bc")
    #expect(ChangeDetector.fingerprint(of: first) != ChangeDetector.fingerprint(of: second))
}

@Test func fingerprintIsStableHex() {
    let fingerprint = ChangeDetector.fingerprint(of: snapshot())
    #expect(fingerprint.count == 64)
    #expect(fingerprint == ChangeDetector.fingerprint(of: snapshot(at: 99)))
}

@Test func emptyTextIsSavedOnceThenSkipped() {
    var detector = ChangeDetector()
    #expect(detector.hasChanged(snapshot(text: "")))
    detector.markSaved(snapshot(text: ""))
    #expect(!detector.hasChanged(snapshot(text: "")))
}

@Test func whitespaceOnlyTextMatchesEmptyText() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot(text: ""))
    #expect(!detector.hasChanged(snapshot(text: "   \n\t  ")))
    #expect(ChangeDetector.normalize(" \n\t ") == "")
}

@Test func textAppearingOrDisappearingCounts() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot(text: ""))
    #expect(detector.hasChanged(snapshot(text: "milk")))
    detector.markSaved(snapshot(text: "milk"))
    #expect(detector.hasChanged(snapshot(text: "  ")))
}

@Test func removingSpaceBetweenWordsCounts() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot(text: "milk eggs"))
    #expect(detector.hasChanged(snapshot(text: "milkeggs")))
}

@Test func sameTextInTwoWindowsCountsEachSwitch() {
    var detector = ChangeDetector()
    detector.markSaved(snapshot(title: "Groceries", text: "milk"))
    #expect(detector.hasChanged(snapshot(title: "Party", text: "milk")))
    detector.markSaved(snapshot(title: "Party", text: "milk"))
    #expect(detector.hasChanged(snapshot(title: "Groceries", text: "milk")))
}

@Test func onlyByteForByteCopiesAreIdentical() {
    let first = snapshot(title: "Caf\u{E9}", url: nil, text: "milk\neggs")
    #expect(ChangeDetector.isIdentical(first, snapshot(title: "Caf\u{E9}", at: 40)))
    #expect(!ChangeDetector.isIdentical(first, snapshot(title: "Cafe\u{301}")))
    #expect(!ChangeDetector.isIdentical(first, snapshot(title: "Caf\u{E9}", text: "milk eggs")))
    #expect(!ChangeDetector.isIdentical(first, snapshot(title: "Caf\u{E9}", url: "https://a.test")))
    #expect(
        !ChangeDetector.isIdentical(
            first,
            snapshot(bundleID: "com.apple.TextEdit", title: "Caf\u{E9}")
        )
    )
}
