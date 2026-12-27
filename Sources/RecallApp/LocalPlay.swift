import CoreGraphics
import Foundation
import RecallCore
import RecallScreen
import RecallStorage
import os

enum LocalPlayStatus: Equatable, Sendable {
    case saving
    case missing(MissReason)
    case blocked(BlockReason)
    case unknown(UnknownReason)
    case ambiguous
    case displaysDiffer
    case lastAttempt(BlockReason, age: TimeInterval)

    var message: String {
        switch self {
        case .saving: "This screen is still being saved."
        case .missing(let reason): "No screen was captured here. \(Self.detail(reason))"
        case .blocked(let reason): Self.detail(reason)
        case .unknown(.noRecord): "There is no capture record for this time."
        case .unknown(.deleted): "This screen was deleted."
        case .unknown(.hidden): "This time is hidden."
        case .unknown(.unreadable): "The capture record for this time could not be read."
        case .unknown(.mismatch): "The capture record does not match the saved screen."
        case .ambiguous: "More than one saved screen matches this time, so none is shown."
        case .displaysDiffer: "Displays recorded different things at this time."
        case .lastAttempt(let reason, let age):
            "There is no capture record for this time. On one display, the latest recorded "
                + "attempt, \(Self.ago(age)), was not kept because \(Self.attempt(reason))."
        }
    }

    private static func ago(_ age: TimeInterval) -> String {
        age < 1 ? "less than a second earlier" : "\(Int(age)) s earlier"
    }

    private static func attempt(_ reason: BlockReason) -> String {
        switch reason {
        case .privateWindow: "a private window was on screen"
        case .blockedApp: "a blocked app was on screen"
        case .blockedSite: "a blocked site was on screen"
        case .addressUnavailable: "a page address could not be read"
        case .frontChanged: "the front window changed during capture"
        case .unidentifiedApp: "the front app could not be identified"
        case .away: "the Mac was locked or asleep"
        case .paused: "recording was paused"
        }
    }

    private static func detail(_ reason: MissReason) -> String {
        switch reason {
        case .filterChanging, .filterSettling: "Capture was adjusting to a window change."
        case .unjudgedWindow, .windowAppeared: "A new window had not been checked yet."
        case .holdFull, .savingBehind: "Saving fell behind."
        case .filterFailed, .copyFailed: "The screen could not be read."
        case .sourceIdle: "The display sent no new picture."
        case .sourceStopped: "Screen capture had stopped."
        case .displayChanged: "The display changed."
        case .clockChanged: "The clock changed."
        case .other: "The reason was not recorded."
        }
    }

    private static func detail(_ reason: BlockReason) -> String {
        switch reason {
        case .privateWindow: "A private window was on screen, so it was not kept."
        case .blockedApp: "A blocked app was on screen, so it was not kept."
        case .blockedSite: "A blocked site was on screen, so it was not kept."
        case .addressUnavailable: "A page address could not be read, so it was not kept."
        case .frontChanged: "The front window changed during capture, so it was not kept."
        case .unidentifiedApp: "The front app could not be identified, so it was not kept."
        case .away: "The Mac was locked or asleep."
        case .paused: "Recording was paused."
        }
    }
}

struct LocalPicture: Equatable, Sendable {
    let requested: Date
    let frame: LocalOnlyFrame
    let from: Date
    let until: Date
    let confirmed: Bool
    var windows: [UInt32] = []

    var savesEveryWindow: Bool { windows.contains(CaptureVisibility.noWindow) }
    var holdsFront: Bool { savesEveryWindow && windows.count > 1 }
    var capturedAt: Date { frame.capturedAt }
    var displayID: UInt32 { frame.displayID }

    func covers(_ time: Date) -> Bool { from <= time && time < until }

    func age(at time: Date) -> TimeInterval { max(0, time.timeIntervalSince(capturedAt)) }
}

enum LocalPlayView: Equatable, Sendable {
    case shareable(capturedAt: Date, displayID: UInt32)
    case local(LocalPicture)
    case withheld(LocalPlayStatus)
}

