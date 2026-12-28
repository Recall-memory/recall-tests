import AppKit
import Darwin
import RecallCore

struct RunningApp: Equatable, Sendable {
    var processID: Int32
    var bundleID: String
    var insideBundleIDs: Set<String>? = []

    var allBundleIDs: Set<String> {
        (insideBundleIDs ?? []).union([bundleID]).filter { !$0.isEmpty }
    }
}

final class AppPresence: @unchecked Sendable {
    typealias Instant = ContinuousClock.Instant
    typealias Reader = @Sendable (@escaping @Sendable (Reading?) -> Void) -> Void
    typealias Trace = @Sendable (Int32) -> Set<String>?
    typealias Life = @Sendable (Int32) -> Bool
    typealias Stamp = @Sendable (Int32) -> ProgramStamp?
    typealias Parents = @Sendable (Int32) -> [Int32]
    typealias Programs = @Sendable () -> [Int32: Int32]?

    private struct Look {
        var at: Instant
        var program: ProgramStamp?
    }

    static let settle: Duration = .seconds(5)
    static let longestGap: Duration = .seconds(6)
    static let mostGone = 4_096
    static let memory: Duration = .seconds(60)
    static let promptAnswer: Duration = .milliseconds(200)
    static let startedPause: Duration = .milliseconds(1_500)
    static let longestLookup: Duration = .milliseconds(250)
    static let longestLookupPerPicture: Duration = .milliseconds(50)

    struct Reading: Equatable, Sendable {
        var apps: [RunningApp]
        var ownWindowShown = false
        var approvedWindowShown = false
    }

    struct Survey {
        var apps: [ScreenApp]
        var windows: [ScreenWindow]
        var exceptedWindowIDs: Set<UInt32>
        var browserReads: BrowserWindowReads
        var titleReads: WindowTitleReads
    }

    enum Known: Equatable, Sendable {
        case apps(Set<String>)
        case refused(ShareRefusal)
    }

    private struct Sighting {
        var askedAt: Instant
        var answeredAt: Instant
        var known: Known
        var isComplete: Bool
        var approvedWindowShown = false
        var processesShown: Set<Int32> = []
    }

    private let lock = NSLock()
    private var running: [Sighting] = []
    private var surveys: [Sighting] = []
    private var barred: Set<UInt32> = []
    private var enclosing: [Int32: (bundleIDs: Set<String>, at: Instant)] = [:]
    private var traced: [Int32: Look] = [:]
    private var gone: [Int32: Instant] = [:]
    private var lookedForStarted: Instant?
    private let protected: ExclusionList
    private let excluded: [String]
    private let ownProcessID: Int32
    private let ownBundleID: String
    private let read: Reader
    private let trace: Trace
    private let stamp: Stamp
    private let isAlive: Life
    private let parents: Parents
    private let programs: Programs
    private let leftOutPrograms: LeftOutPrograms
    let refusesAll: Bool
    private let now: @Sendable () -> Instant

    init(
        exclusions: ExclusionList,
        ownProcessID: Int32,
        ownBundleID: String,
        read: @escaping Reader = AppPresence.live,
        trace: @escaping Trace = { _ in [] },
        stamp: @escaping Stamp = { _ in nil },
        isAlive: @escaping Life = { _ in true },
        parents: @escaping Parents,
        programs: @escaping Programs,
        leftOutPrograms: LeftOutPrograms = LeftOutPrograms(),
        refusesAll: Bool = false,
        now: @escaping @Sendable () -> Instant = { .now }
    ) {
        var protected = exclusions
        protected.recordsPrivateWindows = false
        self.protected = protected
        excluded = exclusions.effectiveBundleIDs.map { $0.lowercased() }
        self.ownProcessID = ownProcessID
        self.ownBundleID = ownBundleID.lowercased()
        self.read = read
        self.trace = trace
        self.stamp = stamp
        self.isAlive = isAlive
        self.parents = parents
        self.programs = programs
        self.leftOutPrograms = leftOutPrograms
        self.refusesAll = refusesAll
        self.now = now
    }

    func look() {
        guard !refusesAll else { return }
        let asked = now()
        read { [weak self] reading in self?.saw(reading, askedAt: asked) }
    }

