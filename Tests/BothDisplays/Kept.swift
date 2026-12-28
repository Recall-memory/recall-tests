import AVFoundation
import ArgumentParser
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct KeptPicture {
    var display: UInt32
    var capturedAt: Date
    var offset: Int
    var movie: String
    var movieStart: Date
    var movieEnd: Date
    var record: FrameRecord?
    var local: LocalOnlyFrame?

    var elapsed: TimeInterval { capturedAt.timeIntervalSince(movieStart) }
}

enum PiecePlace: String, CaseIterable {
    case first, last, only, middle

    init(offset: Int, among offsets: [Int]) {
        let isFirst = offsets.first == offset
        let isLast = offsets.last == offset
        self = isFirst ? (isLast ? .only : .first) : (isLast ? .last : .middle)
    }
}

enum OpeningWay: String, CaseIterable {
    case memory, file
}

struct Tally {
    var tried: [PiecePlace: Int] = [:]
    var closed: [PiecePlace: Int] = [:]
}

struct LoosePicture: Sendable {
    var image: CGImage
    var milliseconds: Double
}

struct KeptPicturesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kept-pictures")

    @OptionGroup var data: DataOptions
    @Argument var from: Double
    @Argument var to: Double
    @Argument var folder: String

    func run() throws {
        let directory = data.directory
        try TestHooksGate.check(directory)
        guard let database = try RecallDatabase.openExisting(in: directory) else {
            throw ValidationError("No history yet.")
        }
        let start = Date(timeIntervalSince1970: from)
        let end = Date(timeIntervalSince1970: to)
        let files = LazyMediaFiles(dataDirectory: directory, keyStore: KeychainKeyStore())
        let coverage = CoverageReader(database: database, files: files)
        let ordinary = try database.video.frames(from: start, to: end)
        let local = try coverage.localOnlyFrames(from: start, to: end)
        for frame in local {
            print("KEPT \(frame.displayID) \(frame.capturedAt.timeIntervalSince1970)")
        }
        print("ORDINARY \(ordinary.count)")
        var pictures: [KeptPicture] = []
        var gone = 0
        for frame in ordinary {
            guard let segment = try database.video.segment(id: frame.videoSegmentID) else {
                gone += 1
                print("CLOSED \(frame.displayID) its video is gone")
                continue
            }
            pictures.append(
                KeptPicture(
                    display: frame.displayID,
                    capturedAt: frame.capturedAt,
                    offset: frame.offsetMilliseconds,
                    movie: segment.file,
                    movieStart: segment.startedAt,
                    movieEnd: segment.endedAt,
                    record: frame
                )
            )
        }
        for frame in local {
            pictures.append(
                KeptPicture(
                    display: frame.displayID,
                    capturedAt: frame.capturedAt,
                    offset: frame.offsetMilliseconds,
                    movie: frame.movie.file,
                    movieStart: frame.movie.startedAt,
                    movieEnd: frame.movie.endedAt,
                    local: frame
                )
            )
        }
        let offsets = Dictionary(grouping: pictures, by: \.movie)
            .mapValues { $0.map(\.offset).sorted() }
        print("PIECES \(offsets.count)")
        let starts = Dictionary(grouping: local, by: \.movie.file)
            .compactMap { $0.value.first?.movie.startedAt }
        let later = starts.filter { Date(timeIntervalSince1970: $0.timeIntervalSince1970) > $0 }
        print("ROUNDED \(later.count) of \(starts.count) starts are later in the database")
        let reader = FrameReader(database: database, files: try files.store())
        var tallies: [OpeningWay: Tally] = [:]
        var held: (name: String, bytes: Data)?
        var tried = gone
        var closed = gone
        for (display, all) in Dictionary(grouping: pictures, by: \.display) {
            let step = max(1, all.count / 12)
            for (index, picture) in all.enumerated() {
                tried += 1
                let siblings = offsets[picture.movie] ?? []
                let place = PiecePlace(offset: picture.offset, among: siblings)
                if tried.isMultiple(of: 50) {
                    print("SO FAR \(tried) tried, \(closed) closed")
                    fflush(nil)
                }
                let movie = { () throws -> Data in
                    if let held, held.name == picture.movie { return held.bytes }
                    let found = try bytes(of: picture, files: files, coverage: coverage)
                    held = (picture.movie, found)
                    return found
                }
                var ways: [(way: OpeningWay, open: () throws -> CGImage)] = [
                    (.memory, { try fromMemory(picture, movie: try movie()) })
                ]
                if let record = picture.record {
                    ways.append(
                        (.file, { try RunLoopWait.run { try await reader.image(of: record) } })
                    )
                } else {
                    ways.append((.file, { try fromFile(picture, movie: try movie()) }))
                }
                var opened: CGImage?
                var refused: [String] = []
                for (way, open) in ways {
                    tallies[way, default: Tally()].tried[place, default: 0] += 1
                    do {
                        opened = try open()
                    } catch {
                        tallies[way, default: Tally()].closed[place, default: 0] += 1
                        let again = (1...3).filter { _ in (try? open()) != nil }.count
                        refused.append(
                            "from \(way.rawValue): \(again) of 3 more tries open, \(error)"
                        )
                    }
                }
                guard refused.isEmpty, let opened else {
                    closed += 1
                    let words = Self.words(for: picture, among: siblings)
                    print(
                        "CLOSED \(display) \(picture.capturedAt.timeIntervalSince1970)",
                        "\(place.rawValue), \(words), \(refused.joined(separator: ", "))"
                    )
                    if closed <= 60 { explain(picture, movie: movie, number: closed) }
                    fflush(nil)
                    continue
                }
                print("OPENED \(display)")
                guard index.isMultiple(of: step), index / step < 14 else { continue }
                let file = URL(fileURLWithPath: folder)
                    .appendingPathComponent("\(display)-\(index).png")
                try? FrameReader.writePNG(opened, to: file)
                print("FILE \(display) \(picture.capturedAt.timeIntervalSince1970) \(file.path)")
            }
        }
        for way in OpeningWay.allCases {
            let tally = tallies[way] ?? Tally()
            for place in PiecePlace.allCases {
                print(
                    "GROUP \(way.rawValue) \(place.rawValue)",
                    "\(tally.tried[place] ?? 0) tried \(tally.closed[place] ?? 0) closed"
                )
            }
            print(
                "WAY \(way.rawValue) \(tally.tried.values.reduce(0, +)) tried",
                "\(tally.closed.values.reduce(0, +)) closed"
            )
        }
        print("ALL TRIED \(tried), closed \(closed)")
        fflush(nil)
    }

    private static func words(for picture: KeptPicture, among offsets: [Int]) -> String {
        let index = offsets.firstIndex(of: picture.offset) ?? 0
        let before = index > 0 ? "\(offsets[index - 1])" : "none"
        let after = index + 1 < offsets.count ? "\(offsets[index + 1])" : "none"
        let length = picture.movieEnd.timeIntervalSince(picture.movieStart) * 1000
        let toEnd = picture.movieEnd.timeIntervalSince(picture.capturedAt) * 1000
        return "picture \(index + 1) of \(offsets.count), \(picture.offset) ms after the start, "
            + "\(toEnd) ms before the end, before it \(before), after it \(after), piece from "
            + "\(picture.movieStart.timeIntervalSince1970) for \(length) ms"
    }

    private func bytes(
        of picture: KeptPicture,
        files: LazyMediaFiles,
        coverage: CoverageReader
    ) throws -> Data {
        guard let local = picture.local else { return try files.store().read(picture.movie) }
        return try coverage.movieStore().read(
            picture.movie,
            sealedSHA256: local.movie.sealedSHA256
        )
    }

    private func fromMemory(_ picture: KeptPicture, movie: Data) throws -> CGImage {
        let (offset, elapsed) = (picture.offset, picture.elapsed)
        return try RunLoopWait.run {
            try await MemoryMovieFrame.image(
                movie: movie,
                offsetMilliseconds: offset,
                elapsed: elapsed
            )
        }
    }

    private func fromFile(_ picture: KeptPicture, movie: Data) throws -> CGImage {
        let (offset, elapsed) = (picture.offset, picture.elapsed)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try movie.write(to: file)
        return try RunLoopWait.run {
            try await ExactFrameImage.image(
                in: AVURLAsset(url: file),
                milliseconds: offset,
                elapsed: elapsed
            )
        }
    }

    private func explain(_ picture: KeptPicture, movie: () throws -> Data, number: Int) {
        let (offset, elapsed) = (picture.offset, picture.elapsed)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let bytes = try? movie(), (try? bytes.write(to: file)) != nil else {
            print("    the video itself can't be read")
            return
        }
        let memory = (try? fromMemory(picture, movie: bytes)) != nil
        let fromFile =
            (try? RunLoopWait.run {
                try await ExactFrameImage.image(
                    in: AVURLAsset(url: file),
                    milliseconds: offset,
                    elapsed: elapsed
                )
            }) != nil
        let why = try? RunLoopWait.run {
            await MovieLook.why(file, milliseconds: offset, elapsed: elapsed)
        }
        print("    from memory \(memory), from a file \(fromFile), \(why ?? "no answer")")
        guard
            let loose = try? RunLoopWait.run({
                try await MovieLook.loose(file, milliseconds: offset)
            })
        else {
            print("    without the exact check: no picture")
            return
        }
        let kept = URL(fileURLWithPath: folder)
            .appendingPathComponent("closed-\(picture.display)-\(number).png")
        try? FrameReader.writePNG(loose.image, to: kept)
        print(
            "    without the exact check: a picture from \(loose.milliseconds) ms,",
            "\(kept.lastPathComponent)"
        )
    }
}

