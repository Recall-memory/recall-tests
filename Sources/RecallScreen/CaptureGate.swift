import CoreGraphics
import Foundation
import RecallCore

final class CaptureGate: @unchecked Sendable {
    let filters = ShownFilters()
    private let lock = NSLock()
    private var plan: CaptureFilterPlan?
    private var isUpdating = false
    private var resets = 0
    private var exclusions: ExclusionList
    private var listedLocalOnly: [UInt32: Set<UInt32>] = [:]
    private var localOnlyPlaces: [UInt32: CGRect] = [:]
    private var departed: [UInt32: [UInt32: Int]] = [:]
    private var everLocalOnly: Set<UInt32> = []
    private var changes = 0
    let identity = UUID()
    private let listWindows: @Sendable () -> [OnScreenWindow]
    private let ownWindows: OwnWindows
    private let leftOut: LeftOutWatch?
    private let now: @Sendable () -> ContinuousClock.Instant
    private let date: @Sendable () -> Date
    private var ownPlace: OwnPlace?
    private var ownPast: [OwnMove] = []
    private var pictured: UUID?
    private var displayFrames: [UInt32: CGRect] = [:]
    private var owed: [UInt32: ContinuousClock.Instant] = [:]
    static let ownFramesInFlight: Duration = .seconds(2)
    static let latestOwnFrame: Duration = .seconds(10)

    private struct OwnPlace {
        var frame: CGRect
        var token: UUID?
        var seen: ContinuousClock.Instant
        var seenAt: Date
    }

    private struct OwnMove {
        var from: OwnPlace
        var to: CGRect?
        var found: ContinuousClock.Instant

        func crosses(_ display: CGRect) -> Bool {
            guard let to else { return from.frame.intersects(display) }
            return WindowPath.crosses(display, from: from.frame, to: to)
        }

        func isNear(_ display: CGRect) -> Bool {
            to.map { from.frame.union($0).intersects(display) } ?? false
        }
    }

    private enum OwnTrace {
        case none, late
        case marked(UUID?, seenAt: Date)
    }

    init(
        exclusions: ExclusionList,
        listWindows: @escaping @Sendable () -> [OnScreenWindow] = OnScreenWindow.all,
        ownWindows: OwnWindows = .shared,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        date: @escaping @Sendable () -> Date = { Date() },
        leftOut: LeftOutWatch? = nil
    ) {
        self.leftOut = leftOut
        self.now = now
        self.date = date
        self.exclusions = exclusions
        self.listWindows = listWindows
        self.ownWindows = ownWindows
    }

    func filterChanging() {
        lock.withLock {
            isUpdating = true
            changes += 1
        }
    }

    var generation: Int { lock.withLock { resets } }

    var change: Int { lock.withLock { changes } }

    var savesEveryWindow: Bool { lock.withLock { plan?.savesEveryWindow ?? false } }

    func filterApplied(
        _ plan: CaptureFilterPlan,
        exclusions: ExclusionList,
        generation: Int? = nil
    ) {
        lock.withLock {
            guard generation == nil || generation == resets else { return }
            changes += 1
            let dropped = (self.plan?.localOnlyBrowserWindows ?? [:]).keys.filter {
                plan.localOnlyBrowserWindows[$0] == nil
            }
            for known in listedLocalOnly.keys {
                for window in dropped {
                    departed[known, default: [:]][window] = Self.framesInFlight
                }
            }
            if self.plan?.ownWindows.isEmpty == false, plan.ownWindows.isEmpty {
                leaveOwnPlaceLocked()
            }
            self.plan = plan
            self.exclusions = exclusions
            isUpdating = false
            everLocalOnly.formUnion(plan.localOnlyBrowserWindows.keys)
        }
    }

    func holdsFront(_ front: OnScreenWindow?, on displayFrame: CGRect) -> Bool {
        let displays = lock.withLock { Array(displayFrames.values) }
        let middle = front.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        let isShown = middle.map { point in displays.contains { $0.contains(point) } } ?? false
        return displayFrame.contains(isShown ? middle ?? .zero : .zero)
    }

    func frontWindow() -> OnScreenWindow? {
        FrontWindowJudge.frontWindow(
            in: listWindows(),
            ownProcessID: ProcessInfo.processInfo.processIdentifier
        )
    }

