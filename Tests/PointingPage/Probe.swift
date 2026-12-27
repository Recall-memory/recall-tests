import CoreVideo
import Foundation

@testable import RecallScreen

func say(_ line: String) {
    print("POINT " + line)
    fflush(stdout)
}

func f(_ value: Double, _ places: Int = 1) -> String { String(format: "%.\(places)f", value) }

func spread(_ values: [Double]) -> String {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return "none" }
    let middle = sorted[sorted.count / 2]
    let high = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
    return "median \(f(middle, 2)) p95 \(f(high, 2)) max \(f(sorted.last ?? 0, 2))"
}

struct Samples: Sendable {
    static let enough = 20

    var vivid = 0
    var blue = 0
    var green = 0
    var colours = Set<Int>()

    static func read(_ buffer: CVPixelBuffer, inside area: CGRect? = nil) -> Samples? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard
            format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let part = (area ?? whole).intersection(whole)
        guard !part.isNull else { return Samples() }
        let columns = Int(part.minX * Double(width))..<Int(part.maxX * Double(width))
        let rows = Int(part.minY * Double(height))..<Int(part.maxY * Double(height))
        var found = Samples()
        for y in rows {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in columns {
                let blue = Int(row[2 * x])
                let red = Int(row[2 * x + 1])
                if blue >= 165, red >= 165 { found.vivid += 1 }
                if blue >= 200, red <= 125 { found.blue += 1 }
                if blue <= 70, red <= 60 { found.green += 1 }
                if area != nil { found.colours.insert(blue / 16 * 16 + red / 16) }
            }
        }
        return found
    }

    static func made(marked: Bool, green: Bool = false) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 400, PixelFormat.screen, nil, &created)
        guard let created else { return nil }
        CVPixelBufferLockBaseAddress(created, [])
        defer { CVPixelBufferUnlockBaseAddress(created, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(created, 1) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(created, 1)
        for y in 0..<200 {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<320 {
                let inside = marked && (100..<110).contains(x) && (50..<60).contains(y)
                row[2 * x] = inside ? (green ? 42 : 214) : 128
                row[2 * x + 1] = inside ? (green ? 26 : 230) : 128
            }
        }
        return created
    }

    static func check() -> Bool {
        let with = made(marked: true).flatMap { read($0)?.vivid }
        let without = made(marked: false).flatMap { read($0)?.vivid }
        let area = CGRect(x: 0.25, y: 0.2, width: 0.2, height: 0.2)
        let colours = made(marked: true).flatMap { read($0, inside: area)?.colours.count }
        say("pointcheck samples: with \(with ?? -1), without \(without ?? -1), colours \(colours ?? -1)")
        let green = made(marked: true, green: true).flatMap { read($0) }
        let isGreen = green?.green == 100 && green?.vivid == 0
        let isClean = made(marked: true).flatMap { read($0)?.green } == 0
        return with == 100 && without == 0 && colours == 2 && isGreen && isClean
    }
}
