import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import RecallScreen
import RecallStorage

package struct VisualRegion: Hashable, Sendable {
    package static let whole = 1_000
    package static let smallest = 10
    package static let largestArea = whole * whole / 2

    package let left: Int
    package let top: Int
    package let width: Int
    package let height: Int

    package init?(left: Int, top: Int, width: Int, height: Int) {
        let sides = Self.smallest...Self.whole
        guard sides.contains(width), sides.contains(height),
            width * height <= Self.largestArea,
            (0...(Self.whole - width)).contains(left),
            (0...(Self.whole - height)).contains(top)
        else { return nil }
        self.left = left
        self.top = top
        self.width = width
        self.height = height
    }

    package init?(_ text: String) {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in
            part.wholeMatch(of: /0|[1-9][0-9]{0,3}/).flatMap { Int($0.output) }
        }
        guard parts.count == 4, numbers.count == 4 else { return nil }
        self.init(left: numbers[0], top: numbers[1], width: numbers[2], height: numbers[3])
    }

    package var text: String { "\(left),\(top),\(width),\(height)" }
}

package struct VisualCrop: Hashable, Sendable {
    package static let largestFrame = 33_177_600

    package let region: VisualRegion
    package let frameWidth: Int
    package let frameHeight: Int

    package init?(region: VisualRegion, frameWidth: Int, frameHeight: Int) {
        guard frameWidth > 0, frameHeight > 0, frameWidth <= Self.largestFrame / frameHeight
        else { return nil }
        self.region = region
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        guard width < frameWidth || height < frameHeight else { return nil }
    }

    package var left: Int { region.left * frameWidth / VisualRegion.whole }
    package var top: Int { region.top * frameHeight / VisualRegion.whole }

    package var width: Int {
        Self.ceiling((region.left + region.width) * frameWidth) - left
    }

    package var height: Int {
        Self.ceiling((region.top + region.height) * frameHeight) - top
    }

    package var rect: CGRect { CGRect(x: left, y: top, width: width, height: height) }

    package var unit: CGRect {
        CGRect(
            x: Double(left) / Double(frameWidth),
            y: Double(top) / Double(frameHeight),
            width: Double(width) / Double(frameWidth),
            height: Double(height) / Double(frameHeight)
        )
    }

    func isUpright(size: CGSize, transform: CGAffineTransform) -> Bool {
        transform.isIdentity && size == CGSize(width: frameWidth, height: frameHeight)
    }

    private static func ceiling(_ thousandths: Int) -> Int {
        (thousandths + VisualRegion.whole - 1) / VisualRegion.whole
    }
}

extension VisualMovie {
    func nativeImage(milliseconds: Int, elapsed: TimeInterval, crop: VisualCrop)
        async throws -> CGImage
    {
        guard let url = URL(string: "recall-memory://visual/native.mp4") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(
            self,
            queue: DispatchQueue(label: "recall.visual.memory.native")
        )
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        guard crop.isUpright(size: size, transform: transform) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let image = try await ExactFrameImage.image(
            in: asset,
            milliseconds: milliseconds,
            elapsed: elapsed
        )
        return withExtendedLifetime(self) { image }
    }
}

extension RecallQueries {
    func visualRender(
        _ source: VisualSource,
        region: VisualRegion?,
        movies: inout [String: VisualMovie]
    ) async throws -> VisualStill {
        guard let region else { return try await visualRender(source, movies: &movies) }
        guard let mediaFiles, let frameID = source.frame.id else { throw VisualWithheld.unreadable }
        guard
            let crop = VisualCrop(
                region: region,
                frameWidth: source.segment.width,
                frameHeight: source.segment.height
            )
        else { throw VisualWithheld.sourceAmbiguous }
        let image: CGImage
        do {
            let file = source.segment.file
            if movies[file] == nil { movies.removeAll() }
            let movie = try movies[file] ?? VisualMovie(data: mediaFiles.store().read(file))
            movies[file] = movie
            image = try await movie.nativeImage(
                milliseconds: source.frame.offsetMilliseconds,
                elapsed: source.frame.capturedAt.timeIntervalSince(source.segment.startedAt),
                crop: crop
            )
        } catch {
            throw VisualWithheld.unreadable
        }
        guard image.width == crop.frameWidth, image.height == crop.frameHeight,
            let part = image.cropping(to: crop.rect),
            part.width == crop.width, part.height == crop.height
        else { throw VisualWithheld.sourceAmbiguous }
        guard let encoded = VisualJPEG.encode(part) else { throw VisualWithheld.tooLarge }
        return VisualStill(
            frameID: frameID,
            capturedAt: source.frame.capturedAt,
            displayID: source.frame.displayID,
            appName: source.appName,
            image: encoded.data,
            mimeType: VisualJPEG.mimeType,
            width: encoded.width,
            height: encoded.height,
            sha256: SHA256.hash(data: encoded.data).map { String(format: "%02x", $0) }.joined(),
            crop: crop
        )
    }
}

