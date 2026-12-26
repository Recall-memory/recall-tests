import CoreGraphics
import Foundation

public final class WindowRecords: @unchecked Sendable {
    struct Record: Equatable, Sendable {
        var windowTitle: String
        var frame: CGRect
        var accessibilityTitles: [String]
        var page: WindowRead?
        var readAt: ContinuousClock.Instant
        var triedIn = 0
    }

    static let refreshesPerSurvey = 2

    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private var records: [UInt32: Record] = [:]
    private var strays: [Int32: [String]] = [:]
    private var lastTried: [Int32: Int] = [:]
    private var surveys = 0
    private var missed: Set<UInt32> = []

    public convenience init() {
        self.init(now: { ContinuousClock.now })
    }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    var count: Int { lock.withLock { records.count } }

    func record(of windowID: UInt32) -> Record? {
        lock.withLock { records[windowID] }
    }

    func forget() {
        lock.withLock {
            records = [:]
            strays = [:]
            lastTried = [:]
        }
    }

    func titleReads(
        windows: [ScreenWindow],
        processIDs: Set<Int32>,
        inTime: () -> Bool,
        candidates: (Int32) -> [WindowTitle]?
    ) -> WindowTitleReads {
        lock.withLock {
            begin(windows)
            let wanted = windows.filter {
                processIDs.contains($0.processID) && $0.isNormalOnScreen
            }
            for (app, _) in chosen(from: wanted) {
                guard inTime() else { break }
                lastTried[app] = surveys
                let mine = wanted.filter { $0.processID == app }
                guard let found = candidates(app) else {
                    tried(mine)
                    continue
                }
                let paired = WindowTitleReads.pair(mine, with: found)
                for window in mine {
                    let titles = paired.titles[window.windowID] ?? []
                    keep(window, titles: titles, page: nil, positive: !titles.isEmpty)
                }
                strays[app] = paired.stray.isEmpty ? nil : paired.stray
            }
            var reads = WindowTitleReads()
            for window in wanted {
                if let record = valid(window), !record.accessibilityTitles.isEmpty {
                    reads.titles[window.windowID] = record.accessibilityTitles
                } else {
                    reads.unread.insert(window.windowID)
                }
                if let stray = strays[window.processID] {
                    reads.strayTitles[window.processID] = stray
                }
            }
            return reads
        }
    }

    func browserReads<Source: WindowAddressSource>(
        windows: [ScreenWindow],
        browserPIDs: Set<Int32>,
        inTime: () -> Bool,
        candidates: (Int32) -> [Source]
    ) -> BrowserWindowReads {
        lock.withLock {
            begin(windows)
            let browserWindows = windows.filter { browserPIDs.contains($0.processID) }
            let wanted = browserWindows.filter { $0.isOnScreen && $0.mayShowAPage }
            var reads = BrowserWindowReads()
            var timedOut = false
            reading: for (app, picked) in chosen(from: wanted) {
                guard inTime() else {
                    timedOut = true
                    break
                }
                lastTried[app] = surveys
                let found = candidates(app)
                for window in picked {
                    guard inTime() else {
                        timedOut = true
                        break reading
                    }
                    let (read, facts) = BrowserWindowAddresses.examine(
                        window,
                        among: found,
                        alongside: browserWindows
                    )
                    let page = read.flatMap { $0 == .unreadable ? nil : $0 }
                    if page == nil {
                        reads.videoReadFailures[window.windowID] = facts.videoReadFailure
                    }
                    reads.unreadAddressTitles[window.windowID] = facts.unreadAddressTitle(of: read)
                    keep(
                        window,
                        titles: facts.accessibilityTitles ?? [],
                        page: page,
                        positive: page != nil
                    )
                }
            }
            for window in browserWindows {
                guard let record = valid(window), let page = record.page else {
                    reads.unreadable.insert(window.windowID)
                    if timedOut, window.isOnScreen, window.mayShowAPage,
                        reads.videoReadFailures[window.windowID] == nil
                    {
                        reads.videoReadFailures[window.windowID] = "window survey timed out"
                    }
                    continue
                }
                reads.fill(window.windowID, with: page, titles: record.accessibilityTitles)
            }
            return reads
        }
    }

