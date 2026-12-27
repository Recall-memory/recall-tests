import CoreGraphics
import Foundation
import RecallScreen
import RecallStorage

extension RecallQueries {
    package static let nearestFrameWindow: TimeInterval = 600

    public func frames(_ parameters: QueryParameters) throws -> FrameList {
        try underCurrentRules { try $0.builtFrames(parameters) }
    }

    private func builtFrames(_ parameters: QueryParameters) throws -> FrameList {
        try parameters.requireOnly(["since", "until", "display", "limit"])
        let range = try parameters.timeRange(defaultSpan: Self.defaultSpan)
        let display = try displayID(parameters)
        let limit = try parameters.limit(default: 300, max: 1_000)
        let frames = try database.video.showingOnlyProvenApps().frames(
            from: range.since,
            to: range.until,
            displayID: display,
            limit: limit + 1
        )
        return FrameList(
            frames: frames.prefix(limit).compactMap(FrameEntry.init),
            hasMore: frames.count > limit
        )
    }

    public func frameImage(_ parameters: QueryParameters) async throws -> FrameImage {
        try parameters.requireOnly(["at", "id", "display"])
        let frame = try findFrame(parameters)
        guard let mediaFiles else {
            throw APIError.notFound("This server cannot read the visual record.")
        }
        let reader = FrameReader(
            database: database,
            files: try mediaFiles.store(),
            cache: frameCache
        )
        let image: CGImage
        do {
            image = try await reader.image(of: frame)
        } catch FrameReaderError.displayMismatch {
            throw APIError.notFound("No frame for that display.")
        } catch {
            throw APIError(
                status: 500,
                code: "frame_unreadable",
                message: "Could not read frame \(frame.id ?? 0): \(error)"
            )
        }
        guard let jpeg = FrameImage.jpegData(image) else {
            throw APIError(status: 500, code: "frame_unreadable", message: "Could not encode.")
        }
        return FrameImage(frame: frame, jpeg: jpeg)
    }

    private func findFrame(_ parameters: QueryParameters) throws -> FrameRecord {
        let display = try displayID(parameters, strict: true)
        switch (try parameters.string("id"), try parameters.time("at")) {
        case (let idText?, nil):
            return try frame(idText: idText, displayID: display)
        case (nil, let at?):
            return try frame(near: at, displayID: display)
        default:
            throw APIError.badRequest("Pass either id (a frame id) or at (a time).")
        }
    }

    private func frame(idText: String, displayID: UInt32?) throws -> FrameRecord {
        guard let id = Int64(idText), id >= 1 else {
            throw APIError.badRequest("id must be a whole number of 1 or more.")
        }
        guard let frame = try database.video.showingOnlyProvenApps().frame(id: id),
            displayID == nil || frame.displayID == displayID
        else {
            throw APIError.notFound("No frame with id \(id).")
        }
        return frame
    }

    private func frame(near date: Date, displayID: UInt32?) throws -> FrameRecord {
        let frame = try database.video.showingOnlyProvenApps().frame(
            nearest: date,
            displayID: displayID
        )
        guard let frame, abs(frame.capturedAt.timeIntervalSince(date)) <= Self.nearestFrameWindow
        else {
            throw APIError.notFound(
                "No frame within 10 minutes of that time. The visual record may be off, "
                    + "or Screen Recording may not be allowed."
            )
        }
        return frame
    }

    private func displayID(_ parameters: QueryParameters, strict: Bool = false) throws -> UInt32? {
        let text = try parameters.string("display")
        guard text != nil || (strict && parameters.values["display"] != nil) else { return nil }
        guard let text, let display = UInt32(text) else {
            throw APIError.badRequest("display must be a display ID, a whole number.")
        }
        return display
    }
}

public struct FrameList: Codable, Equatable, Sendable {
    public var frames: [FrameEntry]
    public var hasMore: Bool
}

public struct FrameEntry: Codable, Equatable, Sendable {
    public var id: Int64
    public var capturedAt: Date
    public var displayID: UInt32

    init?(_ frame: FrameRecord) {
        guard let id = frame.id else { return nil }
        self.id = id
        capturedAt = frame.capturedAt
        displayID = frame.displayID
    }
}