    func lostTrack() {
        guard !refusesAll else { return }
        record(.refused(.lostTrack), askedAt: nil, in: \.running)
        record(.refused(.lostTrack), askedAt: nil, in: \.surveys)
    }

    private func remember(_ apps: [RunningApp]) {
        leftOutPrograms.add(
            apps.reduce(into: [Int32: LeftOutPrograms.Found]()) { found, app in
                let names = (app.insideBundleIDs ?? []).filter { isExcluded($0) }
                guard !names.isEmpty else { return }
                found[app.processID] = LeftOutPrograms.Found(
                    program: stamp(app.processID),
                    bundleIDs: names
                )
            }
        )
        lock.withLock {
            let time = now()
            for app in apps where app.insideBundleIDs?.isEmpty == false {
                let before = enclosing[app.processID]?.bundleIDs ?? []
                enclosing[app.processID] = (before.union(app.allBundleIDs), time)
            }
            enclosing = enclosing.filter { time - $0.value.at < Self.memory }
        }
    }

    private func rememberLeftOut(_ leftOut: Set<Int32>, among apps: [Int32: ScreenApp]) {
        leftOutPrograms.add(
            leftOut.reduce(into: [Int32: LeftOutPrograms.Found]()) { found, process in
                var names: Set<String> = []
                var current = process
                for _ in 0..<ProcessOrigin.longestChain {
                    guard let app = apps[current] else { break }
                    if isExcluded(app.bundleID) { names.insert(app.bundleID) }
                    current = app.parentProcessID
                }
                found[process] = LeftOutPrograms.Found(
                    program: stamp(process),
                    bundleIDs: names
                )
            }
        )
        leftOutPrograms.forgetEnded(at: now, isAlive: isAlive, stamp: stamp)
    }

    @discardableResult
    private func rememberStarted() -> Bool {
        let leftOut = leftOutNow()
        guard !leftOut.isEmpty else { return true }
        guard let parentOf = programs() else { return false }
        var found: [Int32: LeftOutPrograms.Found] = [:]
        for (process, listed) in parentOf where process != ownProcessID {
            var names: Set<String> = []
            var current = listed
            for _ in 0..<ProcessOrigin.longestChain where current > 1 {
                names.formUnion(leftOut[current] ?? [])
                current = parentOf[current] ?? 0
            }
            guard !names.isEmpty else { continue }
            let program = stamp(process)
            let parent = parents(process).first ?? 1
            guard isAlive(process), parent == listed || parent == 1 else { continue }
            found[process] = LeftOutPrograms.Found(program: program, bundleIDs: names)
        }
        leftOutPrograms.add(found)
        return true
    }

    private func leftOutNow() -> [Int32: Set<String>] {
        leftOutPrograms.processes.reduce(into: [Int32: Set<String>]()) { found, process in
            let names = leftOutPrograms.bundleIDs(of: process, running: stamp(process))
                .filter { isExcluded($0) }
            if !names.isEmpty { found[process] = names }
        }
    }

    private func inherited(by process: Int32) -> Set<String> {
        parents(process).reduce(into: []) {
            $0.formUnion(leftOutPrograms.bundleIDs(of: $1, running: stamp($1)))
        }
    }

    private func belongsToLeftOut(_ process: Int32) -> Bool {
        leftOutPrograms.belongs(process) { isExcluded($0) }
    }

    private func untraceable(
        among processes: Set<Int32>,
        first: Set<Int32> = [],
        within limit: Duration
    ) -> Set<Int32> {
        var known: [Int32: Look] = [:]
        var failed: Set<Int32> = []
        var skipped: Set<Int32> = []
        let began = now()
        for process in inOrder(processes, first: first) {
            let asked = now()
            guard asked - began <= limit else {
                skipped.insert(process)
                continue
            }
            let program = stamp(process)
            let fromParents = inherited(by: process)
            let origins = trace(process)
            leftOutPrograms.add([
                process: LeftOutPrograms.Found(
                    program: program,
                    bundleIDs: fromParents.union(origins ?? []).filter { isExcluded($0) }
                )
            ])
            if origins == nil {
                failed.insert(process)
            } else {
                known[process] = Look(at: asked, program: program)
            }
        }
        lock.withLock {
            let time = now()
            traced = traced.filter { time - $0.value.at < Self.memory }
            for process in failed { traced[process] = nil }
            for (process, look) in known {
                if traced[process].map({ $0.at <= look.at }) ?? true { traced[process] = look }
                gone[process] = nil
            }
        }
        return failed.union(skipped)
    }

