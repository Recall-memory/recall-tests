import Foundation
import RecallCore
import RecallStorage

package struct VisualSharePicture: Equatable, Sendable {
    package let frameID: Int64
    package let capturedAt: Date

    package init(frameID: Int64, capturedAt: Date) {
        self.frameID = frameID
        self.capturedAt = capturedAt
    }
}

package struct VisualShareChoice: Equatable, Sendable {
    package let since: Date
    package let until: Date
    package let displayID: UInt32
    package let pictures: [VisualSharePicture]

    package init(
        since: Date,
        until: Date,
        displayID: UInt32,
        pictures: [VisualSharePicture]
    ) {
        self.since = since
        self.until = until
        self.displayID = displayID
        self.pictures = pictures
    }
}

package struct VisualShare: Equatable, Sendable {
    package static let longest: TimeInterval = 900
    package static let mostPictures = 20
    package static let nearest: TimeInterval = 2
    package static let spacing: TimeInterval = 10
    package static let unheard: TimeInterval = 30
    package static let closeSpacing: TimeInterval = 4
    package static let openFor: Duration = .seconds(600)

    package let id: UUID
    package let registration: UUID
    package let launcher: VisualCodeIdentity
    package let choice: VisualShareChoice

    package init(
        id: UUID = UUID(),
        registration: UUID,
        launcher: VisualCodeIdentity,
        choice: VisualShareChoice
    ) {
        self.id = id
        self.registration = registration
        self.launcher = launcher
        self.choice = choice
    }

    var isWellFormed: Bool {
        let pictures = choice.pictures
        return launcher.isSpecific && (1...Self.mostPictures).contains(pictures.count)
            && choice.since < choice.until
            && choice.until.timeIntervalSince(choice.since) <= Self.longest
            && pictures.allSatisfy {
                $0.capturedAt >= choice.since && $0.capturedAt < choice.until
            }
            && zip(pictures, pictures.dropFirst()).allSatisfy { $0.capturedAt < $1.capturedAt }
            && Set(pictures.map(\.frameID)).count == pictures.count
    }

    func includes(_ still: VisualApprovedStill) -> Bool {
        still.displayID == choice.displayID
            && choice.pictures.contains {
                $0.frameID == still.frameID
                    && abs($0.capturedAt.timeIntervalSince(still.capturedAt))
                        < RecallQueries.visualTimeGrain
            }
    }

    func pictures(for ask: VisualAsk, display: UInt32?) -> [VisualSharePicture] {
        guard display == nil || display == choice.displayID else { return [] }
        switch ask {
        case .instant(let at):
            let near = choice.pictures.filter {
                abs($0.capturedAt.timeIntervalSince(at))
                    <= Self.nearest + RecallQueries.visualTimeGrain
            }
            let closest = near.min {
                abs($0.capturedAt.timeIntervalSince(at)) < abs($1.capturedAt.timeIntervalSince(at))
            }
            return closest.map { [$0] } ?? []
        case .interval(let since, let until):
            let inside = choice.pictures.filter { $0.capturedAt >= since && $0.capturedAt < until }
            guard inside.count > RecallQueries.visualStillLimit, let first = inside.first,
                let last = inside.last
            else { return inside }
            return [first, inside[inside.count / 2], last]
        }
    }

    static func targets(
        remarks: [ClosedRange<Date>],
        since: Date,
        until: Date
    ) -> [Date] {
        var all: [Date] = []
        for remark in remarks {
            let length = remark.upperBound.timeIntervalSince(remark.lowerBound)
            for offset in stride(from: 0, through: length, by: spacing) {
                all.append(remark.lowerBound.addingTimeInterval(offset))
            }
            if length > nearest { all.append(remark.upperBound) }
        }
        all = Array(Set(all.filter { $0 >= since && $0 < until })).sorted()
        let length = until.timeIntervalSince(since)
        guard !remarks.isEmpty || length > Double(mostPictures) * closeSpacing else {
            return spread(mostPictures, from: since, over: length)
        }
        let heard = remarks.map(\.upperBound).max() ?? since
        let quiet = max(heard, since, until.addingTimeInterval(-unheard))
        let end = stride(
            from: closeSpacing / 4,
            to: until.timeIntervalSince(quiet),
            by: closeSpacing
        ).map { until.addingTimeInterval(-$0) }
        let left = mostPictures - end.count
        if remarks.isEmpty {
            all = spread(left, from: since, over: quiet.timeIntervalSince(since))
        } else if all.count > left {
            all = (0..<left).map { all[$0 * (all.count - 1) / (left - 1)] }
        }
        return Array(Set(all + end)).sorted()
    }

    private static func spread(
        _ count: Int,
        from start: Date,
        over length: TimeInterval
    ) -> [Date] {
        let step = length / Double(count)
        return (0..<count).map { start.addingTimeInterval((Double($0) + 0.5) * step) }
    }
}

