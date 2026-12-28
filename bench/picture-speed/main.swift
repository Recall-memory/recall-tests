import AVFoundation
import Darwin
import Foundation
import UniformTypeIdentifiers

enum Way: String, CaseIterable {
    case plain
    case preciseTiming = "precise timing"
    case inParts = "answers in parts"
    case renewal = "renewal date"
    case onDemand = "on demand"
}

struct Problem: Error, CustomStringConvertible { var description: String }

final class Movie: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func assetWriter(
        _ writer: AVAssetWriter,
        didOutputSegmentData segmentData: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) { lock.withLock { data.append(segmentData) } }
    var joined: Data { lock.withLock { data } }
}

final class Loader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let data: Data
    let way: Way
    let queue = DispatchQueue(label: "loader")
    init(_ data: Data, _ way: Way) {
        self.data = data
        self.way = way
    }
    func resourceLoader(
        _ loader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = UTType.mpeg4Movie.identifier
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
            if way == .onDemand { info.isEntireLengthAvailableOnDemand = true }
            if way == .renewal { info.renewalDate = Date(timeIntervalSinceNow: 86_400) }
        }
        if let read = request.dataRequest {
            let start = Int(max(read.currentOffset, read.requestedOffset))
            let end =
                read.requestsAllDataToEndOfResource
                ? data.count : min(data.count, Int(read.requestedOffset) + read.requestedLength)
            let step = way == .inParts ? 65_536 : max(1, end - start)
            for at in stride(from: start, to: max(start, end), by: step) {
                read.respond(with: data.subdata(in: at..<min(at + step, end)))
            }
        }
        request.finishLoading()
        return true
    }
}

func make(_ codec: AVVideoCodecType) async throws -> Data {
    let made = Movie()
    let writer = AVAssetWriter(contentType: .mpeg4Movie)
    writer.outputFileTypeProfile = .mpeg4AppleHLS
    writer.preferredOutputSegmentInterval = CMTime(value: 60, timescale: 1)
    writer.initialSegmentStartTime = .zero
    writer.delegate = made
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [AVVideoCodecKey: codec, AVVideoWidthKey: 960, AVVideoHeightKey: 540]
    )
    input.mediaTimeScale = 1_000
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: nil
    )
    writer.add(input)
    guard writer.startWriting() else { throw Problem(description: "\(writer.error as Any)") }
    writer.startSession(atSourceTime: .zero)
    for index in 0..<240 {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else {
                throw Problem(description: "\(writer.error as Any)")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        var filled: CVPixelBuffer?
        CVPixelBufferCreate(
            nil,
            960,
            540,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary,
            &filled
        )
        guard let buffer = filled else { throw Problem(description: "buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
                throw Problem(description: "plane")
            }
            arc4random_buf(
                base,
                CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                    * CVPixelBufferGetHeightOfPlane(buffer, plane)
            )
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard
            adaptor.append(
                buffer,
                withPresentationTime: CMTime(value: Int64(index) * 500, timescale: 1_000)
            )
        else { throw Problem(description: "\(writer.error as Any)") }
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw Problem(description: "\(writer.error as Any)") }
    return made.joined
}

func picture(_ asset: AVURLAsset, _ index: Int) async throws -> Data {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let image = try await generator.image(at: CMTime(value: Int64(index) * 500, timescale: 1_000))
        .image
    guard let data = image.dataProvider?.data else { throw Problem(description: "pixels") }
    return data as Data
}

guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
    print("this only runs on GitHub's Macs")
    exit(64)
}

do {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    print("macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
    let movie: Data
    let codec: AVVideoCodecType
    do {
        movie = try await make(.hevc)
        codec = .hevc
    } catch {
        print("no HEVC here, using H.264")
        movie = try await make(.h264)
        codec = .h264
    }
    print("video of 120 s, \(movie.count / 1_000_000) MB, \(codec.rawValue)")
    let saved = URL(fileURLWithPath: "made-up-\(getpid()).mp4")
    defer { try? FileManager.default.removeItem(at: saved) }
    try movie.write(to: saved)
    let inOrder = Array(100..<130)
    let jumping = (0..<30).map { ($0 * 97 + 13) % 240 }
    var real: [Int: Data] = [:]
    for index in Set(inOrder + jumping) {
        real[index] = try await picture(AVURLAsset(url: saved), index)
    }

    @Sendable func fromMemory(_ index: Int, _ way: Way) async throws -> Data {
        let loader = Loader(movie, way)
        guard let url = URL(string: "memory-movie://local/\(UUID().uuidString).mp4") else {
            throw Problem(description: "address")
        }
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: way == .preciseTiming]
        )
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let data = try await picture(asset, index)
        return withExtendedLifetime(loader) { data }
    }

    for (index, way) in Way.allCases.enumerated() { _ = try await fromMemory(index, way) }
    var good = true
    for (name, indexes) in [
        ("in order", inOrder), ("jumping", jumping), ("in order again", inOrder),
        ("jumping again", jumping),
    ] {
        var times: [Way: [Double]] = [:]
        var same: [Way: Int] = [:]
        for (turn, index) in indexes.enumerated() {
            for step in Way.allCases.indices {
                let way = Way.allCases[(turn * 2 + step) % Way.allCases.count]
                let start = ContinuousClock.now
                let data = try await fromMemory(index, way)
                let took = (ContinuousClock.now - start).components
                if data == real[index] { same[way, default: 0] += 1 }
                times[way, default: []].append(
                    Double(took.seconds) * 1_000 + Double(took.attoseconds) / 1e15
                )
            }
        }
        for way in Way.allCases {
            let sorted = (times[way] ?? []).sorted()
            print(
                String(
                    format:
                        "%@, %@: %d of %d pictures the same, middle %.1f ms, slowest tenth from %.1f ms",
                    name,
                    way.rawValue,
                    same[way, default: 0],
                    indexes.count,
                    sorted[15],
                    sorted[27]
                )
            )
            if same[way, default: 0] != indexes.count { good = false }
        }
    }
    for way in Way.allCases {
        let same = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for index in jumping.prefix(8) {
                group.addTask { (index, try await fromMemory(index, way)) }
            }
            var same = 0
            for try await (index, data) in group where data == real[index] { same += 1 }
            return same
        }
        print("8 at once, \(way.rawValue): \(same) of 8 pictures the same")
        if same != 8 { good = false }
    }
    print(good ? "ALL THE SAME" : "NOT THE SAME")
    print("picture-speed ran through")
    if !good { throw Problem(description: "other pictures") }
} catch {
    print("failed: \(error)")
    exit(1)
}