    public func addMissing(from other: WindowRecords) {
        let known = other.lock.withLock { other.records }
        lock.withLock { records.merge(known) { $0.readAt >= $1.readAt ? $0 : $1 } }
    }

    func readingOrder(_ windows: [ScreenWindow]) -> [ScreenWindow] {
        let missed = lock.withLock { self.missed }
        return windows.filter { missed.contains($0.windowID) }
            + windows.filter { !missed.contains($0.windowID) }
    }

    func remember(missedIn reads: BrowserWindowReads) {
        let late = Set(reads.facts.filter(\.value.outOfTime).keys)
        lock.withLock { missed = late }
    }

    func recall(_ fresh: BrowserWindowReads, windows: [ScreenWindow]) -> BrowserWindowReads {
        lock.withLock {
            let listed = Set(windows.map(\.windowID))
            records = records.filter { listed.contains($0.key) }
            var reads = fresh
            for window in windows {
                if let page = fresh.page(of: window.windowID) {
                    let titles = fresh.accessibilityTitles[window.windowID] ?? []
                    let titled = !titles.isEmpty && !titles.contains(where: \.isEmpty)
                    records[window.windowID] =
                        titled
                        ? Record(
                            windowTitle: window.title,
                            frame: window.frame,
                            accessibilityTitles: titles,
                            page: page,
                            readAt: now()
                        ) : nil
                    continue
                }
                guard !window.isOnScreen else {
                    records[window.windowID] = nil
                    continue
                }
                guard let kept = records[window.windowID], let page = kept.page else { continue }
                guard !window.title.isEmpty, kept.windowTitle == window.title else {
                    records[window.windowID] = nil
                    continue
                }
                reads.unreadable.remove(window.windowID)
                reads.fill(window.windowID, with: page, titles: kept.accessibilityTitles)
            }
            return reads
        }
    }

    private func begin(_ windows: [ScreenWindow]) {
        surveys += 1
        let listed = Set(windows.map(\.windowID))
        let apps = Set(windows.map(\.processID))
        records = records.filter { listed.contains($0.key) }
        strays = strays.filter { apps.contains($0.key) }
        lastTried = lastTried.filter { apps.contains($0.key) }
    }

    private func valid(_ window: ScreenWindow) -> Record? {
        guard let record = records[window.windowID], record.windowTitle == window.title else {
            return nil
        }
        return record
    }

    private func isDue(_ window: ScreenWindow) -> Bool {
        guard let record = valid(window) else { return true }
        return !BrowserWindowAddresses.isSamePlace(record.frame, window.frame)
    }

    private func chosen(from wanted: [ScreenWindow]) -> [(Int32, [ScreenWindow])] {
        let due = wanted.filter(isDue)
        let settled = wanted.filter { !isDue($0) }
        let oldest = settled.sorted { one, other in
            let first = records[one.windowID]?.triedIn ?? 0
            let second = records[other.windowID]?.triedIn ?? 0
            return first == second ? one.windowID < other.windowID : first < second
        }
        let refreshed = oldest.first.map { first in
            oldest.filter { $0.processID == first.processID }.prefix(Self.refreshesPerSurvey)
        }
        let picked = due + (refreshed ?? [])
        let apps = Set(picked.map(\.processID)).sorted { one, other in
            let first = lastTried[one] ?? 0
            let second = lastTried[other] ?? 0
            return first == second ? one < other : first < second
        }
        return apps.map { app in (app, picked.filter { $0.processID == app }) }
    }

    private func tried(_ windows: [ScreenWindow]) {
        for window in windows where records[window.windowID] != nil {
            records[window.windowID]?.triedIn = surveys
        }
    }

    private func keep(_ window: ScreenWindow, titles: [String], page: WindowRead?, positive: Bool) {
        guard positive else {
            records[window.windowID] = nil
            return
        }
        records[window.windowID] = Record(
            windowTitle: window.title,
            frame: window.frame,
            accessibilityTitles: titles,
            page: page,
            readAt: now(),
            triedIn: surveys
        )
    }
}