    func reset() {
        filters.reset()
        lock.withLock {
            resets += 1
            changes += 1
            plan = nil
            isUpdating = false
            listedLocalOnly = [:]
            localOnlyPlaces = [:]
            departed = [:]
            everLocalOnly = []
            ownPlace = nil
            ownPast = []
            displayFrames = [:]
            owed = [:]
        }
    }

    func wasApprovedWhenDrawn(
        _ token: UUID,
        at drawn: ContinuousClock.Instant,
        untilNow: Bool
    ) -> Bool {
        ownWindows.wasApproved(token, at: drawn, untilNow: untilNow)
    }

    func ownWindowPictured(_ token: UUID) {
        lock.withLock { pictured = token }
    }

    var ownWindowNeedsPicture: Bool {
        let (plan, pictured) = lock.withLock { (self.plan, self.pictured) }
        guard let windowID = plan?.ownWindows.keys.first,
            let token = ownWindows.admitted(windowID)
        else { return false }
        return token != pictured
    }

    private func leaveOwnPlaceLocked() {
        let time = now()
        let left = ownPlace ?? OwnPlace(frame: .infinite, seen: time, seenAt: date())
        ownPast.append(OwnMove(from: left, found: time))
        ownPlace = nil
        for displayID in displayFrames.keys { owed[displayID] = time }
    }

    private func seeOwnWindow(at frame: CGRect, token: UUID?) {
        lock.withLock {
            let time = now()
            if let last = ownPlace, last.frame != frame {
                ownPast.append(OwnMove(from: last, to: frame, found: time))
            }
            ownPlace = OwnPlace(frame: frame, token: token, seen: time, seenAt: date())
        }
    }

    private func ownTrace(on displayFrame: CGRect) -> OwnTrace {
        lock.withLock {
            let time = now()
            ownPast.removeAll { $0.found + Self.latestOwnFrame < time }
            let recent = ownPast.last {
                time - $0.found <= Self.ownFramesInFlight && $0.crosses(displayFrame)
            }
            guard let move = recent else { return .none }
            guard time - move.from.seen <= Self.ownFramesInFlight else { return .late }
            return .marked(move.from.token, seenAt: move.from.seenAt)
        }
    }

    func mayShowOwnWindow(
        on displayID: UInt32,
        at displayFrame: CGRect,
        drawn: ContinuousClock.Instant
    ) -> Bool {
        lock.withLock {
            let near = ownPast.contains {
                drawn <= $0.found && ($0.crosses(displayFrame) || $0.isNear(displayFrame))
            }
            if near { owed[displayID] = now() }
            return near
        }
    }

    func lookForOwnWindow() {
        let (plan, displays) = lock.withLock { (self.plan, displayFrames) }
        guard let plan, !plan.ownWindows.isEmpty else { return }
        for window in listWindows()
        where window.processID == plan.ownProcessID && plan.ownWindows[window.windowID] != nil {
            let token = ownWindows.admitted(window.windowID)
            seeOwnWindow(at: window.frame, token: token)
            guard let token else { continue }
            for (displayID, frame) in displays where window.frame.intersects(frame) {
                ownWindows.saw(token, on: displayID, at: date())
            }
        }
    }

    func owePicture(on displayIDs: Set<UInt32>) {
        lock.withLock {
            let time = now()
            for displayID in displayIDs { owed[displayID] = time }
        }
    }

    func owesPicture(on displayID: UInt32) -> Bool {
        lock.withLock { owed[displayID] != nil }
    }

    func released(_ frames: [ScreenFrame]) {
        lock.withLock {
            for frame in frames where frame.ownWindow == nil {
                guard let since = owed[frame.displayID], frame.earliestCapture > since else {
                    continue
                }
                owed[frame.displayID] = nil
            }
        }
    }

    private func noteRefusal(on displayID: UInt32) {
        lock.withLock {
            guard
                ownPlace != nil
                    || ownPast.contains(where: { now() - $0.found <= Self.ownFramesInFlight })
            else { return }
            owed[displayID] = now()
            pictured = nil
        }
    }

    private func noteOwnWindow(in admitted: Admitted, on displayID: UInt32) {
        guard let token = admitted.ownWindow else { return }
        if let seenAt = admitted.ownWindowSeenAt {
            ownWindows.saw(token, on: displayID, at: seenAt)
        }
        lock.withLock { owed[displayID] = now() }
    }

    enum Verdict: Equatable, Sendable {
        case allowed(FilterInEffect)
        case filterChanging
        case ownWindowUnchecked
        case unjudgedWindow

