import Foundation
import RecallCore

package struct KeptEvidence: Equatable, Sendable {
    package let capturedAt: Date
    package let isFresh: Bool
    package let offsetMilliseconds: Int?
    package let source: SampleSource?
    package let session: CaptureSessionID
    package let restriction: FrameRestriction
    package let affectedWindows: [UInt32]
    package let apps: VisibleApps?
    package let rules: RecordedRules?
    package var seenApps: VisibleApps?

    package var listedApps: VisibleApps? { apps ?? seenApps }
}

package enum UnknownReason: Equatable, Sendable {
    case noRecord
    case deleted
    case hidden
    case unreadable
    case mismatch
}

package enum CoverageAnswer: Equatable, Sendable {
    case kept(KeptEvidence)
    case pending
    case missing(MissReason)
    case blocked(BlockReason)
    case unknown(UnknownReason)
}

package struct CoverageSpan: Equatable, Sendable {
    package var start: Date
    package var end: Date
    package var displayID: UInt32
    package var session: CaptureSessionID?
    package var answer: CoverageAnswer

    package init(
        start: Date,
        end: Date,
        displayID: UInt32,
        session: CaptureSessionID? = nil,
        answer: CoverageAnswer
    ) {
        self.start = start
        self.end = end
        self.displayID = displayID
        self.session = session
        self.answer = answer
    }
}

package protocol LiveCoverage: Sendable {
    func pendingSpans(from start: Date, to end: Date, displayID: UInt32) -> [CoverageSpan]
}

package enum ShareRefusal: Equatable, Sendable {
    case unknownProvenance
    case localOnly
    case unattributed
    case deleted
    case hidden
    case mismatch
    case unreadable
}

package struct FrameLists: Equatable, Sendable {
    package var apps: [Int64: VisibleApps] = [:]
    package var withPrivateWindows: Set<Int64> = []
    package var unread: Set<Int64> = []
}

package struct ShareProof: Equatable, Sendable {
    package let frameID: Int64
    package let capturedAt: Date
    package let displayID: UInt32
    package let session: CaptureSessionID
    package let sealedSHA256: Data
    package let apps: VisibleApps
    package let rules: RecordedRules?
}

package enum ShareVerdict: Equatable, Sendable {
    case allowed(ShareProof)
    case refused(ShareRefusal)
}

package struct LocalOnlyFrame: Equatable, Sendable {
    package let capturedAt: Date
    package let displayID: UInt32
    package let offsetMilliseconds: Int
    package let movie: LocalOnlyMovie
    package let session: CaptureSessionID
    package let restriction: FrameRestriction
    package let apps: VisibleApps?
}

