import CoreGraphics
import Foundation
import RecallCore
import ScreenCaptureKit

public struct AudioPrivacy: Equatable, Sendable {
    public var excludedBundleIDs: Set<String>
    public var doubts: [AudioDoubt] = []
    public var unreadWindows: [AppWindowDoubts] = []
    public var browsers: [BrowserDoubts] = []
    public var findings: [String: [String]] = [:]

    public init(
        excludedBundleIDs: Set<String>,
        doubts: [AudioDoubt] = [],
        unreadWindows: [AppWindowDoubts] = [],
        browsers: [BrowserDoubts] = [],
        findings: [String: [String]] = [:]
    ) {
        self.excludedBundleIDs = excludedBundleIDs
        self.doubts = doubts
        self.unreadWindows = unreadWindows
        self.browsers = browsers
        self.findings = findings
    }

    public var doubt: AudioDoubt? { doubts.first }

    public var browserInDoubt: Bool { !doubts.isEmpty }

    public var reason: String? {
        let reasons = doubts.map(\.reason)
        guard let last = reasons.last else { return nil }
        guard reasons.count > 1 else { return last }
        return reasons.dropLast().joined(separator: ", ") + " and " + last
    }
}

public struct BrowserDoubts: Hashable, Sendable {
    public var processID: Int32
    public var bundleID: String
    public var name: String
    public var doubts: [AudioDoubt]

    public init(processID: Int32, bundleID: String, name: String, doubts: [AudioDoubt]) {
        self.processID = processID
        self.bundleID = bundleID
        self.name = name
        self.doubts = doubts
    }

    public var situation: String {
        let parts = doubts.compactMap(\.situation)
        guard let last = parts.last else { return "is in doubt" }
        guard parts.count > 1 else { return "has \(last)" }
        return "has " + parts.dropLast().joined(separator: ", ") + " and " + last
    }
}

public struct CallBrowser: Equatable, Sendable {
    public var bundleID: String
    public var processID: Int32

    public init(bundleID: String, processID: Int32) {
        self.bundleID = bundleID
        self.processID = processID
    }
}

public enum AudioDoubt: Hashable, Sendable, Comparable {
    case privateWindow(app: String)
    case blockedSite(app: String)
    case noAccessibility
    case unreadWindow(app: String)
    case noWindowList

    public var reason: String {
        switch self {
        case .privateWindow(let app): "a private window in \(app)"
        case .blockedSite(let app): "a blocked site in \(app)"
        case .noAccessibility: "Accessibility is not granted"
        case .unreadWindow(let app): "a \(app) window that could not be read"
        case .noWindowList: "the window list could not be read"
        }
    }

    var kind: String {
        switch self {
        case .privateWindow: "private window"
        case .blockedSite: "blocked site"
        case .noAccessibility: "no Accessibility access"
        case .unreadWindow: "unreadable window"
        case .noWindowList: "no window list"
        }
    }

    public var situation: String? {
        switch self {
        case .privateWindow: "a private window"
        case .blockedSite: "a blocked site open"
        case .unreadWindow: "a window that could not be read"
        case .noAccessibility, .noWindowList: nil
        }
    }
}

public enum AudioPrivacySurvey {
    static var addresses: BrowserWindowAddresses {
        var addresses = BrowserWindowAddresses()
        addresses.urlReader.readsGecko = true
        return addresses
    }

    public static func current(
        exclusions: ExclusionList,
        browser: CallBrowser? = nil,
        memory: WindowRecords? = nil,
        detection: BrowserDetection = .shared
    ) async -> AudioPrivacy {
        guard CGPreflightScreenCaptureAccess(),
            let content = try? await SCShareableContent.everything()
        else {
            return withoutWindowList(exclusions)
        }
        let scoped = scope(
            apps: content.screenApps(detection: detection, forSound: true),
            windows: content.screenWindows(),
            to: browser,
            memory: memory
        )
        guard let (apps, windows) = scoped else { return withoutWindowList(exclusions) }
        let browsers = Set(
            apps.filter(\.isBrowser).map(\.processID)
        )
        let titleReads = WindowTitleReads.recorded(
            windows: windows,
            processIDs: Set(
                apps.filter {
                    detection.needsPrivateTitleCheck(bundleID: $0.bundleID, exclusions: exclusions)
                }.map(\.processID)
            ),
            records: memory ?? WindowRecords(),
            deadline: ContinuousClock.now + WindowTitleReads.budget
        )
        let fresh = addresses.reads(
            windows: windows,
            browserPIDs: browsers,
            namesTwins: browser != nil
        )
        if browser != nil { memory?.remember(missedIn: fresh) }
        let browserWindows = windows.filter { browsers.contains($0.processID) }
        let reads = memory?.recall(fresh, windows: browserWindows) ?? fresh
        return privacy(
            apps: apps,
            windows: windows,
            reads: reads,
            exclusions: exclusions,
            titleReads: titleReads,
            detection: detection,
            inBrowserCall: browser != nil
        )
    }

