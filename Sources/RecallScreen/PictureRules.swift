import Foundation
import RecallCore

package struct PictureRules: Sendable {
    private let exclusions: ExclusionList
    private let alwaysBrowsers: Set<String>
    private let checks: [String]

    package init(_ exclusions: ExclusionList, config: RecallConfig) {
        self.exclusions = exclusions
        alwaysBrowsers = Set(config.alwaysBrowserBundleIDs.map { $0.lowercased() })
        checks = BrowserDetection.checks(config)
    }

    package func leftOutEverything(
        beside apps: [String],
        browserWindows: Int,
        by rules: RecordedRules?
    ) -> Bool {
        guard let rules, rules.leftOutPrivateWindows(as: exclusions, checks: checks) else {
            return false
        }
        guard browserWindows > 0 || apps.contains(where: isBrowser) else { return true }
        return rules.leftOutSites(of: exclusions)
    }

    private func isBrowser(_ bundleID: String) -> Bool {
        BrowserURLReader.isBrowser(bundleID: bundleID)
            || alwaysBrowsers.contains(bundleID.lowercased())
    }
}
