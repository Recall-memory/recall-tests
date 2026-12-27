import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import Testing

final class FakeSnapshotProvider: ScreenSnapshotProvider {
    private var snapshots: [ScreenSnapshot]
    var forgetCount = 0

    init(_ snapshots: [ScreenSnapshot]) {
        self.snapshots = snapshots
    }

    func snapshot() throws -> ScreenSnapshot? {
        snapshots.isEmpty ? nil : snapshots.removeFirst()
    }

    func forgetLastRead() {
        forgetCount += 1
    }
}

func makeSnapshot(
    _ text: String,
    app: String = "Notes",
    bundleID: String = "com.apple.Notes",
    title: String = "Shopping list",
    url: String? = nil,
    at seconds: TimeInterval = 1_800_000_000
) -> ScreenSnapshot {
    ScreenSnapshot(
        appName: app,
        bundleID: bundleID,
        windowTitle: title,
        url: url,
        text: text,
        capturedAt: Date(timeIntervalSince1970: seconds)
    )
}

func makePipeline(_ snapshots: [ScreenSnapshot]) throws -> (CapturePipeline, MomentStore) {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-kit-tests-\(UUID().uuidString)")
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider(snapshots),
        store: store,
        exclusions: .defaults
    )
    return (pipeline, store)
}

@Test func secretInTextIsStoredRedacted() throws {
    let card = ["4242", "4242", "4242", "4242"].joined(separator: " ")
    let (pipeline, store) = try makePipeline([
        makeSnapshot("Pay with \(card) today, password: hunter2")
    ])

    try pipeline.captureOnce()

    let stored = try #require(try store.search("pay").first?.moment)
    #expect(!stored.text.contains("4242"))
    #expect(!stored.text.contains("hunter2"))
    #expect(stored.text.contains("[REDACTED:card]"))
    #expect(stored.text.contains("[REDACTED:password]"))
}

@Test func percentEncodedSecretOnScreenIsStoredRedacted() throws {
    let link = "https://app.example.com/login?next=%2Fcb%3Ftoken%3Ds3cr3tValue9"
    let (pipeline, store) = try makePipeline([
        makeSnapshot("Sign in at \(link)", title: "Open \(link)")
    ])

    try pipeline.captureOnce()

    let stored = try #require(try store.search("sign").first?.moment)
    #expect(!stored.text.contains("s3cr3tValue9"))
    #expect(!stored.windowTitle.contains("s3cr3tValue9"))
    #expect(stored.text.contains("[REDACTED:token]"))
}

@Test func secretsInTitleAndURLAreRedactedToo() throws {
    let snapshot = makeSnapshot(
        "release notes",
        app: "Safari",
        bundleID: "com.apple.Safari",
        title: "password: hunter2",
        url: "https://admin:hunter2@example.com/notes"
    )
    let (pipeline, store) = try makePipeline([snapshot])

    let outcome = try pipeline.captureOnce()

    guard case .saved(let moment) = outcome else {
        Issue.record("expected a saved moment, got \(outcome)")
        return
    }
    #expect(!moment.windowTitle.contains("hunter2"))
    #expect(moment.url?.contains("hunter2") == false)
    #expect(try store.search("release").first?.moment == moment)
}

@Test func excludedAppStoresNothing() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("vault items", app: "1Password", bundleID: "com.1password.1password")
    ])

    let outcome = try pipeline.captureOnce()

    #expect(outcome == .excluded(.blockedApp(bundleID: "com.1password.1password")))
    #expect(try store.count() == 0)
}

@Test func privateWindowAndBlockedSiteStoreNothing() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("secret tab", app: "Chrome", title: "New Tab - Incognito"),
        makeSnapshot("balance", app: "Chrome", url: "https://www.chase.com/accounts"),
    ])

    #expect(try pipeline.captureOnce() == .excluded(.privateWindow))
    #expect(try pipeline.captureOnce() == .excluded(.blockedHost("chase.com")))
    #expect(try store.count() == 0)
}

@Test func unchangedSnapshotIsStoredOnce() throws {
    let (pipeline, store) = try makePipeline([makeSnapshot("same text"), makeSnapshot("same text")])

    try pipeline.captureOnce()
    let second = try pipeline.captureOnce()

    #expect(second == .unchanged)
    #expect(try store.count() == 1)
}