package struct CoverageReader: Sendable {
    private let database: RecallDatabase
    private let files: LazyMediaFiles
    private let live: (any LiveCoverage)?

    package init(
        database: RecallDatabase,
        files: LazyMediaFiles,
        live: (any LiveCoverage)? = nil
    ) {
        self.database = database
        self.files = files
        self.live = live
    }

    private enum Kind { case shareable, localOnly, gap }

    private struct Found {
        let segment: VideoSegment
        let page: CoveragePage
        let kind: Kind
    }

    private enum Lookup {
        case none
        case broken(UnknownReason)
        case found(Found)
    }

    private struct Rows {
        var bySegment: [Int64: [Int: Date]] = [:]
    }

    package func coverage(from start: Date, to end: Date, displayID: UInt32) throws
        -> [CoverageSpan]
    {
        guard start < end else { return [] }
        guard let store = try? CoverageStore(main: files.store()) else {
            return [
                CoverageSpan(
                    start: start,
                    end: end,
                    displayID: displayID,
                    answer: .unknown(.unreadable)
                )
            ]
        }
        var claims: [CoverageSpan] = []
        var rows = Rows()
        for segment in try database.video.segments(from: start, to: end)
        where segment.displayID == displayID {
            switch lookup(segment, in: store) {
            case .none:
                continue
            case .broken(let reason):
                claims.append(
                    CoverageSpan(
                        start: segment.startedAt,
                        end: segment.endedAt,
                        displayID: displayID,
                        answer: .unknown(reason)
                    )
                )
            case .found(let found):
                for slot in found.page.slots where slot.start < end && slot.end > start {
                    claims.append(
                        CoverageSpan(
                            start: slot.start,
                            end: slot.end,
                            displayID: displayID,
                            session: found.page.session,
                            answer: try answer(for: slot, in: found, store: store, rows: &rows)
                        )
                    )
                }
            }
        }
        if let live {
            claims += live.pendingSpans(from: start, to: end, displayID: displayID).filter {
                $0.answer == .pending && $0.displayID == displayID && $0.start < $0.end
            }
        }
        return Self.flatten(claims, from: start, to: end, displayID: displayID)
    }

    package func origin(of frame: FrameRecord) throws -> CoverageAnswer {
        guard let id = frame.id, try database.video.frame(id: id) == frame else {
            return .unknown(gone)
        }
        guard let segment = try database.video.segment(id: frame.videoSegmentID) else {
            return .unknown(.deleted)
        }
        guard let store = try? CoverageStore(main: files.store()) else {
            return .unknown(.unreadable)
        }
        switch lookup(segment, in: store) {
        case .none:
            return .unknown(.noRecord)
        case .broken(let reason):
            return .unknown(reason)
        case .found(let found):
            guard found.kind == .shareable, frame.displayID == segment.displayID,
                let slot = found.page.freshSlot(at: frame.capturedAt),
                case .fresh(let offset, _) = slot.state, offset == frame.offsetMilliseconds
            else { return .unknown(.mismatch) }
            var rows = Rows()
            return try answer(for: slot, in: found, store: store, rows: &rows)
        }
    }

    package func shareVerdict(for frame: FrameRecord) throws -> ShareVerdict {
        let evidence: KeptEvidence
        switch try origin(of: frame) {
        case .kept(let kept): evidence = kept
        case .unknown(.noRecord): return .refused(.unknownProvenance)
        case .unknown(.deleted): return .refused(.deleted)
        case .unknown(.hidden): return .refused(.hidden)
        case .unknown(.unreadable): return .refused(.unreadable)
        case .unknown(.mismatch), .pending, .missing, .blocked: return .refused(.mismatch)
        }
        guard !evidence.restriction.isLocalOnly, evidence.isFresh else {
            return .refused(.localOnly)
        }
        guard let apps = evidence.apps else { return .refused(.unattributed) }
        guard let store = try? CoverageStore(main: files.store()) else {
            return .refused(.unreadable)
        }
        let claims = try claims(at: evidence.capturedAt, displayID: frame.displayID, in: store)
        guard claims == [.kept(evidence)] else { return .refused(.mismatch) }
        guard let id = frame.id,
            let segment = try database.video.segment(id: frame.videoSegmentID),
            case .page(let page) = store.page(forWitness: segment.file),
            let movie = page.movie
        else { return .refused(.mismatch) }
        guard page.attribution == .captureFilter else { return .refused(.unattributed) }
        guard page.freshSlot(at: evidence.capturedAt)?.apps == apps,
            let url = try? store.main.folder.url(for: segment.file),
            let sealed = try? CoverageStore.digest(of: url),
            sealed.bytes == movie.bytes, CoverageStore.hex(sealed.sha256) == movie.sha256
        else { return .refused(.mismatch) }
        return .allowed(
            ShareProof(
                frameID: id,
                capturedAt: evidence.capturedAt,
                displayID: frame.displayID,
                session: evidence.session,
                sealedSHA256: sealed.sha256,
                apps: apps,
                rules: evidence.rules
            )
        )
    }

    package func lists(of frames: [FrameRecord]) throws -> FrameLists {
        let media = try files.store()
        guard let store = try? CoverageStore(main: media) else {
            return FrameLists(unread: Set(frames.compactMap(\.id)))
        }
        var known = FrameLists()
        for (segmentID, group) in Dictionary(grouping: frames, by: \.videoSegmentID) {
            guard let segment = try database.video.segment(id: segmentID) else { continue }
            let found: Found
            switch lookup(segment, in: store) {
            case .none: continue
            case .found(let page) where page.kind == .shareable && !page.page.hasUnreadRules:
                found = page
            case .broken, .found:
                known.unread.formUnion(group.compactMap(\.id))
                continue
            }
            if found.page.rules?.recordedPrivateWindows == true {
                known.withPrivateWindows.formUnion(group.compactMap(\.id))
            }
            for frame in group {
                guard let id = frame.id, frame.displayID == segment.displayID,
                    let slot = found.page.freshSlot(at: frame.capturedAt),
                    case .fresh(let offset, _) = slot.state, offset == frame.offsetMilliseconds
                else { continue }
                known.apps[id] = slot.listedApps
            }
        }
        return known
    }

    package func localOnlyFrames(from start: Date, to end: Date, displayID: UInt32? = nil) throws
        -> [LocalOnlyFrame]
    {
        guard start < end, let store = try? CoverageStore(main: files.store()) else { return [] }
        var frames: [LocalOnlyFrame] = []
        for segment in try database.video.segments(from: start, to: end)
        where displayID == nil || segment.displayID == displayID {
            guard case .found(let found) = lookup(segment, in: store), found.kind == .localOnly,
                let movie = found.page.movie,
                let digest = CoverageStore.data(hex: movie.sha256)
            else { continue }
            let local = LocalOnlyMovie(
                file: movie.file,
                displayID: segment.displayID,
                startedAt: segment.startedAt,
                endedAt: segment.endedAt,
                width: movie.width,
                height: movie.height,
                bytes: movie.bytes,
                sealedSHA256: digest
            )
            for slot in found.page.slots where slot.start >= start && slot.start < end {
                guard case .fresh(let offset, _) = slot.state,
                    !hides(slot.apps, at: slot.start, through: slot.end, unattributedHides: true)
                else { continue }
                frames.append(
                    LocalOnlyFrame(
                        capturedAt: slot.start,
                        displayID: segment.displayID,
                        offsetMilliseconds: offset,
                        movie: local,
                        session: found.page.session,
                        restriction: found.page.restriction(of: slot),
                        apps: slot.apps
                    )
                )
            }
        }
        return frames.sorted { $0.capturedAt < $1.capturedAt }
    }

    package func savedEveryWindow(from start: Date, to end: Date) throws -> Bool {
        guard start < end, let store = try? CoverageStore(main: files.store()) else { return false }
        return try database.video.segments(from: start, to: end).contains { segment in
            guard case .found(let found) = lookup(segment, in: store), found.kind == .localOnly
            else { return false }
            return found.page.slots.contains {
                $0.start < end && $0.affectedWindows.contains(CaptureVisibility.noWindow)
            }
        }
    }

    package func isLive(_ frame: LocalOnlyFrame) throws -> Bool {
        try localOnlyFrames(
            from: frame.capturedAt,
            to: frame.capturedAt.addingTimeInterval(CoverageLimits.timeTolerance),
            displayID: frame.displayID
        ).contains(frame)
    }

    package func movieStore() throws -> EncryptedFileStore {
        try CoverageStore(main: files.store()).sealed
    }

    private func claims(at instant: Date, displayID: UInt32, in store: CoverageStore) throws
        -> [CoverageAnswer]
    {
        let early = instant.addingTimeInterval(-CoverageLimits.timeTolerance)
        let late = instant.addingTimeInterval(CoverageLimits.timeTolerance)
        var claims: [CoverageAnswer] = []
        var rows = Rows()
        for segment in try database.video.segments(from: early, to: late)
        where segment.displayID == displayID {
            switch lookup(segment, in: store) {
            case .none:
                continue
            case .broken(let reason):
                claims.append(.unknown(reason))
            case .found(let found):
                for slot in found.page.slots where slot.start <= instant && instant < slot.end {
                    claims.append(try answer(for: slot, in: found, store: store, rows: &rows))
                }
            }
        }
        if let live {
            claims += live.pendingSpans(from: early, to: late, displayID: displayID)
                .filter { $0.displayID == displayID && $0.start <= instant && instant < $0.end }
                .map(\.answer)
        }
        return claims
    }

    private var gone: UnknownReason {
        database.video.hidden.isEmpty ? .deleted : .hidden
    }

    private func hides(
        _ apps: VisibleApps?,
        at time: Date,
        through end: Date,
        unattributedHides: Bool
    ) -> Bool {
        let filter = database.video.hidden
        guard !filter.isEmpty else { return false }
        guard let apps else { return unattributedHides }
        if apps.browserWindows > 0 && !filter.hosts.isEmpty { return true }
        let judgedByRow = !unattributedHides && !filter.hidesRecallItself
        return apps.bundleIDs.contains {
            if judgedByRow, OwnApp.isRecall($0) { return false }
            return filter.hidesScreen(bundleID: $0, url: nil, at: time, through: end)
        }
    }

    private func lookup(_ segment: VideoSegment, in store: CoverageStore) -> Lookup {
        let page: CoveragePage
        switch store.page(forWitness: segment.file) {
        case .none: return .none
        case .unreadable: return .broken(.unreadable)
        case .page(let read): page = read
        }
        func near(_ one: Date, _ other: Date) -> Bool {
            abs(one.timeIntervalSince(other)) < CoverageLimits.timeTolerance
        }
        guard page.displayID == segment.displayID, near(page.start, segment.startedAt),
            near(page.end, segment.endedAt)
        else { return .broken(.mismatch) }
        let onMain = Self.size(of: segment.file, in: store.main) != nil
        guard let movie = page.movie else {
            guard segment.bytes == 0, !onMain else { return .broken(.mismatch) }
            return .found(Found(segment: segment, page: page, kind: .gap))
        }
        guard movie.bytes == segment.bytes, movie.width == segment.width,
            movie.height == segment.height
        else { return .broken(.mismatch) }
        guard page.isLocalOnly else {
            guard movie.file == segment.file else { return .broken(.mismatch) }
            return .found(Found(segment: segment, page: page, kind: .shareable))
        }
        guard !onMain, movie.file == CoverageFiles.localPath(forWitness: segment.file),
            Self.size(of: movie.file, in: store.sealed) == movie.bytes
        else { return .broken(.mismatch) }
        return .found(Found(segment: segment, page: page, kind: .localOnly))
    }

    private static func size(of file: String, in store: EncryptedFileStore) -> Int? {
        guard let url = try? store.folder.url(for: file) else { return nil }
        return try? EncryptedFileStore.size(of: url)
    }

    private func answer(
        for slot: CoverageSlot,
        in found: Found,
        store: CoverageStore,
        rows: inout Rows
    ) throws -> CoverageAnswer {
        let restriction = found.page.restriction(of: slot)
        switch slot.state {
        case .missing(let reason):
            return .missing(reason)
        case .blocked(let reason):
            return .blocked(reason)
        case .fresh(let offset, let source):
            if found.kind == .shareable {
                guard let saved = try savedFrames(of: found.segment, rows: &rows)[offset],
                    abs(saved.timeIntervalSince(slot.start)) < CoverageLimits.timeTolerance
                else { return .unknown(gone) }
            }
            let unattributed = found.kind == .localOnly
            if hides(
                slot.listedApps,
                at: slot.start,
                through: slot.end,
                unattributedHides: unattributed
            ) {
                return .unknown(.hidden)
            }
            return .kept(
                KeptEvidence(
                    capturedAt: slot.start,
                    isFresh: true,
                    offsetMilliseconds: offset,
                    source: source,
                    session: found.page.session,
                    restriction: restriction,
                    affectedWindows: slot.affectedWindows,
                    apps: slot.apps,
                    rules: found.page.rules,
                    seenApps: slot.seenApps
                )
            )
        case .unchanged(let since):
            let sample = try sample(at: since, near: found, store: store, rows: &rows)
            guard case .kept(let kept) = sample else { return sample }
            let strict = kept.restriction.isLocalOnly ? kept.restriction : restriction
            let listed = slot.listedApps ?? kept.listedApps
            let isProven = slot.seenApps == nil && kept.seenApps == nil
            let unattributed = strict.isLocalOnly
            if hides(listed, at: slot.start, through: slot.end, unattributedHides: unattributed) {
                return .unknown(.hidden)
            }
            return .kept(
                KeptEvidence(
                    capturedAt: kept.capturedAt,
                    isFresh: false,
                    offsetMilliseconds: nil,
                    source: nil,
                    session: found.page.session,
                    restriction: strict,
                    affectedWindows: slot.affectedWindows,
                    apps: isProven ? listed : nil,
                    rules: kept.rules,
                    seenApps: isProven ? nil : listed
                )
            )
        }
    }

    private func sample(
        at since: Date,
        near found: Found,
        store: CoverageStore,
        rows: inout Rows
    ) throws -> CoverageAnswer {
        if let slot = found.page.freshSlot(at: since) {
            return try answer(for: slot, in: found, store: store, rows: &rows)
        }
        var reason = UnknownReason.noRecord
        let instant = since.addingTimeInterval(CoverageLimits.timeTolerance)
        for segment in try database.video.segments(from: since, to: instant)
        where segment.displayID == found.segment.displayID && segment.id != found.segment.id {
            switch lookup(segment, in: store) {
            case .none:
                continue
            case .broken(let why):
                reason = why
            case .found(let other):
                guard let slot = other.page.freshSlot(at: since) else { continue }
                return try answer(for: slot, in: other, store: store, rows: &rows)
            }
        }
        return .unknown(reason)
    }

    private func savedFrames(of segment: VideoSegment, rows: inout Rows) throws -> [Int: Date] {
        guard let id = segment.id else { return [:] }
        if let known = rows.bySegment[id] { return known }
        var saved: [Int: Date] = [:]
        let frames = try database.video.frames(
            from: segment.startedAt.addingTimeInterval(-1),
            to: segment.endedAt.addingTimeInterval(1)
        )
        for frame in frames where frame.videoSegmentID == id {
            saved[frame.offsetMilliseconds] = frame.capturedAt
        }
        rows.bySegment[id] = saved
        return saved
    }

    private static func rank(_ answer: CoverageAnswer) -> Int {
        switch answer {
        case .unknown(.noRecord): 0
        case .pending: 1
        case .missing: 2
        case .kept(let kept): kept.restriction.isLocalOnly ? 4 : 3
        case .blocked: 5
        case .unknown: 6
        }
    }

    static func flatten(
        _ claims: [CoverageSpan],
        from start: Date,
        to end: Date,
        displayID: UInt32
    ) -> [CoverageSpan] {
        let ordered = claims.sorted { $0.start < $1.start }
        var cuts: Set<Date> = [start, end]
        for claim in ordered {
            for edge in [claim.start, claim.end] where edge > start && edge < end {
                cuts.insert(edge)
            }
        }
        let edges = cuts.sorted()
        var spans: [CoverageSpan] = []
        var active: [CoverageSpan] = []
        var next = 0
        for (low, high) in zip(edges, edges.dropFirst()) {
            while next < ordered.count, ordered[next].start <= low {
                active.append(ordered[next])
                next += 1
            }
            active.removeAll { $0.end <= low }
            let best = active.filter { $0.end >= high }.max {
                rank($0.answer) < rank($1.answer)
            }
            let span = CoverageSpan(
                start: low,
                end: high,
                displayID: displayID,
                session: best?.session,
                answer: best?.answer ?? .unknown(.noRecord)
            )
            if let last = spans.last, last.end == low, last.answer == span.answer,
                last.session == span.session
            {
                spans[spans.count - 1].end = high
            } else {
                spans.append(span)
            }
        }
        return spans
    }
}
