import Foundation
import RecallCore
import RecallScreen
import RecallStorage
import os

public final class OwnWindowRecorder: CaptureSource, @unchecked Sendable {
    public struct Timing: Sendable {
        public var settle: TimeInterval
        public var longest: TimeInterval
        public var tick: TimeInterval
        static let shortest: TimeInterval = 0.03
        static let holdCheck: TimeInterval = 0.1

        public init(
            settle: TimeInterval = 0.25,
            longest: TimeInterval = 0.75,
            tick: TimeInterval = 2
        ) {
            self.settle = settle
            self.longest = max(settle, longest)
            self.tick = tick
        }

        func delay(waited: TimeInterval) -> TimeInterval {
            min(settle, max(longest - waited, min(settle, Self.shortest)))
        }
    }

    static let longestText = 8_000

    public let name = "Recall windows"

    private struct Showing {
        var view: OwnWindowView
        var token: UUID
        var since: Date
        var stamp: SwitchStamp?
        var more: Bool
    }

    private struct Saved {
        var moment: Moment
        var token: UUID
        var rules: String
    }

    private struct State {
        var started = false
        var recordsScreen = false
        var appStops = false
        var follows = 0
        var mode = OwnWindowRecording.off
        var more = false
        var marking = false
        var view: OwnWindowView?
        var showing: Showing?
        var leftOut = false
        var heldSince: ContinuousClock.Instant?
        var unsavedSince: ContinuousClock.Instant?
        var holds = 0
        var rows: [UUID: [UUID]] = [:]
        var order: [UUID] = []

        var records: Bool { started && recordsScreen && !appStops }
    }

    private let database: RecallDatabase
    private let review: OwnWindowReview
    private let windows: OwnWindows
    private let isAway: @Sendable () -> Bool
    private let isPaused: @Sendable () -> Bool
    private let readsPause: Bool
    private let changes: SwitchChanges
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let proves: @Sendable (OwnWindowView, Date) throws -> Bool
    private let redactor = Redactor()
    private let lock = NSLock()
    private let discards = OSAllocatedUnfairLock(initialState: 0)
    private var state = State()
    private let work = DispatchQueue(label: "io.github.harsha0912.recall.own-windows")
    private var saved: Saved?
    private var opened: (view: OwnWindowView, sources: OwnWindowReview.Sources)?

    public init(
        context: CaptureContext,
        windows: OwnWindows = .shared,
        isAway: @escaping @Sendable () -> Bool = { false },
        isPaused: (@Sendable () -> Bool)? = nil,
        changes: SwitchChanges = .none,
        timing: Timing = Timing(),
        now: @escaping @Sendable () -> Date = { Date() },
        proves: (@Sendable (OwnWindowView, Date) throws -> Bool)? = nil
    ) {
        database = context.database
        let review = OwnWindowReview(context: context)
        self.review = review
        self.proves = proves ?? { try review.allows($0, now: $1) }
        self.windows = windows
        self.isAway = isAway
        self.isPaused = isPaused ?? { false }
        readsPause = isPaused != nil
        self.changes = changes
        self.timing = timing
        self.now = now
        windows.lookUpCopies { [weak self] in self?.copies(of: $0) ?? [] }
    }

    public func start() async throws {
        change { $0.started = true }
    }

    public func stop() async {
        change { $0.started = false }
        await settled()
    }

    public func apply(_ state: RecordingState) async {
        let follows = lock.withLock { self.state.follows }
        let isResumed = !state.paused && readsPause && !isPaused()
        change {
            $0.recordsScreen = state.recordsScreen
            $0.mode = state.ownWindows
            $0.more = state.ownWindowsMore
            if isResumed, $0.follows == follows { $0.appStops = false }
        }
    }

    public func discardBuffered() async {
        discards.withLock { $0 += 1 }
        change { $0.view = nil }
        await settled()
    }

    public func follow(_ control: RecordingState) {
        let isBehind = control.paused && readsPause && !isPaused()
        let stops = !control.recordsScreen && !isBehind
        change {
            $0.mode = control.ownWindows
            $0.more = control.ownWindowsMore
            $0.appStops = stops
            $0.follows += 1
        }
    }

    public func setMarking(_ marking: Bool) {
        change { $0.marking = marking }
    }

    public func hold() {
        lock.withLock {
            state.holds += 1
            if state.heldSince == nil { state.heldSince = .now }
            if let token = state.showing?.token { windows.hold(token) }
        }
    }

    public func show(_ view: OwnWindowView?) {
        change(endsHold: true) { $0.view = view }
    }

    public func statusLine() async -> String {
        lock.withLock {
            guard state.mode != .off else { return "off" }
            guard state.records else { return "paused" }
            guard state.mode.records(marking: state.marking) else { return "waiting for Marking" }
            guard state.view != nil else { return "on, none open that can be recorded" }
            return state.leftOut ? "on, leaving out the open window" : "recording"
        }
    }