@Test func changedSnapshotIsStoredTwice() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("first draft"), makeSnapshot("second draft"),
    ])

    try pipeline.captureOnce()
    try pipeline.captureOnce()

    #expect(try store.count() == 2)
}

@Test func searchFindsTheStoredMoment() throws {
    let (pipeline, store) = try makePipeline([makeSnapshot("Flight to Hyderabad leaves at nine")])

    try pipeline.captureOnce()
    let hits = try store.search("hyderabad")

    #expect(hits.count == 1)
    #expect(hits.first?.moment.appName == "Notes")
    #expect(hits.first?.moment.windowTitle == "Shopping list")
    #expect(hits.first?.snippet.contains("**Hyderabad**") == true)
}

@Test func emptyScreenStoresNothing() throws {
    let (pipeline, store) = try makePipeline([makeSnapshot("", title: "")])

    #expect(try pipeline.captureOnce() == .nothingOnScreen)
    #expect(try pipeline.captureOnce() == .nothingOnScreen)
    #expect(try store.count() == 0)
}

@Test func browserPageWithNoReadableURLIsNotStored() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("balance $1,234", app: "Safari", bundleID: "com.apple.Safari", url: nil),
        makeSnapshot("balance $1,234", app: "Chrome", bundleID: "COM.GOOGLE.CHROME", url: nil),
    ])

    #expect(try pipeline.captureOnce() == .excluded(.browserURLUnavailable))
    #expect(try pipeline.captureOnce() == .excluded(.browserURLUnavailable))
    #expect(try store.count() == 0)
}

@Test func aDetectedBrowserThatIsNotListedSavesNothingWithoutAnAddress() throws {
    var page = makeSnapshot("", app: "Fork", bundleID: "com.example.fork", title: "Statement")
    page.isBrowser = true
    let (pipeline, store) = try makePipeline([page])

    #expect(try pipeline.captureOnce() == .excluded(.browserURLUnavailable))
    #expect(try store.count() == 0)
}

@Test(arguments: [
    "com.google.Chrome.beta",
    "com.google.Chrome.dev",
    "com.microsoft.edgemac.Beta",
    "com.microsoft.edgemac.Dev",
    "com.microsoft.edgemac.Canary",
    "com.brave.Browser.beta",
    "com.brave.Browser.nightly",
    "org.mozilla.firefoxdeveloperedition",
    "org.mozilla.nightly",
    "org.torproject.torbrowser",
    "com.duckduckgo.macos.browser",
    "com.duckduckgo.mobile.ios",
    "com.operasoftware.OperaGX",
    "com.apple.Safari.WebApp.6F1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D",
    "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
])
func pageInLessCommonBrowserWithNoReadableURLIsNotStored(bundleID: String) throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("balance $1,234", app: "Browser", bundleID: bundleID, url: nil)
    ])

    #expect(try pipeline.captureOnce() == .excluded(.browserURLUnavailable))
    #expect(try store.count() == 0)
}

@Test func browserPageOnBlockedHostWithTrailingDotIsNotStored() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot(
            "balance",
            app: "Safari",
            bundleID: "com.apple.Safari",
            url: "https://chase.com./login"
        )
    ])

    #expect(try pipeline.captureOnce() == .excluded(.blockedHost("chase.com")))
    #expect(try store.count() == 0)
}

@Test func excludedAppIsMatchedIgnoringCase() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("vault", app: "1Password", bundleID: "COM.1PASSWORD.1PASSWORD")
    ])

    #expect(
        try pipeline.captureOnce() == .excluded(.blockedApp(bundleID: "COM.1PASSWORD.1PASSWORD"))
    )
    #expect(try store.count() == 0)
}

@Test func momentCountMatchesTheStore() throws {
    let (pipeline, _) = try makePipeline([makeSnapshot("one"), makeSnapshot("two")])
    try pipeline.captureOnce()
    try pipeline.captureOnce()
    #expect(try pipeline.momentCount() == 2)
}

func savedText(_ outcome: CaptureOutcome) -> String? {
    switch outcome {
    case .saved(let moment), .updated(let moment):
        return moment.text
    default:
        return nil
    }
}