        var refusal: String {
            switch self {
            case .allowed: "allowed again a moment later"
            case .filterChanging: FrameDrop.filterChanging.rawValue
            case .ownWindowUnchecked: FrameDrop.ownWindowUnchecked.rawValue
            case .unjudgedWindow: FrameDrop.unjudgedWindow.rawValue
            }
        }
    }

    struct Admitted: Equatable, Sendable {
        var filter: FilterInEffect
        var visibility: CaptureVisibility
        var windows: [OnScreenWindow]
        var bundleIDs: [Int32: String]
        var browserProcessIDs: Set<Int32> = []
        var outsidePlan: Set<Int32> = []
        var ordinaryProcessIDs: Set<Int32> = []
        var ownWindow: UUID?
        var ownWindowSeenAt: Date?
        var sight = Sight.something
        var shownProcessIDs: Set<Int32> = []
    }

    enum Admission: Equatable, Sendable {
        case allowed(Admitted)
        case filterChanging
        case ownWindowUnchecked
        case unjudgedWindow
    }

    func allowsFrame(onDisplayAt displayFrame: CGRect) -> Bool {
        if case .allowed = verdict(onDisplayAt: displayFrame) { return true }
        return false
    }

    static let framesInFlight = 5

    func verdict(onDisplayAt displayFrame: CGRect) -> Verdict {
        let snapshot = lock.withLock { isUpdating ? nil : plan.map { ($0, exclusions) } }
        guard let (plan, exclusions) = snapshot else { return .filterChanging }
        let judged = judge(
            listWindows(),
            plan: plan,
            exclusions: exclusions,
            onDisplayAt: displayFrame
        )
        switch judged {
        case .allowed(let admitted):
            return admitted.visibility.isLocalOnly ? .unjudgedWindow : .allowed(admitted.filter)
        case .filterChanging: return .filterChanging
        case .ownWindowUnchecked: return .ownWindowUnchecked
        case .unjudgedWindow: return .unjudgedWindow
        }
    }

    func admission(onDisplay displayID: UInt32, at displayFrame: CGRect) -> Admission {
        let snapshot = lock.withLock {
            displayFrames[displayID] = displayFrame
            if listedLocalOnly[displayID] == nil {
                listedLocalOnly[displayID] = []
                for window in everLocalOnly {
                    departed[displayID, default: [:]][window] = Self.framesInFlight
                }
            }
            return isUpdating ? nil : plan.map { ($0, exclusions) }
        }
        guard let (plan, exclusions) = snapshot else {
            if let leftOut { _ = leftOut.note(listWindows()) }
            return .filterChanging
        }
        let windows = listWindows()
        if leftOut != nil, windows.isEmpty { return .unjudgedWindow }
        let shown = leftOut?.note(windows) ?? []
        let judged = judge(windows, plan: plan, exclusions: exclusions, onDisplayAt: displayFrame)
        guard case .allowed(var admitted) = judged else {
            if judged == .ownWindowUnchecked { noteRefusal(on: displayID) }
            return judged
        }
        admitted.shownProcessIDs = shown
        noteOwnWindow(in: admitted, on: displayID)
        if admitted.ownWindow == nil {
            admitted.sight = sight(of: windows, on: displayID, at: displayFrame)
        }
        let listed: Set<UInt32> =
            switch admitted.visibility {
            case .eligible: []
            case .localOnly(let windows): windows
            }
        let watched = Set(plan.localOnlyBrowserWindows.keys).union(listed)
        var places: [UInt32: CGRect] = [:]
        for window in windows where watched.contains(window.windowID) {
            places[window.windowID] = places[window.windowID] ?? window.frame
        }
        admitted.visibility = admitted.visibility.merged(
            with: carried(listed: listed, places: places, on: displayID)
        )
        return .allowed(admitted)
    }

    func allowsPicture(on displayID: UInt32) -> Bool {
        guard let frame = lock.withLock({ displayFrames[displayID] }) else { return false }
        return ticket(onDisplay: displayID, at: frame, requestedAt: now())
            .map { $0.ownWindow == nil && $0.sight == .something } ?? false
    }