    private func inOrder(_ processes: Set<Int32>, first: Set<Int32>) -> [Int32] {
        let earlier = lock.withLock { traced }
        return processes.filter { $0 != ownProcessID && $0 > 0 }.sorted { one, other in
            let isFirst = first.contains(one)
            guard isFirst == first.contains(other) else { return isFirst }
            guard let last = earlier[one] else { return earlier[other] != nil }
            return earlier[other].map { last.at < $0.at } ?? false
        }
    }

    private func noteEnded(_ processes: some Sequence<Int32>) {
        let looked = Set(processes.filter { $0 > 0 })
        let ended = looked.filter { !isAlive($0) }
        let time = now()
        lock.withLock {
            for process in looked.subtracting(ended) { returnedLocked(process) }
            if gone.count > Self.mostGone { gone = [:] }
            for process in ended { gone[process] = gone[process] ?? time }
        }
    }

    private func returnedLocked(_ process: Int32) {
        guard gone.removeValue(forKey: process) != nil else { return }
        traced[process] = nil
    }

    private func unproven(_ frame: ScreenFrame, drawn: Instant) -> Bool {
        noteEnded(frame.seenProcessIDs)
        let programs = frame.seenProcessIDs.reduce(into: [Int32: ProgramStamp]()) {
            $0[$1] = stamp($1)
        }
        let time = now()
        let left = lock.withLock {
            frame.seenProcessIDs.filter { process in
                let last = traced[process].flatMap { time - $0.at < Self.memory ? $0 : nil }
                guard let ended = gone[process] else {
                    return last.map { $0.program != programs[process] } ?? true
                }
                return ended >= drawn && last.map { $0.at < drawn } ?? true
            }
        }
        return !untraceable(among: left, within: Self.longestLookupPerPicture).isEmpty
    }

    private func widened(_ frame: ScreenFrame) -> VisibleApps? {
        guard let seen = frame.seenApps ?? frame.shareApps else { return nil }
        let around = lock.withLock {
            frame.seenProcessIDs.reduce(into: Set<String>()) {
                $0.formUnion(enclosing[$1]?.bundleIDs ?? [])
            }
        }
        return VisibleApps.fitting(
            first: around.filter { !isRecall($0) }
                .union(frame.seenInWindows.intersection(seen.bundleIDs)),
            then: Set(seen.bundleIDs),
            browserWindows: seen.browserWindows
        )
    }

    func appChanged(_ app: RunningApp?) {
        guard !refusesAll else { return }
        if let app { remember([app]) }
        let known: Known =
            app.map { app in
                refusal(of: app).map(Known.refused) ?? .apps(names([app]))
            } ?? .refused(.unreadable)
        record(known, askedAt: nil, in: \.running)
        look()
    }

    func surveyed(_ survey: Survey, at time: Instant) {
        let leftOut = CaptureFilterPlan.leftOut(
            apps: survey.apps,
            exclusions: protected,
            ownProcessID: ScreenWindow.noOwner,
            ownBundleID: nil
        )
        let apps = Dictionary(survey.apps.map { ($0.processID, $0) }) { first, _ in first }
        rememberLeftOut(leftOut, among: apps)
        let before = lock.withLock { barred }
        let unsafe = Set(
            survey.windows.lazy.filter { [self] window in
                guard let app = apps[window.processID], app.processID != ownProcessID,
                    !leftOut.contains(app.processID)
                else { return false }
                return isUnsafe(window, of: app, in: survey)
                    || (before.contains(window.windowID) && !window.isNormalOnScreen)
            }.map(\.windowID)
        )
        lock.withLock { barred = unsafe }
        let shown = Set(
            survey.windows.lazy.filter { $0.isOnScreen && !$0.isMenuBarItem }.map(\.processID)
        )
        let panelShown = survey.windows.contains { window in
            window.isOnScreen && Self.isSystemPanel(apps[window.processID]?.bundleID)
        }
        let listed = Set(apps.keys).union(shown)
        noteEnded(listed.union(lock.withLock { Array(traced.keys) }))
        let isListRead = rememberStarted()
        let untraced = untraceable(
            among: listed.subtracting(leftOut),
            first: shown,
            within: Self.longestLookup
        )
        let known: Known =
            if !isListRead || !untraced.isDisjoint(with: shown) {
                .refused(.unreadable)
            } else if !leftOut.isDisjoint(with: shown) {
                .refused(.excludedApp)
            } else if !unsafe.isEmpty {
                .refused(.privateWindow)
            } else if panelShown {
                .refused(.systemPanel)
            } else {
                .apps([])
            }
        record(known, askedAt: time, processesShown: shown, in: \.surveys)
    }

