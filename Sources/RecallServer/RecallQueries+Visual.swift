import CoreGraphics
import CryptoKit
import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage

package enum VisualWithheld: Error, Equatable, Sendable {
    case approvalMismatch
    case unprovenOrigin
    case unknownAddress
    case deleted
    case sourceMissing
    case sourceAmbiguous
    case unprovenApp
    case protected
    case hidden
    case away
    case stale
    case future
    case visualRecordOff
    case tooLarge
    case unreadable
    case settingsUnreadable
}

package enum VisualLookupIssue: Equatable, Sendable {
    case noMatch, unverified, foreground, severalDisplays, withheld

    init(_ error: Error) {
        switch error as? VisualWithheld {
        case .unprovenOrigin: self = .unverified
        case .sourceMissing, .unprovenApp: self = .foreground
        default: self = .withheld
        }
    }
}

struct VisualSeveralDisplays: Error, Equatable {
    let displays: [UInt32]
}

package struct VisualStill: Equatable, Sendable {
    package let frameID: Int64
    package let capturedAt: Date
    package let displayID: UInt32
    package let appName: String
    package let image: Data
    package let mimeType: String
    package let width: Int
    package let height: Int
    package let sha256: String
    package var crop: VisualCrop?
}

package enum VisualAsk: Equatable, Sendable {
    case instant(Date)
    case interval(since: Date, until: Date)

    var instant: Date? {
        guard case .instant(let at) = self else { return nil }
        return at
    }

    var end: Date {
        switch self {
        case .instant(let at): at
        case .interval(_, let until): until
        }
    }
}

struct VisualPolicy: Sendable {
    let exclusions: ExclusionList
    let hidden: ShareFilter
    let visualRecordOff: Bool
    let pictures: PictureRules

    init(config: RecallConfig, exclusions known: ExclusionList) {
        var protected = known
        protected.recordsPrivateWindows = false
        exclusions = protected
        hidden = config.claudeHidden
        visualRecordOff = config.visualRecord.enabled == false
        pictures = PictureRules(protected, config: config)
    }
}

struct VisualSource: Equatable, Sendable {
    let frame: FrameRecord
    let segment: VideoSegment
    let momentID: UUID
    let appName: String
    let surface: VisualSurface
}

struct VisualEvidence: Sendable {
    let raw: RecallDatabase
    let shared: RecallDatabase
    let policy: VisualPolicy
    let pictures: PictureSharing
    let origin: any VisualOrigin
    let files: LazyMediaFiles?

