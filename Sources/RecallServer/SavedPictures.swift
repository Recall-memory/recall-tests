import Foundation
import RecallCore
import RecallKit
import RecallScreen
import RecallStorage

package struct SavedPictures: Sendable {
    static let farthest: TimeInterval = 86_400

    package enum Page: Sendable {
        case id(UUID)
        case row(Int64)
    }

    private let queries: RecallQueries
    private let files: LazyMediaFiles

    package init(database: RecallDatabase, dataDirectory: URL, files: LazyMediaFiles) throws {
        self.files = files
        let shown = database.hiding(ShareFilter())
        queries = try RecallQueries(
            database: shown,
            searcher: ServiceSearch(database: shown, engine: nil),
            control: RecordingControl(dataDirectory: dataDirectory),
            dataDirectory: dataDirectory,
            mediaFiles: files
        ).refreshingClaudeFilter()
    }

    package func near(_ date: Date, displayID: UInt32?) throws -> FrameRecord? {
        try queries.pictureSharing().frame(
            nearest: date,
            within: RecallQueries.nearestFrameWindow,
            displayID: displayID
        )
    }

    package func displays(near date: Date) throws -> Set<UInt32> {
        try queries.pictureSharing().displays(
            near: date,
            within: RecallQueries.nearestFrameWindow
        )
    }

    package func beyond(_ date: Date, displayID: UInt32?) throws -> FrameRecord? {
        let found = try queries.pictureSharing().frame(
            outwardFrom: date,
            within: Self.farthest,
            displayID: displayID
        )
        guard let found, try queries.stillShares(found) else { return nil }
        return found
    }

    package func of(_ page: Page, displayID: UInt32?) throws -> FrameRecord? {
        let row: Int64? =
            switch page {
            case .id(let id): try queries.database.moments.rowID(for: id)
            case .row(let row): row
            }
        guard let row else { return nil }
        return try queries.pictureSharing().frames(ofMoment: row)
            .first { displayID == nil || $0.displayID == displayID }
    }

    package func png(of frame: FrameRecord) async throws -> Data? {
        let reader = FrameReader(database: queries.database, files: try files.store())
        let picture: Data
        do {
            picture = try FrameReader.png(try await reader.image(of: frame))
        } catch {
            guard try queries.stillShares(frame) else { return nil }
            throw error
        }
        return try queries.stillShares(frame) ? picture : nil
    }
}