    static func scope(
        apps: [ScreenApp],
        windows: [ScreenWindow],
        to browser: CallBrowser?,
        memory: WindowRecords? = nil
    ) -> (apps: [ScreenApp], windows: [ScreenWindow])? {
        guard let browser else { return (apps, windows) }
        let family = family(of: browser.bundleID)
        let mine = apps.filter {
            $0.processID == browser.processID || self.family(of: $0.bundleID) == family
        }
        guard mine.contains(where: { $0.processID == browser.processID }) else { return nil }
        let ordered = windows.filter(\.isOnScreen) + windows.filter { !$0.isOnScreen }
        return (mine, memory?.readingOrder(ordered) ?? ordered)
    }

    private static func withoutWindowList(_ exclusions: ExclusionList) -> AudioPrivacy {
        AudioPrivacy(
            excludedBundleIDs: exclusions.bundleIDs,
            doubts: [.noWindowList],
            findings: ["": [AudioDoubt.noWindowList.kind]]
        )
    }

    private static func family(of bundleID: String) -> String {
        let id = bundleID.lowercased()
        let ends = [".app.", ".webapp."].compactMap { id.range(of: $0)?.lowerBound }
        return ends.min().map { String(id[..<$0]) } ?? id
    }

    static func privacy(
        apps: [ScreenApp],
        windows: [ScreenWindow],
        reads: BrowserWindowReads,
        exclusions: ExclusionList,
        titleReads: WindowTitleReads = WindowTitleReads(),
        detection: BrowserDetection = .shared,
        inBrowserCall: Bool = false
    ) -> AudioPrivacy {
        var checkedApps: [Int32: ScreenApp] = [:]
        var leftOut: [Int32: ScreenApp] = [:]
        if inBrowserCall {
            for app in apps
            where exclusions.exclusionReason(bundleID: app.bundleID, windowTitle: "", url: nil)
                != nil
            {
                leftOut[app.processID] = app
            }
        }
        for app in apps
        where exclusions.exclusionReason(bundleID: app.bundleID, windowTitle: "", url: nil) == nil {
            if app.isBrowser
                || detection.needsPrivateTitleCheck(bundleID: app.bundleID, exclusions: exclusions)
            {
                checkedApps[app.processID] = app
            }
        }
        var doubts = Set<AudioDoubt>()
        var perBrowser: [Int32: Set<AudioDoubt>] = [:]
        var unread: [String: [WindowDoubt]] = [:]
        var findings: [String: [String]] = [:]
        for window in windows {
            guard let app = checkedApps[window.processID] ?? leftOut[window.processID] else {
                continue
            }
            let found: AudioDoubt?
            if leftOut[window.processID] != nil {
                guard window.mayShowAPage, window.mayHoldAPage(among: windows) else { continue }
                found = .blockedSite(app: app.displayName)
            } else if app.isBrowser {
                found = doubt(
                    about: window,
                    in: app,
                    among: windows,
                    reads: reads,
                    exclusions: exclusions
                )
            } else if exclusions.isPrivateWindow(title: window.title)
                || titleReads.isPrivate(window, exclusions: exclusions)
            {
                found = .privateWindow(app: app.displayName)
            } else {
                guard
                    window.isNormalOnScreen
                        || (window.mayHoldAPage(among: windows)
                            && (window.frame.isEmpty
                                || (!window.isOnScreen && window.mayShowAPage)))
                else { continue }
                let titles = titleReads.titles[window.windowID] ?? []
                if !titleReads.trusted {
                    found = .noAccessibility
                } else if titleReads.unread.contains(window.windowID) || titles.isEmpty
                    || titles.contains(where: \.isEmpty)
                {
                    found = .unreadWindow(app: app.displayName)
                } else {
                    continue
                }
            }
            guard let found else { continue }
            doubts.insert(found)
            findings[app.bundleID, default: []].append(window.finding(found))
            perBrowser[app.processID, default: []].insert(found)
            if case .unreadWindow(let name) = found {
                unread[name, default: []].append(
                    WindowDoubt(window: window, facts: reads.facts[window.windowID])
                )
            }
        }
        for app in checkedApps.values where inBrowserCall && app.isBrowser {
            let found = AudioDoubt.blockedSite(app: app.name.isEmpty ? app.bundleID : app.name)
            guard perBrowser[app.processID]?.contains(found) != true,
                isBlocked(reads.openPages[app.processID], in: app, exclusions: exclusions)
            else { continue }
            doubts.insert(found)
            findings[app.bundleID, default: []].append("\(found.kind), without its window")
            perBrowser[app.processID, default: []].insert(found)
        }
        return AudioPrivacy(
            excludedBundleIDs: exclusions.bundleIDs,
            doubts: doubts.sorted(),
            unreadWindows: unread.keys.sorted().map {
                AppWindowDoubts(app: $0, windows: unread[$0] ?? [])
            },
            browsers: perBrowser.keys.sorted().compactMap { processID in
                guard let app = checkedApps[processID] ?? leftOut[processID] else { return nil }
                return BrowserDoubts(
                    processID: processID,
                    bundleID: app.bundleID,
                    name: app.name.isEmpty ? app.bundleID : app.name,
                    doubts: (perBrowser[processID] ?? []).sorted()
                )
            },
            findings: findings
        )
    }