    func settled() async {
        await withCheckedContinuation { continuation in
            work.async { continuation.resume() }
        }
    }

    private func change(endsHold: Bool = false, _ edit: (inout State) -> Void) {
        let time = ContinuousClock.now
        let (ended, began, unheld, waited): (Showing?, Showing?, Showing?, TimeInterval) =
            lock.withLock {
                edit(&state)
                let wasHeld = state.heldSince != nil
                if endsHold { state.heldSince = nil }
                let wanted =
                    state.records && state.mode.records(marking: state.marking)
                    ? state.view : nil
                if let showing = state.showing, showing.view == wanted, showing.more == state.more {
                    return (nil, nil, wasHeld && endsHold ? showing : nil, 0)
                }
                let ended = state.showing
                state.leftOut = false
                state.showing =
                    state.heldSince == nil
                    ? wanted.map {
                        Showing(
                            view: $0,
                            token: UUID(),
                            since: now(),
                            stamp: changes.stamp(),
                            more: state.more
                        )
                    } : nil
                if let began = state.showing {
                    windows.show(began.view.windowID, as: began.token)
                } else {
                    windows.clear()
                }
                if state.showing == nil, state.heldSince == nil { state.unsavedSince = nil }
                guard state.showing != nil else { return (ended, nil, nil, 0) }
                let since = state.unsavedSince ?? time
                state.unsavedSince = since
                return (ended, state.showing, nil, (time - since) / .milliseconds(1) / 1_000)
            }
        if let unheld { work.async { self.checkAgain(unheld) } }
        if let ended {
            let end = now()
            work.async { self.finish(ended.token, at: end) }
        }
        if let began {
            work.async { self.noteSources(of: began.view) }
            work.asyncAfter(deadline: .now() + timing.delay(waited: waited)) {
                self.begin(began)
            }
        }
    }

    private func isCurrent(_ token: UUID) -> Bool {
        lock.withLock { state.showing?.token == token }
    }

    private func copies(of token: UUID) -> [UUID] {
        lock.withLock { state.rows[token] } ?? []
    }

    private func noteSources(of view: OwnWindowView) {
        guard opened?.view != view else { return }
        opened = (try? review.sources(of: view)).map { (view, $0) }
    }

    private func allows(_ showing: Showing, under config: RecallConfig) throws -> Bool {
        let view = showing.view
        noteSources(of: view)
        guard let opened, opened.view == view,
            try review.allows(view, under: config, more: showing.more, now: now())
        else {
            return false
        }
        return try !opened.sources.isMissing(from: review.sources(of: view))
    }

    private func unheldCount(_ token: UUID) -> Int? {
        lock.withLock {
            state.heldSince == nil && state.showing?.token == token ? state.holds : nil
        }
    }

    private func waitForHold(_ showing: Showing, then resume: @escaping @Sendable () -> Void) {
        guard let since = lock.withLock({ state.heldSince }) else {
            work.async(execute: resume)
            return
        }
        guard .now - since < OwnWindows.longestWait else {
            change { if $0.showing?.token == showing.token { $0.view = nil } }
            return
        }
        work.asyncAfter(
            deadline: .now() + min(timing.tick, Timing.holdCheck),
            execute: resume
        )
    }

    private func approve(_ showing: Showing, checkedAt holds: Int, isRetry: Bool = false) {
        let isProven: Bool
        if !showing.more {
            isProven = true
        } else if windows.isKnownUnproven(showing.token) {
            isProven = false
        } else {
            guard let answer = try? proves(showing.view, now()) else {
                guard !isRetry else { return }
                work.asyncAfter(deadline: .now() + timing.settle) {
                    self.checkAgain(showing, isRetry: true)
                }
                return
            }
            isProven = answer
        }
        lock.withLock {
            guard state.heldSince == nil, state.holds == holds,
                state.showing?.token == showing.token
            else { return }
            windows.approve(showing.token, isProven: isProven)
        }
    }

    private func checkAgain(_ showing: Showing, isRetry: Bool = false) {
        guard let holds = unheldCount(showing.token), saved?.token == showing.token,
            !isRetry || !isPaused()
        else { return }
        do {
            let config = try ConfigFile.load(dataDirectory: review.dataDirectory)
            guard !isAway(), try allows(showing, under: config) else {
                leaveOut(showing.token)
                finish(showing.token, at: now())
                return
            }
        } catch  where isRetry || BusyRetry.isBusy(error) {
            return
        } catch {
            leaveOut(showing.token)
            finish(showing.token, at: now())
            return
        }
        approve(showing, checkedAt: holds, isRetry: isRetry)
    }

