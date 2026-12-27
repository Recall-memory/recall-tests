import CoreGraphics
import Foundation
import RecallCore

public struct CaptureFilterPlan: Equatable, Sendable {
    public var includedProcessIDs: Set<Int32>
    public var exceptedWindowIDs: Set<UInt32>
    public var browserProcessIDs: Set<Int32> = []
    public var clearedBrowserWindows: [UInt32: String] = [:]
    public var localOnlyBrowserWindows: [UInt32: String] = [:]
    public var leftOutProcessIDs: Set<Int32> = []
    var leftOutNames = SeenNames()
    var appNames: [Int32: Set<String>] = [:]
    private(set) var unnamedBackgroundProcesses: Set<Int32> = []
    private(set) var unnamedOnScreen: Set<Int32> = []
    private(set) var recordingEvidence = false
    private(set) var savesEveryWindow = false
    var streamProcessIDs: Set<Int32> { includedProcessIDs.subtracting(unnamedBackgroundProcesses) }
    var streamBundleIDs: Set<String> {
        streamProcessIDs.reduce(into: []) { $0.formUnion(appNames[$1] ?? []) }
    }
    public var titleCheckedProcessIDs: Set<Int32> = []
    public var clearedWindows: [UInt32: String] = [:]
    public var bundleIDs: [Int32: String] = [:]
    public var ownWindows: [UInt32: UUID] = [:]
    private(set) var ownProcessID = ScreenWindow.noOwner
    var listing = WindowListing()

    public init(includedProcessIDs: Set<Int32>, exceptedWindowIDs: Set<UInt32>) {
        self.includedProcessIDs = includedProcessIDs
        self.exceptedWindowIDs = exceptedWindowIDs
    }

    public var videoDoubts: [AudioDoubt] = []
    private var readFailures: [AudioDoubt: Set<String>] = [:]