package struct VisualShareStatus: Equatable, Sendable {
    package let share: VisualShare
    package let closesAt: Date

    package init(share: VisualShare, closesAt: Date) {
        self.share = share
        self.closesAt = closesAt
    }
}

package struct VisualSentPicture: Equatable, Sendable {
    package let share: UUID
    package let frameID: Int64
    package let kind: String
    package let capturedAt: Date
    package var sentAt: Date
    package var times: Int

    package init(
        share: UUID,
        frameID: Int64,
        kind: String,
        capturedAt: Date,
        sentAt: Date,
        times: Int = 1
    ) {
        self.share = share
        self.frameID = frameID
        self.kind = kind
        self.capturedAt = capturedAt
        self.sentAt = sentAt
        self.times = times
    }
}

extension RecallQueries {
    package func savedEveryWindow(since: Date, until: Date) throws -> Bool {
        guard let mediaFiles else { return false }
        let all = database.hiding(ShareFilter())
        guard try all.video.frames(from: since, to: until).isEmpty else { return false }
        return try CoverageReader(database: all, files: mediaFiles)
            .savedEveryWindow(from: since, to: until)
    }

    package func visualShareChoice(
        since: Date,
        until: Date,
        preferring preferred: UInt32? = nil,
        origin: any VisualOrigin,
        now: Date = Date()
    ) throws -> VisualShareChoice? {
        guard since < until, until <= now,
            until.timeIntervalSince(since) <= VisualShare.longest
        else { return nil }
        let evidence = try visualEvidence(origin: origin)
        let remarks = try evidence.shared.transcripts
            .segments(from: since, to: until, withTextOnly: true)
            .filter { $0.stream == .mic && $0.startedAt <= $0.endedAt }
            .map { $0.startedAt...$0.endedAt }
        let targets = VisualShare.targets(
            remarks: remarks,
            since: since,
            until: until
        )
        let frames = try evidence.shared.video.frames(from: since, to: until)
            .filter { $0.capturedAt >= since && $0.capturedAt < until }
        var best: VisualShareChoice?
        for (displayID, shown) in Dictionary(grouping: frames, by: \.displayID)
            .sorted(by: { $0.key < $1.key })
        {
            try Task.checkCancellation()
            var judged: [Int64: Bool] = [:]
            var chosen: [Int64: Date] = [:]
            for target in targets {
                let near = shown.filter {
                    abs($0.capturedAt.timeIntervalSince(target)) <= VisualShare.nearest
                }.sorted {
                    abs($0.capturedAt.timeIntervalSince(target))
                        < abs($1.capturedAt.timeIntervalSince(target))
                }
                for frame in near {
                    guard let id = frame.id else { continue }
                    let passes =
                        judged[id]
                        ?? ((try? evidence.source(frameID: id, through: nil, now: now)) != nil)
                    judged[id] = passes
                    guard passes else { continue }
                    chosen[id] = frame.capturedAt
                    break
                }
            }
            guard !chosen.isEmpty, best?.displayID != preferred || best == nil,
                displayID == preferred || chosen.count > best?.pictures.count ?? 0
            else { continue }
            best = VisualShareChoice(
                since: since,
                until: until,
                displayID: displayID,
                pictures: chosen.map { VisualSharePicture(frameID: $0.key, capturedAt: $0.value) }
                    .sorted { $0.capturedAt < $1.capturedAt }
            )
        }
        return best
    }
}