    private func showAgain(_ showing: Showing) {
        let isStillShown = lock.withLock {
            guard state.showing?.token == showing.token else { return false }
            state.showing = nil
            state.unsavedSince = nil
            return true
        }
        if isStillShown { change { _ in } }
    }

    private func begin(_ showing: Showing) {
        guard isCurrent(showing.token) else { return }
        guard !isPaused(), changes.stamp() == showing.stamp else {
            showAgain(showing)
            return
        }
        guard let holds = unheldCount(showing.token) else {
            waitForHold(showing) { self.begin(showing) }
            return
        }
        do {
            guard !isAway(),
                try insertIfAllowed(showing, at: showing.since, stamp: showing.stamp)
            else {
                leaveOut(showing.token)
                return
            }
        } catch is CancellationError {
            showAgain(showing)
            return
        } catch  where BusyRetry.isBusy(error) {
            work.asyncAfter(deadline: .now() + timing.settle) { self.begin(showing) }
            return
        } catch {
            leaveOut(showing.token)
            return
        }
        approve(showing, checkedAt: holds)
        work.asyncAfter(deadline: .now() + timing.tick) { self.tick(showing) }
    }

    private func tick(_ showing: Showing) {
        guard isCurrent(showing.token), let current = saved, current.token == showing.token else {
            return
        }
        guard let holds = unheldCount(showing.token) else {
            waitForHold(showing) { self.tick(showing) }
            return
        }
        let stamp = changes.stamp()
        guard !isPaused() else {
            saved = nil
            showAgain(showing)
            return
        }
        let time = now()
        do {
            let config = try ConfigFile.load(dataDirectory: review.dataDirectory)
            guard !isAway(), try allows(showing, under: config),
                time.timeIntervalSince(current.moment.timestamp) <= MomentStore.longestCopy,
                try extend(current, to: time)
            else {
                leaveOut(showing.token)
                finish(showing.token, at: time)
                return
            }
            let age = time.timeIntervalSince(current.moment.timestamp)
            if try WindowCopyRules.fingerprint(config) != current.rules
                || age + 2 * timing.tick >= MomentStore.longestCopy
            {
                guard try insertIfAllowed(showing, at: time, stamp: stamp) else {
                    leaveOut(showing.token)
                    finish(showing.token, at: time)
                    return
                }
            }
            approve(showing, checkedAt: holds)
        } catch  where BusyRetry.isBusy(error) {
        } catch is CancellationError {
            saved = nil
            showAgain(showing)
            return
        } catch {
            leaveOut(showing.token)
            finish(showing.token, at: time)
            return
        }
        work.asyncAfter(deadline: .now() + timing.tick) { self.tick(showing) }
    }

    private func leaveOut(_ token: UUID) {
        windows.leaveOut(token)
        lock.withLock {
            guard state.showing?.token == token else { return }
            state.leftOut = true
            state.unsavedSince = nil
        }
    }

    private func insertIfAllowed(
        _ showing: Showing,
        at time: Date,
        stamp: SwitchStamp?
    ) throws -> Bool {
        let view = showing.view
        let token = showing.token
        let discardsBefore = discards.withLock { $0 }
        let moment = Moment(
            timestamp: time,
            appName: OwnApp.name,
            bundleID: OwnApp.bundleID,
            windowTitle: redactor.redactURL(view.title),
            text: redactor.redact(String(view.text.prefix(Self.longestText))),
            source: .accessibility,
            updatedAt: max(now(), time)
        )
        let rules: String? = try database.inTransaction {
            let config = try ConfigFile.load(dataDirectory: review.dataDirectory)
            guard try allows(showing, under: config) else { return nil }
            try database.moments.insert(moment)
            let note = try WindowCopyRules.note(
                moment.id,
                under: config,
                in: review.dataDirectory,
                database: database
            )
            guard discards.withLock({ $0 }) == discardsBefore, !isPaused(),
                changes.stamp() == stamp
            else { throw CancellationError() }
            return note
        }
        guard let rules else { return false }
        saved = Saved(moment: moment, token: token, rules: rules)
        lock.withLock {
            if state.rows[token] == nil { state.order.append(token) }
            state.rows[token, default: []].append(moment.id)
            state.unsavedSince = nil
            while state.order.count > 256 { state.rows[state.order.removeFirst()] = nil }
        }
        return true
    }

    private func extend(_ current: Saved, to time: Date) throws -> Bool {
        var moment = current.moment
        moment.updatedAt = max(time, moment.updatedAt ?? moment.timestamp)
        guard try database.moments.update(moment, replacing: current.moment) else { return false }
        saved?.moment = moment
        return true
    }

    private func finish(_ token: UUID, at time: Date) {
        guard let current = saved, current.token == token else { return }
        let last = current.moment.timestamp.addingTimeInterval(MomentStore.longestCopy)
        _ = try? extend(current, to: min(time, last))
        saved = nil
    }
}
