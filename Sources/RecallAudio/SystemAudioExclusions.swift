public enum SystemAudioExclusions {
    public static func processIDs(
        running: [(processID: Int32, bundleID: String)],
        silenced: Set<String>
    ) -> Set<Int32> {
        let wanted = silenced.map { $0.lowercased() }
        var excluded = Set<Int32>()
        for app in running {
            let bundleID = app.bundleID.lowercased()
            guard !bundleID.isEmpty else { continue }
            if wanted.contains(where: { bundleID == $0 || bundleID.hasPrefix($0 + ".") }) {
                excluded.insert(app.processID)
            }
        }
        return excluded
    }

    public static func unlistedSilencedApps(
        running: [String],
        listed: [String],
        silenced: Set<String>
    ) -> [String] {
        let wanted = Set(silenced.map { $0.lowercased() })
        let seen = Set(listed.map { $0.lowercased() })
        return running.filter { bundleID in
            let id = bundleID.lowercased()
            return wanted.contains(id) && !seen.contains(id)
        }
    }
}

public struct AudioSilence: Equatable, Sendable {
    public var bundleIDs: Set<String>
    public var everything: Bool
    public var reason: String?
    public var details: [String]
    public var whilePlaying: [PlaybackSilence]
    public var findings: [String: [String]]
    public var unreadOnly: Set<String>
    public var everySoundUnreadOnly: Bool
    public var wasNotChecked: Bool
    public var isBlockedSite: Bool

    public init(
        bundleIDs: Set<String>,
        everything: Bool = false,
        reason: String? = nil,
        details: [String] = [],
        whilePlaying: [PlaybackSilence] = [],
        findings: [String: [String]] = [:],
        unreadOnly: Set<String> = [],
        everySoundUnreadOnly: Bool = false,
        wasNotChecked: Bool = false,
        isBlockedSite: Bool = false
    ) {
        self.bundleIDs = bundleIDs
        self.everything = everything
        self.reason = reason
        self.details = details
        self.whilePlaying = whilePlaying
        self.findings = findings
        self.unreadOnly = unreadOnly
        self.everySoundUnreadOnly = everySoundUnreadOnly
        self.wasNotChecked = wasNotChecked
        self.isBlockedSite = isBlockedSite
    }
}

public typealias SilencedApps = @Sendable () async -> AudioSilence
public typealias SilencedInBrowserCall =
    @Sendable (
        _ browser: String, _ processID: Int32
    ) async -> AudioSilence
