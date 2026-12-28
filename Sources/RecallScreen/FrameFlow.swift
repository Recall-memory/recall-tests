import CoreGraphics
import Foundation
import RecallCore

actor FrameFlow {
    struct Surveyed: Sendable {
        var released: [ScreenFrame] = []
        var retryIn: Duration?
        var filterChanged = false
    }

    nonisolated let gate: CaptureGate
    nonisolated let held: HeldFrames
    nonisolated let ledger: FrameLedger
    nonisolated let witness = AppWitness()
    nonisolated let ownPictures = OwnWindowPictures()
    private nonisolated let missed: MissedPictures?
    nonisolated let presence: AppPresence?
    private let leftOut: LeftOutWatch?
    private let exclusions: ExclusionList
    private let now: @Sendable () -> ContinuousClock.Instant
    private var sync = FilterSync()
    private var session = 0
    private(set) var plan: CaptureFilterPlan?

    init(
        maxFramesPerSecond: Double,
        displays: Int,
        exclusions: ExclusionList,
        ledger: FrameLedger,
        presence: AppPresence? = nil,
        listWindows: @escaping @Sendable () -> [OnScreenWindow] = OnScreenWindow.all,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        ownWindows: OwnWindows = .shared,
        missed: MissedPictures? = MissedPictures(),
        longestHold: TimeInterval = HeldFrames.longestHold,
        leftOut: LeftOutWatch? = nil
    ) {
        gate = CaptureGate(
            exclusions: exclusions,
            listWindows: listWindows,
            ownWindows: ownWindows,
            now: now,
            leftOut: leftOut
        )
        self.leftOut = leftOut
        held = HeldFrames(
            maxFramesPerSecond: maxFramesPerSecond,
            displays: displays,
            ledger: ledger,
            presence: presence,
            longestHold: longestHold
        )
        self.ledger = ledger
        self.missed = missed
        self.presence = presence
        self.exclusions = exclusions
        self.now = now
    }

    var filterNote: String? { sync.note }

    var maySurvey: Bool {
        guard sync.isFailing, let retryAt = sync.retryAt else { return true }
        return now() >= retryAt
    }

    func started(plan: CaptureFilterPlan, displays: [UInt32]) {
        session += 1
        self.plan = plan
        sync.started(on: displays, plan: plan)
        leftOut?.names.streams(sync.namedBundleIDs)
        witness.streamShows(plan, on: displays, since: nil)
        gate.filters.started(plan, on: displays)
        gate.filterApplied(plan, exclusions: exclusions)
    }

    func stopped() {
        session += 1
        plan = nil
        sync.reset()
        gate.reset()
        held.reset()
        ownPictures.reset()
        missed?.reset()
        witness.reset()
    }

    nonisolated func fillTicket(onDisplay displayID: UInt32, at frame: CGRect) -> FillTicket? {
        gate.ticket(onDisplay: displayID, at: frame, requestedAt: now())
    }

    nonisolated func takeMissedPicture(on displayID: UInt32) -> Bool {
        let time = now()
        guard let missed, missed.isDue(on: displayID, at: time),
            held.isReady(for: displayID, at: time),
            gate.allowsPicture(on: displayID)
        else { return false }
        missed.asked(on: displayID, at: time)
        ledger.askedFor()
        return true
    }

    nonisolated func arrived(_ frame: ScreenFrame, onDisplayAt displayFrame: CGRect) -> Bool {
        ledger.received()
        if frame.origin == .stream { missed?.changed(on: frame.displayID, at: frame.heldAt) }
        presence?.look()
        guard frame.origin != .snapshot || frame.fillTicket != nil else {
            witness.forget(frame.displayID)
            ledger.dropped(.filterChanging)
            return false
        }
        switch gate.admission(onDisplay: frame.displayID, at: displayFrame) {
        case .allowed(let admitted):
            let drawn = frame.drawnAt ?? frame.earliestCapture
            if admitted.ownWindow == nil,
                gate.mayShowOwnWindow(on: frame.displayID, at: displayFrame, drawn: drawn)
            {
                witness.forget(frame.displayID)
                ledger.dropped(.ownWindowUnchecked)
                return false
            }
            if let token = admitted.ownWindow,
                !gate.wasApprovedWhenDrawn(
                    token,
                    at: drawn,
                    untilNow: frame.fillTicket != nil || !frame.hasDrawnTime
                )
            {
                witness.forget(frame.displayID)
                ledger.dropped(.ownWindowUnchecked)
                return false
            }
            let front = gate.frontWindow()
            if let ticket = frame.fillTicket,
                let refusal = ticket.refusal(
                    issuer: gate.identity,
                    change: gate.change,
                    displayID: frame.displayID,
                    admitted: admitted,
                    front: FrontWindowStamp(front, ordinary: admitted.ordinaryProcessIDs),
                    at: now()
                )
            {
                witness.forget(frame.displayID)
                ledger.dropped(refusal)
                return refusal == .unjudgedWindow
            }
            var stamped = frame
            stamped.filter = admitted.filter
            stamped.visibility = frame.visibility.merged(with: admitted.visibility)
                .merged(with: frame.fillTicket?.visibility ?? .eligible)
            let start = min(drawn, frame.earliestCapture)
            let isListedInTime = witness.hasListing(frame.displayID, by: start)
            let exact = witness.apps(
                for: admitted,
                displayID: frame.displayID,
                from: frame.earliestCapture,
                listedAt: frame.heldAt
            )
            stamped.apps = exact
            let listed = exact.flatMap {
                witness.streamable(displayID: frame.displayID, at: start, exact: $0)
            }
            let isOwnWindowProven = admitted.ownWindow.map(gate.isProven) ?? true
            stamped.shareApps = isListedInTime && isOwnWindowProven ? listed : nil
            let seen = witness.seen(
                by: admitted,
                displayID: frame.displayID,
                at: start,
                exact: exact,
                isComplete: listed != nil
            )
            stamped.seenApps = seen.apps
            stamped.seenProcessIDs = seen.processIDs
            stamped.seenInWindows = seen.inWindows
            stamped.arrivedFront = FrontWindowStamp(
                front,
                ordinary: admitted.ordinaryProcessIDs
            )
            if let front, gate.savesEveryWindow, gate.holdsFront(front, on: displayFrame) {
                stamped.visibility = stamped.visibility.merged(
                    with: .localOnly(windowIDs: [front.windowID])
                )
            }
            stamped.ownWindow = admitted.ownWindow
            stamped.sight = admitted.sight
            stamped.shownProcessIDs = admitted.shownProcessIDs
                .union(frame.fillTicket?.shownProcessIDs ?? [])
            stamped.front =
                admitted.ownWindow != nil
                ? nil
                : front.map {
                    FrameFront(
                        windowID: $0.windowID,
                        place: WindowPlace(
                            processID: $0.processID,
                            frame: $0.frame,
                            title: $0.title
                        ),
                        display: displayFrame
                    )
                }
            if held.add(stamped), let token = admitted.ownWindow { gate.ownWindowPictured(token) }
            return false
        case .filterChanging:
            witness.forget(frame.displayID)
            ledger.dropped(.filterChanging)
            return false
        case .ownWindowUnchecked:
            witness.forget(frame.displayID)
            ledger.dropped(.ownWindowUnchecked)
            return false
        case .unjudgedWindow:
            witness.forget(frame.displayID)
            ledger.dropped(.unjudgedWindow)
            return true
        }
    }

    nonisolated func windowAppeared(at time: ContinuousClock.Instant) {
        guard !gate.savesEveryWindow else { return }
        held.windowAppeared(at: time)
    }

    nonisolated func pictured(_ frame: ScreenFrame) {
        ledger.received()
        ledger.held()
        if !ownPictures.add(frame) { ledger.dropped(.holdFull) }
    }

    func surveyed(
        startedAt: ContinuousClock.Instant,
        plan: CaptureFilterPlan,
        displays: [UInt32],
        early: (@Sendable ([ScreenFrame]) -> Void)? = nil,
        apply: @Sendable (UInt32) async -> Bool
    ) async -> Surveyed {
        let current = session
        if let early, sync.onlyShowsMore(plan, displays: displays),
            !sync.behind(plan, displays: displays).isEmpty
        {
            early(releaseBeforeUpdate(startedAt: startedAt))
        }
        var result = await judged(
            startedAt: startedAt,
            plan: plan,
            displays: displays,
            apply: apply
        )
        guard current == session else { return Surveyed() }
        let own = ownPictures.take(upTo: startedAt)
        guard !own.isEmpty else { return result }
        ledger.released(own.count)
        gate.owePicture(on: Set(own.map(\.displayID)))
        result.released = (result.released + own).sorted { $0.capturedAt < $1.capturedAt }
        return result
    }

    private func mayShowLeftOut(among names: Set<String>) -> ((ScreenFrame) -> Bool)? {
        leftOut.map { leftOut in
            { leftOut.names.mayShow($0.shownProcessIDs, among: names) }
        }
    }

    private func releaseBeforeUpdate(startedAt: ContinuousClock.Instant) -> [ScreenFrame] {
        let ready = held.surveyFinished(
            startedAt: startedAt,
            appliedAt: nil,
            tightened: false,
            unless: mayShowLeftOut(among: sync.namedBundleIDs)
        )
        gate.released(ready)
        missed?.released(ready)
        let own = ownPictures.take(upTo: startedAt)
        ledger.released(own.count)
        if !own.isEmpty { gate.owePicture(on: Set(own.map(\.displayID))) }
        return (ready + own).sorted { $0.capturedAt < $1.capturedAt }
    }

    private func judged(
        startedAt: ContinuousClock.Instant,
        plan target: CaptureFilterPlan,
        displays: [UInt32],
        apply: @Sendable (UInt32) async -> Bool
    ) async -> Surveyed {
        let current = session
        ledger.surveyTook(now() - startedAt)
        var state = sync
        let namedBefore = sync.namedBundleIDs
        let witness = witness
        let filters = gate.filters
        filters.learn(target)
        witness.learn(target)
        let clock = now
        let outcome = await state.sync(
            to: target,
            displays: displays,
            now: now(),
            gate: gate,
            exclusions: exclusions
        ) { display in
            witness.streamMayShow(target, on: display)
            filters.changing(to: target, on: display)
            let applied = await apply(display)
            if applied {
                witness.streamShows(target, on: [display], since: clock())
                filters.changed(to: target, on: display, at: clock())
            } else {
                filters.failedToChange(on: display)
            }
            return applied
        }
        guard current == session else { return Surveyed() }
        sync = state
        leftOut?.names.streams(sync.namedBundleIDs)
        defer { leftOut?.names.settled(before: startedAt) }
        var result = Surveyed()
        var appliedAt: ContinuousClock.Instant?
        var tightened = false
        switch outcome {
        case .unchanged:
            filters.settled(on: displays)
        case .adopted:
            filters.settled(on: displays)
            plan = target
        case .applied(let tighter):
            filters.settled(on: displays)
            tightened = tighter
            appliedAt = now()
            plan = target
            result.filterChanged = true
        case .failed(let delay, let tighter):
            result.retryIn = delay
            guard !tighter else {
                held.dropAll(because: .filterFailed)
                return result
            }
            plan = target
        case .waiting(let tighter):
            guard !tighter else {
                held.dropAll(because: .filterFailed)
                return result
            }
        }
        result.released = held.surveyFinished(
            startedAt: startedAt,
            appliedAt: appliedAt,
            tightened: tightened,
            unless: mayShowLeftOut(among: namedBefore.union(sync.namedBundleIDs))
        )
        gate.released(result.released)
        missed?.released(result.released)
        ledger.report()
        return result
    }
}