    private static func isSystemPanel(_ bundleID: String?) -> Bool {
        bundleID.map { systemPanels.contains($0.lowercased()) } ?? false
    }

    func surveyFailed(at time: Instant) {
        record(.refused(.unreadable), askedAt: time, in: \.surveys)
    }

    private func isUnsafe(_ window: ScreenWindow, of app: ScreenApp, in survey: Survey) -> Bool {
        if protected.isPrivateWindow(title: window.title)
            || survey.titleReads.isPrivate(window, exclusions: protected)
            || survey.browserReads.titlePrivacy(of: window.windowID, exclusions: protected)
                == .privateWindow
        {
            return true
        }
        guard window.mayShowAPage else { return false }
        if isRecall(app.bundleID)
            || ScreenPrivacy.isAlwaysPrivate(bundleID: app.bundleID, exclusions: protected)
        {
            return true
        }
        guard app.isBrowser else {
            return survey.exceptedWindowIDs.contains(window.windowID)
        }
        var shown = window
        shown.isOnScreen = true
        let read = BrowserVideoRead(
            window: shown,
            app: app,
            reads: survey.browserReads,
            exclusions: protected
        )
        guard read != .cleared else { return false }
        return survey.browserReads.page(of: window.windowID) != nil || !window.isTiny
    }

    func bundleIDs(from start: Instant, through end: Instant) -> Set<String>? {
        guard case .apps(let all) = known(from: start, through: end) else { return nil }
        return all
    }

    func known(
        from start: Instant,
        through end: Instant,
        showingRecall: Bool = false
    ) -> Known {
        lock.withLock {
            guard let seen = Self.covering(running, from: start, through: end),
                let surveyed = Self.covering(surveys, from: start, through: end)
            else { return .refused(.noProof) }
            var all: Set<String> = []
            for sighting in seen + surveyed {
                if sighting.processesShown.contains(where: belongsToLeftOut) {
                    return .refused(.excludedApp)
                }
                if sighting.approvedWindowShown, !showingRecall { return .refused(.recallWindow) }
                switch sighting.known {
                case .apps(let bundleIDs): all.formUnion(bundleIDs)
                case .refused: return sighting.known
                }
            }
            return .apps(all)
        }
    }

    func judged(_ frame: ScreenFrame) -> (frame: ScreenFrame, refusal: ShareRefusal?) {
        var sealed = frame
        sealed.shareApps = nil
        sealed.seenApps = widened(frame)
        guard !refusesAll, !frame.visibility.savesEveryWindow else { return (sealed, .everyWindow) }
        guard let shown = frame.shareApps else { return (sealed, .unknownApp) }
        guard let visible = frame.apps, !visible.bundleIDs.contains(where: Self.isSystemPanel)
        else { return (sealed, .systemPanel) }
        let drawn = frame.drawnAt ?? frame.earliestCapture
        guard !unproven(frame, drawn: drawn) else { return (sealed, .unreadable) }
        guard !frame.seenProcessIDs.contains(where: belongsToLeftOut)
        else { return (sealed, .excludedApp) }
        let proof = known(
            from: min(drawn, frame.earliestCapture),
            through: frame.heldAt,
            showingRecall: frame.ownWindow != nil
        )
        switch proof {
        case .refused(let refusal):
            return (sealed, refusal)
        case .apps(let running):
            let apps = VisibleApps(
                bundleIDs: running.union(shown.bundleIDs).sorted(),
                browserWindows: shown.browserWindows
            )
            guard apps.isWellFormed else { return (sealed, .badList) }
            sealed.shareApps = apps
            sealed.seenApps = nil
            return (sealed, nil)
        }
    }

    private func isExcluded(_ bundleID: String) -> Bool {
        CaptureFilterPlan.belongs(bundleID: bundleID, toAnyOf: excluded)
    }

