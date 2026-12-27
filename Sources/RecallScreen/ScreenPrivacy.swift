import AppKit
import ApplicationServices
import RecallCore

public enum ScreenPrivacy {
    public static func reason(
        bundleID: String,
        windowTitle: String,
        url: String?,
        exclusions: ExclusionList,
        isBrowser: Bool? = nil
    ) -> ExclusionReason? {
        if let reason = exclusions.exclusionReason(
            bundleID: bundleID,
            windowTitle: windowTitle,
            url: url
        ) {
            return reason
        }
        if isBrowser ?? BrowserDetection.isListed(bundleID: bundleID), url == nil {
            return .browserURLUnavailable
        }
        return isAlwaysPrivate(bundleID: bundleID, exclusions: exclusions) ? .privateWindow : nil
    }

    public static func isAlwaysPrivate(bundleID: String, exclusions: ExclusionList) -> Bool {
        !exclusions.recordsPrivateWindows && isAlwaysPrivate(bundleID: bundleID)
    }

    public static let alwaysPrivateBundleIDs: Set<String> = [
        "org.torproject.torbrowser", "net.mullvad.mullvadbrowser",
    ]

    public static func isAlwaysPrivate(bundleID: String) -> Bool {
        alwaysPrivateBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }
}

public struct FrontWindowBlock: Equatable, Sendable {
    public var reason: ExclusionReason
    public var app: String?

    public init(reason: ExclusionReason, app: String?) {
        self.reason = reason
        self.app = app
    }
}

public enum FrontWindowVerdict: Equatable, Sendable {
    case eligible
    case localOnly(windowID: UInt32, app: String?)
    case excluded(FrontWindowBlock)

    public var visibility: CaptureVisibility? {
        switch self {
        case .eligible: .eligible
        case .localOnly(let windowID, _): .localOnly(windowIDs: [windowID])
        case .excluded: nil
        }
    }

    static func refusal(of frame: ScreenFrame, unreadAddress: UnreadAddressPolicy)
        -> FrontWindowVerdict?
    {
        unreadAddress == .leaveOut && frame.visibility.isLocalOnly ? .excluded(.unreadAddress) : nil
    }

    public var failSafeBlock: FrontWindowBlock? {
        switch self {
        case .eligible: nil
        case .localOnly(_, let app): FrontWindowBlock(reason: .browserURLUnavailable, app: app)
        case .excluded(let block): block
        }
    }
}

public protocol FrontWindowCheck: Sendable {
    func block(for frame: ScreenFrame) -> FrontWindowBlock?
    func verdict(for frame: ScreenFrame, unreadAddress: UnreadAddressPolicy) -> FrontWindowVerdict
}

extension FrontWindowCheck {
    public func verdict(for frame: ScreenFrame, unreadAddress: UnreadAddressPolicy)
        -> FrontWindowVerdict
    {
        FrontWindowVerdict.refusal(of: frame, unreadAddress: unreadAddress)
            ?? block(for: frame).map(FrontWindowVerdict.excluded) ?? .eligible
    }

    func checked(
        _ frame: ScreenFrame,
        unreadAddress: UnreadAddressPolicy,
        capturedWhileAway: Bool
    ) -> CheckedFrame {
        let front = verdict(for: frame, unreadAddress: unreadAddress)
        var checked = CheckedFrame(
            frame: frame,
            blockedBy: nil,
            blockedApp: nil,
            capturedWhileAway: capturedWhileAway
        )
        guard let visibility = front.visibility else {
            checked.blockedBy = front.failSafeBlock?.reason
            checked.blockedApp = front.failSafeBlock?.app
            return checked
        }
        let isMarked = unreadAddress == .saveEveryWindow && frame.ownWindow == nil
        let merged = frame.visibility.merged(with: visibility)
            .merged(with: isMarked ? .everyWindow : .eligible)
        if merged.isLocalOnly, unreadAddress == .leaveOut {
            checked.blockedBy = .browserURLUnavailable
        } else {
            checked.frame.visibility = merged
        }
        return checked
    }
}

extension FrontWindowBlock {
    static let unreadAddress = FrontWindowBlock(reason: .browserURLUnavailable, app: nil)
}