@Test func keyValueStaysMaskedAfterItsLabelScrollsOff() throws {
    let value = "Q7mZ2pX9vL3kR8tW1yB6nC4d"
    let (pipeline, _) = try makePipeline([
        makeSnapshot("Settings\napi_key:\n\(value)\nRegion", at: 1_800_000_000),
        makeSnapshot("\(value)\nRegion\nSave", at: 1_800_000_005),
        makeSnapshot("\(value)\nRegion\nSave\nCancel", at: 1_800_000_010),
    ])

    let first = try #require(savedText(try pipeline.captureOnce()))
    let second = try #require(savedText(try pipeline.captureOnce()))
    let third = try #require(savedText(try pipeline.captureOnce()))

    #expect(!first.contains(value))
    #expect(!second.contains(value))
    #expect(second.contains("[REDACTED:api-key]"))
    #expect(!third.contains(value))
}

@Test func wrappedKeyTailStaysMaskedAfterTheFirstHalfScrollsOff() throws {
    let head = "s" + "k-proj4Tg7Wq2Lm9Xc5Rb8Nv"
    let tail = "Hq4Lw8Zr2Tn6Vb"
    let (pipeline, _) = try makePipeline([
        makeSnapshot("Keys\n\(head)\n\(tail)\nDone", at: 1_800_000_000),
        makeSnapshot("\(tail)\nDone\nMore", at: 1_800_000_005),
    ])

    let first = try #require(savedText(try pipeline.captureOnce()))
    let second = try #require(savedText(try pipeline.captureOnce()))

    #expect(!first.contains(tail))
    #expect(!second.contains(tail))
    #expect(second.contains("[REDACTED:api-key]"))
}

@Test(arguments: ["\n", ""])
func carriedKeyStartDoesNotHideTheRestOfTheKey(joiner: String) throws {
    let head = "s" + "k-proj4Tg7Wq2Lm9Xc5Rb8Nv"
    let tail = "Hq4Lw8Zr2Tn6Vb"
    let (pipeline, _) = try makePipeline([
        makeSnapshot("Keys\n\(head)", at: 1_800_000_000),
        makeSnapshot("Keys\n\(head)\(joiner)\(tail)\nDone", at: 1_800_000_005),
    ])

    let first = try #require(savedText(try pipeline.captureOnce()))
    let second = try #require(savedText(try pipeline.captureOnce()))

    #expect(!first.contains("Tg7Wq2Lm9Xc5Rb8Nv"))
    #expect(!second.contains("Tg7Wq2Lm9Xc5Rb8Nv"))
    #expect(!second.contains(tail))
}

@Test func carriedSecretWithPlusStaysMaskedWhenTheURLIsDecoded() throws {
    let value = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    let link = "https://app.example.com/login?next=%2Fcb%3Ftoken%3Ds3cr3tValue9"
    let (pipeline, _) = try makePipeline([
        makeSnapshot("aws_secret_access_key = \(value)\nRegion", at: 1_800_000_000),
        makeSnapshot("\(value)\nRegion\n\(link)", at: 1_800_000_005),
    ])

    let first = try #require(savedText(try pipeline.captureOnce()))
    let second = try #require(savedText(try pipeline.captureOnce()))

    #expect(try pipeline.momentCount() == 2)
    #expect(!first.contains("bPxRfiCYEXAMPLEKEY"))
    #expect(!second.contains("bPxRfiCYEXAMPLEKEY"))
    #expect(!second.contains("s3cr3tValue9"))
}

@Test func forgettingTheLastSavedAlsoForgetsTheLastRead() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-kit-tests-\(UUID().uuidString)")
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let provider = FakeSnapshotProvider([])
    let pipeline = CapturePipeline(provider: provider, store: store, exclusions: .defaults)

    pipeline.forgetLastSaved()

    #expect(provider.forgetCount == 1)
}

@Test func carriedPasswordStaysMaskedWhenItContainsAnotherSecret() throws {
    let value = "alpha." + "41111111" + "11111111"
    let (pipeline, _) = try makePipeline([
        makeSnapshot("password is \(value)", at: 1_800_000_000),
        makeSnapshot("Next\n\(value)\nDone", at: 1_800_000_005),
    ])
    try pipeline.captureOnce()
    let next = try #require(savedText(try pipeline.captureOnce()))
    #expect(!next.contains("alpha."))
    #expect(!next.contains("41111111"))
    #expect(next.contains("Done"))
}