    private static func covering(
        _ sightings: [Sighting],
        from start: Instant,
        through end: Instant
    ) -> ArraySlice<Sighting>? {
        let settled = sightings.lastIndex { $0.isComplete && $0.answeredAt <= start - settle }
        guard let settled else { return nil }
        let complete = sightings[settled...].filter(\.isComplete)
        guard complete.contains(where: { $0.askedAt >= end }),
            zip(complete, complete.dropFirst()).allSatisfy({
                $1.answeredAt - $0.askedAt <= longestGap
            })
        else { return nil }
        return sightings[settled...]
    }

    private func saw(_ reading: Reading?, askedAt asked: Instant) {
        if let reading { remember(reading.apps) }
        record(
            judge(reading, askedAt: asked),
            askedAt: asked,
            approvedWindowShown: reading?.approvedWindowShown ?? false,
            in: \.running
        )
        let time = now()
        let isDue = lock.withLock {
            guard lookedForStarted.map({ time - $0 >= Self.startedPause }) ?? true
            else { return false }
            lookedForStarted = time
            return true
        }
        guard isDue else { return }
        leftOutPrograms.forgetEnded(at: now, isAlive: isAlive, stamp: stamp)
        rememberStarted()
    }

    private func judge(_ reading: Reading?, askedAt asked: Instant) -> Known {
        guard now() - asked <= Self.promptAnswer else { return .refused(.lateAnswer) }
        guard let reading, !reading.apps.isEmpty else { return .refused(.unreadable) }
        if let refusal = reading.apps.lazy.compactMap({ [self] in refusal(of: $0) }).first {
            return .refused(refusal)
        }
        guard !reading.ownWindowShown else { return .refused(.recallWindow) }
        return .apps(names(reading.apps))
    }

    private func names(_ apps: [RunningApp]) -> Set<String> {
        Set(
            apps.lazy.filter { [self] app in
                app.processID != ownProcessID && !app.allBundleIDs.contains(where: isExcluded)
            }
            .flatMap(\.allBundleIDs)
            .filter { [self] in !isRecall($0) }
        )
    }

    private func isRecall(_ bundleID: String) -> Bool {
        !ownBundleID.isEmpty && bundleID.lowercased() == ownBundleID
    }

    private func refusal(of app: RunningApp) -> ShareRefusal? {
        app.insideBundleIDs == nil ? .unreadable : nil
    }

    private func record(
        _ known: Known,
        askedAt asked: Instant?,
        approvedWindowShown: Bool = false,
        processesShown: Set<Int32> = [],
        in history: ReferenceWritableKeyPath<AppPresence, [Sighting]>
    ) {
        lock.withLock {
            let time = now()
            self[keyPath: history].append(
                Sighting(
                    askedAt: min(asked ?? time, time),
                    answeredAt: time,
                    known: known,
                    isComplete: asked != nil,
                    approvedWindowShown: approvedWindowShown,
                    processesShown: processesShown
                )
            )
            let cutoff = time - Self.memory
            if let anchor = self[keyPath: history].lastIndex(where: {
                $0.isComplete && $0.answeredAt <= cutoff
            }) {
                self[keyPath: history].removeFirst(anchor)
            }
        }
    }
}

extension ScreenWindow {
    private static let menuBarItemLayer = 25
    private static let menuBarItemHeight: CGFloat = 48
    private static let menuBarItemWidth: CGFloat = 200

    fileprivate var isMenuBarItem: Bool {
        layer == Self.menuBarItemLayer && !frame.isEmpty && frame.height <= Self.menuBarItemHeight
            && frame.width <= Self.menuBarItemWidth
    }

    fileprivate var isTiny: Bool {
        !frame.isEmpty && (frame.width < Self.tinySide || frame.height < Self.tinySide)
    }
}

