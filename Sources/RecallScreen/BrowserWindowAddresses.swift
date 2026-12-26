import ApplicationServices
import CoreGraphics
import RecallCore

struct BrowserWindowAddresses: Sendable {
    var urlReader = BrowserURLReader()
    var budget: Duration = .milliseconds(1_500)

    func reads(
        windows: [ScreenWindow],
        browserPIDs: Set<Int32>,
        deadline: ContinuousClock.Instant? = nil,
        namesTwins: Bool = false
    ) -> BrowserWindowReads {
        let browserWindows = windows.filter { browserPIDs.contains($0.processID) }
        guard AccessibilityReader.isTrusted else { return Self.untrusted(browserWindows) }
        let deadline = deadline ?? ContinuousClock.now + budget
        return Self.reads(
            windows: browserWindows,
            inTime: { ContinuousClock.now < deadline },
            namesTwins: namesTwins,
            candidates: { AXBrowserWindow.all(of: $0, urlReader: urlReader) }
        )
    }

    func recordedReads(
        windows: [ScreenWindow],
        browserPIDs: Set<Int32>,
        records: WindowRecords,
        deadline: ContinuousClock.Instant
    ) -> BrowserWindowReads {
        guard AccessibilityReader.isTrusted else {
            return Self.untrusted(windows.filter { browserPIDs.contains($0.processID) })
        }
        return records.browserReads(
            windows: windows,
            browserPIDs: browserPIDs,
            inTime: { ContinuousClock.now < deadline },
            candidates: { AXBrowserWindow.all(of: $0, urlReader: urlReader) }
        )
    }

    static func untrusted(_ browserWindows: [ScreenWindow]) -> BrowserWindowReads {
        BrowserWindowReads(unreadable: Set(browserWindows.map(\.windowID)), trusted: false)
    }

    static func reads<Source: WindowAddressSource>(
        windows: [ScreenWindow],
        inTime: () -> Bool,
        namesTwins: Bool = false,
        candidates: (Int32) -> [Source]
    ) -> BrowserWindowReads {
        guard namesTwins else {
            return reads(of: windows, inTime: inTime, namesTwins: false, candidates: candidates)
        }
        var opened: [Int32: [ReadOnce<Source>]] = [:]
        var reads = reads(of: windows, inTime: inTime, namesTwins: true) { processID in
            let found = candidates(processID).map(ReadOnce.init)
            opened[processID] = found
            return found
        }
        for (processID, sources) in opened {
            var walks: [PageWalk] = []
            for source in sources where source.wasRead || inTime() { walks.append(source.walk()) }
            reads.openPages[processID] = addresses(of: walks)
        }
        return reads
    }

    private static func reads<Source: WindowAddressSource>(
        of windows: [ScreenWindow],
        inTime: () -> Bool,
        namesTwins: Bool,
        candidates: (Int32) -> [Source]
    ) -> BrowserWindowReads {
        var reads = BrowserWindowReads()
        var candidatesByApp: [Int32: [Source]] = [:]
        for window in windows {
            guard inTime() else {
                reads.unreadable.insert(window.windowID)
                reads.facts[window.windowID] = WindowReadFacts(outOfTime: true)
                continue
            }
            let found = candidatesByApp[window.processID] ?? candidates(window.processID)
            candidatesByApp[window.processID] = found
            let (read, facts) = examine(
                window,
                among: found,
                alongside: windows,
                namesTwins: namesTwins
            )
            reads.facts[window.windowID] = facts
            switch read {
            case .address(let address): reads.addresses[window.windowID] = address
            case .internalPage: reads.internalPages.insert(window.windowID)
            case .sourceView(let address): reads.sourceViews[window.windowID] = address
            case .unreadable: reads.unreadable.insert(window.windowID)
            case nil: break
            }
            if let titles = facts.accessibilityTitles {
                reads.accessibilityTitles[window.windowID] = titles
            }
            reads.unreadAddressTitles[window.windowID] = facts.unreadAddressTitle(of: read)
        }
        return reads
    }

    static func address(of window: ScreenWindow, among candidates: [some WindowAddressSource])
        -> String?
    {
        guard case .address(let address) = reading(of: window, among: candidates) else {
            return nil
        }
        return address
    }

    static func reading(
        of window: ScreenWindow,
        among candidates: [some WindowAddressSource],
        alongside windows: [ScreenWindow] = []
    ) -> WindowRead? {
        examine(window, among: candidates, alongside: windows).read
    }

