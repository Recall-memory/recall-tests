import Foundation
import RecallAudio
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage

nonisolated struct MeetingAccess: Sendable {
    let exclusions: ExclusionList
    let hidden: ShareFilter
    var alwaysBrowsers: Set<String> = []
    var neverBrowsers: Set<String> = []

    func isBrowser(bundleID: String, bundleURL: URL?) -> Bool {
        let id = bundleID.lowercased()
        if alwaysBrowsers.contains(id) { return true }
        return !neverBrowsers.contains(id)
            && BrowserDetection.shared.isBrowser(bundleID: bundleID, bundleURL: bundleURL)
    }

    func hearsZoom(at date: Date = Date()) -> Bool {
        guard let bundleID = MeetingApp.zoom.bundleID else { return false }
        return exclusions.exclusionReason(bundleID: bundleID, windowTitle: "", url: nil) == nil
            && !hidden.hides(bundleID: bundleID, url: nil, at: date, through: date)
    }

    func mayAsk(about bundleID: String, at date: Date = Date()) -> Bool {
        exclusions.exclusionReason(bundleID: bundleID, windowTitle: "", url: nil) == nil
            && !hidden.hides(bundleID: bundleID, url: nil, at: date, through: date)
    }

    func offersMeet(in browser: MeetBrowser, at date: Date = Date()) -> Bool {
        let bundleID = browser.rawValue
        return exclusions.exclusionReason(
            bundleID: bundleID,
            windowTitle: "",
            url: MeetCall.site
        ) == nil && !hidden.hides(bundleID: bundleID, url: MeetCall.site, at: date, through: date)
    }

    func mayRead(windowTitle title: String?) -> Bool {
        guard !exclusions.recordsPrivateWindows else { return true }
        guard let title, !title.isEmpty else { return false }
        return !exclusions.isPrivateWindow(title: title)
    }
}

extension MeetingAccess {
    nonisolated init?(_ context: CaptureContext) {
        guard let hidden = try? CallHideRules.shared.filter(in: context.dataDirectory) else {
            return nil
        }
        self.init(
            exclusions: context.exclusions.current,
            hidden: hidden,
            alwaysBrowsers: Set(context.config.alwaysBrowserBundleIDs.map { $0.lowercased() }),
            neverBrowsers: Set(context.config.neverBrowserBundleIDs.map { $0.lowercased() })
        )
    }

    nonisolated static func leavesOutSound(of app: MeetingApp, in exclusions: ExclusionList)
        -> Bool
    {
        app == .meet && !exclusions.recordsPrivateWindows
    }

    nonisolated static func keepsPrivateWindows(
        in endpoint: MeetingEndpoint,
        asksAnyCall: Bool
    ) -> Bool {
        asksAnyCall && (endpoint.app == .meet || endpoint.source?.isBrowser == true)
    }

    nonisolated static func leavesOutSound(
        of endpoint: MeetingEndpoint,
        in exclusions: ExclusionList
    ) -> Bool {
        guard endpoint.app != .other else { return false }
        return leavesOutSound(of: endpoint.app, in: exclusions)
    }

    nonisolated static func soundSource(of endpoint: MeetingEndpoint, in context: CaptureContext)
        -> String?
    {
        soundSource(of: endpoint, bundleID: endpoint.bundleID, in: context)
    }

    nonisolated static func soundSource(
        of endpoint: MeetingEndpoint,
        bundleID: String?,
        in context: CaptureContext
    ) -> String? {
        guard let bundleID, !leavesOutSound(of: endpoint, in: context.exclusions.current),
            SystemAudioExclusions.processIDs(
                running: [(processID: endpoint.pid, bundleID: bundleID)],
                silenced: context.exclusions.current.effectiveBundleIDs
            ).isEmpty
        else { return nil }
        if endpoint.app == .zoom, MeetingAccess(context)?.hearsZoom() != true { return nil }
        if endpoint.app == .other, MeetingAccess(context)?.mayAsk(about: bundleID) != true {
            return nil
        }
        if endpoint.app == .meet {
            guard let browser = MeetBrowser(rawValue: bundleID),
                MeetingAccess(context)?.offersMeet(in: browser) == true
            else { return nil }
        }
        return bundleID
    }
}
