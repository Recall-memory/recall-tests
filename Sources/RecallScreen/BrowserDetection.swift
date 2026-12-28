import AppKit
import Foundation
import RecallCore

public enum AppKind: Equatable, Sendable {
    case browser
    case embedsChromium
    case other
}

public enum BundleEngine: Equatable, Sendable {
    case chromiumBrowser
    case geckoBrowser
    case webHandler
    case embeddedChromium
    case other

    var kind: AppKind {
        switch self {
        case .chromiumBrowser, .geckoBrowser, .webHandler: .browser
        case .embeddedChromium: .embedsChromium
        case .other: .other
        }
    }
}

public final class BrowserDetection: @unchecked Sendable {
    public static let shared = BrowserDetection()

    static let notBrowsers: Set<String> = ["org.mozilla.thunderbird"]
    private static let version = 3

    package static func checks(_ config: RecallConfig) -> [String] {
        let groups: [[String]] = [
            Array(BrowserURLReader.browserBundleIDs), BrowserURLReader.browserBundleIDPrefixes,
            Array(ScreenPrivacy.alwaysPrivateBundleIDs), Array(notBrowsers),
            Array(GeckoBrowser.bundleIDs),
            Array(BundleInspection.webSchemes),
            [
                BundleInspection.chromiumMarker, BundleInspection.electronFramework,
                BundleInspection.embeddedFramework,
            ],
            config.alwaysBrowserBundleIDs.map { $0.lowercased() },
            config.neverBrowserBundleIDs.map { $0.lowercased() },
        ]
        return ["\(version)"] + groups.map { Set($0).sorted().joined(separator: " ") }
    }

    private let alwaysBrowsers: Set<String>
    private let neverBrowsers: Set<String>
    private let lock = NSLock()
    private var engines: [String: BundleEngine] = [:]
    private var processKinds: [String: AppKind] = [:]
    private let inspect: @Sendable (URL) -> BundleEngine
    private let locate: @Sendable (Int32) -> URL?
    private let isGecko: @Sendable (Int32, String) -> Bool

    public init(
        alwaysBrowserBundleIDs: [String] = [],
        neverBrowserBundleIDs: [String] = [],
        inspect: @escaping @Sendable (URL) -> BundleEngine = BundleInspection.engine(ofBundleAt:),
        locate: @escaping @Sendable (Int32) -> URL? = {
            NSRunningApplication(processIdentifier: $0)?.bundleURL
        },
        isGecko: @escaping @Sendable (Int32, String) -> Bool = {
            GeckoBrowser.isRunning(as: $0, bundleID: $1)
        }
    ) {
        alwaysBrowsers = Set(alwaysBrowserBundleIDs.map { $0.lowercased() })
        neverBrowsers = Set(neverBrowserBundleIDs.map { $0.lowercased() })
        self.inspect = inspect
        self.locate = locate
        self.isGecko = isGecko
    }

    public convenience init(config: RecallConfig) {
        self.init(
            alwaysBrowserBundleIDs: config.alwaysBrowserBundleIDs,
            neverBrowserBundleIDs: config.neverBrowserBundleIDs
        )
    }

    private func configuredKind(bundleID: String) -> AppKind? {
        if ScreenPrivacy.isAlwaysPrivate(bundleID: bundleID)
            || alwaysBrowsers.contains(bundleID.lowercased())
        {
            return .browser
        }
        return neverBrowsers.contains(bundleID.lowercased()) ? .other : nil
    }

    func isNeverBrowser(bundleID: String) -> Bool {
        configuredKind(bundleID: bundleID) == .other
            || Self.notBrowsers.contains(bundleID.lowercased())
    }

    func needsPrivateTitleCheck(bundleID: String, exclusions: ExclusionList) -> Bool {
        guard !exclusions.recordsPrivateWindows, configuredKind(bundleID: bundleID) == .other
        else { return false }
        return !CaptureFilterPlan.belongs(
            bundleID: bundleID,
            toAnyOf: exclusions.effectiveBundleIDs.map { $0.lowercased() }
        )
    }

    public func isDetectedOnly(bundleID: String, bundleURL: URL?) -> Bool {
        configuredKind(bundleID: bundleID) == nil && !Self.isListed(bundleID: bundleID)
            && !GeckoBrowser.isListed(bundleID: bundleID)
            && isBrowser(bundleID: bundleID, bundleURL: bundleURL)
    }

    public func statusLines() -> [String] {
        statusLines(
            applications: NSWorkspace.shared.runningApplications.compactMap { app in
                guard let bundleID = app.bundleIdentifier else { return nil }
                return (bundleID, app.localizedName ?? bundleID, app.bundleURL)
            }
        )
    }

