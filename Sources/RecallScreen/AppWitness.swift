import Foundation
import RecallCore

final class AppWitness: @unchecked Sendable {
    static let bracket: Duration = .seconds(2)

    private struct Listing {
        var at: ContinuousClock.Instant
        var admitted: CaptureGate.Admitted
    }

    private struct Streamed {
        var shows: Set<Int32>
        var lagging: Set<Int32> = []
        var lagUntil: ContinuousClock.Instant?

        func processIDs(at time: ContinuousClock.Instant) -> Set<Int32> {
            guard let lagUntil, time < lagUntil else { return shows }
            return shows.union(lagging)
        }
    }

    private let lock = NSLock()
    private var last: [UInt32: Listing] = [:]
    private var streamed: [UInt32: Streamed] = [:]
    private var names: [Int32: Set<String>] = [:]
    private var browsers: Set<Int32> = []

    func apps(
        for admitted: CaptureGate.Admitted,
        displayID: UInt32,
        from start: ContinuousClock.Instant,
        listedAt time: ContinuousClock.Instant
    ) -> VisibleApps? {
        let (before, shown) = lock.withLock {
            let before = last[displayID]
            last[displayID] = Listing(at: time, admitted: admitted)
            return (before, streamed[displayID]?.processIDs(at: min(start, time)))
        }
        guard let before, let shown, before.at <= min(start, time),
            time - before.at <= Self.bracket
        else { return nil }
        return Self.apps(in: [before.admitted, admitted], streamShows: shown)
    }

    func hasListing(_ displayID: UInt32, by time: ContinuousClock.Instant) -> Bool {
        lock.withLock { last[displayID].map { $0.at <= time } ?? false }
    }

    func streamable(
        displayID: UInt32,
        at start: ContinuousClock.Instant,
        exact: VisibleApps
    ) -> VisibleApps? {
        let (shown, names, browsers) = lock.withLock {
            (streamed[displayID]?.processIDs(at: start), self.names, self.browsers)
        }
        guard let shown else { return nil }
        return Self.streamable(shown, names: names, browsers: browsers, exact: exact)
    }

    func seen(
        by admitted: CaptureGate.Admitted,
        displayID: UInt32,
        at start: ContinuousClock.Instant,
        exact: VisibleApps?,
        isComplete: Bool
    ) -> (apps: VisibleApps?, processIDs: Set<Int32>, inWindows: Set<String>) {
        let (shown, names, browsers) = lock.withLock {
            (self.streamed[displayID]?.processIDs(at: start) ?? [], self.names, self.browsers)
        }
        let listed = Set(admitted.windows.map(\.processID))
        let inWindows = Set(exact?.bundleIDs ?? []).union(
            listed.compactMap { admitted.bundleIDs[$0] }
        )
        let streamed = shown.reduce(into: Set<String>()) { $0.formUnion(names[$1] ?? []) }
        let mayHoldBrowser =
            !isComplete || !listed.isDisjoint(with: admitted.browserProcessIDs)
            || !shown.isDisjoint(with: browsers)
        let apps = VisibleApps.fitting(
            first: inWindows,
            then: streamed,
            browserWindows: max(exact?.browserWindows ?? 0, mayHoldBrowser ? 1 : 0)
        )
        return (apps, shown.union(listed), inWindows)
    }

    func learn(_ plan: CaptureFilterPlan) {
        lock.withLock { remember(plan) }
    }

    func streamMayShow(_ plan: CaptureFilterPlan, on displayID: UInt32) {
        lock.withLock {
            remember(plan)
            _ = streamed[displayID]?.shows.formUnion(plan.streamProcessIDs)
        }
    }

    func streamShows(
        _ plan: CaptureFilterPlan,
        on displayIDs: [UInt32],
        since time: ContinuousClock.Instant?
    ) {
        let processIDs = plan.streamProcessIDs
        lock.withLock {
            remember(plan)
            for displayID in displayIDs {
                guard let time, let before = streamed[displayID] else {
                    streamed[displayID] = Streamed(shows: processIDs)
                    continue
                }
                streamed[displayID] = Streamed(
                    shows: processIDs,
                    lagging: before.processIDs(at: time),
                    lagUntil: time + FrameHold<ScreenFrame>.settle
                )
            }
        }
    }

    func forget(_ displayID: UInt32) {
        lock.withLock { last[displayID] = nil }
    }

    func reset() {
        lock.withLock {
            last = [:]
            streamed = [:]
            names = [:]
            browsers = []
        }
    }

    private func remember(_ plan: CaptureFilterPlan) {
        for (processID, bundleID) in plan.bundleIDs {
            if plan.unnamedBackgroundProcesses.contains(processID),
                names[processID] == nil || names[processID] == [WindowServerProcess.bundleID]
            {
                continue
            }
            if bundleID == WindowServerProcess.bundleID, names[processID] == [""] {
                names[processID] = nil
            }
            names[processID, default: []].insert(bundleID)
        }
        browsers.formUnion(plan.browserProcessIDs)
    }

    static func streamable(
        _ shown: Set<Int32>,
        names: [Int32: Set<String>],
        browsers: Set<Int32>,
        exact: VisibleApps
    ) -> VisibleApps? {
        var bundleIDs = Set(exact.bundleIDs)
        for processID in shown {
            guard let named = names[processID], !named.isEmpty, !named.contains("") else {
                return nil
            }
            bundleIDs.formUnion(named)
        }
        guard !bundleIDs.isEmpty, bundleIDs.count <= CoverageLimits.maxVisibleApps else {
            return nil
        }
        let anyBrowser = !shown.isDisjoint(with: browsers)
        return VisibleApps(
            bundleIDs: bundleIDs.sorted(),
            browserWindows: max(exact.browserWindows, anyBrowser ? 1 : 0)
        )
    }

    static func apps(in listings: [CaptureGate.Admitted], streamShows: Set<Int32>)
        -> VisibleApps?
    {
        var bundleIDs: Set<String> = []
        var browserWindows: Set<UInt32> = []
        for listing in listings {
            guard listing.outsidePlan.isDisjoint(with: streamShows) else { return nil }
            for window in listing.windows {
                guard let bundleID = listing.bundleIDs[window.processID], !bundleID.isEmpty
                else { return nil }
                bundleIDs.insert(bundleID)
                if listing.browserProcessIDs.contains(window.processID) {
                    browserWindows.insert(window.windowID)
                }
            }
        }
        guard !bundleIDs.isEmpty, bundleIDs.count <= CoverageLimits.maxVisibleApps else {
            return nil
        }
        return VisibleApps(bundleIDs: bundleIDs.sorted(), browserWindows: browserWindows.count)
    }
}
