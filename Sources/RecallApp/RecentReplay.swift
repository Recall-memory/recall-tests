import Foundation
import RecallCore
import RecallKit
import RecallStorage

enum RecentFrameRanges {
    static let longest: TimeInterval = 3_600

    static func ranges(
        for asked: [ClosedRange<Date>],
        now: Date,
        moments: (ClosedRange<Date>) throws -> [Moment],
        before: (Date) throws -> Moment?,
        nextMoment: (Date) throws -> Date?
    ) rethrows -> [ClosedRange<Date>] {
        let floor = now.addingTimeInterval(-longest)
        var found: [ClosedRange<Date>] = []
        for range in asked {
            let lower = max(range.lowerBound, floor)
            let upper = min(range.upperBound, now)
            guard lower <= upper else { continue }
            var shown = try moments(lower...upper)
            if let carried = try before(lower) { shown.insert(carried, at: 0) }
            let items = shown.map {
                SearchItem(source: .screen($0), snippet: "", score: 0, foundBy: [])
            }
            found += try TimelineFrameRanges.ranges(of: items, nextMoment: nextMoment).compactMap {
                let start = max($0.lowerBound, lower)
                let end = min($0.upperBound, upper)
                return start <= end ? start...end : nil
            }
        }
        return TimelineFrameSaves.merged(found)
    }

    static func withEveryPicture(
        _ found: [ClosedRange<Date>],
        asked: [ClosedRange<Date>],
        now: Date
    ) -> [ClosedRange<Date>] {
        let floor = now.addingTimeInterval(-longest)
        return TimelineFrameSaves.merged(
            found
                + asked.compactMap {
                    let start = max($0.lowerBound, floor)
                    let end = min($0.upperBound, now)
                    return start <= end ? start...end : nil
                }
        )
    }

    @concurrent
    static func load(
        _ asked: [ClosedRange<Date>],
        now: Date,
        database: RecallDatabase
    ) async -> [ClosedRange<Date>] {
        let store = database.moments
        return
            (try? ranges(
                for: asked,
                now: now,
                moments: {
                    try store.recentMoments(from: $0.lowerBound, to: $0.upperBound, limit: .max)
                },
                before: { lower in
                    try store.recentMoments(from: .distantPast, to: lower, limit: 1).first
                },
                nextMoment: { try store.nextTimestamp(after: $0) }
            )) ?? []
    }
}

enum RecentSpeechCut {
    typealias Cut = @Sendable (Date, @escaping @Sendable () async -> Bool) async -> Void

    @MainActor
    static func request(
        at cutoff: Date,
        isShowing: @escaping @MainActor () -> Bool,
        cut: @escaping Cut
    ) {
        guard isShowing() else { return }
        Task { await cut(cutoff) { await MainActor.run { isShowing() } } }
    }
}

extension RecentCapture {
    init?(_ state: MenuState?, visualAllowed: Bool) {
        guard let state else { return nil }
        switch state.phase {
        case .paused, .asleep, .away:
            self = .paused
        case .recording:
            if state.control.isStopped {
                self = .paused
            } else if state.control.recordsScreenPixels && visualAllowed {
                self = .recording
            } else {
                self = .screenOff
            }
        case .starting, .needsPermission, .upgrading, .error:
            return nil
        }
    }

    static func shown(_ state: MenuState?, visualAllowed: Bool) -> RecentCapture? {
        let capture = RecentCapture(state, visualAllowed: visualAllowed)
        guard let state, capture != .paused else { return capture }
        if state.screenTextFails || capture == .recording && state.screenVideoFails {
            return .screenFailed
        }
        return capture
    }
}

extension AppDelegate {
    func openRecentReplay() {
        guard !awayGate.isAway, !controller.state.isAway, !controller.state.isAsleep else { return }
        searchPanel.showRecent(search: panelSearch, state: controller.state) {
            [weak self] context in
            self?.canAccess(context) == true
        }
    }

    func wireRecentReplay() {
        searchPanel.recentOpened = { [weak self] model, session in
            session.player.capture = { [weak self] in
                RecentCapture.shown(
                    self?.controller.state,
                    visualAllowed: self?.lifecycleCoordinator.visualRecordAllowed == true
                )
            }
            guard let self, let sources = self.sources, let context = model.search?.context else {
                return
            }
            let database = context.database
            let isShowing: @MainActor () -> Bool = { [weak self, weak model, weak session] in
                guard let self, let model, let session,
                    !self.controller.state.control.paused,
                    self.searchPanel.model === model, model.visibleTimeline === session
                else { return false }
                return self.canAccess(context)
            }
            let savesEveryWindow: @MainActor @Sendable () -> Bool = { [weak self] in
                self?.controller.state.control.visualTrial.saveEveryWindow == true
            }
            RecentSpeechCut.request(at: Date(), isShowing: isShowing) { cutoff, isWanted in
                await sources.saveSpeechAtNextPause(heardBy: cutoff, isWanted: isWanted)
            }
            session.player.requestSave = self.timelineFrames.timelineOpened(
                [],
                ranges: { _ in [] },
                isShowing: isShowing,
                save: { asked, isWanted in
                    guard await isWanted() else { return }
                    let now = Date()
                    var wanted = await RecentFrameRanges.load(asked, now: now, database: database)
                    if await savesEveryWindow() {
                        wanted = RecentFrameRanges.withEveryPicture(wanted, asked: asked, now: now)
                    }
                    guard !wanted.isEmpty else { return }
                    await sources.saveBuffered(capturedIn: wanted, isWanted: isWanted)
                }
            )
        }
    }
}
