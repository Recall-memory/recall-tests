import CoreGraphics
import Foundation
import RecallAudio
import RecallCore
import Testing

@testable import RecallKit
@testable import RecallScreen

private let chrome = "com.google.Chrome"
private let chromeCall = CallBrowser(bundleID: chrome, processID: 10)
private let frame = CGRect(x: 0, y: 25, width: 1_000, height: 700)
private let sites: [(bundleID: String, ends: Bool)] = [
    ("com.google.Chrome", true),
    ("com.google.Chrome.app.example", true),
    ("com.apple.Safari", false),
    ("org.mozilla.firefox", false),
    ("com.microsoft.edgemac", false),
]

private var callRules: ExclusionList {
    var rules = ExclusionList.defaults
    rules.hosts.append("bank.example")
    rules.recordsPrivateWindows = true
    rules.recordsUnverifiedBrowserAudio = true
    return rules
}

private struct Look {
    var apps = [ScreenApp(processID: 10, bundleID: chrome, name: "Chrome", kind: .browser)]
    var windows = [ScreenWindow(windowID: 1, processID: 10, title: "Call", frame: frame)]
    var reads = BrowserWindowReads(
        addresses: [1: "https://call.example"],
        accessibilityTitles: [1: ["Call"]]
    )

    mutating func open(
        _ address: String?,
        in bundleID: String = chrome,
        title: String = "Page",
        isOnScreen: Bool = true
    ) {
        let isSame = bundleID == chrome
        if !isSame {
            apps.append(
                ScreenApp(processID: 20, bundleID: bundleID, name: "Second", kind: .browser)
            )
        }
        windows.append(
            ScreenWindow(
                windowID: 2,
                processID: isSame ? 10 : 20,
                title: title,
                frame: frame,
                isOnScreen: isOnScreen
            )
        )
        if let address { reads.addresses[2] = address } else { reads.unreadable.insert(2) }
    }

    func silence(rules: ExclusionList = callRules, browser: String? = chrome) -> AudioSilence {
        let call = browser.map { id in
            CallBrowser(
                bundleID: id,
                processID: apps.first { $0.bundleID.lowercased() == id.lowercased() }?.processID
                    ?? 99
            )
        }
        guard let scope = AudioPrivacySurvey.scope(apps: apps, windows: windows, to: call) else {
            return AudioSilence(bundleIDs: [], everything: true, reason: "not listed")
        }
        return SystemAudioPrivacy.silence(
            from: AudioPrivacySurvey.privacy(
                apps: scope.apps,
                windows: scope.windows,
                reads: reads,
                exclusions: rules,
                inBrowserCall: browser != nil
            ),
            endsCall: browser != nil
        )
    }
}

@Test(arguments: [true, false])
func aWindowRecallCannotReadKeepsABrowserCallsSound(isOnScreen: Bool) {
    var look = Look()
    look.open(nil, isOnScreen: isOnScreen)
    #expect(!look.silence().everything)
    #expect(look.silence().whilePlaying.isEmpty)
    var ordinary = callRules
    ordinary.recordsPrivateWindows = false
    ordinary.recordsUnverifiedBrowserAudio = false
    #expect(look.silence(rules: ordinary, browser: nil).whilePlaying.map(\.processID) == [10])
}

@Test(arguments: ["Account", "Account - Google Chrome (Incognito)"], [true, false])
func aBlockedSiteEndsABrowserCallsSoundInEveryWindow(title: String, isOnScreen: Bool) {
    var look = Look()
    look.open("https://bank.example/home", title: title, isOnScreen: isOnScreen)
    #expect(look.silence().everything)
    #expect(look.silence().reason == "a blocked site in Chrome")
}

@Test func aPrivateWindowKeepsABrowserCallsSound() {
    var look = Look()
    look.open("https://garden.example", title: "Garden - Google Chrome (Incognito)")
    #expect(!look.silence().everything && look.silence().whilePlaying.isEmpty)
}

@Test(arguments: sites)
func onlyTheCallsOwnBrowserAndItsWebAppsEndItsSound(bundleID: String, ends: Bool) {
    var look = Look()
    look.open("https://bank.example/home", in: bundleID)
    let silence = look.silence()
    #expect(silence.everything == ends)
    #expect(silence.whilePlaying.isEmpty)
    #expect(silence.bundleIDs == callRules.bundleIDs)
}

@Test func aWebAppLeftOutOfRecallEndsItsBrowsersCall() {
    let webApp = "com.google.Chrome.app.example"
    var rules = callRules
    rules.bundleIDs.insert(webApp)
    var look = Look()
    look.open("https://garden.example", in: webApp)
    #expect(look.silence(rules: rules).everything)
    #expect(!look.silence().everything)
    #expect(!look.silence(rules: rules, browser: nil).everything)
    look.windows.removeLast()
    #expect(!look.silence(rules: rules).everything)
}