public struct NoFrontWindowCheck: FrontWindowCheck {
    public init() {}

    public func block(for frame: ScreenFrame) -> FrontWindowBlock? {
        frame.visibility.isLocalOnly ? .unreadAddress : nil
    }

    public func verdict(for frame: ScreenFrame, unreadAddress: UnreadAddressPolicy)
        -> FrontWindowVerdict
    {
        FrontWindowVerdict.refusal(of: frame, unreadAddress: unreadAddress) ?? .eligible
    }
}

struct FrontApp: Equatable, Sendable {
    var processID: Int32
    var bundleID: String
    var name: String?
    var isBrowser: Bool
    var mayBeGecko = false
}

struct FrontWindowStamp: Equatable, Sendable {
    var windowID: UInt32
    var processID: Int32
    var title: String
    var isOrdinary: Bool

    init(_ window: OnScreenWindow?, ordinary: Set<Int32>) {
        windowID = window?.windowID ?? kCGNullWindowID
        processID = window?.processID ?? ScreenWindow.noOwner
        title = window?.title ?? ""
        isOrdinary = window.map { ordinary.contains($0.processID) } ?? false
    }

    func isStill(_ now: FrontWindowStamp) -> Bool {
        guard now.windowID == windowID, now.processID == processID else { return false }
        if now.title == title { return true }
        return isOrdinary && now.isOrdinary
            && ChangingTitle.onlySpinsOrCounts(now.title, since: title)
    }
}

struct FrontWindowRead: Equatable, Sendable {
    var title: String
    var page: BrowserPage?

    var url: String? { page?.address }
}

enum FrontWindowJudge {
    static func frontWindow(in windows: [OnScreenWindow], ownProcessID: Int32) -> OnScreenWindow? {
        windows.first { window in
            window.layer == 0 && window.processID != ownProcessID
                && window.frame.width >= ScreenWindow.normalMinimumSide
                && window.frame.height >= ScreenWindow.normalMinimumSide
        }
    }

    static func block(
        windows: [OnScreenWindow],
        ownProcessID: Int32,
        filter: FilterInEffect?,
        exclusions: ExclusionList,
        app: (Int32) -> FrontApp?,
        read: (FrontApp, OnScreenWindow) -> FrontWindowRead?,
        arrived: FrontWindowStamp? = nil
    ) -> FrontWindowBlock? {
        verdict(
            windows: windows,
            ownProcessID: ownProcessID,
            filter: filter,
            exclusions: exclusions,
            unreadAddress: .leaveOut,
            app: app,
            read: read,
            arrived: arrived
        ).failSafeBlock
    }

    static func verdict(
        windows: [OnScreenWindow],
        ownProcessID: Int32,
        filter: FilterInEffect?,
        exclusions: ExclusionList,
        unreadAddress: UnreadAddressPolicy,
        app: (Int32) -> FrontApp?,
        read: (FrontApp, OnScreenWindow) -> FrontWindowRead?,
        arrived: FrontWindowStamp? = nil
    ) -> FrontWindowVerdict {
        let front = frontWindow(in: windows, ownProcessID: ownProcessID)
        if let arrived, unreadAddress != .saveEveryWindow {
            let owner = front.flatMap { app($0.processID) }
            let ordinary = owner.flatMap { $0.isBrowser ? nil : $0.processID }
            let now = FrontWindowStamp(front, ordinary: ordinary.map { [$0] } ?? [])
            guard arrived.isStill(now) else {
                return .excluded(FrontWindowBlock(reason: .frontWindowChanged, app: owner?.name))
            }
        }
        guard let front,
            filter?.hides(windowID: front.windowID, processID: front.processID) != true
        else { return .eligible }
        guard let owner = app(front.processID) else {
            if unreadAddress == .saveEveryWindow { return .eligible }
            return .excluded(FrontWindowBlock(reason: .unidentifiedApp, app: nil))
        }
        let block = { (reason: ExclusionReason) in
            FrontWindowVerdict.excluded(FrontWindowBlock(reason: reason, app: owner.name))
        }
        if let reason = exclusions.exclusionReason(
            bundleID: owner.bundleID,
            windowTitle: "",
            url: nil
        ) {
            return block(reason)
        }
        if unreadAddress == .saveEveryWindow {
            return owner.mayBeGecko ? block(.browserURLUnavailable) : .eligible
        }
        let seen = read(owner, front)
        guard
            let reason = ScreenPrivacy.reason(
                bundleID: owner.bundleID,
                windowTitle: seen?.title ?? front.title,
                url: seen?.url,
                exclusions: exclusions,
                isBrowser: owner.isBrowser
            )
        else { return .eligible }
        guard reason == .browserURLUnavailable, unreadAddress == .keepLocalOnly, let seen,
            seen.page == .unread,
            BrowserWindowAddresses.titleMatches(
                accessibility: seen.title,
                windowList: front.title,
                withoutSoundMark: SoundMark.removed(from: front.title, bundleID: owner.bundleID)
            ),
            !ScreenPrivacy.isAlwaysPrivate(bundleID: owner.bundleID, exclusions: exclusions)
        else { return block(reason) }
        return .localOnly(windowID: front.windowID, app: owner.name)
    }
}