extension AppPresence {
    static let live: Reader = { done in
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                let found = MainActor.assumeIsolated { listed() }
                readings.async {
                    done(reading(found.apps.map(RunningApp.init), own: found.windows))
                }
            }
        }
    }

    private static let readings = DispatchQueue(label: "recall.running-apps", qos: .userInitiated)

    struct OwnWindow: Sendable {
        var isMinimized = false
        var isNormal = false
        var isApproved = false
    }

    static func reading(_ apps: [RunningApp], own windows: [OwnWindow]) -> Reading {
        let isApproved = { (window: OwnWindow) in window.isApproved && !window.isMinimized }
        let shown = windows.filter { $0.isMinimized || $0.isNormal }
        return Reading(
            apps: apps,
            ownWindowShown: !shown.allSatisfy(isApproved),
            approvedWindowShown: shown.contains(where: isApproved)
        )
    }

    @MainActor private static func listed() -> (apps: [RunningApp.Listed], windows: [OwnWindow]) {
        let windows = (NSApp?.windows ?? []).map { window in
            OwnWindow(
                isMinimized: window.isMiniaturized,
                isNormal: window.isVisible
                    && (0...ScreenWindow.floatingLayer).contains(window.level.rawValue)
                    && window.frame.width >= ScreenWindow.normalMinimumSide
                    && window.frame.height >= ScreenWindow.normalMinimumSide,
                isApproved: UInt32(exactly: window.windowNumber).map(OwnWindows.shared.isApproved)
                    ?? false
            )
        }
        return (NSWorkspace.shared.runningApplications.map(RunningApp.Listed.init), windows)
    }
}

extension AppPresence {
    func watchRunningApps() -> NSKeyValueObservation {
        NSWorkspace.shared.observe(\.runningApplications, options: [.new, .old]) {
            [weak self] _, change in
            for app in (change.newValue ?? []) + (change.oldValue ?? []) {
                self?.appChanged(RunningApp(RunningApp.Listed(app)))
            }
        }
    }
}

extension RunningApp {
    struct Listed: Sendable {
        var processID: Int32
        var bundleID: String
        var file: URL?

        init(_ app: NSRunningApplication) {
            processID = app.processIdentifier
            bundleID = app.bundleIdentifier ?? ""
            file = app.executableURL ?? app.bundleURL
        }
    }

    init(_ app: Listed) {
        self.init(
            processID: app.processID,
            bundleID: app.bundleID,
            insideBundleIDs: EnclosingBundles.shared.bundleIDs(
                of: app.file,
                process: app.processID
            )
        )
    }
}

enum ProcessOrigin {
    static let longestChain = 32

    static func bundleIDs(of process: Int32) -> Set<String>? {
        bundleIDs(
            of: process,
            inside: { process in
                KnownPrograms.shared.names(
                    of: ProgramStamp(process),
                    in: file(of: process),
                    reading: { EnclosingBundles.shared.bundleIDs(of: $0, process: process) }
                )
            },
            parent: parent(of:)
        )
    }

    static func parents(of process: Int32) -> [Int32] {
        var found: [Int32] = []
        var current = parent(of: process)
        while current > 1, found.count < longestChain, !found.contains(current) {
            found.append(current)
            current = parent(of: current)
        }
        return found
    }

    static func running() -> [Int32: Int32]? {
        let room = Int(proc_listallpids(nil, 0))
        guard room > 0 else { return nil }
        var listed = [Int32](repeating: 0, count: room + 256)
        let size = Int32(listed.count * MemoryLayout<Int32>.stride)
        let count = Int(proc_listallpids(&listed, size))
        guard count > 0, count < listed.count else { return nil }
        return listed.prefix(count).reduce(into: [Int32: Int32]()) {
            let above = $1 > 0 ? parent(of: $1) : 0
            if above > 0 { $0[$1] = above }
        }
    }

    static func isAlive(_ process: Int32) -> Bool {
        process == 1 || parent(of: process) > 0
    }

    static func parent(of process: Int32) -> Int32 {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(process, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else {
            return 0
        }
        return Int32(bitPattern: info.pbsi_ppid)
    }

    static func bundleIDs(
        of process: Int32,
        inside: (Int32) -> Set<String>?,
        parent: (Int32) -> Int32
    ) -> Set<String>? {
        var found: Set<String> = []
        var current = process
        for _ in 0..<longestChain {
            guard let names = inside(current) else { return nil }
            found.formUnion(names)
            current = parent(current)
            guard current > 0 else { return nil }
            if current == 1 { return found }
        }
        return nil
    }

    private static func file(of process: Int32) -> URL? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(process, &path, UInt32(path.count)) > 0 else { return nil }
        let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(filePath: String(decoding: bytes, as: UTF8.self))
    }
}