    static func make(
        apps: [ScreenApp],
        windows: [ScreenWindow],
        exclusions: ExclusionList,
        ownProcessID: Int32,
        ownBundleID: String? = nil,
        browserReads: BrowserWindowReads = BrowserWindowReads(),
        titleReads: WindowTitleReads = WindowTitleReads(),
        unreadAddress: UnreadAddressPolicy = .leaveOut,
        recordingEvidence: Bool = false,
        ownWindows: [UInt32: UUID] = [:],
        geckoProcessIDs: Set<Int32> = [],
        leftOutFamily: Set<Int32> = [],
        sameName: Set<Int32> = []
    ) -> CaptureFilterPlan {
        var plan = CaptureFilterPlan(includedProcessIDs: [], exceptedWindowIDs: [])
        plan.leftOutProcessIDs = leftOut(
            apps: apps,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            also: geckoProcessIDs.union(leftOutFamily)
        )
        .union(sameName)
        plan.savesEveryWindow = unreadAddress == .saveEveryWindow
        for window in windows {
            plan.listing.owners[window.windowID] = window.processID
            if window.isOnScreen { plan.listing.onScreen.insert(window.windowID) }
        }
        var unnamed = Set<Int32>()
        plan.recordingEvidence = recordingEvidence
        if recordingEvidence {
            var names: [Int32: String] = [:]
            for app in apps where !plan.leftOutProcessIDs.contains(app.processID) {
                let previous = names.updateValue(app.bundleID, forKey: app.processID)
                if app.bundleID.allSatisfy(\.isWhitespace)
                    || app.bundleID.utf8.count > CoverageLimits.maxTextBytes
                    || (previous != nil && previous != app.bundleID)
                {
                    unnamed.insert(app.processID)
                }
            }
            let visible = Set(windows.lazy.filter(\.isOnScreen).map(\.processID))
            plan.unnamedBackgroundProcesses = unnamed.subtracting(visible)
            plan.unnamedOnScreen = unnamed.intersection(visible)
        }
        var included: [Int32: ScreenApp] = [:]
        for app in apps where !plan.leftOutProcessIDs.contains(app.processID) {
            plan.includedProcessIDs.insert(app.processID)
            plan.bundleIDs[app.processID] = unnamed.contains(app.processID) ? "" : app.bundleID
            included[app.processID] = app
            if app.isBrowser {
                plan.browserProcessIDs.insert(app.processID)
            } else if titleReads.trusted, !exclusions.recordsPrivateWindows, !plan.savesEveryWindow
            {
                plan.titleCheckedProcessIDs.insert(app.processID)
            }
        }
        if !ownWindows.isEmpty, let ownBundleID, !ownBundleID.isEmpty {
            plan.ownWindows = ownWindows
            plan.ownProcessID = ownProcessID
            plan.bundleIDs[ownProcessID] = ownBundleID
        }
        guard !plan.savesEveryWindow else {
            let shown = Set(
                windows.lazy.filter { $0.isOnScreen && $0.mayShowAPage }.map(\.processID)
            )
            plan.videoDoubts =
                Set(
                    apps.lazy
                        .filter { geckoProcessIDs.contains($0.processID) }
                        .filter { shown.contains($0.processID) }
                        .map { AudioDoubt.unreadWindow(app: $0.displayName) }
                )
                .sorted()
            return plan
        }
        var doubts = Set<AudioDoubt>()
        for window in windows {
            guard let app = included[window.processID] else { continue }
            guard plan.browserProcessIDs.contains(window.processID) else {
                let read = otherAppRead(
                    window: window,
                    app: app,
                    exclusions: exclusions,
                    titleReads: titleReads
                )
                switch read {
                case .leftOut(let doubt):
                    plan.exceptedWindowIDs.insert(window.windowID)
                    if let doubt { doubts.insert(doubt) }
                case .localOnly:
                    plan.exceptedWindowIDs.insert(window.windowID)
                case .cleared:
                    if titleReads.trusted, window.isNormalOnScreen {
                        plan.clearedWindows[window.windowID] = window.title
                    }
                }
                continue
            }
            switch BrowserVideoRead(
                window: window,
                app: app,
                reads: browserReads,
                exclusions: exclusions,
                unreadAddress: unreadAddress
            ) {
            case .cleared:
                plan.clearedBrowserWindows[window.windowID] = window.title
            case .localOnly:
                plan.localOnlyBrowserWindows[window.windowID] = window.title
            case .leftOut(let doubt):
                plan.exceptedWindowIDs.insert(window.windowID)
                if let doubt, window.isOnScreen, window.mayHoldAPage(among: windows),
                    doubt != .unreadWindow(app: app.displayName) || window.mayShowAPage
                {
                    doubts.insert(doubt)
                    if case .unreadWindow = doubt,
                        let failure = browserReads.videoReadFailures[window.windowID]
                    {
                        plan.readFailures[doubt, default: []].insert(failure)
                    }
                }
            }
        }
        plan.videoDoubts = doubts.sorted()
        return plan
    }

    static func otherAppRead(
        window: ScreenWindow,
        app: ScreenApp,
        exclusions: ExclusionList,
        titleReads: WindowTitleReads
    ) -> BrowserVideoRead {
        if exclusions.isPrivateWindow(title: window.title) {
            return .leftOut(nil)
        }
        guard !exclusions.recordsPrivateWindows else { return .cleared }
        if titleReads.isPrivate(window, exclusions: exclusions) {
            return .leftOut(.privateWindow(app: app.displayName))
        }
        if titleReads.trusted, titleReads.unread.contains(window.windowID) {
            return .leftOut(.unreadWindow(app: app.displayName))
        }
        return .cleared
    }

    public func tightens(from old: CaptureFilterPlan) -> Bool {
        streamChange(from: old) == .tightens
    }

    public enum StreamChange: Equatable, Sendable {
        case none
        case widens
        case tightens
        case refreshesEvidence
    }

    public func streamChange(from shown: CaptureFilterPlan) -> StreamChange {
        if !exceptedWindowIDs.isSubset(of: shown.exceptedWindowIDs)
            || !leftOutProcessIDs.isDisjoint(with: shown.includedProcessIDs)
            || makesLocalOnly(beyond: shown)
            || !Set(shown.ownWindows.keys).isSubset(of: ownWindows.keys)
        {
            return .tightens
        }
        if !streamProcessIDs.isSubset(of: shown.streamProcessIDs)
            || !shown.exceptedWindowIDs.isSubset(of: exceptedWindowIDs)
            || !Set(ownWindows.keys).isSubset(of: shown.ownWindows.keys)
        {
            return .widens
        }
        if !unnamedBackgroundProcesses.isDisjoint(with: shown.streamProcessIDs)
            || !shown.unnamedOnScreen.isSubset(of: unnamedOnScreen)
        {
            return .refreshesEvidence
        }
        return .none
    }

