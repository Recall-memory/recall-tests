import Foundation
import RecallCore
import RecallStorage

public struct SegmentSaver: Sendable {
    public static let momentLinkAllowance = PendingMediaRows.momentLinkAllowance

    private let database: RecallDatabase
    private let mediaFiles: LazyMediaFiles
    private let busyRetry: BusyRetry

    public init(
        database: RecallDatabase,
        mediaFiles: LazyMediaFiles,
        busyRetry: BusyRetry = .standard
    ) {
        self.database = database
        self.mediaFiles = mediaFiles
        self.busyRetry = busyRetry
    }

    @discardableResult
    public func save(_ segment: ClosedSegment) throws -> VideoSegment {
        try save(segment, onDeferred: { _ in })
    }

    @discardableResult
    func save(_ segment: ClosedSegment, onDeferred: (VideoSegment) -> Void) throws
        -> VideoSegment
    {
        let files = try mediaFiles.store()
        let path = try files.write(
            segment.movie,
            kind: .video,
            startedAt: segment.startedAt,
            fileExtension: "mp4"
        )
        let frames = segment.frames.map {
            PendingFrame(capturedAt: $0.capturedAt, offsetMilliseconds: $0.offsetMilliseconds)
        }
        var pending: VideoSegment?
        do {
            let row = VideoSegment(
                displayID: segment.displayID,
                file: path,
                startedAt: segment.startedAt,
                endedAt: segment.endedAt,
                bytes: try files.folder.url(for: path).fileSize(),
                width: segment.width,
                height: segment.height
            )
            pending = row
            return try busyRetry.run {
                try database.insertVideo(row, frames: frames, showing: segment.copies)
            }
        } catch {
            database.noteFailedSave(error)
            let isKept = database.keepsFile(after: error) && segment.copies.isEmpty
            let known =
                BusyRetry.isBusy(error)
                ? frames : framesOfSavedPages(frames, from: segment.startedAt)
            if !isKept || known.isEmpty && !frames.isEmpty {
                try? files.delete(path)
                if isKept {
                    MediaLossLog(dataDirectory: files.folder.dataDirectory).record(1, at: Date())
                }
            } else if let pending {
                PendingMediaRows.keepOrRecordLoss(.video(pending, frames: known), in: files)
                onDeferred(pending)
            }
            throw error
        }
    }
}

extension SegmentSaver {
    private func framesOfSavedPages(_ frames: [PendingFrame], from start: Date)
        -> [PendingFrame]
    {
        guard let end = database.moments.savedPages.end(for: start) else {
            return frames
        }
        return frames.filter { $0.capturedAt <= end }
    }
}

package enum SavedSegment: Equatable, Sendable {
    case shareable(VideoSegment, attested: Bool)
    case localOnly(LocalOnlyMovie)
}

extension SegmentSaver {
    @discardableResult
    package func save(
        _ segment: ClosedSegment,
        evidence: SegmentEvidence,
        mayWaitLonger: () -> Bool = { true },
        onDeferred: (VideoSegment) -> Void = { _ in }
    ) throws -> SavedSegment {
        let writer = CoverageWriter(database: database, files: mediaFiles, busyRetry: busyRetry)
        let frames = segment.frames.map {
            PendingFrame(capturedAt: $0.capturedAt, offsetMilliseconds: $0.offsetMilliseconds)
        }
        let localOnly: Bool
        do {
            localOnly = try CoverageWriter.isLocalOnly(evidence, frames: frames)
        } catch {
            if let files = try? mediaFiles.store() {
                MediaLossLog(dataDirectory: files.folder.dataDirectory).record(1, at: Date())
            }
            throw error
        }
        guard localOnly else {
            let saved = try save(segment, onDeferred: onDeferred)
            let attested = (try? writer.attest(saved, evidence: evidence)) != nil
            return .shareable(saved, attested: attested)
        }
        return .localOnly(
            try saveLocalOnly(
                segment,
                evidence: evidence,
                writer: writer,
                mayWaitLonger: mayWaitLonger
            )
        )
    }

