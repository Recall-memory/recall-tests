import Foundation
import RecallCore

package struct LocalOnlyMovie: Equatable, Sendable {
    package let file: String
    package let displayID: UInt32
    package let startedAt: Date
    package let endedAt: Date
    package let width: Int
    package let height: Int
    package let bytes: Int
    package let sealedSHA256: Data
}

package struct CoverageWriter: Sendable {
    private let database: RecallDatabase
    private let files: LazyMediaFiles
    private let busyRetry: BusyRetry

    package init(
        database: RecallDatabase,
        files: LazyMediaFiles,
        busyRetry: BusyRetry = .standard
    ) {
        self.database = database
        self.files = files
        self.busyRetry = busyRetry
    }

    package static func isLocalOnly(
        _ evidence: SegmentEvidence,
        frames: [PendingFrame]
    ) throws -> Bool {
        var fresh = 0
        for slot in evidence.slots {
            guard case .fresh(let offset, _) = slot.state else { continue }
            fresh += 1
            let matches = frames.contains { frame in
                frame.offsetMilliseconds == offset
                    && abs(frame.capturedAt.timeIntervalSince(slot.start))
                        < CoverageLimits.timeTolerance
            }
            guard matches else { throw CoverageProblem.evidenceMismatch }
        }
        guard fresh == frames.count, Set(frames.map(\.offsetMilliseconds)).count == fresh else {
            throw CoverageProblem.evidenceMismatch
        }
        return evidence.slots.contains { $0.restriction.isLocalOnly }
    }

    package func attest(_ segment: VideoSegment, evidence: SegmentEvidence) throws {
        let store = try CoverageStore(main: files.store())
        guard let path = CoverageFiles.pagePath(forWitness: segment.file) else {
            throw CoverageProblem.badMovie
        }
        let sealed = try CoverageStore.digest(of: store.main.folder.url(for: segment.file))
        guard sealed.bytes == segment.bytes else { throw CoverageProblem.badMovie }
        let page = CoveragePage(
            path: path,
            displayID: segment.displayID,
            session: evidence.session,
            start: segment.startedAt,
            end: segment.endedAt,
            movie: CoverageMovie(
                file: segment.file,
                bytes: segment.bytes,
                width: segment.width,
                height: segment.height,
                sha256: CoverageStore.hex(sealed.sha256)
            ),
            slots: evidence.slots,
            attribution: evidence.attribution,
            rules: evidence.rules
        )
        guard !page.isLocalOnly else { throw CoverageProblem.evidenceMismatch }
        try store.write(page)
    }

    package func saveLocalOnly(
        movie: Data,
        displayID: UInt32,
        startedAt: Date,
        endedAt: Date,
        width: Int,
        height: Int,
        evidence: SegmentEvidence,
        isLost: (any Error) -> Bool = { _ in true }
    ) throws -> LocalOnlyMovie {
        guard evidence.slots.contains(where: { $0.restriction.isLocalOnly }) else {
            throw CoverageProblem.evidenceMismatch
        }
        let store = try CoverageStore(main: files.store())
        let witness = store.main.folder.newRelativePath(
            kind: .video,
            date: startedAt,
            fileExtension: "mp4"
        )
        guard let path = CoverageFiles.pagePath(forWitness: witness),
            let local = CoverageFiles.localPath(forWitness: witness)
        else { throw CoverageProblem.badMovie }
        do {
            try store.write(movie: movie, at: local, holdingFor: witness)
            let sealed = try CoverageStore.digest(of: store.sealed.folder.url(for: local))
            try store.write(
                CoveragePage(
                    path: path,
                    displayID: displayID,
                    session: evidence.session,
                    start: startedAt,
                    end: endedAt,
                    movie: CoverageMovie(
                        file: local,
                        bytes: sealed.bytes,
                        width: width,
                        height: height,
                        sha256: CoverageStore.hex(sealed.sha256)
                    ),
                    slots: evidence.slots
                ),
                holdingFor: witness
            )
            let row = VideoSegment(
                displayID: displayID,
                file: witness,
                startedAt: startedAt,
                endedAt: endedAt,
                bytes: sealed.bytes,
                width: width,
                height: height
            )
            _ = try busyRetry.run { try database.insertVideo(row, frames: []) }
            return LocalOnlyMovie(
                file: local,
                displayID: displayID,
                startedAt: startedAt,
                endedAt: endedAt,
                width: width,
                height: height,
                bytes: sealed.bytes,
                sealedSHA256: sealed.sha256
            )
        } catch {
            store.paths.discard(witnesses: [witness])
            if isLost(error) {
                MediaLossLog(dataDirectory: store.main.folder.dataDirectory).record(1, at: Date())
            }
            throw error
        }
    }

    package func record(
        gaps: [CoverageSlot],
        displayID: UInt32,
        session: CaptureSessionID
    ) throws {
        guard let first = gaps.first, let last = gaps.last,
            !gaps.contains(where: {
                if case .fresh = $0.state { return true }
                return false
            })
        else { throw CoverageProblem.evidenceMismatch }
        let store = try CoverageStore(main: files.store())
        let witness = store.main.folder.newRelativePath(
            kind: .video,
            date: first.start,
            fileExtension: "mp4"
        )
        guard let path = CoverageFiles.pagePath(forWitness: witness) else {
            throw CoverageProblem.badMovie
        }
        try store.write(
            CoveragePage(
                path: path,
                displayID: displayID,
                session: session,
                start: first.start,
                end: last.end,
                movie: nil,
                slots: gaps
            ),
            holdingFor: witness
        )
        do {
            let row = VideoSegment(
                displayID: displayID,
                file: witness,
                startedAt: first.start,
                endedAt: last.end,
                bytes: 0,
                width: 0,
                height: 0
            )
            _ = try busyRetry.run { try database.insertVideo(row, frames: []) }
        } catch {
            store.paths.discard(witnesses: [witness])
            throw error
        }
    }
}