    static func examine(
        _ window: ScreenWindow,
        among candidates: [some WindowAddressSource],
        alongside windows: [ScreenWindow],
        namesTwins: Bool = false
    ) -> (read: WindowRead?, facts: WindowReadFacts) {
        let samePlace = candidates.filter { candidate in
            guard let frame = candidate.frame else { return false }
            return Self.isSamePlace(frame, window.frame)
        }
        let placeTwins = windows.filter {
            $0.windowID != window.windowID && $0.processID == window.processID
                && Self.isSamePlace($0.frame, window.frame)
        }
        let sameTitle = candidates.filter {
            Self.titleMatches(accessibility: $0.title, of: window)
        }
        var facts = WindowReadFacts(
            listed: !samePlace.isEmpty || !sameTitle.isEmpty,
            minimized: (samePlace + sameTitle).first?.minimized,
            sharesFrame: !placeTwins.isEmpty
        )
        let isAlone = placeTwins.isEmpty && window.isOnScreen && samePlace.count == 1
        let placeWindows = placeTwins + [window]
        if !samePlace.isEmpty, samePlace.count < placeWindows.count,
            !Self.pairsOneToOne(placeWindows, samePlace.map(\.title))
        {
            if namesTwins { facts.possible = Self.addresses(of: samePlace.map { $0.walk() }) }
            return (.unreadable, facts)
        }
        let matching = samePlace.filter {
            Self.titleMatches(accessibility: $0.title, of: window)
        }
        guard !matching.isEmpty else {
            if namesTwins {
                let near = samePlace + sameTitle
                facts.possible = Self.addresses(
                    of: (near.isEmpty ? candidates : near).map { $0.walk() }
                )
            }
            if facts.listed, window.title.isEmpty {
                facts.mismatch = .emptyWindowTitle
            } else if samePlace.count == 1, sameTitle.isEmpty {
                facts.mismatch =
                    samePlace[0].title?.isEmpty == false ? .differentTitles : .missingTitle
            } else if samePlace.isEmpty, sameTitle.count == 1 {
                facts.mismatch = sameTitle[0].frame == nil ? .missingFrame : .differentFrames
            }
            guard isAlone else { return (nil, facts) }
            facts.accessibilityTitles = samePlace.map { $0.title ?? "" }
            return (.unreadable, facts)
        }
        facts.accessibilityTitles = matching.map { $0.title ?? "" }
        let titleTwins = placeTwins.filter { twin in
            matching.contains {
                Self.titleMatches(accessibility: $0.title, of: twin)
            }
        }
        guard matching.count > titleTwins.count else {
            if namesTwins { facts.possible = Self.addresses(of: matching.map { $0.walk() }) }
            return (.unreadable, facts)
        }
        let walks = matching.map { $0.walk() }
        facts.walk = walks.first
        facts.walk?.hitLimit = walks.contains { $0.hitLimit }
        let found = Set(walks.map(\.page))
        guard found.count == 1, let only = found.first else {
            if namesTwins { facts.possible = Self.addresses(of: walks) }
            return (.unreadable, facts)
        }
        switch only {
        case .address(let address): return (.address(address), facts)
        case .internalPage: return (.internalPage, facts)
        case .sourceView(let address): return (.sourceView(address), facts)
        case .unread: return (.unreadable, facts)
        }
    }

    private static func addresses(of walks: [PageWalk]) -> [String] {
        walks.compactMap { walk in
            switch walk.page {
            case .address(let address), .sourceView(let address): address
            case .internalPage, .unread: nil
            }
        }
    }

    static func pairsOneToOne(_ windows: [ScreenWindow], _ titles: [String?]) -> Bool {
        let titlesPair = titles.allSatisfy { title in
            windows.count { titleMatches(accessibility: title, of: $0) } == 1
        }
        let windowsPair = windows.allSatisfy { window in
            let count = titles.count { titleMatches(accessibility: $0, of: window) }
            return count == 1 || (count == 0 && !window.isOnScreen)
        }
        return titlesPair && windowsPair
    }

    static let titleSeparators = [" - ", " \u{2014} ", " \u{2013} "]

    static func titleMatches(accessibility: String?, of window: ScreenWindow) -> Bool {
        titleMatches(
            accessibility: accessibility,
            windowList: window.title,
            withoutSoundMark: window.titleWithoutSoundMark
        )
    }

    static func titleMatches(
        accessibility: String?,
        windowList: String,
        withoutSoundMark plain: String?
    ) -> Bool {
        titleMatches(accessibility: accessibility, windowList: windowList)
            || plain.map { titleMatches(accessibility: accessibility, windowList: $0) } ?? false
    }

    static func titleMatches(accessibility: String?, windowList: String) -> Bool {
        guard let accessibility, !windowList.isEmpty else { return false }
        return accessibility == windowList
            || titleSeparators.contains { accessibility.hasPrefix(windowList + $0) }
    }

    static func isSamePlace(_ one: CGRect, _ other: CGRect) -> Bool {
        abs(one.minX - other.minX) <= 2 && abs(one.minY - other.minY) <= 2
            && abs(one.width - other.width) <= 2 && abs(one.height - other.height) <= 2
    }
}

enum WindowRead: Equatable, Sendable {
    case address(String)
    case internalPage
    case sourceView(String)
    case unreadable
}

struct BrowserWindowReads: Equatable, Sendable {
    var addresses: [UInt32: String] = [:]
    var unreadable: Set<UInt32> = []
    var trusted = true
    var internalPages: Set<UInt32> = []
    var sourceViews: [UInt32: String] = [:]
    var facts: [UInt32: WindowReadFacts] = [:]
    var videoReadFailures: [UInt32: String] = [:]
    var accessibilityTitles: [UInt32: [String]] = [:]
    var unreadAddressTitles: [UInt32: String] = [:]
    var openPages: [Int32: [String]] = [:]