    func ticket(
        onDisplay displayID: UInt32,
        at displayFrame: CGRect,
        requestedAt: ContinuousClock.Instant
    ) -> FillTicket? {
        let snapshot: (CaptureFilterPlan, ExclusionList, Int, Set<UInt32>)? = lock.withLock {
            guard !isUpdating, let plan else { return nil }
            let seeded = listedLocalOnly[displayID] == nil ? everLocalOnly : []
            let pending = seeded.union((departed[displayID] ?? [:]).keys)
            return (plan, exclusions, changes, pending)
        }
        guard let (plan, exclusions, change, pending) = snapshot else { return nil }
        let windows = listWindows()
        if leftOut != nil, windows.isEmpty { return nil }
        let shown = leftOut?.note(windows) ?? []
        let judged = judge(windows, plan: plan, exclusions: exclusions, onDisplayAt: displayFrame)
        guard case .allowed(let admitted) = judged else { return nil }
        let front = FrontWindowJudge.frontWindow(
            in: windows,
            ownProcessID: ProcessInfo.processInfo.processIdentifier
        )
        return FillTicket(
            issuer: identity,
            change: change,
            displayID: displayID,
            filter: admitted.filter,
            windows: admitted.windows,
            front: FrontWindowStamp(front, ordinary: admitted.ordinaryProcessIDs),
            visibility: pending.isEmpty
                ? admitted.visibility
                : admitted.visibility.merged(with: .localOnly(windowIDs: pending)),
            requestedAt: requestedAt,
            ownWindow: admitted.ownWindow,
            sight: admitted.ownWindow == nil
                ? sight(of: windows, on: displayID, at: displayFrame) : .something,
            shownProcessIDs: shown
        )
    }

    private func sight(
        of windows: [OnScreenWindow],
        on displayID: UInt32,
        at displayFrame: CGRect
    ) -> Sight {
        filters.sight(among: windows, on: displayID, at: displayFrame, time: now())
    }

    private func judge(
        _ windows: [OnScreenWindow],
        plan: CaptureFilterPlan,
        exclusions: ExclusionList,
        onDisplayAt displayFrame: CGRect
    ) -> Admission {
        if !plan.localOnlyBrowserWindows.isEmpty {
            let listed = Set(windows.map(\.windowID))
            guard plan.localOnlyBrowserWindows.keys.allSatisfy(listed.contains) else {
                return .unjudgedWindow
            }
        }
        var judged: [OnScreenWindow] = []
        var localOnly: Set<UInt32> = []
        var ownWindow: UUID?
        var ownWindowSeenAt: Date?
        let own = windows.filter { $0.processID == plan.ownProcessID }
        for windowID in plan.ownWindows.keys {
            guard let window = own.first(where: { $0.windowID == windowID }) else {
                return .ownWindowUnchecked
            }
            let token = ownWindows.admitted(windowID)
            seeOwnWindow(at: window.frame, token: token)
            guard window.frame.intersects(displayFrame) else { continue }
            guard let token else { return .ownWindowUnchecked }
            guard
                !own.contains(where: {
                    $0.windowID != windowID && $0.frame.intersects(window.frame)
                })
            else { return .unjudgedWindow }
            ownWindow = token
            ownWindowSeenAt = date()
        }
        if ownWindow == nil {
            switch ownTrace(on: displayFrame) {
            case .none: break
            case .late, .marked(nil, _): return .ownWindowUnchecked
            case .marked(let token?, let seenAt):
                ownWindow = token
                ownWindowSeenAt = seenAt
            }
        }
        for window in windows where window.frame.intersects(displayFrame) {
            if plan.ownWindows[window.windowID] != nil {
                judged.append(window)
                continue
            }
            guard plan.includedProcessIDs.contains(window.processID),
                !plan.exceptedWindowIDs.contains(window.windowID)
            else { continue }
            if plan.savesEveryWindow {
                judged.append(window)
                continue
            }
            if window.isNormal, plan.unnamedBackgroundProcesses.contains(window.processID) {
                return .unjudgedWindow
            }
            judged.append(window)
            if plan.browserProcessIDs.contains(window.processID) {
                guard plan.clearedBrowserWindows[window.windowID] != window.title else { continue }
                guard plan.localOnlyBrowserWindows[window.windowID] == window.title else {
                    return .unjudgedWindow
                }
                localOnly.insert(window.windowID)
            } else if plan.titleCheckedProcessIDs.contains(window.processID), window.isNormal,
                !Self.isStillCleared(window, in: plan)
            {
                return .unjudgedWindow
            } else if exclusions.exclusionReason(
                bundleID: "",
                windowTitle: window.title,
                url: nil
            ) != nil {
                return .unjudgedWindow
            }
        }
        let processes = Set(judged.map(\.processID))
        let onDisplay = windows.filter { $0.frame.intersects(displayFrame) }.map(\.processID)
        return .allowed(
            Admitted(
                filter: FilterInEffect(plan),
                visibility: plan.savesEveryWindow
                    ? .everyWindow
                    : localOnly.isEmpty ? .eligible : .localOnly(windowIDs: localOnly),
                windows: judged,
                bundleIDs: plan.bundleIDs.filter { processes.contains($0.key) },
                browserProcessIDs: plan.browserProcessIDs.intersection(processes),
                outsidePlan: Set(onDisplay).subtracting(plan.includedProcessIDs),
                ordinaryProcessIDs: plan.includedProcessIDs.subtracting(plan.browserProcessIDs),
                ownWindow: ownWindow,
                ownWindowSeenAt: ownWindowSeenAt
            )
        )
    }