@Test func aBrowserCallRemembersItsWindowsApartFromEveryOtherCheck() {
    let memory = SoundWindowMemory()
    let ordinary = memory.records(for: nil)
    #expect(ordinary === memory.records(for: nil))
    #expect(memory.records(for: chromeCall) !== ordinary)
    let known = ScreenWindow(windowID: 7, processID: 10, title: "Account", frame: frame)
    let hidden = ScreenWindow(
        windowID: 7,
        processID: 10,
        title: "Account",
        frame: frame,
        isOnScreen: false
    )
    let read = BrowserWindowReads(
        addresses: [7: "https://bank.example"],
        accessibilityTitles: [7: ["Account"]]
    )
    _ = ordinary.recall(read, windows: [known])
    let unread = BrowserWindowReads(unreadable: [7])
    let inCall = memory.records(for: chromeCall).recall(unread, windows: [hidden])
    #expect(inCall.addresses[7] == "https://bank.example")
    _ = memory.records(for: chromeCall).recall(unread, windows: [])
    #expect(ordinary.recall(unread, windows: [hidden]).addresses[7] == "https://bank.example")
}

@Test func theNewerLookAtAWindowCountsInABrowserCall() {
    let memory = SoundWindowMemory()
    let window = ScreenWindow(windowID: 7, processID: 10, title: "Login", frame: frame)
    let hidden = ScreenWindow(
        windowID: 7,
        processID: 10,
        title: "Login",
        frame: frame,
        isOnScreen: false
    )
    func read(_ address: String) -> BrowserWindowReads {
        BrowserWindowReads(addresses: [7: address], accessibilityTitles: [7: ["Login"]])
    }
    _ = memory.records(for: chromeCall).recall(read("https://garden.example"), windows: [window])
    _ = memory.records(for: nil).recall(read("https://bank.example"), windows: [window])
    let unread = BrowserWindowReads(unreadable: [7])
    let later = memory.records(for: chromeCall).recall(unread, windows: [hidden])
    #expect(later.addresses[7] == "https://bank.example")
}

@Test func aBrowserMissingFromTheListEndsItsCallsSound() {
    let look = Look()
    let unnamed = [ScreenApp(processID: 10, bundleID: "", name: "Chrome", kind: .browser)]
    #expect(AudioPrivacySurvey.scope(apps: [], windows: look.windows, to: chromeCall) == nil)
    let found = AudioPrivacySurvey.scope(apps: unnamed, windows: look.windows, to: chromeCall)
    #expect(found?.apps == unnamed)
    let missing = AudioPrivacy(excludedBundleIDs: [], doubts: [.noWindowList])
    for endsCall in [true, false] {
        let silence = SystemAudioPrivacy.silence(from: missing, endsCall: endsCall)
        #expect(silence.everything)
        #expect(silence.wasNotChecked == endsCall)
    }
    var blocked = Look()
    blocked.open("https://bank.example/home")
    #expect(!blocked.silence().wasNotChecked)
}

private struct Page: WindowAddressSource {
    var frame: CGRect?
    var title: String?
    var url: String
    func address() -> String? { url }
}

@Test(arguments: [true, false])
func aBlockedSiteInOneOfTwoWindowsThatLookAlikeEndsTheSound(isBlocked: Bool) {
    var look = Look()
    look.windows = [1, 2].map {
        ScreenWindow(windowID: $0, processID: 10, title: "Account", frame: frame)
    }
    let pages = [
        isBlocked ? "https://bank.example/a" : "https://garden.example/a", "https://shop.example",
    ]
    .map { Page(frame: frame, title: "Account", url: $0) }
    for namesTwins in [true, false] {
        look.reads = BrowserWindowAddresses.reads(
            windows: look.windows,
            inTime: { true },
            namesTwins: namesTwins,
            candidates: { _ in pages }
        )
        #expect(look.reads.unreadable == [1, 2])
        #expect(look.silence().everything == (isBlocked && namesTwins))
    }
}