@Test func aScrolledWindowOfWideCharactersIsCappedByCharactersNotBytes() throws {
    let lines = (0..<700).map { "第\($0)行の会議メモと確認事項" }
    let first = lines.joined(separator: "\n")
    let second = (lines.dropFirst() + ["新しい行"]).joined(separator: "\n")
    #expect(first.utf8.count > 20_000)
    #expect(second.count + lines[0].count < 20_000)
    let (pipeline, store) = try makePipeline([
        makeSnapshot(first, at: 1_800_000_000),
        makeSnapshot(second, at: 1_800_000_002),
    ])
    try pipeline.captureOnce()
    guard case .updated(let merged) = try pipeline.captureOnce() else {
        Issue.record("expected the scrolled screen to update the first moment")
        return
    }
    #expect(merged.text.contains(lines[0]))
    #expect(merged.text.contains("新しい行"))
    #expect(try store.count() == 1)
}

@Test func carriedPasswordWithAnUnpairedSurrogateStaysMasked() throws {
    func bridged(_ text: String) -> String {
        let units = text.utf16.flatMap { $0 == 0xFFFD ? [0xD800] : [$0] }
        return NSString(characters: units, length: units.count) as String
    }
    let value = "zz\u{FFFD} 4111111111111111 qq"
    let (pipeline, _) = try makePipeline([
        makeSnapshot(bridged("password: \(value)"), at: 1_800_000_000),
        makeSnapshot(bridged(value), at: 1_800_000_005),
    ])
    try pipeline.captureOnce()
    let next = try #require(savedText(try pipeline.captureOnce()))
    #expect(!next.contains("zz"))
    #expect(!next.contains("qq"))
}

@Test func recallWindowsStayOutOfTextCaptureAcrossProcesses() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try RecallDatabase.open(in: folder, keyStore: InMemoryKeyStore()).moments
    let recall = "io.github.harsha0912.recall"
    let vault = "com.1password.1password"
    let snapshots = [
        makeSnapshot("marigold", bundleID: recall, title: "Quick Search"),
        makeSnapshot("marigold", bundleID: recall.uppercased(), title: "Timeline"),
        makeSnapshot("marigold", bundleID: recall, title: ""),
        makeSnapshot("marigold", app: "Recall", bundleID: vault),
        makeSnapshot("orchard", app: "Recall", bundleID: recall + "ish", title: "Quick Search"),
    ]
    let pipeline = CapturePipeline(
        provider: FakeSnapshotProvider(snapshots),
        store: store,
        exclusions: .defaults
    )
    for _ in 0..<3 {
        #expect(try pipeline.captureOnce() == .nothingOnScreen)
    }
    #expect(try pipeline.captureOnce() == .excluded(.blockedApp(bundleID: vault)))
    #expect(try store.count() == 0)
    try pipeline.captureOnce()
    #expect(try store.search("orchard").count == 1)
    #expect(try store.search("marigold").isEmpty)
}

@Test func anIdenticalWindowIsSkippedOnlyWhileItsSaveIsRemembered() throws {
    let (pipeline, store) = try makePipeline([
        makeSnapshot("same text", title: "A", url: "https://a.test/1", at: 0),
        makeSnapshot("same text", title: "A", url: "https://a.test/1", at: 2),
        makeSnapshot("same  text", title: "A", url: "https://a.test/1", at: 4),
        makeSnapshot("same text", title: "B", url: "https://a.test/1", at: 6),
        makeSnapshot("same text", title: "B", url: "https://a.test/2", at: 8),
        makeSnapshot("same text", title: "B", url: "https://a.test/2", at: 10),
        makeSnapshot("same text", title: "B", url: "https://a.test/2", at: 12),
    ])
    try pipeline.captureOnce()
    #expect(try pipeline.captureOnce() == .unchanged)
    #expect(try pipeline.captureOnce() == .unchanged)
    try pipeline.captureOnce()
    #expect(try store.count() == 2)
    try pipeline.captureOnce()
    #expect(try store.count() == 3)
    #expect(try pipeline.captureOnce() == .unchanged)
    pipeline.forgetLastSaved()
    try pipeline.captureOnce()
    #expect(try store.count() == 4)
}
