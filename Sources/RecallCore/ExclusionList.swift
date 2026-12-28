import Foundation

public struct ExclusionList: Equatable, Codable, Sendable {
    public var bundleIDs: Set<String>

    public var hosts: [String]

    public var privateWindowMarkers: [String]

    public var recordsPrivateWindows: Bool

    public var recordsUnverifiedBrowserAudio = false

    public init(
        bundleIDs: Set<String>,
        hosts: [String],
        privateWindowMarkers: [String],
        recordsPrivateWindows: Bool = false
    ) {
        self.bundleIDs = bundleIDs
        self.hosts = hosts
        self.privateWindowMarkers = privateWindowMarkers
        self.recordsPrivateWindows = recordsPrivateWindows
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleIDs = try container.decode(Set<String>.self, forKey: .bundleIDs)
        hosts = try container.decode([String].self, forKey: .hosts)
        privateWindowMarkers = try container.decode([String].self, forKey: .privateWindowMarkers)
        recordsPrivateWindows =
            try container.decodeIfPresent(Bool.self, forKey: .recordsPrivateWindows) ?? false
        recordsUnverifiedBrowserAudio =
            try container.decodeIfPresent(Bool.self, forKey: .recordsUnverifiedBrowserAudio)
            ?? false
    }

    public var privateWindowsLine: String {
        recordsPrivateWindows ? "Private windows: recorded" : "Private windows: left out"
    }

    public static let defaults = ExclusionList(
        bundleIDs: defaultBundleIDs,
        hosts: defaultHosts,
        privateWindowMarkers: defaultPrivateWindowMarkers
    )

    public func exclusionReason(
        bundleID: String,
        windowTitle: String,
        url: String?
    ) -> ExclusionReason? {
        if excludesApp(bundleID: bundleID) {
            return .blockedApp(bundleID: bundleID)
        }
        if isPrivateWindow(title: windowTitle) {
            return .privateWindow
        }
        if let host = blockedHost(for: url) {
            return .blockedHost(host)
        }
        return nil
    }

    package var hasOwnEntries: Bool {
        let builtIn = Self.defaults
        return !bundleIDs.isSubset(of: builtIn.bundleIDs) || !Set(hosts).isSubset(of: builtIn.hosts)
    }

    static let systemPasswordPrompts: Set<String> = ["com.apple.SecurityAgent"]

    public var effectiveBundleIDs: Set<String> {
        bundleIDs.union(Self.systemPasswordPrompts)
    }

    func excludesApp(bundleID: String) -> Bool {
        coversApp(bundleID: bundleID, helpers: true)
    }

    func coversApp(bundleID: String, helpers: Bool = false) -> Bool {
        let wanted = bundleID.lowercased()
        return effectiveBundleIDs.contains { excluded in
            let lowered = excluded.lowercased()
            if wanted == lowered { return true }
            guard wanted.hasPrefix(lowered + ".") else { return false }
            return wanted.hasPrefix(lowered + ".app.") || wanted.hasPrefix(lowered + ".webapp.")
                || helpers && Self.builtInBundleIDs.contains(lowered)
        }
    }

    private static let builtInBundleIDs = Set(
        defaultBundleIDs.union(systemPasswordPrompts).map { $0.lowercased() }
    )

    package func leavesOutOfVideo(bundleID: String) -> Bool {
        let wanted = bundleID.lowercased()
        return effectiveBundleIDs.contains {
            let excluded = $0.lowercased()
            return wanted == excluded || wanted.hasPrefix(excluded + ".")
        }
    }

    public func isPrivateWindow(title: String) -> Bool {
        guard !recordsPrivateWindows else { return false }
        return PrivateTitleMemo.shared.answer(title: title, markers: privateWindowMarkers) {
            privateWindowMarkers.contains { marker in
                title.localizedCaseInsensitiveContains(marker)
            }
        }
    }

