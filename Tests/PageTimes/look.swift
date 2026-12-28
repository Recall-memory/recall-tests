import AppKit

setbuf(stdout, nil)
guard ProcessInfo.processInfo.environment["RECALL_CLOUD_JOB"] == "1" else {
    print("Only for a cloud Mac.")
    exit(3)
}

func line(_ value: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
    print(String(decoding: data, as: UTF8.self))
}

func shares(_ path: String) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return line(["file": path, "error": "not readable"]) }
    let (width, height) = (320, 240)
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drawn else { return line(["file": path, "error": "not drawn"]) }
    var (first, second) = (0, 0)
    for at in stride(from: 0, to: pixels.count, by: 4) {
        let (red, green, blue) = (Int(pixels[at]), Int(pixels[at + 1]), Int(pixels[at + 2]))
        if green > red + 60, green > blue + 60 { first += 1 }
        if red > green + 90, blue > green + 90 { second += 1 }
    }
    let all = Double(width * height) / 100
    line(["file": path, "first": Double(first) / all, "second": Double(second) / all])
}

let words = Array(CommandLine.arguments.dropFirst())
switch words.first ?? "" {
case "shares":
    for path in words.dropFirst() { shares(path) }
default:
    print("shares FILE ...")
    exit(2)
}
