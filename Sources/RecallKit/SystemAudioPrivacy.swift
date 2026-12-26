import RecallAudio
import RecallCore
import RecallScreen

public enum SystemAudioPrivacy {
    public static func silence(
        exclusions: ExclusionList,
        browser: CallBrowser? = nil,
        memory: WindowRecords? = nil,
        detection: BrowserDetection = .shared
    ) async -> AudioSilence {
        silence(
            from: await AudioPrivacySurvey.current(
                exclusions: exclusions,
                browser: browser,
                memory: memory,
                detection: detection
            ),
            endsCall: browser != nil
        )
    }

    static func silence(from privacy: AudioPrivacy, endsCall: Bool = false) -> AudioSilence {
        var whilePlaying: [PlaybackSilence] = []
        var covered = Set<AudioDoubt>()
        var unhandled = Set<AudioDoubt>()
        for browser in privacy.browsers {
            let mappable =
                !endsCall
                && PlaybackMapping.isMappable(browserBundleID: browser.bundleID)
                && browser.doubts.allSatisfy { $0.situation != nil }
            guard mappable else {
                unhandled.formUnion(browser.doubts)
                continue
            }
            covered.formUnion(browser.doubts)
            whilePlaying.append(
                PlaybackSilence(
                    processID: browser.processID,
                    bundleID: browser.bundleID,
                    name: browser.name,
                    situation: browser.situation,
                    fallback: AudioPrivacy(excludedBundleIDs: [], doubts: browser.doubts).reason
                        ?? "privacy"
                )
            )
        }
        let unhandledApps = Set(
            unhandled.compactMap { doubt -> String? in
                guard case .unreadWindow(let app) = doubt else { return nil }
                return app
            }
        )
        let coveredApps = Set(whilePlaying.map(\.name)).subtracting(unhandledApps)
        let kept = Set(privacy.doubts).subtracting(covered).union(unhandled).sorted()
        let seen = Set(privacy.browsers.filter { !isUnreadOnly($0.doubts) }.map(\.bundleID))
        return AudioSilence(
            bundleIDs: privacy.excludedBundleIDs,
            everything: !kept.isEmpty,
            reason: AudioPrivacy(excludedBundleIDs: [], doubts: kept).reason,
            details: privacy.unreadWindows.map {
                $0.line(silencesEverything: !coveredApps.contains($0.app))
            },
            whilePlaying: whilePlaying,
            findings: privacy.findings,
            unreadOnly: Set(privacy.browsers.map(\.bundleID)).subtracting(seen),
            everySoundUnreadOnly: isUnreadOnly(kept),
            wasNotChecked: endsCall && privacy.doubts.contains(.noWindowList),
            isBlockedSite: endsCall
                && kept.contains {
                    if case .blockedSite = $0 { true } else { false }
                }
        )
    }

    private static func isUnreadOnly(_ doubts: [AudioDoubt]) -> Bool {
        !doubts.isEmpty
            && doubts.allSatisfy {
                if case .unreadWindow = $0 { true } else { false }
            }
    }
}