    private static func isBlocked(
        _ pages: [String]?,
        in app: ScreenApp,
        exclusions: ExclusionList
    ) -> Bool {
        pages?.contains {
            switch exclusions.exclusionReason(bundleID: app.bundleID, windowTitle: "", url: $0) {
            case nil, .privateWindow: false
            case .some: true
            }
        } == true
    }

    private static func doubt(
        about window: ScreenWindow,
        in app: ScreenApp,
        among windows: [ScreenWindow],
        reads: BrowserWindowReads,
        exclusions: ExclusionList
    ) -> AudioDoubt? {
        let name = app.name.isEmpty ? app.bundleID : app.name
        let address = reads.addresses[window.windowID] ?? reads.sourceViews[window.windowID]
        switch exclusions.exclusionReason(
            bundleID: app.bundleID,
            windowTitle: window.title,
            url: address
        ) {
        case .privateWindow: return .privateWindow(app: name)
        case .some: return .blockedSite(app: name)
        case nil: break
        }
        let titlePrivacy = reads.titlePrivacy(of: window.windowID, exclusions: exclusions)
        if titlePrivacy == .privateWindow
            || ScreenPrivacy.isAlwaysPrivate(bundleID: app.bundleID, exclusions: exclusions)
        {
            return .privateWindow(app: name)
        }
        if isBlocked(reads.facts[window.windowID]?.possible, in: app, exclusions: exclusions) {
            return .blockedSite(app: name)
        }
        let isInternal = reads.internalPages.contains(window.windowID)
        let unread =
            reads.unreadable.contains(window.windowID)
            || (address == nil && !isInternal && window.mayShowAPage)
            || ((address != nil || isInternal) && titlePrivacy != .notPrivate)
        guard unread, window.mayHoldAPage(among: windows) else { return nil }
        guard reads.trusted else { return .noAccessibility }
        if exclusions.recordsPrivateWindows,
            !window.isOnScreen || exclusions.recordsUnverifiedBrowserAudio
        {
            return nil
        }
        return .unreadWindow(app: name)
    }
}

extension ScreenWindow {
    func finding(_ doubt: AudioDoubt) -> String {
        let size = "\(Self.points(frame.width))x\(Self.points(frame.height))"
        return "\(doubt.kind), \(size), layer \(layer), "
            + (isOnScreen ? "on screen, " : "not on screen, ")
            + (title.isEmpty ? "without a title" : "with a title")
    }

    private static func points(_ length: CGFloat) -> Int {
        length.isFinite ? Int(min(max(length, 0), 100_000).rounded()) : 0
    }
}
