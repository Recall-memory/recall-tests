import CoreGraphics
import CoreImage
import CoreML
import Foundation
import VideoToolbox
import Vision

@testable import RecallScreen

enum Pictures {
    static func graphics() -> (mb: Double, regions: Int) {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/vmmap")
        task.arguments = ["-summary", "\(getpid())"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return (-1, -1) }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        func size(_ word: Substring) -> Double {
            let value = Double(word.dropLast()) ?? 0
            return word.hasSuffix("G") ? value * 1_024 : word.hasSuffix("M") ? value : value / 1_024
        }
        var total = 0.0
        var regions = 0
        for line in text.split(separator: "\n") where line.hasPrefix("IOAccelerator") {
            let parts = line.split(separator: " ").filter { $0.first?.isNumber == true }
            guard parts.count >= 8 else { continue }
            total += size(parts[2]) + size(parts[3])
            regions += Int(parts[7]) ?? 0
        }
        return (total, regions)
    }

    static func image(_ index: Int, _ screen: SyntheticScreen) -> CGImage? {
        guard let frame = screen.frame(at: Double(index) * 7 + 21, start: Date(timeIntervalSince1970: 0)) else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(frame.pixelBuffer, options: nil, imageOut: &image)
        return image
    }

    nonisolated(unsafe) static let sequence = VNSequenceRequestHandler()

    static func words(_ request: VNRecognizeTextRequest) -> String {
        (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.sorted().joined(separator: "\n")
    }

    static func plain(_ image: CGImage, _ request: VNRecognizeTextRequest) throws -> String {
        try VNImageRequestHandler(cgImage: image).perform([request])
        return words(request)
    }

    static func request() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        return request
    }

    static func read(_ image: CGImage, _ variant: String, _ shared: VNRecognizeTextRequest) throws -> String {
        switch variant {
        case "pool", "real": return try autoreleasepool { try OCRTextReader.text(in: image) }
        case "reuse": return try autoreleasepool { try plain(image, shared) }
        case "cpu":
            return try autoreleasepool {
                let request = request()
                for (stage, devices) in try request.supportedComputeStageDevices {
                    let cpu = devices.first { if case .cpu = $0 { true } else { false } }
                    if let cpu { request.setComputeDevice(cpu, for: stage) }
                }
                return try plain(image, request)
            }
        case "none": return ""
        case "software":
            return try autoreleasepool {
                let request = request()
                let context = CIContext(options: [.useSoftwareRenderer: true])
                try VNImageRequestHandler(cgImage: image, options: [.ciContext: context]).perform([request])
                return words(request)
            }
        case "sequence":
            return try autoreleasepool {
                let request = request()
                try sequence.perform([request], on: image)
                return words(request)
            }
        case "rev2":
            return try autoreleasepool {
                let request = request()
                request.revision = VNRecognizeTextRequestRevision2
                return try plain(image, request)
            }
        case "gray":
            return try autoreleasepool {
                guard let context = CGContext(
                    data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { throw CocoaError(.featureUnsupported) }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                guard let flat = context.makeImage() else { throw CocoaError(.featureUnsupported) }
                return try plain(flat, request())
            }
        case "fast":
            return try autoreleasepool {
                let request = request()
                request.recognitionLevel = .fast
                return try plain(image, request)
            }
        case "find":
            return try autoreleasepool {
                let request = VNDetectTextRectanglesRequest()
                try VNImageRequestHandler(cgImage: image).perform([request])
                return "\(request.results?.count ?? 0)"
            }
        default: return try OCRTextReader.text(in: image)
        }
    }

    static func run(_ variant: String, reads: Int) {
        let screen = SyntheticScreen(width: 2_056, height: 1_328)
        let queue = DispatchQueue(label: "soak.pictures", qos: .utility)
        let shared = request()
        if let devices = try? shared.supportedComputeStageDevices {
            say("P \(variant) devices \(devices.map { "\($0.key.rawValue): \($0.value.map { "\($0)".prefix(24) })" })")
        }
        var letters = 0
        var failed = 0
        var seconds = 0.0
        func show(_ name: String) {
            let use = Usage.of()
            let held = graphics()
            say("P \(variant) \(name) mb=\(f(use.footprint)) heap=\(f(mallocMB())) gfx=\(f(held.mb)) regions=\(held.regions) port=\(portCount()) cpu=\(f(use.cpu)) read_s=\(f(seconds)) letters=\(letters) failed=\(failed)")
        }
        show("start")
        for index in 1...reads {
            queue.sync {
                autoreleasepool {}
                guard let image = image(variant == "same" ? 1 : index, screen) else { return }
                let begin = Date()
                do { letters += try read(image, variant, shared).count } catch { failed += 1 }
                seconds += Date().timeIntervalSince(begin)
            }
            if variant == "paced" { Thread.sleep(forTimeInterval: 1.5) }
            if variant == "real" { Thread.sleep(forTimeInterval: 4.8) }
            if index == 1 || index == 10 || index % (variant == "real" ? 5 : 50) == 0 { show("reads \(index)") }
        }
        Thread.sleep(forTimeInterval: 40)
        show("idle 40 s")
        Thread.sleep(forTimeInterval: 80)
        show("idle 2 min")
        malloc_zone_pressure_relief(nil, 0)
        Thread.sleep(forTimeInterval: 2)
        show("after relief")
    }
}
