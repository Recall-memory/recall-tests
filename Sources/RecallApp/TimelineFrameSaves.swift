import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage

enum TimelineFrameRanges {
    static func ranges(
        of items: [SearchItem],
        nextMoment: (Date) throws -> Date?
    ) rethrows -> [ClosedRange<Date>] {
        let allowance = SegmentSaver.momentLinkAllowance
        return try items.compactMap { item -> ClosedRange<Date>? in
            guard case .screen(let moment) = item.source else { return nil }
            let lower = moment.timestamp.addingTimeInterval(-allowance)
            var upper = (moment.updatedAt ?? moment.timestamp)
                .addingTimeInterval(MomentStore.onScreenLimit - allowance)
            if let next = try nextMoment(moment.timestamp) {
                upper = min(upper, next.addingTimeInterval(-allowance - 0.001))
            }
            return upper >= lower ? lower...upper : nil
        }
    }

    @concurrent
    static func load(_ items: [SearchItem], database: RecallDatabase) async -> [ClosedRange<Date>] {
        (try? ranges(of: items) { try database.moments.nextTimestamp(after: $0) }) ?? []
    }

    @concurrent
    static func areStored(_ items: [SearchItem], database: RecallDatabase) async -> Bool {
        let stored = try? items.allSatisfy {
            try TimelineEvidence.stored($0.source, database: database) != nil
        }
        return stored == true
    }

    static func rechecked(
        _ items: [SearchItem],
        database: RecallDatabase,
        save: @escaping TimelineFrameSaves.Save
    ) -> TimelineFrameSaves.Save {
        { ranges, isWanted in
            await save(ranges) {
                guard await isWanted() else { return false }
                return await areStored(items, database: database)
            }
        }
    }
}

enum SpokenFrameRanges {
    static func isSpeechOnly(_ items: [SearchItem]) -> Bool {
        !items.isEmpty
            && items.allSatisfy { item in
                if case .audio = item.source { true } else { false }
            }
    }

    static func speech(
        _ items: [SearchItem],
        now: Date,
        stored: (SearchItem.Source) throws -> SearchItem.Source?,
        away: (Date, Date) throws -> [DateInterval]
    ) rethrows -> [ClosedRange<Date>] {
        var found: [ClosedRange<Date>] = []
        for item in items {
            guard case .audio(let record) = item.source, record.startedAt < record.endedAt,
                record.endedAt <= now,
                now.timeIntervalSince(record.endedAt) < TimelineEvidence.recentLimit,
                let current = try stored(item.source),
                TimelineEvidence.continues(current, from: item.source),
                try away(record.startedAt, now).isEmpty
            else { return [] }
            found.append(record.startedAt...record.endedAt)
        }
        return TimelineFrameSaves.merged(found)
    }

    @concurrent
    static func speech(_ items: [SearchItem], now: Date, database: RecallDatabase) async
        -> [ClosedRange<Date>]
    {
        let found = try? speech(
            items,
            now: now,
            stored: { try TimelineEvidence.stored($0, database: database) },
            away: { try database.moments.awayStretches(from: $0, to: $1) }
        )
        return found ?? []
    }

    @concurrent
    static func load(_ items: [SearchItem], now: Date, database: RecallDatabase) async
        -> [ClosedRange<Date>]
    {
        let spoken = await speech(items, now: now, database: database)
        guard !spoken.isEmpty else { return [] }
        return await RecentFrameRanges.load(spoken, now: now, database: database)
    }

    static func rechecked(
        _ items: [SearchItem],
        database: RecallDatabase,
        now: @escaping @Sendable () -> Date,
        save: @escaping TimelineFrameSaves.Save
    ) -> TimelineFrameSaves.Save {
        { ranges, isWanted in
            await save(ranges) {
                guard await isWanted() else { return false }
                let spoken = await speech(items, now: now(), database: database)
                return !spoken.isEmpty
            }
        }
    }
}

@MainActor
final class TimelineFrameSaves {
    typealias Ranges = @Sendable ([SearchItem]) async -> [ClosedRange<Date>]
    typealias Save =
        @Sendable ([ClosedRange<Date>], @escaping @Sendable () async -> Bool) async -> Void
    typealias Request = @MainActor (ClosedRange<Date>) -> Void