    func makesLocalOnly(beyond judged: CaptureFilterPlan) -> Bool {
        localOnlyBrowserWindows.keys.contains {
            judged.localOnlyBrowserWindows[$0] == nil && !judged.exceptedWindowIDs.contains($0)
        }
    }

    public var leftOutNote: String? {
        let parts = videoDoubts.map { doubt in
            if let failures = readFailures[doubt] {
                return doubt.reason + " (" + failures.sorted().joined(separator: ", ") + ")"
            }
            return doubt == .noAccessibility
                ? "every browser window (Accessibility is not granted)" : doubt.reason
        }
        guard let last = parts.last else { return nil }
        let listed =
            parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " and " + last : last
        return "leaving out of the video \(listed)"
    }

    static func leftOut(
        apps: [ScreenApp],
        exclusions: ExclusionList,
        ownProcessID: Int32,
        ownBundleID: String?,
        also others: Set<Int32> = []
    ) -> Set<Int32> {
        var bundles = exclusions.effectiveBundleIDs.map { $0.lowercased() }
        if let ownBundleID, !ownBundleID.isEmpty {
            bundles.append(ownBundleID.lowercased())
        }
        let excluded = Set(bundles)
        func matches(_ bundleID: String) -> Bool {
            guard !bundleID.isEmpty else { return false }
            guard bundleID.utf8.count <= 256, bundleID.utf8.allSatisfy({ $0 < 128 }) else {
                return Self.belongs(bundleID: bundleID, toAnyOf: bundles)
            }
            let id = bundleID.lowercased()
            if excluded.contains(id) { return true }
            for dot in id.indices where id[dot] == "." {
                if excluded.contains(String(id[..<dot])) { return true }
            }
            return false
        }
        var leftOut = Set(
            apps.filter { app in
                app.processID == ownProcessID || others.contains(app.processID)
                    || matches(app.bundleID)
            }
            .map(\.processID)
        )
        var grew = true
        while grew {
            let children = apps.filter {
                !leftOut.contains($0.processID) && leftOut.contains($0.parentProcessID)
            }
            leftOut.formUnion(children.map(\.processID))
            grew = !children.isEmpty
        }
        return leftOut
    }

    static func belongs(bundleID: String, toAnyOf bundles: [String]) -> Bool {
        let id = bundleID.lowercased()
        guard !id.isEmpty else { return false }
        return bundles.contains { id == $0 || id.hasPrefix($0 + ".") }
    }
}

public struct ScreenApp: Equatable, Sendable {
    public var processID: Int32
    public var bundleID: String
    public var name: String
    public var parentProcessID: Int32
    public var kind: AppKind

    public init(
        processID: Int32,
        bundleID: String,
        name: String = "",
        parentProcessID: Int32 = 0,
        kind: AppKind? = nil
    ) {
        self.processID = processID
        self.bundleID = bundleID
        self.name = name
        self.parentProcessID = parentProcessID
        self.kind = kind ?? (BrowserDetection.isListed(bundleID: bundleID) ? .browser : .other)
    }

    public var isBrowser: Bool { kind == .browser }

    var displayName: String { name.isEmpty ? bundleID : name }
}

public struct ScreenWindow: Equatable, Sendable {
    public var windowID: UInt32
    public var processID: Int32
    public var title: String
    public var frame: CGRect
    public var isOnScreen: Bool
    public var layer: Int
    var titleWithoutSoundMark: String?

    public init(
        windowID: UInt32,
        processID: Int32,
        title: String,
        frame: CGRect = .zero,
        isOnScreen: Bool = true,
        layer: Int = 0
    ) {
        self.windowID = windowID
        self.processID = processID
        self.title = title
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.layer = layer
    }

    static let noOwner: Int32 = 0

    static let normalMinimumSide: CGFloat = 100

    static let floatingLayer = 3

    var mayShowAPage: Bool {
        guard title.isEmpty else { return true }
        return (0...Self.floatingLayer).contains(layer) && frame.width >= Self.normalMinimumSide
            && frame.height >= Self.normalMinimumSide
    }
}
