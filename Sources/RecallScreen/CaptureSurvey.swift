import AppKit
import Foundation
import RecallCore
import ScreenCaptureKit

struct CaptureSurvey: Sendable {
    var exclusions: ExclusionList
    var unreadAddress: UnreadAddressPolicy = .leaveOut
    var recordingEvidence = false
    var detection: BrowserDetection = .shared
    var addresses = BrowserWindowAddresses()
    var records = WindowRecords()
    var family = LeftOutFamily()
    var ownProcessID: Int32 = ProcessInfo.processInfo.processIdentifier
    var processBundleID: String? = Bundle.main.bundleIdentifier

    var ownBundleID: String {
        guard let processBundleID, !processBundleID.isEmpty else {
            return AccessibilityReader.recallBundleID
        }
        return processBundleID
    }

    func take(
        phase: (String) -> Void = { _ in }
    ) async throws -> (SCShareableContent, CaptureFilterPlan) {
        phase("window list")
        let content = try await SCShareableContent.everything()
        phase("reading windows")
        return (content, plan(of: content))
    }

    func plan(of content: SCShareableContent) -> CaptureFilterPlan {
        let apps = content.screenApps(detection: detection)
        let windows = content.screenWindows()
        guard unreadAddress != .saveEveryWindow else {
            return everyWindowPlan(apps: apps, windows: windows)
        }
        let deadline = ContinuousClock.now + addresses.budget
        let titleReads = WindowTitleReads.recorded(
            windows: windows,
            processIDs: titledProcessIDs(apps: apps),
            records: records,
            deadline: min(deadline, ContinuousClock.now + WindowTitleReads.budget)
        )
        let reads = addresses.recordedReads(
            windows: windows,
            browserPIDs: Set(apps.filter(\.isBrowser).map(\.processID)),
            records: records,
            deadline: deadline
        )
        return CaptureFilterPlan.make(
            apps: apps,
            windows: windows,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            browserReads: reads,
            titleReads: titleReads,
            unreadAddress: unreadAddress,
            recordingEvidence: recordingEvidence
        )
    }

    func everyWindowPlan(
        apps: [ScreenApp],
        windows: [ScreenWindow],
        isGecko: ((ScreenApp) -> Bool?)? = nil
    ) -> CaptureFilterPlan {
        let apps = family.living(apps)
        let isGecko = isGecko ?? { Self.isGecko($0, detection: detection) }
        let answers = apps.map { (processID: $0.processID, isGecko: isGecko($0)) }
        let gecko = Set(answers.filter { $0.isGecko == true }.map(\.processID))
        let unsure = Set(answers.filter { $0.isGecko == nil }.map(\.processID))
        let list = exclusions.effectiveBundleIDs
        let bundles = list.map { $0.lowercased() }
        var reasons: [Int32: String] = [:]
        let unseen = family.unseen(besides: apps)
        let hidden = Set(unseen.filter { isGecko($0) == true }.map(\.processID))
        for app in apps + unseen {
            if let reason = reason(app, list: bundles, isGecko: gecko.union(hidden)) {
                reasons[app.processID] = reason
            }
        }
        let known = CaptureFilterPlan.leftOut(
            apps: apps,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            also: gecko.union(reasons.keys)
        )
        let remembered = family.all(
            among: apps,
            from: reasons,
            unsure: unsure,
            following: list
        )
        return CaptureFilterPlan.make(
            apps: apps,
            windows: windows,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            unreadAddress: .saveEveryWindow,
            recordingEvidence: recordingEvidence,
            geckoProcessIDs: gecko.union(unsure),
            leftOutFamily: remembered.union(known)
        )
    }

    private func reason(_ app: ScreenApp, list: [String], isGecko: Set<Int32>) -> String? {
        let staysOut =
            app.processID == ownProcessID || isGecko.contains(app.processID)
            || GeckoBrowser.isListed(bundleID: app.bundleID)
            || LeftOutFamily.isSystemDialog(bundleID: app.bundleID)
            || CaptureFilterPlan.belongs(
                bundleID: app.bundleID,
                toAnyOf: [ownBundleID.lowercased()]
            )
        if staysOut { return LeftOutFamily.always }
        guard CaptureFilterPlan.belongs(bundleID: app.bundleID, toAnyOf: list) else { return nil }
        return app.bundleID.lowercased()
    }

    static func mayBeGecko(_ app: ScreenApp, detection: BrowserDetection = .shared) -> Bool {
        isGecko(app, detection: detection) != false
    }

    static func isGecko(_ app: ScreenApp, detection: BrowserDetection = .shared) -> Bool? {
        if GeckoBrowser.isListed(bundleID: app.bundleID) { return true }
        let answer = GeckoBrowser.answer(
            for: app.processID,
            bundleID: app.bundleID,
            bundle: NSRunningApplication(processIdentifier: app.processID)?.bundleURL
        )
        return isGecko(app, engine: answer, detection: detection)
    }

    static func isGecko(
        _ app: ScreenApp,
        engine answer: Bool?,
        detection: BrowserDetection = .shared
    ) -> Bool? {
        if !app.isBrowser, detection.isNeverBrowser(bundleID: app.bundleID) { return false }
        return answer ?? (GeckoBrowser.mayBeGecko(bundleID: app.bundleID) ? nil : false)
    }

    func titledProcessIDs(apps: [ScreenApp]) -> Set<Int32> {
        guard !exclusions.recordsPrivateWindows else { return [] }
        let leftOut = CaptureFilterPlan.leftOut(
            apps: apps,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID
        )
        return Set(
            apps.filter { !$0.isBrowser && !leftOut.contains($0.processID) }.map(\.processID)
        )
    }
}