enum MovieLook {
    static func loose(_ file: URL, milliseconds: Int) async throws -> LoosePicture {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.requestedTimeToleranceBefore = CMTime(value: 500, timescale: 1000)
        generator.requestedTimeToleranceAfter = CMTime(value: 500, timescale: 1000)
        let time = CMTime(value: Int64(milliseconds), timescale: 1000)
        let result = try await generator.image(at: time)
        return LoosePicture(image: result.image, milliseconds: result.actualTime.seconds * 1000)
    }

    static func why(_ file: URL, milliseconds: Int, elapsed: TimeInterval) async -> String {
        let asset = AVURLAsset(url: file)
        let apart = elapsed * 1000 - Double(milliseconds)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard tracks.count == 1, let track = tracks.first else {
                return "refused: \(tracks.count) video tracks"
            }
            let scale = try await track.load(.naturalTimeScale)
            let facts = "time scale \(scale), apart \(apart) ms"
            let isNear =
                scale == 1000
                ? abs(apart) <= 0.501 : scale == 600 && apart >= -0.001 && apart < 1.001
            guard isNear else { return "\(facts), refused: the two times differ" }
            let stored = CMTime(value: Int64(milliseconds), timescale: 1000)
            let time =
                scale == 600
                ? stored.convertScale(scale, method: .roundHalfAwayFromZero) : stored
            let range = try await track.load(.timeRange)
            let near = try samples(in: asset, track: track, around: time, whole: false)
            let whole = try samples(in: asset, track: track, around: time, whole: true)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var exact = "exact picture failed"
            do {
                let result = try await generator.image(at: time)
                exact = "exact picture from \(result.actualTime.seconds * 1000) ms"
            } catch {
                exact += " \(error)"
            }
            return
                "\(facts), track ends at \(range.end.seconds * 1000) ms, near it: \(near), whole video: \(whole), \(exact)"
        } catch {
            return "apart \(apart) ms, stopped by \(error)"
        }
    }

    private static func samples(
        in asset: AVURLAsset,
        track: AVAssetTrack,
        around time: CMTime,
        whole: Bool
    ) throws -> String {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return "the reader takes no output" }
        reader.add(output)
        if !whole {
            let tick = CMTime(value: 1, timescale: time.timescale)
            let lower = max(CMTime.zero, time - tick)
            reader.timeRange = CMTimeRange(start: lower, end: time + tick + tick)
        }
        guard reader.startReading() else {
            return "the reader doesn't start, \(reader.error.map { "\($0)" } ?? "no error")"
        }
        var times: [Double] = []
        var lastShown = "unknown"
        var empty = 0
        var many = 0
        while let sample = output.copyNextSampleBuffer() {
            let count = CMSampleBufferGetNumSamples(sample)
            if count == 0 { empty += 1 }
            if count > 1 { many += 1 }
            guard count > 0 else { continue }
            times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds * 1000)
            lastShown = "\(CMSampleBufferGetDuration(sample).seconds * 1000)"
        }
        let wanted = time.seconds * 1000
        let shown = times.sorted { abs($0 - wanted) < abs($1 - wanted) }.prefix(4).sorted()
        return
            "\(times.count) pictures, nearest \(shown), last \(times.max() ?? -1) shown for \(lastShown) ms, "
            + "\(empty) empty, \(many) joined, status \(reader.status.rawValue)"
            + (reader.error.map { ", \($0)" } ?? "")
    }
}