extension VisualTool {
    static let regionRules =
        "region must be left,top,width,height in thousandths of the screen from its top left, "
        + "like 350,400,400,300: whole numbers, width and height from "
        + "\(VisualRegion.smallest) to \(VisualRegion.whole), inside the screen, covering at "
        + "most half of it. A larger part is refused, never shrunk."

    static let regionNeeds = "region needs at and display, and no since, until or request."

    static let regionNote = "Part of the screen only. The rest of the frame was not shared."

    static func definition(_ limits: VisualLimits) -> JSONValue {
        guard limits.sharesOpenRange,
            case .object(var tool) = definition(regions: limits.regions)
        else { return definition(regions: limits.regions) }
        tool["description"] = .string(rangeDescription)
        if case .object(var schema)? = tool["inputSchema"],
            case .object(var properties)? = schema["properties"]
        {
            properties["at"] = .object(["type": "string", "description": .string(rangeAt)])
            schema["properties"] = .object(properties)
            tool["inputSchema"] = .object(schema)
        }
        return .object(tool)
    }

    static func definition(regions: Bool) -> JSONValue {
        guard regions, case .object(var tool) = definition,
            case .string(let description)? = tool["description"],
            case .object(var schema)? = tool["inputSchema"],
            case .object(var properties)? = schema["properties"]
        else { return definition }
        properties["region"] = .object([
            "type": "string",
            "description": .string(
                "One part of the screen at that time, as left,top,width,height in thousandths "
                    + "of the screen from its top left, like 350,400,400,300. Needs at and "
                    + "display. At most half the screen. A part up to "
                    + "\(VisualJPEG.steps[0].edge) screen pixels a side "
                    + "is usually shared unscaled, so small text stays readable. The reply "
                    + "says whether it was."
            ),
        ])
        schema["properties"] = .object(properties)
        tool["inputSchema"] = .object(schema)
        tool["description"] = .string(
            description + " With region, the result contains only the requested part of one still."
        )
        return .object(tool)
    }

    static func request(_ arguments: [String: JSONValue], regions: Bool) throws -> (
        call: VisualCall, region: VisualRegion?
    ) {
        guard regions, let asked = arguments["region"] else {
            return (try request(arguments), nil)
        }
        guard case .string(let text) = asked, let region = VisualRegion(text) else {
            throw APIError.badRequest(regionRules)
        }
        var rest = arguments
        rest["region"] = nil
        let call = try request(rest)
        guard case .ask(.instant, display: .some) = call else {
            throw APIError.badRequest(regionNeeds)
        }
        return (call, region)
    }

    static func disclosed(_ image: JSONValue, _ still: VisualStill) -> JSONValue {
        guard let crop = still.crop, case .object(var fields) = image else { return image }
        fields["region"] = .object([
            "asked": .string(crop.region.text),
            "left": .integer(crop.left),
            "top": .integer(crop.top),
            "width": .integer(crop.width),
            "height": .integer(crop.height),
            "frameWidth": .integer(crop.frameWidth),
            "frameHeight": .integer(crop.frameHeight),
            "native": .bool(still.width == crop.width && still.height == crop.height),
            "note": .string(regionNote),
        ])
        return .object(fields)
    }
}
