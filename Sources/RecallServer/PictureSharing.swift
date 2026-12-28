import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage
import os

package struct PictureSharing: Sendable {
    private static let searchStep: TimeInterval = 3_600

    private let database: RecallDatabase
    private let video: VideoStore
    private let files: LazyMediaFiles?
    private let exclusions: ExclusionList?

    init(
        database: RecallDatabase,
        files: LazyMediaFiles?,
        exclusions: ExclusionList?,
        shownCopies: WindowCopyRange?,
        provesApp: Bool
    ) {
        self.database = database
        self.files = files
        self.exclusions = exclusions
        let shown = provesApp ? database.video.showingOnlyProvenApps() : database.video
        guard var rules = exclusions else {
            video = shown
            return
        }
        if !rules.recordsPrivateWindows {
            rules.bundleIDs.formUnion(ScreenPrivacy.alwaysPrivateBundleIDs)
        }
        video = shown.leavingOut(
            rules,
            needsPage: exclusions?.hasOwnEntries == true,
            shownCopies: shownCopies
        )
    }

    package func mayLeave(_ frame: FrameRecord) throws -> Bool {
        guard let id = frame.id, let current = try video.frame(id: id),
            current.videoSegmentID == frame.videoSegmentID,
            current.capturedAt == frame.capturedAt
        else { return false }
        return try !allowed([current]).isEmpty
    }

    func frame(id: Int64) throws -> FrameRecord? {
        guard let frame = try video.frame(id: id) else { return nil }
        return try allowed([frame]).first
    }

    func frame(nearest date: Date, within reach: TimeInterval, displayID: UInt32?) throws
        -> FrameRecord?
    {
        func distance(_ frame: FrameRecord) -> TimeInterval {
            abs(frame.capturedAt.timeIntervalSince(date))
        }
        guard let nearest = try video.frame(nearest: date, displayID: displayID, within: reach),
            distance(nearest) <= reach
        else { return nil }
        if let frame = try allowed([nearest]).first { return frame }
        let around = try video.frames(from: date - reach, to: date + reach + 0.001)
            .filter { (displayID == nil || $0.displayID == displayID) && distance($0) <= reach }
        return try allowed(around).min { distance($0) < distance($1) }
    }

    func displays(near date: Date, within reach: TimeInterval) throws -> Set<UInt32> {
        let around = try video.frames(from: date - reach, to: date + reach + 0.001)
            .filter { abs($0.capturedAt.timeIntervalSince(date)) <= reach }
        return Set(try allowed(around).map(\.displayID))
    }

    func frame(outwardFrom date: Date, within reach: TimeInterval, displayID: UInt32?) throws
        -> FrameRecord?
    {
        var inner: TimeInterval = 0
        while inner < reach {
            let outer = min(inner + Self.searchStep, reach)
            let earlier = try video.frames(from: date - outer, to: date - inner)
            let later = try video.frames(from: date + inner, to: date + outer)
            let found = (earlier + later).filter { displayID == nil || $0.displayID == displayID }
            let nearest = try allowed(found).min {
                abs($0.capturedAt.timeIntervalSince(date))
                    < abs($1.capturedAt.timeIntervalSince(date))
            }
            if let nearest { return nearest }
            inner = outer
        }
        return nil
    }

    func frames(ofMoment row: Int64) throws -> [FrameRecord] {
        try allowed(video.frames(forMomentRowID: row))
    }

    func frames(from start: Date, to end: Date, displayID: UInt32?, limit: Int) throws
        -> [FrameRecord]
    {
        var shown: [FrameRecord] = []
        var from = start
        var seen: Set<Int64?> = []
        while true {
            let asked = limit + seen.count
            let found = try video.frames(from: from, to: end, displayID: displayID, limit: asked)
            shown += try allowed(found.filter { !seen.contains($0.id) })
            guard shown.count < limit, found.count == asked, let last = found.last else {
                return Array(shown.prefix(limit))
            }
            from = max(start, last.capturedAt - 0.001)
            seen = Set(found.filter { $0.capturedAt >= from - 0.001 }.map(\.id))
        }
    }

    private func allowed(_ frames: [FrameRecord]) throws -> [FrameRecord] {
        guard let exclusions, let files, !frames.isEmpty else { return frames }
        let lists = try CoverageReader(database: database, files: files).lists(of: frames)
        return frames.filter { frame in
            guard let id = frame.id else { return true }
            guard !lists.withPrivateWindows.contains(id), !lists.unread.contains(id)
            else { return false }
            guard let seen = lists.apps[id] else { return true }
            return !seen.bundleIDs.contains(where: exclusions.leavesOutOfVideo)
        }
    }
}

final class KnownExclusions: Sendable {
    private let last = OSAllocatedUnfairLock<ExclusionList?>(initialState: nil)
    private let inUse: LiveExclusions?

    init(_ inUse: LiveExclusions?) {
        self.inUse = inUse
    }

    func current(in directory: URL, keeping: @Sendable () -> Bool) throws -> ExclusionList {
        try last.withLock { previous in
            let saved = try ConfigFile.savedExclusions(in: directory)
            if let saved {
                if keeping() { previous = saved }
                return saved
            }
            return Self.strictest(previous, inUse?.current)
        }
    }

    private static func strictest(_ first: ExclusionList?, _ second: ExclusionList?)
        -> ExclusionList
    {
        guard var rules = first ?? second else { return .defaults }
        guard let second else { return rules }
        rules.bundleIDs.formUnion(second.bundleIDs)
        rules.hosts += second.hosts.filter { !rules.hosts.contains($0) }
        rules.recordsPrivateWindows = rules.recordsPrivateWindows && second.recordsPrivateWindows
        return rules
    }
}