extension LocalPlayView {
    var attempt: (reason: BlockReason, age: TimeInterval)? {
        guard case .withheld(.lastAttempt(let reason, let age)) = self else { return nil }
        return (reason, age)
    }
}

struct LocalPlayChanged: Error, Equatable {}

final class LocalPlayLive: Sendable {
    static let shared = LocalPlayLive()

    private let current = OSAllocatedUnfairLock<(any LiveCoverage)?>(initialState: nil)

    var source: (any LiveCoverage)? { current.withLock { $0 } }

    func use(_ live: (any LiveCoverage)?) { current.withLock { $0 = live } }
}

struct LocalPlayLookup: Sendable {
    static let tick: TimeInterval = 0.001
    static let sameFrame: TimeInterval = 0.003
    static let lookback: TimeInterval = 600
    static let horizon: TimeInterval = 1
    static let hold: TimeInterval = 2
    static let bridge: TimeInterval = 10

    private let database: RecallDatabase
    private let coverage: CoverageReader
    private let movies: LocalPlayMovies
    private let live: (any LiveCoverage)?

    init(
        context: CaptureContext,
        hidden: ShareFilter,
        live: (any LiveCoverage)? = LocalPlayLive.shared.source,
        movies: LocalPlayMovies = LocalPlayMovies()
    ) {
        database = context.database
        self.movies = movies
        self.live = live
        coverage = CoverageReader(
            database: context.database.hiding(hidden),
            files: context.mediaFiles,
            live: live
        )
    }

    func evidenced(from start: Date, to end: Date, near displays: Set<UInt32>) throws
        -> Set<UInt32>
    {
        guard start < end else { return [] }
        let local = try coverage.localOnlyFrames(
            from: start.addingTimeInterval(-Self.lookback),
            to: end,
            displayID: nil
        )
        var found = Set(local.map(\.displayID))
        for display in displays where !found.contains(display) {
            let spans = try coverage.coverage(from: start, to: end, displayID: display)
            let recorded = spans.contains {
                $0.answer != .unknown(.noRecord) && $0.answer != .unknown(.unreadable)
            }
            if recorded { found.insert(display) }
        }
        return found
    }

    func views(at time: Date, among displays: Set<UInt32>) throws -> [UInt32: LocalPlayView] {
        var views: [UInt32: LocalPlayView] = [:]
        for display in displays { views[display] = try view(at: time, displayID: display) }
        return views
    }

    func view(at time: Date, among displays: Set<UInt32>, preferring display: UInt32?) throws
        -> LocalPlayView
    {
        Self.choose(try views(at: time, among: displays), preferring: display)
    }

    static func choose(_ views: [UInt32: LocalPlayView], preferring display: UInt32?)
        -> LocalPlayView
    {
        let nothing = LocalPlayView.withheld(.unknown(.noRecord))
        let recorded = views.mapValues { $0.attempt == nil ? $0 : nothing }
        let chosen = chooseRecorded(recorded, preferring: display)
        guard chosen == nothing else { return chosen }
        let attempts = views.sorted { $0.key < $1.key }.compactMap(\.value.attempt)
        guard let youngest = attempts.min(by: { $0.age < $1.age }) else { return nothing }
        return .withheld(.lastAttempt(youngest.reason, age: youngest.age))
    }

    private static func chooseRecorded(
        _ views: [UInt32: LocalPlayView],
        preferring display: UInt32?
    ) -> LocalPlayView {
        let nothing = LocalPlayView.withheld(.unknown(.noRecord))
        let shown = views.values.filter { if case .withheld = $0 { false } else { true } }
        if shown.count > 1, let inFront = front(of: Array(shown)) { return inFront }
        if let display, let chosen = views[display], chosen != nothing { return chosen }
        if shown.count > 1 { return .withheld(.ambiguous) }
        if let only = shown.first { return only }
        var reasons: [LocalPlayView] = []
        for view in views.values where view != nothing && !reasons.contains(view) {
            reasons.append(view)
        }
        guard let only = reasons.first else { return nothing }
        return reasons.count == 1 ? only : .withheld(.displaysDiffer)
    }

