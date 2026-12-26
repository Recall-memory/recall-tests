import Foundation

public struct WindowCopyRange: Equatable, Codable, Sendable {
    public var after: Int64
    public var through: Int64
    public var newest: UUID

    public init(after: Int64, through: Int64, newest: UUID) {
        self.after = after
        self.through = through
        self.newest = newest
    }
}

public struct ShareFilter: Equatable, Codable, Sendable {
    public var bundleIDs: [String]
    public var hosts: [String]
    public var intervals: [AppHideInterval]
    public var windowCopies: WindowCopyRange?

    public init(bundleIDs: [String] = [], hosts: [String] = [], intervals: [AppHideInterval] = []) {
        self.intervals = intervals
        self.bundleIDs = bundleIDs
        self.hosts = hosts
    }

    public var isEmpty: Bool {
        bundleIDs.isEmpty && hosts.isEmpty && intervals.isEmpty
    }

    public func hides(bundleID: String, url: String?) -> Bool {
        hides(bundleID: bundleID, url: url, at: .distantPast, through: .distantFuture)
    }

    public func hides(bundleID: String, url: String?, at: Date, through: Date? = nil) -> Bool {
        if !isEmpty, OwnApp.isRecall(bundleID) { return true }
        let wanted = bundleID.lowercased()
        func matches(_ hidden: String) -> Bool {
            let lowered = hidden.lowercased()
            guard !lowered.isEmpty else { return false }
            return wanted == lowered || wanted.hasPrefix(lowered + ".app.")
                || wanted.hasPrefix(lowered + ".webapp.")
        }
        if bundleIDs.contains(where: matches) || hidesSite(url) { return true }
        let last = max(at, through ?? at)
        return intervals.contains {
            $0.start <= last && at < $0.end && (wanted.isEmpty || matches($0.bundleID))
        }
    }

    package func stillHolds(under current: ShareFilter) -> Bool {
        var (old, new) = (self, current)
        old.windowCopies = nil
        new.windowCopies = nil
        guard old == new else { return false }
        guard !isEmpty, let copies = windowCopies else { return true }
        guard let grown = current.windowCopies else { return false }
        return copies.after == grown.after && copies.through <= grown.through
    }

    public var hidesRecallItself: Bool {
        (bundleIDs + intervals.map(\.bundleID)).contains {
            $0.isEmpty || OwnApp.bundleID.hasPrefix($0.lowercased())
        }
    }

    private func hidesSite(_ url: String?) -> Bool {
        guard !hosts.isEmpty else { return false }
        let sites = ExclusionList(bundleIDs: [], hosts: hosts, privateWindowMarkers: [])
        return sites.blockedHost(for: url) != nil
    }
}