public struct AccessibilityFrontWindowCheck: FrontWindowCheck {
    private let list: LiveExclusions
    public var exclusions: ExclusionList { list.current }
    public var detection: BrowserDetection
    public var urlReader: BrowserURLReader

    public init(
        exclusions: ExclusionList,
        live: LiveExclusions? = nil,
        urlReader: BrowserURLReader = BrowserURLReader(),
        detection: BrowserDetection = .shared
    ) {
        list = live ?? LiveExclusions(exclusions)
        self.urlReader = urlReader
        self.detection = detection
    }

    public func block(for frame: ScreenFrame) -> FrontWindowBlock? {
        verdict(for: frame, unreadAddress: .leaveOut).failSafeBlock
    }

    public func verdict(for frame: ScreenFrame, unreadAddress: UnreadAddressPolicy)
        -> FrontWindowVerdict
    {
        if let refused = FrontWindowVerdict.refusal(of: frame, unreadAddress: unreadAddress) {
            return refused
        }
        return FrontWindowJudge.verdict(
            windows: OnScreenWindow.all(),
            ownProcessID: ProcessInfo.processInfo.processIdentifier,
            filter: frame.filter,
            exclusions: exclusions,
            unreadAddress: unreadAddress,
            app: { Self.app(processID: $0, detection: detection) },
            read: read(_:window:),
            arrived: frame.arrivedFront
        )
    }

    static func app(processID: Int32, detection: BrowserDetection = .shared) -> FrontApp? {
        guard let running = NSRunningApplication(processIdentifier: processID),
            let bundleID = running.bundleIdentifier
        else { return nil }
        let app = ScreenApp(
            processID: processID,
            bundleID: bundleID,
            kind: detection.screenKind(processID: processID, bundleID: bundleID)
        )
        return front(
            app,
            name: running.localizedName,
            isGecko: CaptureSurvey.isGecko(app, detection: detection)
        )
    }

    static func front(_ app: ScreenApp, name: String?, isGecko: Bool?) -> FrontApp {
        FrontApp(
            processID: app.processID,
            bundleID: app.bundleID,
            name: name,
            isBrowser: app.isBrowser,
            mayBeGecko: isGecko != false
        )
    }

    func read(_ app: FrontApp, window: OnScreenWindow) -> FrontWindowRead? {
        guard AccessibilityReader.isTrusted else { return nil }
        let appElement = AXUIElementCreateApplication(app.processID)
        AXUIElementSetMessagingTimeout(appElement, AccessibilityReader.messagingTimeout)
        let root = AXElementNode(element: appElement)
        let isFront = { (candidate: AXElementNode) in
            candidate.frame.map { BrowserWindowAddresses.isSamePlace($0, window.frame) } ?? false
        }
        let focused = root.node(kAXFocusedWindowAttribute).flatMap { isFront($0) ? $0 : nil }
        let match = focused ?? root.nodes(kAXWindowsAttribute).first(where: isFront)
        guard let match else { return nil }
        return FrontWindowRead(
            title: match.title ?? "",
            page: app.isBrowser ? urlReader.walk(in: match).keptPage : nil
        )
    }
}