    private static func isStillCleared(_ window: OnScreenWindow, in plan: CaptureFilterPlan)
        -> Bool
    {
        guard let checked = plan.clearedWindows[window.windowID] else { return false }
        return ChangingTitle.onlySpinsOrCounts(window.title, since: checked)
    }

    private func carried(listed: Set<UInt32>, places: [UInt32: CGRect], on display: UInt32)
        -> CaptureVisibility
    {
        lock.withLock {
            let left = (listedLocalOnly[display] ?? []).subtracting(listed)
            let moved = places.keys.filter { localOnlyPlaces[$0] != places[$0] }
            let gone = localOnlyPlaces.keys.filter { places[$0] == nil }
            listedLocalOnly[display] = listed
            localOnlyPlaces = places
            let leaving = left.union(moved).union(gone)
            for known in listedLocalOnly.keys where !leaving.isEmpty {
                for window in leaving {
                    departed[known, default: [:]][window] = Self.framesInFlight
                }
            }
            let marked = Set((departed[display] ?? [:]).keys)
            departed[display] = departed[display]?.compactMapValues { $0 > 1 ? $0 - 1 : nil }
            return marked.isEmpty ? .eligible : .localOnly(windowIDs: marked)
        }
    }
}

enum WindowPath {
    static func crosses(_ display: CGRect, from start: CGRect, to end: CGRect) -> Bool {
        var first = 0.0
        var last = 1.0
        for (before, after) in [
            (display.maxX - start.minX, display.maxX - end.minX),
            (start.maxX - display.minX, end.maxX - display.minX),
            (display.maxY - start.minY, display.maxY - end.minY),
            (start.maxY - display.minY, end.maxY - display.minY),
        ] {
            let change = after - before
            if change == 0 {
                guard before > 0 else { return false }
            } else if change > 0 {
                first = max(first, -before / change)
            } else {
                last = min(last, -before / change)
            }
        }
        return first < last
    }
}

struct OnScreenWindow: Equatable, Sendable {
    var windowID: UInt32
    var processID: Int32
    var title: String
    var frame: CGRect
    var layer = 0
    var isClear = false

    var isNormal: Bool {
        (0...ScreenWindow.floatingLayer).contains(layer)
            && frame.width >= ScreenWindow.normalMinimumSide
            && frame.height >= ScreenWindow.normalMinimumSide
    }

    var mayHoldContent: Bool {
        layer >= 0 && layer != Int(CGWindowLevelForKey(.dockWindow))
            && frame.width >= ScreenWindow.normalMinimumSide
            && frame.height >= ScreenWindow.normalMinimumSide
    }

    func isSeen(on display: CGRect) -> Bool {
        let part = frame.intersection(display)
        return !part.isNull && part.width >= min(frame.width, ScreenWindow.normalMinimumSide)
            && part.height >= min(frame.height, ScreenWindow.normalMinimumSide)
    }

    @Sendable static func all() -> [OnScreenWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return list.compactMap { info in
            guard let number = info[kCGWindowNumber as String] as? UInt32,
                let owner = info[kCGWindowOwnerPID as String] as? Int32,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            else { return nil }
            return OnScreenWindow(
                windowID: number,
                processID: owner,
                title: info[kCGWindowName as String] as? String ?? "",
                frame: frame,
                layer: info[kCGWindowLayer as String] as? Int ?? 0,
                isClear: info[kCGWindowAlpha as String] as? Double == 0
            )
        }
    }
}