    private struct Session {
        let id: Int
        var waiting: [ClosedRange<Date>] = []
        var sending = false
    }

    private struct Handlers: Sendable {
        let isShowing: @MainActor () -> Bool
        let save: Save
    }

    private var opens = 0
    private var session: Session?

    @discardableResult
    func timelineOpened(
        _ items: [SearchItem],
        ranges: @escaping Ranges,
        isShowing: @escaping @MainActor () -> Bool,
        save: @escaping Save
    ) -> Request {
        opens += 1
        let mine = opens
        session = Session(id: mine)
        let handlers = Handlers(isShowing: isShowing, save: save)
        Task { self.want(await ranges(items), in: mine, handlers) }
        return { [weak self] range in self?.want([range], in: mine, handlers) }
    }

    nonisolated static func merged(_ ranges: [ClosedRange<Date>]) -> [ClosedRange<Date>] {
        ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { result, range in
            guard let last = result.last, range.lowerBound <= last.upperBound else {
                result.append(range)
                return
            }
            result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
        }
    }

    private func want(_ ranges: [ClosedRange<Date>], in id: Int, _ handlers: Handlers) {
        guard !ranges.isEmpty, var current = session, current.id == id, handlers.isShowing()
        else { return }
        current.waiting = Self.merged(current.waiting + ranges)
        session = current
        if !current.sending { send(id, handlers) }
    }

    private func send(_ id: Int, _ handlers: Handlers) {
        guard var current = session, current.id == id else { return }
        guard !current.waiting.isEmpty, handlers.isShowing() else {
            current.waiting = []
            current.sending = false
            session = current
            return
        }
        let wanted = current.waiting
        current.waiting = []
        current.sending = true
        session = current
        Task {
            await handlers.save(wanted) { [weak self] in
                guard let self else { return false }
                return await MainActor.run { self.session?.id == id && handlers.isShowing() }
            }
            self.send(id, handlers)
        }
    }
}

extension SearchPanelModel {
    func requestSelectionFrames(
        using frames: TimelineFrameSaves,
        ranges: @escaping TimelineFrameSaves.Ranges,
        allowed: @escaping @MainActor () -> Bool,
        save: @escaping TimelineFrameSaves.Save
    ) {
        guard let timeline = visibleTimeline, !timeline.isRecent else { return }
        let isShowing: @MainActor () -> Bool = { [weak self, weak timeline] in
            guard let timeline, self?.visibleTimeline === timeline else { return false }
            return allowed() && timeline.canAccess()
        }
        timeline.requestSelectionFrames = { [weak timeline] in
            guard let timeline, isShowing() else { return }
            timeline.player.resumeSelectionFrameWatch()
            frames.timelineOpened(timeline.items, ranges: ranges, isShowing: isShowing, save: save)
        }
        timeline.requestSelectionFrames?()
    }
}

extension AppDelegate {
    func saveFramesWhenTimelineOpens() {
        searchPanel.timelineOpened = { [weak self] model, session in
            guard let self, let sources = self.sources, let context = model.search?.context else {
                return
            }
            let database = context.database
            let items = session.items
            let spoken = SpokenFrameRanges.isSpeechOnly(items)
            let save: TimelineFrameSaves.Save = { ranges, isWanted in
                await sources.saveBuffered(capturedIn: ranges, isWanted: isWanted)
            }
            model.requestSelectionFrames(
                using: self.timelineFrames,
                ranges: { items in
                    guard spoken else {
                        return await TimelineFrameRanges.load(items, database: database)
                    }
                    return await SpokenFrameRanges.load(items, now: Date(), database: database)
                },
                allowed: { [weak self] in
                    guard let self, self.sources === sources, self.canAccess(context) else {
                        return false
                    }
                    let capture = RecentCapture(
                        self.controller.state,
                        visualAllowed: self.lifecycleCoordinator.visualRecordAllowed
                    )
                    return capture == .recording
                },
                save: spoken
                    ? SpokenFrameRanges.rechecked(
                        items,
                        database: database,
                        now: { Date() },
                        save: save
                    ) : TimelineFrameRanges.rechecked(items, database: database, save: save)
            )
        }
    }
}
