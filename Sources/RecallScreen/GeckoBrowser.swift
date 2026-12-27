import AppKit
import Darwin

public enum GeckoBrowser {
    static let bundleIDs: Set<String> = [
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "org.mozilla.nightlyunofficial",
        "org.mozilla.seamonkey",
        "org.mozilla.waterfox",
        "org.mozilla.com.zen.browser",
        "org.torproject.torbrowser",
        "org.waterfoxproject.waterfox",
        "app.zen-browser.zen",
        "io.gitlab.librewolf-community.librewolf",
        "net.librewolf.librewolf",
        "net.mullvad.mullvadbrowser",
        "net.waterfox.waterfox",
        "one.ablaze.floorp",
    ]

    static func isListed(bundleID: String) -> Bool {
        bundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    static func hasEngine(contents: URL) -> Bool {
        func holds(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: contents.appending(path: name).path)
        }
        return ["MacOS/XUL", "Frameworks/XUL.framework"].contains(where: holds)
            && !["Resources/app", "Resources/app.asar"].contains(where: holds)
    }

    static func owns(processID: Int32) -> Bool {
        let app = NSRunningApplication(processIdentifier: processID)
        return answer(for: processID, bundleID: app?.bundleIdentifier, bundle: app?.bundleURL)
            ?? mayBeGecko(bundleID: app?.bundleIdentifier)
    }

    public static func isRunning(as processID: Int32, bundleID: String) -> Bool {
        answer(
            for: processID,
            bundleID: bundleID,
            bundle: NSRunningApplication(processIdentifier: processID)?.bundleURL
        ) ?? false
    }

    static func mayBeGecko(bundleID: String?) -> Bool {
        bundleID.map { !BrowserURLReader.isBrowser(bundleID: $0) } ?? true
    }

    static func answer(
        for processID: Int32,
        bundleID: String?,
        bundle: @autoclosure () -> URL?,
        processes: GeckoProcesses = .shared,
        started: (Int32) -> UInt64? = started(_:),
        executable: (Int32) -> URL? = executable(of:)
    ) -> Bool? {
        if let bundleID, isListed(bundleID: bundleID) { return true }
        return processes.answer(for: processID, started: started(processID)) {
            let isThere = { (place: URL) in FileManager.default.fileExists(atPath: place.path) }
            let program = executable(processID)?.resolvingSymlinksInPath()
            let own = program.flatMap { isThere($0) ? $0 : nil }
            let places = [
                program?.deletingLastPathComponent().deletingLastPathComponent(),
                bundle()?.appending(path: "Contents"),
            ]
            .compactMap(\.self)
            .filter(isThere)
            guard !places.isEmpty else { return nil }
            let found = places.contains(where: hasEngine(contents:))
            return (found, found || own != nil)
        }
    }

    private static func executable(of processID: Int32) -> URL? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(processID, &path, UInt32(path.count)) > 0 else { return nil }
        return URL(filePath: String(cString: path))
    }

    static func started(_ processID: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
}

final class GeckoProcesses: @unchecked Sendable {
    static let shared = GeckoProcesses()
    static let mostProcesses = 4_000

    private let lock = NSLock()
    private var answers: [Int32: (started: UInt64, isGecko: Bool)] = [:]

    func answer(for processID: Int32, started: UInt64?, look: () -> (isGecko: Bool, isSure: Bool)?)
        -> Bool?
    {
        guard let started else { return look()?.isGecko }
        if let known = lock.withLock({ answers[processID] }), known.started == started {
            return known.isGecko
        }
        guard let found = look() else { return nil }
        guard found.isSure else { return found.isGecko }
        lock.withLock {
            if answers.count >= Self.mostProcesses { answers = [:] }
            answers[processID] = (started, found.isGecko)
        }
        return found.isGecko
    }
}