    public func statusLines(
        applications: [(bundleID: String, name: String, bundleURL: URL?)]
    ) -> [String] {
        let lines: [String] = applications.compactMap { app in
            guard isDetectedOnly(bundleID: app.bundleID, bundleURL: app.bundleURL) else {
                return nil
            }
            return "Detected browser: \(app.name) (\(app.bundleID)). "
                + (engine(bundleID: app.bundleID, bundleURL: app.bundleURL) == .geckoBrowser
                    ? "Windows are left out because it's built on Firefox. "
                    : "Windows are left out until their addresses can be read. ")
                + "Set neverBrowserBundleIDs if this is not a browser."
        }
        return Set(lines).sorted()
    }

    public static func isListed(bundleID: String) -> Bool {
        BrowserURLReader.isBrowser(bundleID: bundleID)
            || ScreenPrivacy.isAlwaysPrivate(bundleID: bundleID)
    }

    public func kind(bundleID: String, bundleURL: URL?) -> AppKind {
        if let kind = configuredKind(bundleID: bundleID) { return kind }
        if Self.isListed(bundleID: bundleID) { return .browser }
        let kind = engine(bundleID: bundleID, bundleURL: bundleURL).kind
        if kind == .browser, Self.notBrowsers.contains(bundleID.lowercased()) {
            return .other
        }
        return kind
    }

    public func kind(processID: Int32, bundleID: String) -> AppKind {
        if let kind = configuredKind(bundleID: bundleID) { return kind }
        if Self.isListed(bundleID: bundleID) { return .browser }
        let key = "\(processID)\n\(bundleID)"
        if let known = lock.withLock({ processKinds[key] }) { return known }
        guard let url = locate(processID) else { return kind(bundleID: bundleID, bundleURL: nil) }
        let found = kind(bundleID: bundleID, bundleURL: url)
        lock.withLock { processKinds[key] = found }
        return found
    }

    func screenKind(processID: Int32, bundleID: String) -> AppKind {
        if GeckoBrowser.isListed(bundleID: bundleID) { return .browser }
        let mayAsk =
            configuredKind(bundleID: bundleID) == nil && !Self.isListed(bundleID: bundleID)
            && !Self.notBrowsers.contains(bundleID.lowercased())
        if mayAsk, isGecko(processID, bundleID) { return .browser }
        return kind(processID: processID, bundleID: bundleID)
    }

    public func isBrowser(bundleID: String, bundleURL: URL?) -> Bool {
        kind(bundleID: bundleID, bundleURL: bundleURL) == .browser
    }

    func engine(bundleID: String, bundleURL: URL?) -> BundleEngine {
        guard let bundleURL else { return .other }
        let key = [
            bundleID.lowercased(), bundleURL.standardizedFileURL.path, Self.stamp(of: bundleURL),
        ]
        .joined(separator: "\n")
        if let known = lock.withLock({ engines[key] }) { return known }
        let found = inspect(bundleURL)
        lock.withLock { engines[key] = found }
        return found
    }
}

extension BrowserDetection {
    static func stamp(of bundleURL: URL) -> String {
        let plist = bundleURL.appending(path: "Contents/Info.plist")
        let changed = try? plist.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate
        return changed.map { String($0.timeIntervalSinceReferenceDate) } ?? ""
    }
}

public enum BundleInspection {
    static let chromiumMarker = "chrome_100_percent.pak"
    static let electronFramework = "Electron Framework.framework"
    static let embeddedFramework = "Chromium Embedded Framework.framework"
    static let webSchemes: Set<String> = ["http", "https"]

    @Sendable public static func engine(ofBundleAt url: URL) -> BundleEngine {
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        let frameworks = contents.appending(path: "Frameworks", directoryHint: .isDirectory)
        let resources = contents.appending(path: "Resources", directoryHint: .isDirectory)
        let files = FileManager.default
        let names = (try? files.contentsOfDirectory(atPath: frameworks.path)) ?? []
        if names.contains(electronFramework) || names.contains(embeddedFramework)
            || files.fileExists(atPath: resources.appending(path: "app.asar").path)
            || files.fileExists(atPath: resources.appending(path: "app").path)
        {
            return .embeddedChromium
        }
        if GeckoBrowser.hasEngine(contents: contents) { return .geckoBrowser }
        let chromium = names.filter { $0.hasSuffix(".framework") }.contains { name in
            let framework = frameworks.appending(path: name, directoryHint: .isDirectory)
            return ["Resources", "Versions/Current/Resources"].contains { folder in
                files.fileExists(
                    atPath: framework.appending(path: folder).appending(path: chromiumMarker).path
                )
            }
        }
        if chromium { return .chromiumBrowser }
        return handlesWebAddresses(contents: contents) ? .webHandler : .other
    }

    static func handlesWebAddresses(contents: URL) -> Bool {
        guard let data = try? Data(contentsOf: contents.appending(path: "Info.plist")),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
            let types = plist["CFBundleURLTypes"] as? [[String: Any]]
        else { return false }
        return types.contains { type in
            let schemes = type["CFBundleURLSchemes"] as? [String] ?? []
            return schemes.contains { webSchemes.contains($0.lowercased()) }
        }
    }
}