    static let localOnlyRounds = 4

    private func saveLocalOnly(
        _ segment: ClosedSegment,
        evidence: SegmentEvidence,
        writer: CoverageWriter,
        mayWaitLonger: () -> Bool
    ) throws -> LocalOnlyMovie {
        var round = 1
        while true {
            var mayWait = false
            do {
                return try writer.saveLocalOnly(
                    movie: segment.movie,
                    displayID: segment.displayID,
                    startedAt: segment.startedAt,
                    endedAt: segment.endedAt,
                    width: segment.width,
                    height: segment.height,
                    evidence: evidence,
                    isLost: {
                        mayWait =
                            round < Self.localOnlyRounds && BusyRetry.isBusy($0)
                            && mayWaitLonger()
                        return !mayWait
                    }
                )
            } catch {
                guard mayWait else { throw error }
                round += 1
            }
        }
    }
}

extension SegmentEvidence {
    var savedLine: String {
        let pictures = slots.filter {
            if case .fresh = $0.state { return true }
            return false
        }
        let unproven = pictures.filter { $0.apps == nil }.count
        return "app list saved: rules \(rules == nil ? "no" : "yes"), "
            + "\(pictures.count) pictures, \(unproven) not proven"
    }

    package struct Kept: Sendable {
        package var frame: KeptFrame
        package var source: SampleSource
        package var restriction: FrameRestriction
        package var affectedWindows: [UInt32]
        package var apps: VisibleApps?
        package var seenApps: VisibleApps?

        package init(
            frame: KeptFrame,
            source: SampleSource = .stream,
            restriction: FrameRestriction = .shareable,
            affectedWindows: [UInt32] = [],
            apps: VisibleApps? = nil,
            seenApps: VisibleApps? = nil
        ) {
            self.frame = frame
            self.source = source
            self.restriction = restriction
            self.affectedWindows = affectedWindows
            self.apps = apps
            self.seenApps = seenApps
        }
    }

    package struct Blocked: Equatable, Sendable {
        package var at: Date
        package var reason: BlockReason

        package init(at: Date, reason: BlockReason) {
            self.at = at
            self.reason = reason
        }
    }

    package static func kept(
        session: CaptureSessionID,
        frames: [Kept],
        blocked: [Blocked] = [],
        endingAt last: Date? = nil
    ) -> SegmentEvidence {
        let keptAt = Set(frames.map(\.frame.capturedAt))
        let first = frames.first?.frame.capturedAt
        let marks = blocked.filter { mark in
            guard let first, mark.at > first, !keptAt.contains(mark.at) else { return false }
            return last.map { mark.at < $0 } ?? true
        }
        var points: [(at: Date, kept: Kept?, reason: BlockReason?)] = frames.map {
            ($0.frame.capturedAt, $0, nil)
        }
        points += marks.map { ($0.at, nil, $0.reason) }
        points.sort { $0.at < $1.at }
        var slots: [CoverageSlot] = []
        for (index, point) in points.enumerated() {
            var end = point.at.addingTimeInterval(0.001)
            if index + 1 < points.count { end = min(end, points[index + 1].at) }
            if let last { end = min(end, last) }
            guard let kept = point.kept else {
                guard let reason = point.reason, end > point.at else { continue }
                slots.append(CoverageSlot(start: point.at, end: end, state: .blocked(reason)))
                continue
            }
            slots.append(
                CoverageSlot(
                    start: point.at,
                    end: end,
                    state: .fresh(
                        offsetMilliseconds: kept.frame.offsetMilliseconds,
                        source: kept.source
                    ),
                    restriction: kept.restriction,
                    affectedWindows: kept.affectedWindows.sorted(),
                    apps: kept.apps,
                    seenApps: kept.seenApps
                )
            )
        }
        return SegmentEvidence(session: session, slots: slots)
    }
}

extension URL {
    func fileSize() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }
}