@Test(
    arguments: [true, false],
    [("Other", 0), (nil, 0), ("Account", 300), ("Other", 300)] as [(String?, CGFloat)]
)
func aBlockedSiteInAWindowThatDoesNotFitItsEntryEndsTheSound(
    isBlocked: Bool,
    entry: (title: String?, moved: CGFloat)
) {
    var look = Look()
    look.windows = [ScreenWindow(windowID: 1, processID: 10, title: "Account", frame: frame)]
    let page = Page(
        frame: frame.offsetBy(dx: entry.moved, dy: entry.moved),
        title: entry.title,
        url: isBlocked ? "https://bank.example/a" : "https://garden.example/a"
    )
    for namesTwins in [true, false] {
        look.reads = BrowserWindowAddresses.reads(
            windows: look.windows,
            inTime: { true },
            namesTwins: namesTwins,
            candidates: { _ in [page] }
        )
        #expect(look.reads.addresses.isEmpty)
        #expect(look.silence().everything == (isBlocked && namesTwins))
    }
}

@Test func aFreshSuspicionCountsMoreThanARememberedPage() {
    for (page, ends) in [("https://bank.example/a", true), ("https://shop.example", false)] {
        for isOnScreen in [true, false] {
            var look = Look()
            look.open("https://garden.example", isOnScreen: isOnScreen)
            look.reads.accessibilityTitles[2] = ["Page"]
            #expect(!look.silence().everything)
            look.reads.facts[2] = WindowReadFacts(possible: [page])
            #expect(look.silence().everything == ends)
        }
    }
}

@Test func aCallInAWebAppAlsoEndsForItsBrowser() {
    var look = Look()
    look.open("https://bank.example/home")
    for (webApp, ends) in [
        ("com.google.chrome.app.example", true), ("com.apple.Safari.WebApp.example", false),
    ] {
        look.apps.append(ScreenApp(processID: 40, bundleID: webApp, name: "Web App"))
        #expect(look.silence(browser: webApp).reason == (ends ? "a blocked site in Chrome" : nil))
        look.apps.removeLast()
    }
}

@Test func missingAccessibilityStillEndsABrowserCallsSound() {
    var look = Look()
    look.open(nil)
    look.reads.trusted = false
    #expect(look.silence().everything)
    #expect(look.silence().reason == "Accessibility is not granted")
}

@Test func windowsOnScreenAreReadFirstInABrowserCall() {
    let windows = [(1, false), (2, true), (3, false), (4, true)].map {
        ScreenWindow(windowID: $0.0, processID: 10, title: "Page", isOnScreen: $0.1)
    }
    let memory = WindowRecords()
    func order(_ browser: CallBrowser?) -> [UInt32]? {
        AudioPrivacySurvey.scope(
            apps: Look().apps,
            windows: windows,
            to: browser,
            memory: memory
        )?.windows.map(\.windowID)
    }
    #expect(order(chromeCall) == [2, 4, 1, 3])
    var left = 2
    let reads = BrowserWindowAddresses.reads(
        windows: windows,
        inTime: {
            left -= 1
            return left >= 0
        },
        candidates: { _ in [AXBrowserWindow]() }
    )
    memory.remember(missedIn: reads)
    #expect(order(chromeCall) == [4, 3, 2, 1])
    #expect(order(nil) == [1, 2, 3, 4])
}

@Test func everyOtherCheckSeesAllAppsAsBefore() {
    var look = Look()
    look.open("https://bank.example/home", in: "com.apple.Safari")
    let scope = AudioPrivacySurvey.scope(apps: look.apps, windows: look.windows, to: nil)
    #expect(scope?.apps == look.apps)
    #expect(scope?.windows == look.windows)
    #expect(look.silence(browser: nil).everything)
}

@Test(arguments: [true, false])
func aBlockedSiteBehindAnotherWindowInTheSamePlaceEndsTheSound(isBlocked: Bool) {
    var look = Look()
    look.windows = [
        ScreenWindow(windowID: 1, processID: 10, title: "Call", frame: frame),
        ScreenWindow(windowID: 2, processID: 10, title: "Account", frame: frame),
    ]
    let pages = [
        Page(frame: frame, title: "Call", url: "https://call.example"),
        Page(
            frame: frame.offsetBy(dx: 3, dy: 0),
            title: "Other",
            url: isBlocked ? "https://bank.example/a" : "https://garden.example/a"
        ),
    ]
    look.reads = BrowserWindowAddresses.reads(
        windows: look.windows,
        inTime: { true },
        namesTwins: true,
        candidates: { _ in pages }
    )
    #expect(look.silence().everything == isBlocked)
    #expect(look.silence().isBlockedSite == isBlocked)
}

@Test func onlyABlockedSiteStopsACallForGood() {
    var look = Look()
    look.open(nil)
    look.reads.trusted = false
    #expect(look.silence().everything)
    #expect(!look.silence().isBlockedSite)
    var other = Look()
    other.open("https://bank.example/home", in: "com.apple.Safari")
    #expect(other.silence(browser: nil).everything)
    #expect(!other.silence(browser: nil).isBlockedSite)
}