struct ProgramStamp: Hashable, Sendable {
    var processID: Int32
    var seconds: UInt64
    var microseconds: UInt64
    var name: String

    init(processID: Int32, seconds: UInt64, microseconds: UInt64, name: String) {
        self.processID = processID
        self.seconds = seconds
        self.microseconds = microseconds
        self.name = name
    }

    var started: UInt64 { seconds * 1_000_000 + microseconds }

    func startedWith(_ other: ProgramStamp) -> Bool {
        processID == other.processID && seconds == other.seconds
            && microseconds == other.microseconds
    }

    init?(_ process: Int32) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let name = withUnsafeBytes(of: info.pbi_comm) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        self.init(
            processID: process,
            seconds: info.pbi_start_tvsec,
            microseconds: info.pbi_start_tvusec,
            name: name
        )
    }
}

final class KnownPrograms: @unchecked Sendable {
    static let shared = KnownPrograms()
    static let mostKnown = 4_096

    private let lock = NSLock()
    private var known: [ProgramStamp: Set<String>] = [:]

    func names(
        of program: ProgramStamp?,
        in file: URL?,
        reading read: (URL) -> Set<String>?
    ) -> Set<String>? {
        guard let file else {
            return program.flatMap { program in lock.withLock { known[program] } }
        }
        guard let names = read(file) else { return nil }
        guard let program else { return names }
        return lock.withLock {
            let all = names.union(known[program] ?? [])
            if known.count >= Self.mostKnown { known = [:] }
            known[program] = all
            return all
        }
    }
}

final class EnclosingBundles: @unchecked Sendable {
    static let shared = EnclosingBundles()
    static let mostKnown = 4_096
    static let firstRetry: Duration = .seconds(2)
    static let retry: Duration = .seconds(30)

    private struct Program: Hashable {
        var processID: Int32
        var path: String
    }

    private let lock = NSLock()
    private var known: [Program: Set<String>] = [:]
    private var failed: [Program: (at: ContinuousClock.Instant, count: Int)] = [:]
    private let reads: TimedReads
    private let identify: @Sendable (URL) -> String?
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        identify: @escaping @Sendable (URL) -> String? = EnclosingBundles.identifier,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        reads: TimedReads = TimedReads()
    ) {
        self.reads = reads
        self.identify = identify
        self.now = now
    }

    func bundleIDs(of file: URL?, process processID: Int32) -> Set<String>? {
        guard let file else { return nil }
        let program = Program(processID: processID, path: file.path)
        if let answer = remembered(program) { return answer.bundleIDs }
        return reads.answer { [self] in read(program, at: file) } ?? nil
    }

    private struct Answer {
        var bundleIDs: Set<String>?
    }

    private func remembered(_ program: Program) -> Answer? {
        let (before, failure) = lock.withLock { (known[program], failed[program]) }
        if let before { return Answer(bundleIDs: before) }
        guard let failure else { return nil }
        let pause = failure.count == 1 ? Self.firstRetry : Self.retry
        return now() - failure.at < pause ? Answer(bundleIDs: nil) : nil
    }

    private func read(_ program: Program, at file: URL) -> Set<String>? {
        if let answer = remembered(program) { return answer.bundleIDs }
        var folder = file.resolvingSymlinksInPath().standardizedFileURL
        var found: Set<String> = []
        while folder.pathComponents.count > 1 {
            if folder.pathExtension.lowercased() == "app" {
                guard let name = identify(folder) else {
                    lock.withLock {
                        if failed.count >= Self.mostKnown { failed = [:] }
                        failed[program] = (now(), (failed[program]?.count ?? 0) + 1)
                    }
                    return nil
                }
                if !name.isEmpty { found.insert(name) }
            }
            folder.deleteLastPathComponent()
        }
        lock.withLock {
            if known.count >= Self.mostKnown { known = [:] }
            known[program] = found
            failed[program] = nil
        }
        return found
    }

    static func identifier(of app: URL) -> String? {
        for place in ["Contents/Info.plist", "Info.plist"] {
            guard let info = NSDictionary(contentsOf: app.appending(path: place)) else { continue }
            return info["CFBundleIdentifier"] as? String ?? ""
        }
        return Bundle(url: app)?.bundleIdentifier
    }
}