    private static func front(of views: [LocalPlayView]) -> LocalPlayView? {
        let pictures = views.compactMap { view -> LocalPicture? in
            guard case .local(let picture) = view, picture.savesEveryWindow else { return nil }
            return picture
        }
        guard pictures.count == views.count else { return nil }
        return pictures.max { one, other in
            if one.holdsFront != other.holdsFront { return other.holdsFront }
            if one.capturedAt != other.capturedAt { return one.capturedAt < other.capturedAt }
            return one.displayID > other.displayID
        }
        .map(LocalPlayView.local)
    }

    func view(at time: Date, displayID: UInt32) throws -> LocalPlayView {
        let recorded = try recorded(at: time, displayID: displayID)
        guard recorded == .withheld(.unknown(.noRecord)) else { return recorded }
        if let reason = (live as? CaptureCoverage)?.explanation(at: time) {
            return .withheld(.blocked(reason))
        }
        let near = try coverage.coverage(
            from: time.addingTimeInterval(-Self.hold),
            to: time.addingTimeInterval(Self.tick),
            displayID: displayID
        )
        guard
            let attempt = CaptureExplanation.lastAttempt(
                at: time,
                displayID: displayID,
                in: near,
                hold: Self.hold
            ),
            try database.video.frames(
                from: attempt.at,
                to: time.addingTimeInterval(Self.tick),
                displayID: displayID,
                limit: 1
            ).isEmpty
        else { return recorded }
        return .withheld(.lastAttempt(attempt.reason, age: time.timeIntervalSince(attempt.at)))
    }

    private func recorded(at time: Date, displayID: UInt32) throws -> LocalPlayView {
        let here = try coverage.coverage(
            from: time,
            to: time.addingTimeInterval(Self.tick),
            displayID: displayID
        )
        guard let span = here.first, span.start <= time, time < span.end else {
            return .withheld(.unknown(.noRecord))
        }
        if case .kept(let kept) = span.answer {
            return try picture(of: kept, at: time, displayID: displayID)
        }
        guard span.answer == .unknown(.noRecord) else {
            return .withheld(Self.status(span.answer))
        }
        guard let last = try lastLocal(before: time, displayID: displayID),
            time < last.movie.endedAt.addingTimeInterval(Self.bridge)
        else { return .withheld(.unknown(.noRecord)) }
        let at = try coverage.coverage(
            from: last.capturedAt,
            to: last.capturedAt.addingTimeInterval(Self.tick),
            displayID: displayID
        )
        guard case .kept(let kept)? = at.first?.answer, kept.isFresh,
            kept.capturedAt == last.capturedAt,
            time < last.capturedAt.addingTimeInterval(Self.reach(of: kept)),
            try time < shownUntil(last, kept: kept)
        else { return .withheld(.unknown(.noRecord)) }
        return try picture(of: kept, at: time, displayID: displayID)
    }

    private func shownUntil(_ frame: LocalOnlyFrame, kept: KeptEvidence) throws -> Date {
        let end = frame.movie.endedAt
        guard kept.affectedWindows.contains(CaptureVisibility.noWindow) else { return end }
        let next = try coverage.localOnlyFrames(
            from: end,
            to: end.addingTimeInterval(Self.bridge),
            displayID: frame.displayID
        )
        .first { $0.capturedAt >= end }
        guard let next, next.session == frame.session else { return end }
        return next.capturedAt
    }

    private static func reach(of kept: KeptEvidence) -> TimeInterval {
        kept.affectedWindows.contains(CaptureVisibility.noWindow) ? lookback : hold
    }

