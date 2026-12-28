import Foundation
import RecallCore

public final class VideoStore: @unchecked Sendable {
    let database: Database
    let hidden: ShareFilter
    let coverage: CoverageFiles?
    let provesApp: Bool
    let leavesOutEmptied: Bool
    let exclusions: ExclusionList?
    let needsPage: Bool
    let shownCopies: WindowCopyRange?

    init(
        database: Database,
        hidden: ShareFilter = ShareFilter(),
        coverage: CoverageFiles? = nil,
        provesApp: Bool = false,
        leavesOutEmptied: Bool = false,
        exclusions: ExclusionList? = nil,
        needsPage: Bool = false,
        shownCopies: WindowCopyRange? = nil
    ) {
        self.exclusions = exclusions
        self.needsPage = needsPage
        self.shownCopies = shownCopies
        self.leavesOutEmptied = leavesOutEmptied
        self.database = database
        self.hidden = hidden
        self.coverage = coverage
        self.provesApp = provesApp
    }

    func dropped(_ segments: [VideoSegment]) -> [VideoSegment] {
        guard let coverage, !segments.isEmpty else { return segments }
        let files = segments.map(\.file)
        database.whenCommitted { coverage.discard(witnesses: files) }
        return segments
    }

    @discardableResult
    public func insertSegment(_ segment: VideoSegment) throws -> VideoSegment {
        try database.locked {
            let statement = try database.prepare(
                """
                INSERT INTO video_segments
                    (display_id, file, started_at, ended_at, bytes, width, height)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """
            )
            try statement.bind(Int(segment.displayID), at: 1)
            try statement.bind(segment.file, at: 2)
            try statement.bind(segment.startedAt, at: 3)
            try statement.bind(segment.endedAt, at: 4)
            try statement.bind(segment.bytes, at: 5)
            try statement.bind(segment.width, at: 6)
            try statement.bind(segment.height, at: 7)
            _ = try statement.step()
            var saved = segment
            saved.id = database.lastInsertRowID
            database.whenCommitted { UnsavedMedia.settle(segment.file) }
            return saved
        }
    }

    public func segment(id: Int64) throws -> VideoSegment? {
        try database.locked {
            let statement = try database.prepare(
                "SELECT \(Self.segmentColumns) FROM video_segments "
                    + "WHERE id = ? AND \(try keptSQL("file"))"
            )
            try statement.bind(id, at: 1)
            return try Self.segments(from: statement).first
        }
    }

    public func segments(from start: Date, to end: Date) throws -> [VideoSegment] {
        try database.locked {
            let statement = try database.prepare(
                "SELECT \(Self.segmentColumns) FROM video_segments "
                    + "WHERE \(TimeRange.overlapsSQL) AND \(try keptSQL("file")) "
                    + "ORDER BY started_at"
            )
            try TimeRange.bind(start, end, to: statement)
            return try Self.segments(from: statement)
        }
    }

    package func filesWithoutFrames() throws -> Set<String> {
        try database.locked {
            let statement = try database.prepare(
                "SELECT file FROM video_segments WHERE NOT EXISTS "
                    + "(SELECT 1 FROM frames WHERE video_segment_id = video_segments.id)"
            )
            var files: Set<String> = []
            while try statement.step() {
                if let file = statement.string(at: 0) { files.insert(file) }
            }
            return files
        }
    }

    @discardableResult
    public func deleteSegments(from start: Date, to end: Date) throws -> [VideoSegment] {
        try database.locked {
            let statement = try database.prepare(
                "DELETE FROM video_segments WHERE \(TimeRange.overlapsSQL) "
                    + "RETURNING \(Self.segmentColumns)"
            )
            try TimeRange.bind(start, end, to: statement)
            return dropped(try Self.segments(from: statement))
        }
    }

    @discardableResult
    public func deleteSegment(id: Int64, matchingFile: String? = nil) throws -> VideoSegment? {
        try database.locked {
            let statement = try database.prepare(
                "DELETE FROM video_segments WHERE id = ?1 AND (?2 IS NULL OR file = ?2) "
                    + "RETURNING \(Self.segmentColumns)"
            )
            try statement.bind(id, at: 1)
            try statement.bind(matchingFile, at: 2)
            return dropped(try Self.segments(from: statement)).first
        }
    }

    static let segmentColumns =
        "id, display_id, file, started_at, ended_at, bytes, width, height"

    static func segments(from statement: Statement) throws -> [VideoSegment] {
        var segments: [VideoSegment] = []
        while try statement.step() {
            segments.append(
                VideoSegment(
                    id: statement.int64(at: 0),
                    displayID: UInt32(truncatingIfNeeded: statement.int(at: 1)),
                    file: statement.string(at: 2) ?? "",
                    startedAt: statement.date(at: 3),
                    endedAt: statement.date(at: 4),
                    bytes: statement.int(at: 5),
                    width: statement.int(at: 6),
                    height: statement.int(at: 7)
                )
            )
        }
        return segments
    }
}
