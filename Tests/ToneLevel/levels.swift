import AVFoundation
import AppKit
import ScreenCaptureKit
import WebKit

setbuf(stdout, nil)
let pitches = [500.0, 1400, 2000, 4500, 5100, 5400, 6000, 6300, 7500]
let size = 0.1, rate = 48_000.0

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

final class Listener: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        try? buffer.withAudioBufferList { list, _ in
            guard let data = list.first?.mData, let bytes = list.first?.mDataByteSize else { return }
            let new = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(bytes) / 4)
            lock.withLock { samples += new }
        }
    }

    func forget() { lock.withLock { samples = [] } }
    func heard() -> [Float] { lock.withLock { samples } }
}

final class Player {
    private let engine = AVAudioEngine()

    init(_ pitch: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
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
    }

    func stop() { engine.stop() }
}

func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

func level(_ listener: Listener, _ pitch: Double) async -> Double? {
    await pause(1.5)
    listener.forget()
    await pause(1.5)
    let samples = listener.heard()
    guard samples.count > 48_000 else { return nil }
    return stride(from: 0, through: 43_200, by: 4_800).map { loudness(samples[$0..<$0 + 4_800], pitch) }.min()
}

func show(_ level: Double?) -> String { level.map { String(format: "%.1f dB", $0) } ?? "no samples" }

@MainActor func run() async throws -> Bool {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    guard let display = content.displays.first else { return false }
    let setup = SCStreamConfiguration()
    setup.capturesAudio = true
    setup.excludesCurrentProcessAudio = false
    setup.sampleRate = Int(rate)
    setup.channelCount = 1
    setup.width = 2
    setup.height = 2
    let listener = Listener()
    let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
    let stream = SCStream(filter: filter, configuration: setup, delegate: nil)
    try stream.addStreamOutput(listener, type: .audio, sampleHandlerQueue: DispatchQueue(label: "levels"))
    try await stream.startCapture()

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    let options = WKWebViewConfiguration()
    options.mediaTypesRequiringUserActionForPlayback = []
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100), configuration: options)
    window.contentView?.addSubview(view)
    window.orderFront(nil)

    print("played at \(String(format: "%.1f", 20 * log10(size))) dB, quietest tenth of a second of one second")
    var isSame = true
    for pitch in pitches {
        let player = try Player(pitch)
        let program = await level(listener, pitch)
        player.stop()
        await pause(0.5)
        view.loadHTMLString(
            "<script>const c=new AudioContext(),o=c.createOscillator(),g=c.createGain();g.gain.value=\(size);o.frequency.value=\(pitch);o.connect(g);g.connect(c.destination);o.start();c.resume()</script>",
            baseURL: URL(string: "https://tone.example"))
        await pause(1)
        let web = await level(listener, pitch)
        view.loadHTMLString("", baseURL: nil)
        await pause(1)
        let silent = await level(listener, pitch)
        print("\(Int(pitch)) Hz: program \(show(program)), web page \(show(web)), nothing playing \(show(silent))")
        for found in [program, web] { isSame = isSame && found.map { abs($0 + 20) < 1 } == true }
    }
    try await stream.stopCapture()
    print(isSame ? "EVERY PITCH WITHIN 1 dB" : "NOT EVERY PITCH WITHIN 1 dB")
    return isSame
}

print("may capture \(CGPreflightScreenCaptureAccess())")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.global().asyncAfter(deadline: .now() + 240) { print("took too long"); exit(2) }
Task { @MainActor in
    do { exit(try await run() ? 0 : 1) } catch { print("stopped: \(error)"); exit(1) }
}
app.run()