    static func unknownAddress(bundleID: String, url: String?) -> Bool {
        BrowserURLReader.isBrowser(bundleID: bundleID)
            && (url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func source(frameID: Int64, through asked: Date?, now: Date) throws -> VisualSource {
        if policy.visualRecordOff { throw VisualWithheld.visualRecordOff }
        guard let frame = try raw.video.frame(id: frameID) else { throw VisualWithheld.deleted }
        guard try shared.video.frame(id: frameID) == frame else { throw VisualWithheld.hidden }
        let captured = frame.capturedAt
        let through = asked ?? captured
        guard through <= now else { throw VisualWithheld.future }
        let surface = try origin.surface(of: frame, database: shared, files: files)
        guard case .witnessed(let apps, let browserWindows, let rules) = surface, !apps.isEmpty,
            browserWindows >= 0
        else { throw VisualWithheld.unprovenOrigin }
        for app in apps {
            guard !app.isEmpty else { throw VisualWithheld.unprovenOrigin }
            if policy.exclusions.leavesOutOfVideo(bundleID: app) {
                throw VisualWithheld.protected
            }
            if OwnApp.isRecall(app) {
                guard let row = frame.momentRowID,
                    try raw.showsWindowCopy(row: row, under: policy.hidden)
                else { throw VisualWithheld.hidden }
                continue
            }
            if policy.hidden.hides(bundleID: app, url: nil, at: captured, through: through) {
                throw VisualWithheld.hidden
            }
        }
        let browsing =
            browserWindows > 0 || apps.contains { BrowserURLReader.isBrowser(bundleID: $0) }
        if browsing, !policy.hidden.hosts.isEmpty { throw VisualWithheld.hidden }
        guard
            policy.pictures.leftOutEverything(
                beside: apps,
                browserWindows: browserWindows,
                by: rules
            )
        else { throw VisualWithheld.protected }
        guard let segment = try raw.video.segment(id: frame.videoSegmentID) else {
            throw VisualWithheld.deleted
        }
        guard through >= captured, through < segment.endedAt,
            through.timeIntervalSince(captured) <= RecallQueries.visualStaleLimit
        else { throw VisualWithheld.stale }
        do {
            try ExactFrameImage.validate(frame, segment: segment, database: raw)
        } catch {
            throw VisualWithheld.sourceAmbiguous
        }
        guard segment.bytes > 0, segment.bytes <= RecallQueries.visualSegmentByteLimit else {
            throw VisualWithheld.tooLarge
        }
        let allowance = PendingMediaRows.momentLinkAllowance
        let frames = try raw.video.frames(from: captured - allowance, to: through + allowance)
            .filter { $0.displayID == frame.displayID }
        guard frames.filter({ $0.capturedAt == captured }).count == 1 else {
            throw VisualWithheld.sourceAmbiguous
        }
        guard !frames.contains(where: { $0.capturedAt > captured && $0.capturedAt <= through })
        else { throw VisualWithheld.stale }
        guard
            try raw.moments.awayStretches(from: captured - allowance, to: through + allowance)
                .isEmpty
        else { throw VisualWithheld.away }
        guard let rowID = frame.momentRowID,
            let linked = try raw.moments.moments(rowIDs: [rowID])[rowID]
        else { throw VisualWithheld.sourceMissing }
        func seenUntil(_ moment: Moment) -> Date {
            max(moment.timestamp, moment.updatedAt ?? .distantPast)
        }
        let nearby = try raw.moments.moments(
            from: captured - MomentStore.onScreenLimit,
            to: through.addingTimeInterval(allowance + 0.001),
            withText: false
        )
        guard
            let inEffect = nearby.filter({ $0.timestamp <= through })
                .max(by: { $0.timestamp < $1.timestamp }),
            seenUntil(inEffect).addingTimeInterval(allowance) >= through
        else { throw VisualWithheld.unprovenApp }
        let window = nearby.filter {
            $0.timestamp <= through + allowance && seenUntil($0) >= captured - allowance
        }
        for moment in window + [linked] {
            if policy.exclusions.exclusionReason(
                bundleID: moment.bundleID,
                windowTitle: moment.windowTitle,
                url: moment.url
            ) != nil {
                throw VisualWithheld.protected
            }
            if OwnApp.isRecall(moment.bundleID) {
                guard let row = try raw.moments.rowID(for: moment.id),
                    try raw.showsWindowCopy(row: row, under: policy.hidden)
                else { throw VisualWithheld.hidden }
                continue
            }
            if policy.hidden.hides(
                bundleID: moment.bundleID,
                url: moment.url,
                at: min(moment.timestamp, captured),
                through: max(seenUntil(moment), through)
            ) {
                throw VisualWithheld.hidden
            }
            if Self.unknownAddress(bundleID: moment.bundleID, url: moment.url) {
                throw VisualWithheld.unknownAddress
            }
        }
        guard window.contains(where: { $0.id == linked.id }) else {
            throw VisualWithheld.sourceAmbiguous
        }
        guard !inEffect.bundleID.isEmpty,
            window.allSatisfy({ $0.bundleID.lowercased() == inEffect.bundleID.lowercased() }),
            window.contains(where: { $0.timestamp <= captured }),
            window.contains(where: { seenUntil($0) >= captured })
        else { throw VisualWithheld.unprovenApp }
        guard try pictures.mayLeave(frame) else { throw VisualWithheld.protected }
        return VisualSource(
            frame: frame,
            segment: segment,
            momentID: inEffect.id,
            appName: inEffect.appName,
            surface: surface
        )
    }
}

extension RecallQueries {
    static let visualStaleLimit: TimeInterval = 5
    static let visualTimeGrain: TimeInterval = 0.001
    static let visualSegmentByteLimit = 268_435_456
    static let visualStillLimit = 3
    static let visualLongestInterval: TimeInterval = 60

    func visualEvidence(origin: any VisualOrigin) throws -> VisualEvidence {
        do {
            let current = try refreshingClaudeFilter()
            let config = try ConfigFile.load(dataDirectory: dataDirectory)
            return VisualEvidence(
                raw: database.hiding(ShareFilter()),
                shared: current.database,
                policy: VisualPolicy(config: config, exclusions: try current.currentExclusions()),
                pictures: try current.pictureSharing(forImageTool: true),
                origin: origin,
                files: mediaFiles
            )
        } catch {
            throw VisualWithheld.settingsUnreadable
        }
    }

    func visualRender(_ source: VisualSource, movies: inout [String: VisualMovie]) async throws
        -> VisualStill
    {
        guard let mediaFiles, let frameID = source.frame.id else { throw VisualWithheld.unreadable }
        let image: CGImage
        do {
            let file = source.segment.file
            if movies[file] == nil { movies.removeAll() }
            let movie = try movies[file] ?? VisualMovie(data: mediaFiles.store().read(file))
            movies[file] = movie
            image = try await movie.image(
                milliseconds: source.frame.offsetMilliseconds,
                elapsed: source.frame.capturedAt.timeIntervalSince(source.segment.startedAt)
            )
        } catch {
            throw VisualWithheld.unreadable
        }
        guard let encoded = VisualJPEG.encode(image) else { throw VisualWithheld.tooLarge }
        return VisualStill(
            frameID: frameID,
            capturedAt: source.frame.capturedAt,
            displayID: source.frame.displayID,
            appName: source.appName,
            image: encoded.data,
            mimeType: VisualJPEG.mimeType,
            width: encoded.width,
            height: encoded.height,
            sha256: SHA256.hash(data: encoded.data).map { String(format: "%02x", $0) }.joined()
        )
    }

    package func visualPreview(
        frameID: Int64,
        region: VisualRegion? = nil,
        origin: any VisualOrigin,
        now: @Sendable () -> Date = { Date() }
    ) async -> Result<VisualStill, VisualWithheld> {
        do {
            let source = try visualEvidence(origin: origin)
                .source(frameID: frameID, through: nil, now: now())
            var movies: [String: VisualMovie] = [:]
            let still = try await visualRender(source, region: region, movies: &movies)
            guard
                try visualEvidence(origin: origin)
                    .source(frameID: frameID, through: nil, now: now()) == source
            else { return .failure(.sourceAmbiguous) }
            return .success(still)
        } catch let reason as VisualWithheld {
            return .failure(reason)
        } catch {
            return .failure(.unreadable)
        }
    }

    func visualCandidates(
        _ ask: VisualAsk,
        display: UInt32?,
        origin: any VisualOrigin,
        now: Date = Date(),
        onRefusal: (VisualLookupIssue) -> Void = { _ in }
    ) throws -> [Int64] {
        let evidence = try visualEvidence(origin: origin)
        func eligible(_ frame: FrameRecord, through: Date?) -> Bool {
            guard let id = frame.id else { return false }
            do {
                _ = try evidence.source(frameID: id, through: through, now: now)
                return true
            } catch {
                onRefusal(VisualLookupIssue(error))
                return false
            }
        }
        switch ask {
        case .instant(let at):
            let recent = try evidence.raw.video.frames(
                from: at - Self.visualStaleLimit,
                to: at + Self.visualTimeGrain
            )
            var newest: [UInt32: FrameRecord] = [:]
            for frame in recent
            where frame.capturedAt <= at && (display == nil || frame.displayID == display) {
                newest[frame.displayID] = frame
            }
            let shown = newest.values.filter { eligible($0, through: at) }
            try Self.requireOneDisplay(shown)
            return shown.compactMap(\.id)
        case .interval(let since, let until):
            let frames = try evidence.shared.video.frames(from: since, to: until).filter {
                (display == nil || $0.displayID == display) && eligible($0, through: nil)
            }
            try Self.requireOneDisplay(frames)
            guard frames.count > Self.visualStillLimit, let first = frames.first,
                let last = frames.last
            else { return frames.compactMap(\.id) }
            func longestGap(_ frame: FrameRecord) -> TimeInterval {
                max(
                    frame.capturedAt.timeIntervalSince(first.capturedAt),
                    last.capturedAt.timeIntervalSince(frame.capturedAt)
                )
            }
            let middle = frames.dropFirst().dropLast().min { longestGap($0) < longestGap($1) }
            return [first.id, middle?.id, last.id].compactMap { $0 }
        }
    }

    private static func requireOneDisplay(_ frames: [FrameRecord]) throws {
        let displays = Set(frames.map(\.displayID))
        guard displays.count <= 1 else {
            throw VisualSeveralDisplays(displays: displays.sorted())
        }
    }

    package func visualPicturesPass(
        _ stills: [VisualApprovedStill],
        origin: any VisualOrigin
    ) -> Bool {
        guard let evidence = try? visualEvidence(origin: origin) else { return false }
        return stills.allSatisfy { still in
            guard
                let source = try? evidence.source(
                    frameID: still.frameID,
                    through: nil,
                    now: Date()
                )
            else { return false }
            return source.frame.displayID == still.displayID
                && abs(source.frame.capturedAt.timeIntervalSince(still.capturedAt))
                    < Self.visualTimeGrain
        }
    }

    func visualDelivery(
        _ ask: VisualAsk,
        approved: [VisualApprovedStill],
        origin: any VisualOrigin,
        now: @Sendable () -> Date
    ) async -> Result<[VisualStill], VisualWithheld> {
        do {
            return .success(
                try await deliveredStills(ask, approved: approved, origin: origin, now: now)
            )
        } catch let reason as VisualWithheld {
            return .failure(reason)
        } catch {
            return .failure(.unreadable)
        }
    }

    private func deliveredStills(
        _ ask: VisualAsk,
        approved: [VisualApprovedStill],
        origin: any VisualOrigin,
        now: @Sendable () -> Date
    ) async throws -> [VisualStill] {
        guard !approved.isEmpty, ask.end <= now() else { throw VisualWithheld.future }
        func through(_ approval: VisualApprovedStill) -> Date? {
            ask.instant.map { max($0, approval.capturedAt) }
        }
        let before = try visualEvidence(origin: origin)
        var movies: [String: VisualMovie] = [:]
        var rendered: [(approval: VisualApprovedStill, source: VisualSource, still: VisualStill)] =
            []
        for approval in approved {
            let source = try before.source(
                frameID: approval.frameID,
                through: through(approval),
                now: now()
            )
            let still = try await visualRender(
                source,
                region: approval.crop?.region,
                movies: &movies
            )
            guard
                abs(still.capturedAt.timeIntervalSince(approval.capturedAt)) < Self.visualTimeGrain,
                still.displayID == approval.displayID, still.sha256 == approval.sha256,
                still.crop == approval.crop
            else { throw VisualWithheld.approvalMismatch }
            rendered.append((approval, source, still))
        }
        movies = [:]
        let after = try visualEvidence(origin: origin)
        for item in rendered {
            let current = try after.source(
                frameID: item.approval.frameID,
                through: through(item.approval),
                now: now()
            )
            guard current == item.source else { throw VisualWithheld.sourceAmbiguous }
        }
        return rendered.map(\.still)
    }
}