    private func lastLocal(before time: Date, displayID: UInt32) throws -> LocalOnlyFrame? {
        for reach in [Self.hold, Self.lookback] {
            let found = try coverage.localOnlyFrames(
                from: time.addingTimeInterval(-reach),
                to: time.addingTimeInterval(Self.tick),
                displayID: displayID
            )
            if let last = found.last { return last }
        }
        return nil
    }

    private func picture(of kept: KeptEvidence, at time: Date, displayID: UInt32) throws
        -> LocalPlayView
    {
        guard kept.capturedAt <= time else { return .withheld(.unknown(.mismatch)) }
        let from = kept.capturedAt.addingTimeInterval(-Self.sameFrame)
        let to = kept.capturedAt.addingTimeInterval(Self.sameFrame + Self.tick)
        let rows = try database.video.frames(from: from, to: to, displayID: displayID, limit: 2)
        let local = try coverage.localOnlyFrames(from: from, to: to, displayID: displayID)
        guard kept.restriction.isLocalOnly else {
            guard local.isEmpty, rows.count == 1 else { return .withheld(.ambiguous) }
            let apart = abs(rows[0].capturedAt.timeIntervalSince(kept.capturedAt))
            guard apart < CoverageLimits.timeTolerance else {
                return .withheld(.unknown(.mismatch))
            }
            return .shareable(capturedAt: kept.capturedAt, displayID: displayID)
        }
        guard rows.isEmpty, local.count == 1 else {
            return .withheld(rows.isEmpty && local.isEmpty ? .unknown(.deleted) : .ambiguous)
        }
        let frame = local[0]
        guard frame.capturedAt == kept.capturedAt, frame.displayID == displayID,
            frame.movie.displayID == displayID, frame.session == kept.session,
            frame.restriction == kept.restriction, frame.offsetMilliseconds >= 0,
            try coverage.isLive(frame)
        else { return .withheld(.unknown(.mismatch)) }
        return try run(of: frame, kept: kept, at: time)
    }

    private func run(of frame: LocalOnlyFrame, kept: KeptEvidence, at time: Date) throws
        -> LocalPlayView
    {
        let display = frame.displayID
        let chain = try coverage.coverage(
            from: frame.capturedAt,
            to: time.addingTimeInterval(Self.horizon),
            displayID: display
        )
        guard let opening = chain.first, opening.start <= frame.capturedAt,
            case .kept(let first) = opening.answer, first.isFresh,
            first.capturedAt == frame.capturedAt,
            let index = chain.firstIndex(where: { $0.start <= time && time < $0.end })
        else { return .withheld(.unknown(.mismatch)) }
        func same(_ link: CoverageSpan) -> Bool {
            guard case .kept(let other) = link.answer else { return false }
            return other.capturedAt == kept.capturedAt && other.session == kept.session
                && other.restriction == kept.restriction && link.displayID == display
        }
        let held = min(
            frame.capturedAt.addingTimeInterval(Self.reach(of: kept)),
            try shownUntil(frame, kept: kept)
        )
        func open(_ link: CoverageSpan) -> Bool {
            link.answer == .unknown(.noRecord) && link.start < held
        }
        let confirmed = same(chain[index])
        let unbroken = chain[...index].allSatisfy { same($0) || open($0) }
        guard confirmed || (open(chain[index]) && unbroken) else {
            return .withheld(.unknown(.noRecord))
        }
        let fits = { (link: CoverageSpan) in confirmed ? same(link) : same(link) || open(link) }
        var low = index
        while low > 0, fits(chain[low - 1]), chain[low - 1].end >= chain[low].start { low -= 1 }
        var high = index
        while high + 1 < chain.count, fits(chain[high + 1]),
            chain[high + 1].start <= chain[high].end
        {
            high += 1
        }
        let from = low == 0 ? frame.capturedAt : chain[low].start
        var until = chain[high].end
        if !confirmed { until = min(until, held) }
        if let next = try nextFrame(after: frame, from: from, before: until) {
            guard next > time else {
                return .withheld(confirmed ? .ambiguous : .unknown(.noRecord))
            }
            until = next
        }
        guard from <= time, time < until else { return .withheld(.unknown(.noRecord)) }
        return .local(
            LocalPicture(
                requested: time,
                frame: frame,
                from: from,
                until: until,
                confirmed: confirmed,
                windows: kept.affectedWindows
            )
        )
    }

