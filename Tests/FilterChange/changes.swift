import AVFoundation
import AppKit
import ScreenCaptureKit

setbuf(stdout, nil)
let rate = 48_000.0, pitch = 6000.0, size = 0.1
let pairs = [(5400.0, 6600.0), (5100.0, 6900.0), (6300.0, 5700.0)]

func loudness(_ samples: ArraySlice<Float>, _ pitch: Double) -> Double {
    let count = Double(samples.count), turn = 2 * Double.pi * pitch / rate
    var real = 0.0, imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let shape = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / count)
        real += Double(sample) * shape * cos(turn * Double(index))
        imaginary += Double(sample) * shape * sin(turn * Double(index))
    }
    return 20 * log10(max(4 * (real * real + imaginary * imaginary).squareRoot() / count, 1e-9))
}

func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
func text(_ value: Double) -> String { String(format: "%.3f", value) }

final class Listener: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [(at: Double, samples: [Float])] = []

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        let at = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        try? buffer.withAudioBufferList { list, _ in
            guard let data = list.first?.mData, let bytes = list.first?.mDataByteSize else { return }
            let new = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(bytes) / 4))
            lock.withLock { parts.append((at, new)) }
        }
    }

    func steps(_ from: Double, _ to: Double) {
        let found = lock.withLock { parts.filter { $0.at >= from && $0.at < to } }
        let gaps = zip(found, found.dropFirst()).map { ($1.at - $0.at - Double($0.samples.count) / rate) * 1000 }
        let over = [1.0, 2, 5, 10, 15, 20, 50].map { limit in "\(Int(limit)) ms: \(gaps.filter { abs($0) > limit }.count)" }.joined(separator: ", ")
        let count = found.dropLast().reduce(0) { $0 + $1.samples.count }
        let drift = found.count > 1 ? (found.last!.at - found[0].at - Double(count) / rate) * 1000 : 0
        print("one app for 60 s: \(found.count) parts, sizes \(Set(found.map(\.samples.count)).sorted()), between parts \(text(gaps.min() ?? 0)) to \(text(gaps.max() ?? 0)) ms, over \(over), all together \(text(drift)) ms")
    }

    func between(_ from: Double, _ to: Double) -> (samples: [Float], start: Double, hole: Double) {
        let found = lock.withLock { parts.filter { $0.at + Double($0.samples.count) / rate > from && $0.at < to } }
        var samples: [Float] = [], hole = 0.0, next = found.first?.at ?? to
        for part in found {
            hole = max(hole, abs(part.at - next))
            samples += part.samples
            next = part.at + Double(part.samples.count) / rate
        }
        hole = max(hole, (found.first?.at ?? to) - from, to - next)
        return (samples, found.first?.at ?? to, hole)
    }
}

@MainActor func run() async throws -> Bool {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "Changes"
    window.orderFront(nil)
    let engine = AVAudioEngine(), format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    var phase = 0.0
    let source = AVAudioSourceNode(format: format) { _, _, frames, list in
        let out = UnsafeMutableAudioBufferListPointer(list)[0].mData!.assumingMemoryBound(to: Float.self)
        for index in 0..<Int(frames) {
            out[index] = Float(sin(phase) * size)
            phase += 2 * Double.pi * pitch / rate
        }
        return noErr
    }
    engine.attach(source)
    engine.connect(source, to: engine.mainMixerNode, format: format)
    try engine.start()
    await pause(2)

    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let own = content.applications.filter { $0.processID == getpid() }
    print("own app in the list: \(own.count)")
    guard let display = content.displays.first, own.count == 1 else { return false }
    let nothing = SCContentFilter(display: display, including: [], exceptingWindows: [])
    let one = SCContentFilter(display: display, including: own, exceptingWindows: [])
    let setup = SCStreamConfiguration()
    setup.capturesAudio = true
    setup.excludesCurrentProcessAudio = false
    setup.sampleRate = Int(rate)
    setup.channelCount = 1
    setup.width = 2
    setup.height = 2
    let listener = Listener()
    let stream = SCStream(filter: nothing, configuration: setup, delegate: nil)
    try stream.addStreamOutput(listener, type: .audio, sampleHandlerQueue: DispatchQueue(label: "changes"))
    try await stream.startCapture()
    await pause(2)

    let first = now()
    await pause(1.5)
    let before = listener.between(first, first + 1)
    print("nothing named from the start: \(before.samples.count) samples in 1 s, longest hole \(text(before.hole)) s")
    var found = 0
    for turn in 1...24 {
        let starts = turn % 2 == 1, call = now()
        try await stream.updateContentFilter(starts ? one : nothing)
        let back = now()
        await pause(1.5)
        let heard = listener.between(call - 0.5, back + 0.8), samples = heard.samples
        let loud = stride(from: 0, to: max(samples.count - 48, 0), by: 48).map { start in
            samples[start..<start + 48].map { abs(Double($0)) }.max()! / size
        }
        let edge = starts ? loud.firstIndex { $0 > 0.05 } : loud.lastIndex { $0 > 0.05 }
        guard let edge else {
            print("change \(turn), \(starts ? "one app" : "nothing"): no edge found, \(samples.count) samples, longest hole \(text(heard.hole)) s")
            continue
        }
        let full = starts ? loud[edge...].firstIndex { $0 > 0.9 } : loud[...edge].lastIndex { $0 > 0.9 }
        found += 1
        var gaps: [String] = []
        for (other, silent) in pairs {
            let levels = stride(from: 0, to: max(samples.count - 4_800, 0), by: 2_400).map { start in
                (loudness(samples[start..<start + 4_800], other), loudness(samples[start..<start + 4_800], silent))
            }.filter { $0.0 > -80 }
            gaps.append("\(Int(other)) \(levels.max { $0.0 - $0.1 < $1.0 - $1.1 }.map { String(format: "%.1f dB, difference %.1f", $0.0, $0.0 - $0.1) } ?? "quiet")")
        }
        print("change \(turn), \(starts ? "one app" : "nothing"): call \(text(back - call)) s, edge \(text(heard.start + Double(edge) / 1000 - call)) s after the call, \(full.map { abs($0 - edge) } ?? -1) ms from 5% to 90%, longest hole \(text(heard.hole)) s | \(gaps.joined(separator: " | "))")
    }
    try await stream.updateContentFilter(one)
    await pause(1)
    let from = now()
    await pause(60)
    let to = now()
    await pause(1)
    listener.steps(from, to)
    try await stream.stopCapture()
    return found == 24
}

print("may capture \(CGPreflightScreenCaptureAccess())")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.global().asyncAfter(deadline: .now() + 240) { print("took too long"); exit(2) }
Task { @MainActor in
    do { exit(try await run() ? 0 : 1) } catch { print("stopped: \(error)"); exit(1) }
}
app.run()