    func page(of windowID: UInt32) -> WindowRead? {
        if let address = addresses[windowID] { return .address(address) }
        if internalPages.contains(windowID) { return .internalPage }
        if let address = sourceViews[windowID] { return .sourceView(address) }
        return nil
    }

    mutating func fill(_ windowID: UInt32, with page: WindowRead, titles: [String]) {
        accessibilityTitles[windowID] = titles
        switch page {
        case .address(let address): addresses[windowID] = address
        case .internalPage: internalPages.insert(windowID)
        case .sourceView(let address): sourceViews[windowID] = address
        case .unreadable: unreadable.insert(windowID)
        }
    }

    func titlePrivacy(of windowID: UInt32, exclusions: ExclusionList) -> TitlePrivacy {
        guard !exclusions.recordsPrivateWindows else { return .notPrivate }
        guard let titles = accessibilityTitles[windowID], !titles.isEmpty else { return .unknown }
        if titles.contains(where: exclusions.isPrivateWindow) { return .privateWindow }
        return titles.contains(where: \.isEmpty) ? .unknown : .notPrivate
    }
}

enum TitlePrivacy: Equatable, Sendable {
    case privateWindow
    case notPrivate
    case unknown
}

enum WindowMismatch: String, Sendable {
    case emptyWindowTitle = "empty screen capture title"
    case missingTitle = "missing Accessibility title"
    case differentTitles = "titles differ"
    case missingFrame = "missing Accessibility frame"
    case differentFrames = "window frames differ"
    case ambiguous = "ambiguous window match"
}

struct WindowReadFacts: Equatable, Sendable {
    var mismatch: WindowMismatch?
    var listed = false
    var minimized: Bool?
    var walk: PageWalk?
    var sharesFrame = false
    var outOfTime = false
    var accessibilityTitles: [String]?
    var possible: [String] = []

    var videoReadFailure: String {
        if !listed { return "no matching Accessibility window" }
        guard let walk else { return (mismatch ?? .ambiguous).rawValue }
        if walk.hitLimit { return "window read hit its node or time limit" }
        if walk.sawFileURL { return "no verified web address, file URL detected" }
        if walk.page != .unread { return WindowMismatch.ambiguous.rawValue }
        return "no verified web address"
    }

    func unreadAddressTitle(of read: WindowRead?) -> String? {
        guard read == .unreadable, walk?.page == .unread, walk?.mustStayOut == false,
            let titles = accessibilityTitles, titles.count == 1
        else { return nil }
        return titles[0]
    }
}

protocol WindowAddressSource {
    var frame: CGRect? { get }
    var title: String? { get }
    var minimized: Bool? { get }
    func address() -> String?
    func page() -> BrowserPage
    func walk() -> PageWalk
}

extension WindowAddressSource {
    var title: String? { nil }

    var minimized: Bool? { nil }

    func page() -> BrowserPage {
        address().map(BrowserPage.address) ?? .unread
    }

    func walk() -> PageWalk {
        PageWalk(page: page())
    }
}

private final class ReadOnce<Source: WindowAddressSource>: WindowAddressSource {
    private let source: Source
    private var walked: PageWalk?
    let frame: CGRect?
    let title: String?
    let minimized: Bool?

    init(_ source: Source) {
        self.source = source
        frame = source.frame
        title = source.title
        minimized = source.minimized
    }

    var wasRead: Bool { walked != nil }

    func address() -> String? { source.address() }

    func page() -> BrowserPage { walk().page }

    func walk() -> PageWalk {
        if let walked { return walked }
        let walk = source.walk()
        walked = walk
        return walk
    }
}

struct AXBrowserWindow: WindowAddressSource {
    let node: AXElementNode
    let urlReader: BrowserURLReader
    let frame: CGRect?
    let title: String?
    let minimized: Bool?

    static func all(of processID: Int32, urlReader: BrowserURLReader) -> [AXBrowserWindow] {
        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, AccessibilityReader.messagingTimeout)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        guard result == .success, let elements = value as? [AXUIElement]
        else { return [] }
        return elements.map { element in
            AXBrowserWindow(
                node: AXElementNode.bounded(element),
                urlReader: urlReader,
                frame: frame(of: element),
                title: title(of: element),
                minimized: minimized(element)
            )
        }
    }

    func address() -> String? {
        urlReader.url(in: node)
    }

    func page() -> BrowserPage {
        urlReader.page(in: node)
    }

    func walk() -> PageWalk {
        urlReader.walk(in: node)
    }

    private static func minimized(_ element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value)
                == .success
        else { return nil }
        return value as? Bool
    }

    static func title(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
                == .success
        else { return nil }
        return value as? String
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = axValue(element, kAXPositionAttribute),
            AXValueGetValue(position, .cgPoint, &origin),
            let extent = axValue(element, kAXSizeAttribute),
            AXValueGetValue(extent, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func axValue(_ element: AXUIElement, _ name: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        // swift-format-ignore: NeverForceUnwrap
        return (value as! AXValue)
    }
}