    private func nextFrame(after frame: LocalOnlyFrame, from: Date, before end: Date) throws
        -> Date?
    {
        let after = frame.capturedAt.addingTimeInterval(CoverageLimits.timeTolerance)
        let start = max(from, after)
        guard start < end else { return nil }
        let display = frame.displayID
        let rows = try database.video.frames(from: start, to: end, displayID: display, limit: 1)
        let local = try coverage.localOnlyFrames(from: start, to: end, displayID: display)
        return ([rows.first?.capturedAt, local.first?.capturedAt].compactMap { $0 }).min()
    }

    func image(of picture: LocalPicture, preview: Bool = false) async throws -> CGImage {
        try recheck(picture)
        let movie = picture.frame.movie
        let bytes = try await movies.bytes(of: movie, from: coverage)
        let image = try await MemoryMovieFrame.image(
            movie: bytes,
            offsetMilliseconds: picture.frame.offsetMilliseconds,
            elapsed: picture.capturedAt.timeIntervalSince(movie.startedAt),
            preview: preview
        )
        try Task.checkCancellation()
        try recheck(picture)
        return image
    }

    func recheck(_ picture: LocalPicture) throws {
        let now = try view(at: picture.requested, displayID: picture.displayID)
        guard case .local(let again) = now, again.frame == picture.frame,
            again.covers(picture.requested)
        else {
            throw LocalPlayChanged()
        }
    }

    private static func status(_ answer: CoverageAnswer) -> LocalPlayStatus {
        switch answer {
        case .kept: .unknown(.mismatch)
        case .pending: .saving
        case .missing(let reason): .missing(reason)
        case .blocked(let reason): .blocked(reason)
        case .unknown(let reason): .unknown(reason)
        }
    }
}

actor LocalPlayMovies {
    private var cached: (movie: LocalOnlyMovie, bytes: Data)?

    func bytes(of movie: LocalOnlyMovie, from coverage: CoverageReader) throws -> Data {
        if let cached, cached.movie == movie { return cached.bytes }
        cached = nil
        let bytes = try coverage.movieStore().read(movie.file, sealedSHA256: movie.sealedSHA256)
        cached = (movie, bytes)
        return bytes
    }
}

enum LocalPlayShown: Sendable {
    case picture(LocalPicture, CGImage)
    case status(LocalPlayStatus)
}

actor LocalPlayScreen {
    private let movies = LocalPlayMovies()
    private var last: (frame: LocalOnlyFrame, image: CGImage)?

    func displays(
        from start: Date,
        to end: Date,
        near displays: Set<UInt32>,
        context: CaptureContext,
        hidden: @Sendable () throws -> ShareFilter
    ) throws -> Set<UInt32> {
        try LocalPlayLookup(context: context, hidden: hidden(), movies: movies)
            .evidenced(from: start, to: end, near: displays)
    }

    func show(
        at time: Date,
        among displays: Set<UInt32>,
        preferring display: UInt32?,
        context: CaptureContext,
        hidden: @Sendable () throws -> ShareFilter,
        preview: Bool
    ) async throws -> LocalPlayShown? {
        guard !displays.isEmpty else { return nil }
        let lookup = LocalPlayLookup(context: context, hidden: try hidden(), movies: movies)
        switch try lookup.view(at: time, among: displays, preferring: display) {
        case .shareable, .withheld(.unknown(.noRecord)):
            return nil
        case .withheld(let status):
            return .status(status)
        case .local(let picture):
            if let last, last.frame == picture.frame { return .picture(picture, last.image) }
            let image = try await lookup.image(of: picture, preview: preview)
            last = (picture.frame, image)
            return .picture(picture, image)
        }
    }
}
