import CoreGraphics
import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallScreen

private let steps = [0.0, 0.75, 1.5]

private func isDark(_ image: CGImage, x: Int, y: Int) throws -> Bool {
    var pixel = [UInt8](repeating: 0, count: 1)
    let context = try #require(
        CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
    )
    context.draw(
        image,
        in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height)
    )
    return pixel[0] < 65
}

private func saveSquares(_ test: VisualTestFolder, from began: Date) async throws {
    let encoder = try SegmentEncoder(width: 320, height: 192)
    for (index, step) in steps.enumerated() {
        let square = squareFrame(x: index * 100, at: 0)
        let added = try await encoder.append(square.pixelBuffer, at: step)
        try #require(added)
    }
    let movie = try await encoder.finish(at: 2)
    let frames = steps.map {
        KeptFrame(
            capturedAt: began.addingTimeInterval($0),
            offsetMilliseconds: Int($0 * 1_000)
        )
    }
    let session = CaptureSessionID()
    let evidence = SegmentEvidence.kept(
        session: session,
        frames: frames.map {
            SegmentEvidence.Kept(
                frame: $0,
                restriction: .localOnly(.addressUnknown),
                affectedWindows: []
            )
        }
    )
    let saver = SegmentSaver(
        database: test.context.database,
        mediaFiles: test.context.mediaFiles
    )
    _ = try saver.save(
        ClosedSegment(
            displayID: 1,
            startedAt: began,
            endedAt: began.addingTimeInterval(2),
            width: 320,
            height: 192,
            movie: movie,
            frames: frames
        ),
        evidence: evidence
    )
}

@Test(arguments: [(0.0, 0), (0.1, -1), (0.4, 1)])
func everyLocalPictureOpensHoweverItsStartIsRounded(
    second: TimeInterval,
    rounded: Int
) async throws {
    let test = try VisualTestFolder()
    defer { try? FileManager.default.removeItem(at: test.folder) }
    let began = moment(0).addingTimeInterval(second)
    try await saveSquares(test, from: began)

    let rows = try test.context.database.video.segments(from: moment(-1), to: moment(10))
    let row = try #require(rows.first)
    #expect(rows.count == 1)
    let shift = row.startedAt.timeIntervalSince(began)
    #expect(abs(shift) < 0.000_001)
    #expect((shift > 0 ? 1 : shift < 0 ? -1 : 0) == rounded)

    let reader = CoverageReader(database: test.context.database, files: test.context.mediaFiles)
    let frames = try reader.localOnlyFrames(from: moment(-1), to: moment(10))
    try #require(frames.count == steps.count)
    for (index, frame) in frames.enumerated() {
        let movie = try reader.movieStore().read(
            frame.movie.file,
            sealedSHA256: frame.movie.sealedSHA256
        )
        let image = try await MemoryMovieFrame.image(
            movie: movie,
            offsetMilliseconds: frame.offsetMilliseconds,
            elapsed: frame.capturedAt.timeIntervalSince(frame.movie.startedAt)
        )
        for other in steps.indices {
            #expect(try isDark(image, x: other * 100 + 48, y: 100) == (other == index))
        }
    }
}

@Test func aLocalPictureFromAnotherMomentIsStillRefused() async throws {
    let test = try VisualTestFolder()
    defer { try? FileManager.default.removeItem(at: test.folder) }
    try await saveSquares(test, from: moment(0).addingTimeInterval(0.4))
    let reader = CoverageReader(database: test.context.database, files: test.context.mediaFiles)
    let frames = try reader.localOnlyFrames(from: moment(-1), to: moment(10))
    let first = try #require(frames.first)
    let movie = try reader.movieStore().read(
        first.movie.file,
        sealedSHA256: first.movie.sealedSHA256
    )
    for (milliseconds, elapsed) in [(0, 0.75), (750, 0.0), (0, 0.000_502), (0, -0.000_002)] {
        await #expect(throws: FrameReaderError.unverifiedFrame) {
            try await MemoryMovieFrame.image(
                movie: movie,
                offsetMilliseconds: milliseconds,
                elapsed: elapsed
            )
        }
    }
}