    func blockedHost(for url: String?) -> String? {
        guard let url = url.flatMap(URL.init(string:)),
            let rawHost = url.host(percentEncoded: false) ?? url.host()
        else {
            return nil
        }
        let host = Self.normalized(rawHost)
        return hosts.first { entry in
            let blockedHost = Self.normalizedEntry(entry)
            guard !blockedHost.isEmpty else { return false }
            return host == blockedHost || host.hasSuffix("." + blockedHost)
        }
    }

    static func normalizedEntry(_ entry: String) -> String {
        let bytes = entry.utf8
        let dot = UInt8(ascii: ".")
        if !bytes.isEmpty, bytes.first != dot, bytes.last != dot,
            bytes.allSatisfy({ byte in
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-") || byte == dot
            })
        {
            return entry
        }
        var host = Substring(entry.trimmingCharacters(in: .whitespacesAndNewlines))
        let isPathCharacter: (Character) -> Bool = { "/?#".contains($0) }
        if let scheme = host.range(of: "://"),
            !host[..<scheme.lowerBound].contains(where: isPathCharacter)
        {
            host = host[scheme.upperBound...]
        }
        if let end = host.firstIndex(where: isPathCharacter) {
            host = host[..<end]
        }
        if let at = host.lastIndex(of: "@") {
            host = host[host.index(after: at)...]
        }
        if host.hasPrefix("[") {
            if let close = host.firstIndex(of: "]") {
                host = host[host.index(after: host.startIndex)..<close]
            }
        } else if let colon = host.firstIndex(of: ":") {
            host = host[..<colon]
        }
        host = host.drop(while: { $0 == "*" }).drop(while: { $0 == "." })
        return normalized(String(host))
    }

    private static func normalized(_ host: String) -> String {
        var host = host.lowercased().precomposedStringWithCanonicalMapping
        for fullStop in ["\u{3002}", "\u{FF0E}", "\u{FF61}"] {
            host = host.replacingOccurrences(of: fullStop, with: ".")
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map { label in
            label.allSatisfy(\.isASCII) ? String(label) : "xn--" + punycode(label)
        }
        return labels.joined(separator: ".")
    }

    private static func punycode(_ label: Substring) -> String {
        let base = 36
        let codePoints = label.unicodeScalars.map { Int($0.value) }
        guard codePoints.count <= 63 else {
            return String(label)
        }
        var output = ""
        for scalar in label.unicodeScalars where scalar.isASCII {
            output.unicodeScalars.append(scalar)
        }
        let basicCount = output.unicodeScalars.count
        if basicCount > 0 {
            output += "-"
        }
        var handledCount = basicCount
        var n = 128
        var delta = 0
        var bias = 72
        while handledCount < codePoints.count {
            let next = codePoints.filter { $0 >= n }.min() ?? n
            delta += (next - n) * (handledCount + 1)
            n = next
            for codePoint in codePoints {
                if codePoint < n {
                    delta += 1
                }
                if codePoint == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? 1 : (k >= bias + 26 ? 26 : k - bias)
                        if q < t {
                            break
                        }
                        output.append(punycodeDigit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(punycodeDigit(q))
                    bias = punycodeBias(
                        delta: delta,
                        pointCount: handledCount + 1,
                        isFirst: handledCount == basicCount
                    )
                    delta = 0
                    handledCount += 1
                }
            }
            delta += 1
            n += 1
        }
        return output
    }

    private static func punycodeBias(delta: Int, pointCount: Int, isFirst: Bool) -> Int {
        var delta = isFirst ? delta / 700 : delta / 2
        delta += delta / pointCount
        var k = 0
        while delta > 455 {
            delta /= 35
            k += 36
        }
        return k + (36 * delta) / (delta + 38)
    }

    private static func punycodeDigit(_ digit: Int) -> Character {
        let ascii = digit < 26 ? 97 + digit : 22 + digit
        return Character(Unicode.Scalar(UInt8(ascii)))
    }
}
